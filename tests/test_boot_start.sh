#!/bin/sh

set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
test_tmp=$(mktemp -d)
boot_lib="$test_tmp/boot-functions.sh"
fake_wgksu="$test_tmp/wgksu-fail-once"
fake_worker="$test_tmp/wgksu-worker"
count_file="$test_tmp/start-count"
log_file="$test_tmp/error.log"

extra_pids=""
kill_extra_pids() {
  for p in $extra_pids; do
    kill -KILL "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
  done
  extra_pids=""
}
cleanup() {
  kill_extra_pids
  rm -rf "$test_tmp"
}
trap cleanup 0 1 2 15

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

awk '$0 == "(" { exit } { print }' "$repo_dir/boot-completed.sh" > "$boot_lib"
cp "$repo_dir/tests/helpers/wgksu-fail-once" "$fake_wgksu"
chmod 755 "$fake_wgksu"
cat > "$fake_worker" <<'EOF'
#!/bin/sh
case "${1:-}" in
  auto-tunnel-watch|notif-watch|auto-tunnel-watch-old)
    [ "${2:-}" != ignore-term ] || trap '' TERM
    while :; do :; done
    ;;
  *) exit 2 ;;
esac
EOF
chmod 755 "$fake_worker"
busybox=busybox
export busybox
# shellcheck disable=SC1090
. "$boot_lib"

wg_data="$test_tmp/data"
mkdir -p "$wg_data/run"
log_file="$test_tmp/error.log"
WGKSU="$fake_worker"
WGKSU_TEST_COUNT_FILE="$count_file"
export WGKSU WGKSU_TEST_COUNT_FILE wg_data

: > "$wg_data/run/autotunnel.pid"
: > "$wg_data/run/notifwatch.pid"
clear_stale_worker_pidfiles
[ ! -e "$wg_data/run/autotunnel.pid" ] || fail "boot retained the stale supervisor pidfile"
[ ! -e "$wg_data/run/notifwatch.pid" ] || fail "boot retained the stale notification pidfile"

# A live worker from an in-place upgrade is stopped before its pidfile is
# cleared; merely unlinking it could let the boot path launch a duplicate.
sh "$fake_worker" auto-tunnel-watch &
old_worker_pid=$!
printf '%s\n' "$old_worker_pid" > "$wg_data/run/autotunnel.pid"
clear_stale_worker_pidfiles
wait "$old_worker_pid" 2>/dev/null || true
if kill -0 "$old_worker_pid" 2>/dev/null; then
  fail "boot left the old supervisor running"
fi
# A process can disappear between kill -0 and /proc identity checks. A
# later cleanup must reclaim any conservatively retained pidfile.
clear_stale_worker_pidfiles
[ ! -e "$wg_data/run/autotunnel.pid" ] || fail "boot retained a reaped supervisor pidfile"

echo "boot clears stale daemon pidfiles before ensure"

# The notification watcher pidfile is checked against its own marker.
sh "$fake_worker" notif-watch &
old_notif_pid=$!
printf '%s\n' "$old_notif_pid" > "$wg_data/run/notifwatch.pid"
clear_stale_worker_pidfiles
wait "$old_notif_pid" 2>/dev/null || true
if kill -0 "$old_notif_pid" 2>/dev/null; then
  fail "boot left the old notification watcher running"
fi
clear_stale_worker_pidfiles
[ ! -e "$wg_data/run/notifwatch.pid" ] || fail "boot retained a reaped notification watcher pidfile"

# A PID reused by an unrelated process must survive; only the stale claim goes.
sh -c 'while :; do sleep 1; done' unrelated-app &
reused_pid=$!
extra_pids="$extra_pids $reused_pid"
# Lookalike marker (prefix match only) and the other worker's marker are also
# unrelated to the pidfile being cleared.
sh "$fake_worker" auto-tunnel-watch-old &
lookalike_pid=$!
extra_pids="$extra_pids $lookalike_pid"
sh "$fake_worker" auto-tunnel-watch &
cross_pid=$!
extra_pids="$extra_pids $cross_pid"
printf '%s\n' "$reused_pid" > "$wg_data/run/autotunnel.pid"
printf '%s\n' "$cross_pid" > "$wg_data/run/notifwatch.pid"
clear_stale_worker_pidfiles
kill -0 "$reused_pid" 2>/dev/null || fail "boot killed an unrelated process that reused the supervisor PID"
kill -0 "$cross_pid" 2>/dev/null || fail "boot killed a supervisor listed in the notification pidfile"
[ ! -e "$wg_data/run/autotunnel.pid" ] || fail "boot kept a supervisor pidfile owned by an unrelated process"
[ ! -e "$wg_data/run/notifwatch.pid" ] || fail "boot kept a notification pidfile owned by another worker"
printf '%s\n' "$lookalike_pid" > "$wg_data/run/autotunnel.pid"
clear_stale_worker_pidfiles
kill -0 "$lookalike_pid" 2>/dev/null || fail "boot matched a lookalike worker name by prefix"
[ ! -e "$wg_data/run/autotunnel.pid" ] || fail "boot kept a pidfile owned by a lookalike process"
kill_extra_pids

# Garbage and dead PIDs are discarded without signalling anything.
printf 'not-a-pid\n' > "$wg_data/run/autotunnel.pid"
sh -c 'exit 0' &
dead_pid=$!
wait "$dead_pid" 2>/dev/null || true
printf '%s\n' "$dead_pid" > "$wg_data/run/notifwatch.pid"
clear_stale_worker_pidfiles
[ ! -e "$wg_data/run/autotunnel.pid" ] || fail "boot kept a non-numeric pidfile"
[ ! -e "$wg_data/run/notifwatch.pid" ] || fail "boot kept a dead worker pidfile"

