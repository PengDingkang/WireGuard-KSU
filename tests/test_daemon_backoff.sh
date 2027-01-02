#!/bin/sh
set -eu
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
test_shell=${WGKSU_TEST_SHELL:-sh}
test_tmp=$(mktemp -d)
trap 'rm -rf "$test_tmp"' 0
mkdir -p "$test_tmp/data" "$test_tmp/requests"
sed -e "s|^wg_data=.*|wg_data=\"$test_tmp/data\"|" \
    -e "s|^wg_module=.*|wg_module=\"$test_tmp/module\"|" "$repo_dir/wgksu" |
  awk '$0=="case \"$1\" in" {exit} {print}' > "$test_tmp/lib"

# Execute each loop in a separate shell because the daemon installs EXIT traps.
cat > "$test_tmp/supervisor" <<'EOF'
. "$TEST_LIB"
daemon_claim_pidfile() { :; }
daemon_with_pidfile_lock() { :; }
daemon_keep_pidfile() { :; }
daemon_release_pidfile() { :; }
tick=0
fake_now=1000
date() { echo "$fake_now"; }
supervisor_has_work() {
  sup_notif=1
  sup_autotunnel=0
  sup_running=1
  case "$tick" in
    9) sup_running=0 ;;
    11|12|13|14|15) sup_autotunnel=1 ;;
  esac
}
get_underlay_signature() {
  if [ "$tick" -ge 6 ]; then echo mobile; else echo wifi; fi
}
get_underlay_fingerprint() { get_underlay_signature; }
notif_ensure_daemon() { :; }
detect_network_state() { net_transport=wifi; net_wifi_ssid=test; net_sim_slot=unknown; }
sync_status_notification() { notif_delivered=1; }
endpoint_routes_missing() { return 1; }
supervisor_reresolve() { :; }
tunnel_operation() { :; }
get_android_unvalidated_netids() { :; }
any_running() { return 1; }
auto_tunnel_apply_detected() { at_apply_changed=0; }
supervisor_wait() {
  tick=$((tick + 1))
  printf '%s ' "$1" >> "$TEST_LOG"
  fake_now=$((fake_now + $1))
  [ "$tick" -lt 16 ] || exit 0
}
auto_tunnel_watch
EOF
TEST_LIB="$test_tmp/lib" TEST_LOG="$test_tmp/supervisor.log" WGKSU_NOTIF_DIR="$test_tmp/requests" busybox=busybox \
  "${WGKSU_TEST_SHELL:-sh}" "$test_tmp/supervisor"
# Runtime timers advance only after fake wall time elapses, so the first
# stable 30-second interval begins after four 10-second samples (initial tick
# itself contributes zero elapsed seconds).
expected='10 10 10 10 30 30 30 10 30 300 10 10 10 10 10 10 '
actual=$(cat "$test_tmp/supervisor.log")
[ "$actual" = "$expected" ] || { echo "FAIL: supervisor intervals: $actual" >&2; exit 1; }
echo 'supervisor intervals and handoff reset passed'

echo 'an interrupted strict-DNS start is recovered after 60 seconds with no tunnel'
cat > "$test_tmp/recover" <<'EOF'
. "$TEST_LIB"
daemon_claim_pidfile() { :; }
daemon_with_pidfile_lock() { :; }
daemon_keep_pidfile() { :; }
daemon_release_pidfile() { :; }
get_underlay_signature() { echo wifi; }
get_underlay_fingerprint() { echo stable; }
fake_now=0
date() { echo "$fake_now"; }
: > "$wg_data/.dns-pending"
tunnel_operation() {
  echo "$fake_now:$*" >> "$TEST_LOG"
  rm -f "$wg_data/.dns-pending"
}
supervisor_wait() {
  [ "$fake_now" -lt 120 ] || exit 1
  fake_now=$((fake_now + $1))
}
auto_tunnel_watch
EOF
TEST_LIB="$test_tmp/lib" TEST_LOG="$test_tmp/recover.log" busybox=busybox "$test_shell" "$test_tmp/recover"
[ "$(cat "$test_tmp/recover.log")" = '60:recover-dns' ] || exit 1

