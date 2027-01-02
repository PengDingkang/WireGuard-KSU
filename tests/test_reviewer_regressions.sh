#!/bin/sh
# Regression coverage for supervisor wakeups/deadlines and stale PID claims.
# shellcheck disable=SC1091,SC2034,SC2317,SC2329
set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
test_shell=${WGKSU_TEST_SHELL:-sh}
test_shell_bin=$(command -v "$test_shell")
tmp=$(mktemp -d)
waiter_pid=""
claim_pids=""
cleanup() {
  [ -z "$waiter_pid" ] || kill "$waiter_pid" 2>/dev/null || true
  for pid in $claim_pids; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$tmp"
}
trap cleanup 0 1 2 15
fail() { echo "FAIL: $*" >&2; exit 1; }

awk '$0 == "case \"$1\" in" { exit } { print }' "$repo_dir/wgksu" > "$tmp/wgksu-lib"
[ -s "$tmp/wgksu-lib" ] || fail "could not extract wgksu function library"
busybox=busybox
. "$tmp/wgksu-lib"

echo "1. Existing supervisor is woken and notification retries cap sleep"
cat > "$tmp/waiter" <<'EOF'
#!/bin/sh
busybox=busybox
. "$WGKSU_TEST_LIB"
wg_data="$WGKSU_TEST_DATA"
wgksu_self="$0"
autotunnel_pid_file="$wg_data/run/autotunnel.pid"
autotunnel_wake_file="$wg_data/.autotunnel_wake.pid"
sup_wake_requested=0
sup_sleep_pid=""
printf '%s\n' "$$" > "$autotunnel_pid_file"
trap 'supervisor_wake_signal' USR1
printf '%s %s\n' "$$" "$(proc_starttime "$$")" > "$autotunnel_wake_file"
supervisor_wait 300
[ "$sup_wake_requested" = 1 ] || exit 1
: > "$WGKSU_TEST_DATA/woke"
rm -f "$autotunnel_pid_file" "$autotunnel_wake_file"
EOF
mkdir -p "$tmp/wake-data/run"
WGKSU_TEST_LIB="$tmp/wgksu-lib" WGKSU_TEST_DATA="$tmp/wake-data" \
  "$test_shell" "$tmp/waiter" auto-tunnel-watch &
waiter_pid=$!
tries=0
while [ ! -f "$tmp/wake-data/.autotunnel_wake.pid" ]; do
  tries=$((tries + 1)); [ "$tries" -lt 100 ] || fail "supervisor waiter did not become ready"
  sleep 0.02
done
(
  busybox=busybox
  . "$tmp/wgksu-lib"
  wg_data="$tmp/wake-data"
  autotunnel_pid_file="$wg_data/run/autotunnel.pid"
  autotunnel_wake_file="$wg_data/.autotunnel_wake.pid"
  wgksu_self="$tmp/waiter"
  supervisor_has_work() { sup_running=0; sup_autotunnel=0; sup_notif=1; return 0; }
  auto_tunnel_ensure_daemon
)
tries=0
while [ ! -f "$tmp/wake-data/woke" ]; do
  tries=$((tries + 1)); [ "$tries" -lt 100 ] || fail "ensure did not interrupt the 300s sleep"
  sleep 0.02
done
wait "$waiter_pid" 2>/dev/null || true
waiter_pid=""
[ "$(supervisor_next_wait 300 10 1)" = 10 ] || fail "unlock retry did not shorten supervisor sleep"
[ "$(supervisor_next_wait 30 7 1)" = 7 ] || fail "short notification retry was ignored"
[ "$(supervisor_next_wait 30 7 0)" = 30 ] || fail "disabled notification affected supervisor sleep"
[ "$(supervisor_wake_min_wait 0)" = 5 ] || fail "wake burst did not gate an immediate full check"
[ "$(supervisor_wake_min_wait 1)" = 4 ] || fail "wake cooldown was not included in the full-check gate"
[ "$(supervisor_wake_min_wait 5)" = 0 ] || fail "full-check gate delayed a normally spaced tick"
[ "$(supervisor_elapsed_seconds 100 101)" = 1 ] || fail "elapsed timer ignored real time"
[ "$(supervisor_elapsed_seconds 100 100)" = 0 ] || fail "zero-duration wake advanced timers"
[ "$(supervisor_elapsed_seconds 100 90)" = 0 ] || fail "clock rollback advanced timers"
[ "$(supervisor_elapsed_seconds 100 9999)" = 300 ] || fail "large clock jump was not clamped"
stat_with_parens='123 (process ) name) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 900'
[ "$(proc_starttime_from_stat "$stat_with_parens")" = 900 ] ||
  fail "proc stat starttime parser mishandled parentheses in comm"