# An old worker that ignores SIGTERM is escalated to SIGKILL.
sh "$fake_worker" auto-tunnel-watch ignore-term &
stubborn_pid=$!
extra_pids="$extra_pids $stubborn_pid"
printf '%s\n' "$stubborn_pid" > "$wg_data/run/autotunnel.pid"
clear_stale_worker_pidfiles
wait "$stubborn_pid" 2>/dev/null || true
if kill -0 "$stubborn_pid" 2>/dev/null; then
  fail "boot left a SIGTERM-ignoring supervisor running"
fi
# SIGKILL may not have taken effect at the immediate post-signal check;
# preserving the claim then is intentional. Once the process is reaped, a
# subsequent cleanup must remove it.
clear_stale_worker_pidfiles
[ ! -e "$wg_data/run/autotunnel.pid" ] || fail "boot retained a reaped supervisor pidfile"
extra_pids=""

echo "boot stops only verified old workers"

WGKSU="$fake_wgksu"
export WGKSU

# Called indirectly by start_iface_when_ready from the sourced boot script.
# shellcheck disable=SC2317,SC2329
boot_network_ready() {
  return 0
}

# Called indirectly by start_iface_when_ready from the sourced boot script.
# shellcheck disable=SC2317,SC2329
sleep() {
  [ -n "${network_elapsed:-}" ] || return 0
  network_elapsed=$((network_elapsed + ${1:-1}))
}

start_iface_when_ready "$test_tmp/wg1.conf" wg1 ||
  fail "boot worker did not recover from a transient start failure"

[ "$(cat "$count_file")" = "2" ] ||
  fail "expected two start attempts"
grep -q "start failed; retrying" "$log_file" ||
  fail "boot retry was not logged"

echo "Partial route repair leaves the tunnel running without boot retries"
rm -f "$count_file" "$log_file"
WGKSU_TEST_START_RC=3 start_iface_when_ready "$test_tmp/wg1.conf" wg1 ||
  fail "treated an incomplete repair as a stopped tunnel"
[ "$(cat "$count_file")" = 1 ] || fail "boot retried a partial repair"
[ "$(cat "$log_file")" = 'live tunnel, deferred route repair' ] || fail "expected exactly one warning"

echo "Ordinary failure still uses all three startup attempts"
rm -f "$count_file" "$log_file"
if WGKSU_TEST_START_RC=1 start_iface_when_ready "$test_tmp/wg1.conf" wg1; then
  fail "boot ignored ordinary start failures"
fi
[ "$(cat "$count_file")" = 3 ] || fail "ordinary failure changed the retry budget"
[ "$(grep -c 'start failed; retrying' "$log_file")" = 2 ] || fail "wrong number of retries"
grep -q 'failed to start after 3 attempts' "$log_file" || fail "missing final start failure"

echo "late network readiness preserves the startup retry budget"
rm -f "$count_file" "$log_file"
network_checks=0
network_elapsed=0
# Called indirectly by start_iface_when_ready from the sourced boot script.
# shellcheck disable=SC2317,SC2329
boot_network_ready() {
  network_checks=$((network_checks + 1))
  [ "$network_elapsed" -ge 295 ]
}

start_iface_when_ready "$test_tmp/wg1.conf" wg1 ||
  fail "late network readiness consumed the startup retry budget"

[ "$network_elapsed" = "305" ] ||
  fail "expected a 300s boot readiness window plus one 5s start retry"
[ "$network_checks" -lt 20 ] ||
  fail "boot readiness still used a high-frequency polling loop"
[ "$(cat "$count_file")" = "2" ] ||
  fail "expected two start attempts after late network readiness"
grep -q "network ready after 300s" "$log_file" ||
  fail "late network readiness was not logged"
if grep -q "network not ready" "$log_file"; then
  fail "late network readiness was incorrectly reported as a timeout"
fi

echo "boot readiness backs off 5/10/20/30s and stops at the 300s window"
rm -f "$count_file" "$log_file"
network_checks=0
network_elapsed=0
sleep_log="$test_tmp/boot-sleeps"
: > "$sleep_log"
sleep() {
  printf '%s ' "$1" >> "$sleep_log"
  network_elapsed=$((network_elapsed + ${1:-1}))
}
# Called indirectly by start_iface_when_ready from the sourced boot script.
# shellcheck disable=SC2317,SC2329
boot_network_ready() {
  network_checks=$((network_checks + 1))
  return 1
}

if start_iface_when_ready "$test_tmp/wg1.conf" wg1; then
  fail "boot autostarted although the network never became ready"
fi
[ "$(cat "$sleep_log")" = "5 10 20 30 30 30 30 30 30 30 30 25 " ] ||
  fail "unexpected boot readiness backoff: $(cat "$sleep_log")"
[ "$network_elapsed" = 300 ] || fail "boot readiness waited ${network_elapsed}s instead of 300s"
[ "$network_checks" = 13 ] || fail "expected 13 readiness checks, got $network_checks"
[ ! -e "$count_file" ] || fail "boot started a tunnel without network readiness"
grep -q "wg1: network not ready after 300s; skipped autostart" "$log_file" ||
  fail "boot readiness timeout was not logged with the real wait"
[ "$(grep -c 'waiting for physical network' "$log_file")" = 1 ] ||
  fail "boot waiting message was not logged exactly once"

echo "boot start retry test passed"