echo 'DNS state that cannot be restored is retried less and less often'
cat > "$test_tmp/recover-backoff" <<'EOF'
. "$TEST_LIB"
daemon_claim_pidfile() { :; }
daemon_with_pidfile_lock() { :; }
daemon_keep_pidfile() { :; }
daemon_release_pidfile() { :; }
get_underlay_signature() { echo wifi; }
get_underlay_fingerprint() { echo stable; }
fake_now=0
date() { echo "$fake_now"; }
: > "$wg_data/.dns-pending"
tunnel_operation() { printf '%s ' "$fake_now" >> "$TEST_LOG"; }
supervisor_wait() {
  [ "$fake_now" -lt 2000 ] || exit 0
  fake_now=$((fake_now + $1))
}
auto_tunnel_watch
EOF
TEST_LIB="$test_tmp/lib" TEST_LOG="$test_tmp/recover-backoff.log" busybox=busybox "$test_shell" "$test_tmp/recover-backoff"
actual=$(cat "$test_tmp/recover-backoff.log")
[ "$actual" = '60 180 420 900 1860 ' ] || { echo "FAIL: recovery backoff: $actual" >&2; exit 1; }
rm -f "$test_tmp/data/.dns-pending"

echo 'supervisor CE retry backs off to 60s and delivers after unlock'
cat > "$test_tmp/ce" <<'EOF'
. "$TEST_LIB"
daemon_claim_pidfile() { :; }
daemon_with_pidfile_lock() { :; }
daemon_keep_pidfile() { :; }
daemon_release_pidfile() { :; }
supervisor_has_work() { sup_notif=1; sup_autotunnel=0; sup_running=0; }
get_underlay_signature() { echo wifi; }
notif_ensure_daemon() { :; }
get_notification_enabled() { echo 1; }
load_status_strings() { status_locale=en; }
detect_network_state() { net_transport=none; }
primary_iface_name() { echo wg0; }
iface_running() { return 1; }
get_notif_block_label() { :; }
ensure_companion_installed() { return 0; }
getprop() { [ "$tick" -lt 6 ] && echo false || echo true; }
am() { echo "$fake_now" >> "$TEST_LOG"; echo 'Broadcast completed: result=7135'; }
tick=0
fake_now=1000
date() { echo "$fake_now"; }
supervisor_wait() {
  if [ "$tick" -lt 6 ]; then
    [ "$notif_retry_delay:${notif_skip:-0}:${notif_backoff:-0}" = 10:0:0 ] || exit 1
    case "$tick:$1:$notif_ce_delay" in
      0:10:20|1:20:40|2:40:60|3:60:60|4:60:60|5:60:60) ;;
      *) echo "unexpected CE schedule tick=$tick sleep=$1 next=$notif_ce_delay" >&2; exit 1 ;;
    esac
    fake_now=$((fake_now + $1))
    tick=$((tick + 1))
  else
    [ "$1:$notif_delivered" = 300:1 ] || exit 1
    [ "$notif_ce_delay" = 10 ] || exit 1
    exit 0
  fi
}
auto_tunnel_watch
EOF
TEST_LIB="$test_tmp/lib" TEST_LOG="$test_tmp/ce.log" busybox=busybox "$test_shell" "$test_tmp/ce"
# Six locked waits total 250s. The first check after unlock sends one UPDATE.
[ "$(cat "$test_tmp/ce.log")" = 1250 ] || exit 1
echo 'supervisor CE retry cap and unlock recovery passed'


# A notification-only supervisor must also recover without an unblock event.
cat > "$test_tmp/blocked" <<'EOF'
. "$TEST_LIB"
daemon_claim_pidfile() { :; }
daemon_with_pidfile_lock() { :; }
daemon_keep_pidfile() { :; }
daemon_release_pidfile() { :; }
supervisor_has_work() { sup_notif=1; sup_autotunnel=0; sup_running=0; }
get_underlay_signature() { echo wifi; }
notif_ensure_daemon() { :; }
detect_network_state() { :; }
fake_now=0
date() { echo "$fake_now"; }
touch "$notif_blocked_file"
sync_status_notification() {
  notif_suppressed=1
  if [ "$2" = refresh ]; then echo "$fake_now" >> "$TEST_LOG"; fi
}
supervisor_wait() {
  [ "$1" = 300 ] || exit 1
  [ "$fake_now" -lt 3600 ] || exit 0
  fake_now=$((fake_now + $1))
}
auto_tunnel_watch
EOF
TEST_LIB="$test_tmp/lib" TEST_LOG="$test_tmp/blocked.log" busybox=busybox "$test_shell" "$test_tmp/blocked"
[ "$(cat "$test_tmp/blocked.log")" = "1800
3600" ] || exit 1
echo 'notification-only blocked probes occur once per 30 minutes'

# Run the real supervisor loop with a burst during work and another burst
# while waiting. Its first sample is immediate, then one sample at +5s.
cat > "$test_tmp/storm" <<'EOF'
. "$TEST_LIB"
daemon_claim_pidfile() { :; }
daemon_with_pidfile_lock() { :; }
daemon_keep_pidfile() { :; }
daemon_release_pidfile() { :; }
supervisor_has_work() { sup_notif=0; sup_autotunnel=1; sup_running=1; }
get_underlay_signature() { echo stable; }
detect_network_state() { echo sample >> "$TEST_LOG"; net_transport=none; }
endpoint_routes_missing() { return 1; }
supervisor_reresolve() { echo "check $sup_now" >> "$TEST_LOG"; }
tunnel_operation() { echo "$*" >> "$TEST_LOG"; }
fake_now=1000
date() { echo "$fake_now"; }
supervisor_wake_cooldown_wait() {
  fake_now=$((fake_now + $1))
  supervisor_wake_signal
}
supervisor_wait() {
  case "$fake_now" in
    1000)
      for burst in 1 2 3 4 5; do supervisor_wake_signal; done
      fake_now=1001 ;;
    1005)
      [ "$sup_wake_requested" = 0 ] || exit 1
      supervisor_wake_signal
      fake_now=1012 ;;
    1012) exit 0 ;;
    *) exit 1 ;;
  esac
}
auto_tunnel_watch
EOF
TEST_LIB="$test_tmp/lib" TEST_LOG="$test_tmp/storm.log" busybox=busybox \
  "${WGKSU_TEST_SHELL:-sh}" "$test_tmp/storm"