(
  sup_wake_requested=0
  sup_wake_cooldown=1
  sup_sleep_pid=999999
  kill() { printf '%s\n' "$*" >> "$tmp/cooldown-signals"; }
  supervisor_wake_signal
  [ "$sup_wake_requested" = 0 ] || fail "wake storm bypassed the cooldown"
  [ ! -s "$tmp/cooldown-signals" ] || fail "cooldown tried to interrupt a sleep child"
)

(
  wg_data="$tmp/metadata"
  mkdir -p "$wg_data/run"
  printf 'AUTOTUNNEL_ENABLED=1\n' > "$wg_data/run/autotunnel.pid.identity"
  if any_autotunnel_enabled; then fail "worker metadata was sourced as an Auto-Tunnel policy"; fi
)

echo "Wake markers recover after deletion, corruption and old-owner cleanup"
(
  autotunnel_pid_file="$tmp/wake-data/autotunnel.pid"
  autotunnel_wake_file="$tmp/wake-data/.autotunnel_wake.pid"
  sup_starttime=$(proc_starttime "$$")
  daemon_with_pidfile_lock() { daemon_pidfile_locked "$@"; }
  echo "$$" > "$autotunnel_pid_file"
  echo "$$ $sup_starttime" > "$autotunnel_pid_file.identity"
  for damage in missing stale; do
    rm -f "$autotunnel_wake_file"
    [ "$damage" != stale ] || echo "$$ 0" > "$autotunnel_wake_file"
    supervisor_keep_wake_marker
    [ "$(cat "$autotunnel_wake_file")" = "$$ $sup_starttime" ] || fail "wake marker not repaired"
  done
  echo "123 456" > "$autotunnel_wake_file"
  cleanup_auto_tunnel_watch
  [ "$(cat "$autotunnel_wake_file")" = "123 456" ] || fail "removed another generation's wake marker"
  echo 123 > "$autotunnel_pid_file"
  echo "123 456" > "$autotunnel_pid_file.identity"
  supervisor_keep_wake_marker
  cleanup_auto_tunnel_watch
  [ "$(cat "$autotunnel_wake_file")" = "123 456" ] || fail "old worker replaced successor marker"
)

echo "1b. Stop waits for the old worker before the next ensure"
mkdir -p "$tmp/stop-data"
cat > "$tmp/stop-worker" <<'EOF'
#!/bin/sh
busybox=busybox
. "$STOP_LIB"
wg_data="$STOP_DATA"
wgksu_self="$0"
case "$1" in
  daemon-claim-pidfile-locked) shift; daemon_pidfile_locked "$@"; exit $? ;;
  auto-tunnel-watch) pidfile="$wg_data/run/autotunnel.pid" ;;
  notif-watch) pidfile="$wg_data/run/notifwatch.pid" ;;
  *) exit 2 ;;
esac
[ "${2:-}" != ignore-term ] || trap '' TERM
[ -z "${WGKSU_COMPANION_APK:-}" ] || exit 3
if [ "${2:-}" = overlap ]; then
  trap 'touch "$STOP_DATA/retiring"; while [ ! -f "$STOP_DATA/finish" ]; do sleep 0.02; done; exit 0' TERM
  trap ':' USR1
  printf '%s %s\n' "$$" "$(proc_starttime "$$")" > "$STOP_DATA/.autotunnel_wake.pid"