[ "$(cat "$test_tmp/storm.log")" = 'check 1000
sample
check 1005
check 1012' ] || { cat "$test_tmp/storm.log" >&2; exit 1; }
echo 'supervisor wake coalescing and elapsed sampling passed'

# An endpoint route that cannot be restored: one immediate attempt, then only
# the 120-second repair. A handoff and a new SSID still get a full repair.
cat > "$test_tmp/repairs" <<'EOF'
. "$TEST_LIB"
daemon_claim_pidfile() { :; }
daemon_with_pidfile_lock() { :; }
daemon_keep_pidfile() { :; }
daemon_release_pidfile() { :; }
supervisor_has_work() { sup_notif=0; sup_autotunnel=1; sup_running=1; }
any_running() { return 0; }
any_shared_running() { return 1; }
dns_policy_wanted() { return 1; }
tick=0
fake_now=1000
date() { echo "$fake_now"; }
get_underlay_signature() { if [ "$tick" -ge 28 ]; then echo mobile; else echo wifi; fi; }
get_underlay_fingerprint() { if [ "$tick" -ge 28 ]; then echo c; elif [ "$tick" -ge 26 ]; then echo b; elif [ "$tick" -ge 25 ]; then echo flushed; else echo a; fi; }
detect_network_state() {
  net_transport=wifi; net_sim_slot=none; net_wifi_ssid=Home
  [ "$tick" -lt 26 ] || net_wifi_ssid=Cafe
}
auto_tunnel_apply_detected() { at_apply_changed=0; }
endpoint_routes_missing() { [ "$tick" -ge 2 ] && [ "$tick" -lt 25 ]; }
supervisor_reresolve() { :; }
get_android_unvalidated_netids() { :; }
repair_endpoint_routes() { echo "$tick:${2:-full}" >> "$TEST_LOG"; }
supervisor_wait() {
  tick=$((tick + 1)); fake_now=$((fake_now + 10))
  [ "$tick" -lt 30 ] || exit 0
}
auto_tunnel_watch
EOF
TEST_LIB="$test_tmp/lib" TEST_LOG="$test_tmp/repairs.log" busybox=busybox \
  "${WGKSU_TEST_SHELL:-sh}" "$test_tmp/repairs"
actual=$(tr '\n' ' ' < "$test_tmp/repairs.log")
[ "$actual" = '0:full 2:periodic 14:periodic 25:periodic 26:full 28:1 ' ] || { echo "FAIL: repairs: $actual" >&2; exit 1; }
echo 'an unrestorable endpoint route does not repair forever, a new SSID is handled at once'

cat > "$test_tmp/watcher" <<'EOF'
. "$TEST_LIB"
daemon_claim_pidfile() { :; }
daemon_with_pidfile_lock() { :; }
daemon_keep_pidfile() { :; }
daemon_release_pidfile() { :; }
notif_inotifyd_available() { notif_inotifyd=test; }
notification_wanted() { return 0; }
notif_run_inotifyd() { return 1; }
getprop() {
  case "$TEST_MODE:$tick" in
    locked:0|locked:1|locked:2|locked:3) echo false ;;
    locked:4) echo unknown ;;
    *) echo true ;;
  esac
}
cmd() { echo RUNNING_UNLOCKING; }
if [ "$TEST_MODE" = fifo ]; then
  mkfifo() { return 1; }