fi
daemon_claim_pidfile "$pidfile" "$1" || exit 1
# Leave cleanup to stop, including the forced termination path.
while :; do sleep 0.1; done
EOF
(
  STOP_LIB="$tmp/wgksu-lib"
  STOP_DATA="$tmp/stop-data"
  export STOP_LIB STOP_DATA
  wg_data="$STOP_DATA"
  wgksu_self="$tmp/stop-worker"
  autotunnel_pid_file="$wg_data/run/autotunnel.pid"
  autotunnel_wake_file="$wg_data/.autotunnel_wake.pid"
  notif_pid_file="$wg_data/run/notifwatch.pid"
  WGKSU_NO_DAEMON=0
  supervisor_has_work() { [ -f "$STOP_DATA/enabled" ]; }
  notification_wanted() { [ -f "$STOP_DATA/enabled" ]; }
  notif_inotifyd_available() { return 0; }
  stop_children=""
  cleanup_stop_workers() {
    for child in $stop_children; do kill -KILL "$child" 2>/dev/null || true; done
  }
  trap cleanup_stop_workers 0
  touch "$STOP_DATA/enabled"
  for mode in term ignore-term notification legacy; do
    marker=auto-tunnel-watch
    pidfile="$autotunnel_pid_file"
    if [ "$mode" = notification ]; then
      marker=notif-watch
      pidfile="$notif_pid_file"
    fi
    "$test_shell" "$wgksu_self" "$marker" "$mode" &
    stop_pid=$!
    stop_children="$stop_pid"
    tries=0
    while [ "$(cat "$pidfile" 2>/dev/null || true)" != "$stop_pid" ]; do
      tries=$((tries + 1)); [ "$tries" -lt 150 ] || fail "$mode worker did not become ready"
      sleep 0.02
    done
    [ "$mode" != legacy ] || rm -f "$pidfile.identity"
    stop_started=$(date +%s)
    if [ "$mode" = notification ]; then
      notif_stop_daemon
      stop_elapsed=$(($(date +%s) - stop_started))
      WGKSU_COMPANION_APK=/installer/only notif_ensure_daemon
    else
      auto_tunnel_stop_daemon
      stop_elapsed=$(($(date +%s) - stop_started))
      WGKSU_COMPANION_APK=/installer/only auto_tunnel_ensure_daemon
    fi
    replacement=$!
    stop_children="$stop_pid $replacement"
    duration=$(($(date +%s) - stop_started))
    # A 3 s TERM grace, then KILL. Leave room for a busy CI host, but not for
    # a wait without a bound.
    [ "$stop_elapsed" -le 20 ] || fail "$mode exceeded bounded TERM/KILL wait (${stop_elapsed}s)"
    [ "$mode" != ignore-term ] || [ "$duration" -ge 3 ] || fail "KILL skipped TERM grace period"
    tries=0
    while [ "$(cat "$pidfile" 2>/dev/null || true)" != "$replacement" ] ||
        ! daemon_process_matches "$replacement" "$wgksu_self" "$marker"; do
      tries=$((tries + 1)); [ "$tries" -lt 150 ] || fail "$mode replacement never took ownership"
      sleep 0.02
    done
    [ "$replacement" != "$stop_pid" ] || fail "ensure retained the old worker"
    wait "$stop_pid" 2>/dev/null || true
    stop_children="$replacement"
    daemon_stop_pidfile "$pidfile" "$marker"
    if [ -e "$pidfile" ] || [ -e "$pidfile.identity" ]; then fail "$mode retained the old claim"; fi
    wait "$replacement" 2>/dev/null || true
    stop_children=""
  done
  echo "Concurrent enable during TERM must replace both kinds of worker"
  for marker in auto-tunnel-watch notif-watch; do
    rm -f "$STOP_DATA/retiring" "$STOP_DATA/finish" "$STOP_DATA/enabled"
    case "$marker" in
      auto-tunnel-watch) pidfile="$autotunnel_pid_file" ;;
      notif-watch) pidfile="$notif_pid_file" ;;
    esac
    "$test_shell" "$wgksu_self" "$marker" overlap &
    stop_pid=$!
    stop_children="$stop_pid"
    tries=0
    until [ "$(cat "$pidfile" 2>/dev/null || true)" = "$stop_pid" ]; do
      tries=$((tries + 1)); [ "$tries" -lt 150 ] || fail "overlap worker not ready"
      sleep 0.02
    done
    (
      tries=0
      until [ -f "$STOP_DATA/retiring" ]; do
        tries=$((tries + 1)); [ "$tries" -lt 120 ] || fail "TERM did not reach worker"
        sleep 0.02
      done
      touch "$STOP_DATA/enabled"
      case "$marker" in
        auto-tunnel-watch) auto_tunnel_ensure_daemon ;;
        notif-watch) notif_ensure_daemon ;;
      esac
      [ "$(cat "$pidfile")" = "$stop_pid" ] || fail "concurrent ensure missed retiring worker"
      touch "$STOP_DATA/finish"
    ) &
    enabler=$!
    case "$marker" in
      auto-tunnel-watch) auto_tunnel_ensure_daemon ;;
      notif-watch) notif_ensure_daemon ;;
    esac
    replacement=$!
    wait "$enabler" || fail "concurrent enable failed"
    wait "$stop_pid" || fail "retiring worker failed"
    [ "$replacement" != "$enabler" ] || fail "$marker stop did not recheck work"
    stop_children="$replacement"
    [ "$replacement" != "$stop_pid" ] || fail "$marker supervisor was lost"
    tries=0
    until [ "$(cat "$pidfile" 2>/dev/null || true)" = "$replacement" ] &&
        daemon_process_matches "$replacement" "$wgksu_self" "$marker"; do
      tries=$((tries + 1)); [ "$tries" -lt 150 ] || fail "$marker replacement did not start"
      sleep 0.02
    done
    daemon_stop_pidfile "$pidfile" "$marker"
    wait "$replacement" 2>/dev/null || true
    stop_children=""
  done
)

echo "A stale liveness result after stop cannot suppress a replacement launch"
(
  WGKSU_NO_DAEMON=0
  work=0
  supervisor_has_work() { [ "$work" = 1 ]; }
  notification_wanted() { [ "$work" = 1 ]; }
  auto_tunnel_stop_daemon() { work=1; }
  notif_stop_daemon() { work=1; }
  autotunnel_daemon_running() { return 0; }
  notif_daemon_running() { return 0; }
  notif_inotifyd_available() { return 0; }
  nohup() { echo "$3" >> "$tmp/replacement-launches"; }
  auto_tunnel_ensure_daemon
  wait
  work=0
  notif_ensure_daemon
  wait
  [ "$(cat "$tmp/replacement-launches")" = "auto-tunnel-watch
notif-watch" ] || fail "ensure did not launch both replacements"
)

echo "1c. Reused PID or changed owner prevents escalation and cleanup"
(
  pidfile="$tmp/stop-data/reused.pid"
  printf '4242\n' > "$pidfile"
  printf '4242 100\n' > "$pidfile.identity"
  proc_starttime() { echo 100; }
  daemon_process_matches() { return 0; }
  kill() { [ "$1" = -0 ] || echo "$*" >> "$tmp/stop-signals"; }
  sleep() { printf '4242 101\n' > "$pidfile.identity"; }
  daemon_stop_pidfile "$pidfile" notif-watch
  daemon_remove_stopped_pidfile "$pidfile" 4242 100 1
  daemon_stop_pidfile "$pidfile" notif-watch
  [ "$(cat "$tmp/stop-signals")" = "-TERM 4242" ] || fail "signal sent to replacement"
  [ "$(cat "$pidfile")" = 4242 ] || fail "removed a new generation's claim"
  printf '4243\n' > "$pidfile"
  daemon_remove_stopped_pidfile "$pidfile" 4242 100 1
  [ "$(cat "$pidfile")" = 4243 ] || fail "removed another PID's claim"
  printf '4242\n' > "$pidfile"
  rm -f "$pidfile.identity"
  daemon_process_matches() { return 1; }
  daemon_stop_pidfile "$pidfile" notif-watch
  [ "$(wc -l < "$tmp/stop-signals")" = 1 ] || fail "signalled an unverified legacy claim"
)

echo "5. A recovered inotify listener resets its retry backoff"
notif_watch_retry_delay=60
notif_watch_retry_session 100 130
[ "$notif_watch_retry_delay" = 1 ] || fail "long-lived listener did not reset retry backoff"
notif_watch_retry_delay=32
notif_watch_retry_reset
[ "$notif_watch_retry_delay" = 1 ] || fail "handled event did not reset retry backoff"

echo "2. Re-resolution deadline survives 10/30s tick changes and clock rollback"
mkdir -p "$tmp/rr-data"
printf '[Peer]\nEndpoint = peer.example:51820\n' > "$tmp/rr-data/wg0.conf"
printf '[Peer]\nEndpoint = 192.0.2.8:51820\n[Peer]\nEndpoint = [2001:db8::1]:53\n' > "$tmp/rr-data/wg1.conf"
printf '[Peer]\n# Endpoint = peer.example:51820\n' > "$tmp/rr-data/listener.conf"
printf 'RERESOLVE_ENABLED=1\nRERESOLVE_INTERVAL=120\n' > "$tmp/rr-data/reresolve.wg0"
(
  busybox=busybox
  . "$tmp/wgksu-lib"
  wg_data="$tmp/rr-data"
  fake_now=1000
  date() { echo "$fake_now"; }
  iface_running() { return 0; }
  tunnel_operation() { printf '%s\n' "$*" >> "$tmp/reresolve.calls"; }
  supervisor_reresolve || true
  for fake_now in 1010 1020 1050 1080 1110; do supervisor_reresolve || true; done
  [ ! -s "$tmp/reresolve.calls" ] || fail "re-resolved before interval elapsed"
  fake_now=1120; supervisor_reresolve || true
  [ "$(wc -l < "$tmp/reresolve.calls")" = 1 ] || fail "variable tick missed the first deadline"
  fake_now=1200; supervisor_reresolve || true
  [ "$(wc -l < "$tmp/reresolve.calls")" = 1 ] || fail "re-resolved before second deadline"
  fake_now=1240; supervisor_reresolve || true
  [ "$(wc -l < "$tmp/reresolve.calls")" = 2 ] || fail "missed the second deadline"
  fake_now=1200; supervisor_reresolve || true
  fake_now=1319; supervisor_reresolve || true
  [ "$(wc -l < "$tmp/reresolve.calls")" = 2 ] || fail "clock rollback caused an early re-resolve"
  fake_now=1320; supervisor_reresolve || true
  if grep -vx 'reresolve wg0' "$tmp/reresolve.calls"; then fail "started a worker for a listener or IP endpoint"; fi
  [ "$(wc -l < "$tmp/reresolve.calls")" = 3 ] || fail "deadline did not recover after clock rollback"
)

echo "3. Concurrent claims cannot remove a newly published PID owner"
mkdir -p "$tmp/claim-data" "$tmp/ready"
cp "$repo_dir/tests/helpers/busybox" "$tmp/busybox"
cp "$repo_dir/tests/helpers/busybox-no-flock" "$tmp/busybox-no-flock"
chmod +x "$tmp/busybox" "$tmp/busybox-no-flock"
printf '99999999\n' > "$tmp/claim-data/claim.pid"
cat > "$tmp/claimant" <<'EOF'
#!/bin/sh
busybox="$WGKSU_TEST_BUSYBOX"
. "$WGKSU_TEST_LIB"
wg_data="$WGKSU_TEST_DATA"
WGKSU_SELF="$WGKSU_TEST_WGKSU"
wgksu_self="$WGKSU_TEST_WGKSU"
busybox="$WGKSU_TEST_BUSYBOX"
if [ "${1:-}" = daemon-claim-pidfile-locked ]; then
  daemon_claim_pidfile_locked "$2" "$3" "$4"
  exit $?
fi
: > "$WGKSU_TEST_READY/$2"
while [ ! -f "$WGKSU_TEST_GO" ]; do sleep 0.01; done
if daemon_claim_pidfile "$WGKSU_TEST_PIDFILE" auto-tunnel-watch; then
  printf '%s\n' "$$" >> "$WGKSU_TEST_WINNERS"
  sleep 1
fi
EOF
claim_i=1
while [ "$claim_i" -le 8 ]; do
  WGKSU_TEST_LIB="$tmp/wgksu-lib" WGKSU_TEST_DATA="$tmp/claim-data" \
    WGKSU_TEST_WGKSU="$tmp/claimant" WGKSU_TEST_BUSYBOX="$tmp/busybox" \
    WGKSU_TEST_PIDFILE="$tmp/claim-data/claim.pid" WGKSU_TEST_READY="$tmp/ready" \
    WGKSU_TEST_GO="$tmp/go" WGKSU_TEST_WINNERS="$tmp/winners" \
    "$test_shell" "$tmp/claimant" auto-tunnel-watch "$claim_i" &
  claim_pids="$claim_pids $!"
  claim_i=$((claim_i + 1))
done
tries=0
while [ "$(find "$tmp/ready" -type f | wc -l | tr -d ' ')" != 8 ]; do
  tries=$((tries + 1)); [ "$tries" -lt 100 ] || fail "claim contenders did not reach barrier"
  sleep 0.02
done
: > "$tmp/go"
for pid in $claim_pids; do wait "$pid" || fail "claim contender failed"; done
claim_pids=""
[ "$(wc -l < "$tmp/winners")" = 1 ] || fail "stale PID race produced multiple owners"
[ "$(cat "$tmp/claim-data/claim.pid")" = "$(cat "$tmp/winners")" ] ||
  fail "claim winner lost its PID file"

echo "4. Without flock, a stale PID claim is recovered using mkdir locking"
mkdir -p "$tmp/no-flock-bin" "$tmp/no-flock-data"
for tool in chmod mkdir grep cat ln rm mv rmdir tr awk sleep cut sed; do ln -s "$(command -v "$tool")" "$tmp/no-flock-bin/$tool"; done
ln -s /usr/bin/printf "$tmp/no-flock-bin/printf"
(
  # shellcheck disable=SC2123 # Deliberately hide system flock from command -v.
  PATH="$tmp/no-flock-bin"
  busybox="$tmp/busybox-no-flock"
  wg_data="$tmp/no-flock-data"
  printf '99999999\n' > "$wg_data/claim.pid"
  daemon_claim_pidfile "$wg_data/claim.pid" auto-tunnel-watch || fail "no-flock fallback could not recover a stale pidfile"
  [ "$(cat "$wg_data/claim.pid")" = "$$" ] || fail "no-flock fallback published the wrong owner"
  [ ! -e "$wg_data/claim.pid.claim.lock" ] || fail "no-flock fallback left its mkdir lock behind"
)
mkdir -p "$tmp/fallback-race-data/claim.pid.claim.lock" "$tmp/fallback-ready"
printf '99999999 100\n' > "$tmp/fallback-race-data/claim.pid.claim.lock/owner"
printf '99999999\n' > "$tmp/fallback-race-data/claim.pid"
claim_i=1
while [ "$claim_i" -le 8 ]; do
  PATH="$tmp/no-flock-bin" WGKSU_TEST_LIB="$tmp/wgksu-lib" \
    WGKSU_TEST_DATA="$tmp/fallback-race-data" WGKSU_TEST_WGKSU="$tmp/claimant" \
    WGKSU_TEST_BUSYBOX="$tmp/busybox-no-flock" \
    WGKSU_TEST_PIDFILE="$tmp/fallback-race-data/claim.pid" WGKSU_TEST_READY="$tmp/fallback-ready" \
    WGKSU_TEST_GO="$tmp/fallback-go" WGKSU_TEST_WINNERS="$tmp/fallback-winners" \
    "$test_shell_bin" "$tmp/claimant" auto-tunnel-watch "$claim_i" 2>>"$tmp/fallback-stderr" &
  claim_pids="$claim_pids $!"
  claim_i=$((claim_i + 1))
done
tries=0
while [ "$(find "$tmp/fallback-ready" -type f | wc -l | tr -d ' ')" != 8 ]; do
  tries=$((tries + 1)); [ "$tries" -lt 100 ] || fail "no-flock contenders missed barrier"
  sleep 0.02
done
: > "$tmp/fallback-go"
for pid in $claim_pids; do wait "$pid" || fail "no-flock contender failed"; done
claim_pids=""
[ "$(wc -l < "$tmp/fallback-winners")" = 1 ] || fail "mkdir fallback produced multiple owners"
[ "$(cat "$tmp/fallback-race-data/claim.pid")" = "$(cat "$tmp/fallback-winners")" ] ||
  fail "mkdir fallback winner lost its PID file"
[ ! -s "$tmp/fallback-stderr" ] || fail "mkdir fallback emitted a stale-lock rename warning: $(cat "$tmp/fallback-stderr")"

# Force the owner rename to lose its directory. The failed contender must
# not publish a PID or remove the new owner's directory.
(
  wg_data="$tmp/no-flock-data"
  lock="$wg_data/lost.pid.claim.lock"
  mv() {
    command mv "$lock" "$lock.retired"
    mkdir "$lock"
    echo "99999999 200" > "$lock/owner"
    command mv "$@"
  }
  if daemon_claim_pidfile_mkdir_locked "$wg_data/lost.pid" notif-watch "$$" 2>"$tmp/lost-stderr"; then
    fail "published a PID after losing the mkdir lock"
  fi
  [ ! -s "$tmp/lost-stderr" ] || fail "rename race leaked diagnostics"
  [ ! -e "$wg_data/lost.pid" ] || fail "failed contender retained PID file"
  [ "$(cat "$lock/owner")" = "99999999 200" ] || fail "failed contender removed a replacement lock"
)

echo "6. Ensure rejects stale PID, unreadable cmdline and mismatched starttime"
(
  wg_data="$tmp/wake-data"
  mkdir -p "$wg_data"
  autotunnel_pid_file="$wg_data/run/autotunnel.pid"
  autotunnel_wake_file="$wg_data/.autotunnel_wake.pid"
  supervisor_has_work() { return 0; }
  autotunnel_daemon_running() { return 0; }
  proc_starttime() { echo "$test_current_start"; }
  daemon_process_matches() { [ "$test_cmdline_match" = 1 ]; }
  kill() { [ "$1" = -USR1 ] || return 0; printf '%s\n' "$*" >> "$tmp/signals"; return 0; }
  nohup() { :; }
  test_current_start=222
  test_cmdline_match=1
  printf '%s\n' "$$" > "$autotunnel_pid_file"
  # A same-PID v1 marker has no starttime and is not trusted.
  printf '%s\n' "$$" > "$autotunnel_wake_file"
  auto_tunnel_ensure_daemon
  [ ! -s "$tmp/signals" ] || fail "ensure signalled a stale same-PID marker"
  # Proc cmdline unavailable/unreadable: do not send USR1.
  printf '%s %s\n' "$$" "$test_current_start" > "$autotunnel_wake_file"
  test_cmdline_match=0
  auto_tunnel_ensure_daemon
  [ ! -s "$tmp/signals" ] || fail "ensure signalled when /proc cmdline was unavailable"
  # Correct command but old starttime indicates PID reuse.
  test_cmdline_match=1
  printf '%s %s\n' "$$" 111 > "$autotunnel_wake_file"
  auto_tunnel_ensure_daemon
  [ ! -s "$tmp/signals" ] || fail "ensure signalled a starttime-mismatched PID"
)

# A raw USR1 delivered before a shell installs its trap has the default
# terminating action; the missing marker above prevents ensure from doing so.
sh -c 'trap - USR1; : > "$1"; while :; do :; done' unready "$tmp/unready" &
unready_pid=$!
claim_pids="$unready_pid"
tries=0
while [ ! -f "$tmp/unready" ]; do
  tries=$((tries + 1)); [ "$tries" -lt 200 ] || fail "unready process did not start"
  sleep 0.02
done
kill -USR1 "$unready_pid"
if wait "$unready_pid" 2>/dev/null; then
  fail "untrapped USR1 did not terminate the unready process"
fi
claim_pids=""

echo "7. A SIGKILL-stale claim can be recovered with flock"
mkdir -p "$tmp/killed-data"
sh -c 'while :; do :; done' auto-tunnel-watch &
killed_pid=$!
claim_pids="$killed_pid"
printf '%s\n' "$killed_pid" > "$tmp/killed-data/autotunnel.pid"
kill -KILL "$killed_pid"
wait "$killed_pid" 2>/dev/null || true
claim_pids=""
(
  wg_data="$tmp/killed-data"
  wgksu_self="$repo_dir/wgksu"
  busybox="$tmp/busybox"
  autotunnel_pid_file="$wg_data/run/autotunnel.pid"
  autotunnel_wake_file="$wg_data/.autotunnel_wake.pid"
  supervisor_has_work() { return 0; }
  # Replace only the detached launch with a controlled claimant. Ensure must
  # still recognize the killed owner as stale and invoke that launch path.
  nohup() {
    if daemon_claim_pidfile "$autotunnel_pid_file" auto-tunnel-watch; then
      : > "$wg_data/reclaimed"
    fi
  }
  auto_tunnel_ensure_daemon
  tries=0
  while [ ! -f "$wg_data/reclaimed" ]; do
    tries=$((tries + 1)); [ "$tries" -lt 200 ] || fail "ensure did not reclaim a SIGKILL-stale pidfile"
    sleep 0.02
  done
  [ "$(cat "$autotunnel_pid_file")" = "$$" ] || fail "reclaimed pidfile has the wrong owner"
)

echo "supervisor wake, deadline and PID claim regressions passed"