fi
tick=0
notif_watch_sleep() {
  tick=$((tick + 1))
  printf '%s ' "$1" >> "$TEST_LOG"
  case "$TEST_MODE:$tick" in
    directory:5|locked:8) mkdir "$notif_req_dir" ;;
    directory:6) rmdir "$notif_req_dir" ;;
  esac
  [ "$tick" -lt 9 ] || exit 0
}
notif_watch
EOF
for mode in directory locked inotify fifo; do
  expected='1 2 4 8 16 32 60 60 60 '
  if [ "$mode" = directory ]; then
    rmdir "$test_tmp/requests"
    expected='10 20 40 60 60 1 10 20 40 '
  elif [ "$mode" = locked ]; then
    rmdir "$test_tmp/requests" 2>/dev/null || true
    expected='10 10 10 10 10 10 20 40 1 '
  else
    mkdir -p "$test_tmp/requests"
  fi
  TEST_MODE="$mode" TEST_LIB="$test_tmp/lib" TEST_LOG="$test_tmp/$mode.log" WGKSU_NOTIF_DIR="$test_tmp/requests" busybox=busybox \
    "${WGKSU_TEST_SHELL:-sh}" "$test_tmp/watcher"
  actual=$(cat "$test_tmp/$mode.log")
  [ "$actual" = "$expected" ] || { echo "FAIL: $mode watcher backoff: $actual" >&2; exit 1; }
done
echo 'watcher stop reaps its interrupted sleep and FIFO before KILL'
mkdir -p "$test_tmp/sleep-bin" "$test_tmp/stop-data"
cat > "$test_tmp/sleep-bin/sleep" <<'EOF'
#!/bin/sh
printf '%s\n' "$$" > "$TEST_SLEEP_PID"
exec /bin/sleep "$@"
EOF
chmod +x "$test_tmp/sleep-bin/sleep"
cat > "$test_tmp/stop-watcher" <<'EOF'
. "$TEST_LIB"
wg_data="$TEST_DATA"
wgksu_self="$0"
notif_pid_file="$wg_data/notifwatch.pid"
notif_req_dir="$TEST_DATA/not-visible-until-unlock"
notif_req_file="$notif_req_dir/action.req"
notif_inotifyd_available() { notif_inotifyd=test; return 0; }
notification_wanted() { return 0; }
getprop() { echo false; }
daemon_claim_pidfile() {
  printf '%s\n' "$$" > "$1"
  printf '%s %s\n' "$$" "$(proc_starttime "$$")" > "$1.identity"
}
daemon_keep_pidfile() { return 0; }
case "$1" in
  notif-watch) notif_watch ;;
  daemon-claim-pidfile-locked) shift; daemon_pidfile_locked "$@" ;;
  *) exit 2 ;;
esac
EOF
PATH="$test_tmp/sleep-bin:$PATH" TEST_LIB="$test_tmp/lib" TEST_DATA="$test_tmp/stop-data" \
  TEST_SLEEP_PID="$test_tmp/sleeper.pid" busybox=busybox "$test_shell" "$test_tmp/stop-watcher" notif-watch &
watcher=$!
tries=0
while [ ! -s "$test_tmp/sleeper.pid" ]; do
  tries=$((tries + 1)); [ "$tries" -lt 100 ] || { echo 'watcher did not enter CE wait' >&2; exit 1; }
  command sleep 0.02
done
sleeper=$(cat "$test_tmp/sleeper.pid")
mkfifo "$test_tmp/stop-data/.notif-events.$watcher"
(
  export busybox=busybox
  # shellcheck disable=SC1091
  . "$test_tmp/lib"
  wg_data="$test_tmp/stop-data"
  export wgksu_self="$test_tmp/stop-watcher"
  notif_pid_file="$wg_data/notifwatch.pid"
  # shellcheck disable=SC2317,SC2329
  daemon_with_pidfile_lock() { daemon_pidfile_locked "$@"; }
  # Check the signal directly. mksh may report status 0 after an EXIT trap.
  # shellcheck disable=SC2317,SC2329
  kill() {
    case "$1" in -TERM|-KILL) echo "$*" >> "$test_tmp/signals" ;; esac
    command kill "$@"
  }
  started=$(date +%s)
  daemon_stop_pidfile "$notif_pid_file" notif-watch
  elapsed=$(($(date +%s) - started))
  [ "$elapsed" -lt 3 ] || { echo "watcher stop waited ${elapsed}s" >&2; exit 1; }
)
[ "$(cat "$test_tmp/signals")" = "-TERM $watcher" ] || { echo 'unexpected stop signals' >&2; exit 1; }
wait "$watcher" 2>/dev/null || true
if kill -0 "$sleeper" 2>/dev/null; then echo 'orphan sleep remained after TERM cleanup' >&2; exit 1; fi
[ ! -e "$test_tmp/stop-data/.notif-events.$watcher" ] || { echo 'TERM cleanup retained FIFO' >&2; exit 1; }
echo 'watcher TERM cleanup completed inside the grace period'

echo 'watcher failure backoff and cap passed'
