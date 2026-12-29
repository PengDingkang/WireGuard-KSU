#!/bin/sh
# End-to-end module stages. Only Android commands and wgksu's payload are fake.
set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
test_shell=${WGKSU_TEST_SHELL:-sh}
tmp=$(mktemp -d)
data="$tmp/data"
events="$tmp/events"
marker="$data/.boot_autostart.done"
lock="$data/.boot_autostart.lock"
boot_source=${WGKSU_TEST_BOOT_SOURCE:-$repo_dir/boot-completed.sh}
stage_pid=""
queued_pid=""

cleanup() {
  if [ -n "$stage_pid" ]; then
    touch "$tmp/network-ready"
    wait "$stage_pid" 2>/dev/null || true
  fi
  if [ -n "$queued_pid" ]; then wait "$queued_pid" 2>/dev/null || true; fi
  if [ -s "$tmp/daemon" ]; then
    kill "$(cat "$tmp/daemon")" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup 0 1 2 15

fail() {
  echo "FAIL: $*" >&2
  cat "$events" "$data/error.log" "$tmp/errors" >&2 2>/dev/null || true
  exit 1
}

mkdir -p "$tmp/bin" "$data" "$tmp/module"
export WGKSU_TEST_BOOT="$tmp"
export WGKSU_TEST_ALLOW_DIRECT_FLOCK=1
cp "$repo_dir/tests/helpers/busybox" "$tmp/bin/"
cp "$repo_dir/service.sh" "$tmp/module/"
# Some BusyBox builds always prefer their applets to PATH, so bind the fakes
# by absolute path instead of relying on lookup order.
sed -e "s|^wg_data=.*|wg_data=\"$data\"|" \
    -e "s|/system/bin/ip|$tmp/bin/ip|g" \
    -e "s|busybox=\"busybox\"|busybox=\"$tmp/bin/busybox\"|" \
    "$boot_source" > "$tmp/module/boot-completed.sh"

cat > "$tmp/bin/getprop" <<'EOF'
#!/bin/sh
[ "$1" = sys.boot_completed ] || exit 1
# First service poll models Magisk late_start, before the framework is ready.
if [ ! -f "$WGKSU_TEST_BOOT/ready" ]; then
  echo 0
  touch "$WGKSU_TEST_BOOT/polled"
else
  echo 1
fi
EOF
cat > "$tmp/bin/sleep" <<'EOF'
#!/bin/sh
# Advance getprop on the first sleep and compress the PID sampling deadline.
if [ -f "$WGKSU_TEST_BOOT/hold-network" ] && [ ! -f "$WGKSU_TEST_BOOT/network-ready" ]; then
  : > "$WGKSU_TEST_BOOT/network-waiting"
  while [ ! -f "$WGKSU_TEST_BOOT/network-ready" ]; do /bin/sleep 0.02; done
fi
touch "$WGKSU_TEST_BOOT/ready"
echo "$1" >> "$WGKSU_TEST_BOOT/sleeps"
EOF
cat > "$tmp/bin/pidof" <<'EOF'
#!/bin/sh
cat "$WGKSU_TEST_BOOT/$1"
EOF
cat > "$tmp/bin/ip" <<'EOF'
#!/bin/sh
case "$*" in
  '-4 route show table all')
    [ ! -f "$WGKSU_TEST_BOOT/hold-network" ] || [ -f "$WGKSU_TEST_BOOT/network-ready" ] || exit 0
    echo 'default dev wlan0 table 1017' ;;
  'link show wg1'|'link show wg2'|'link show wg4'|'link show wg5'|'link show wg6')
    echo "42: $3: <POINTOPOINT,NOARP,UP> mtu 1420" ;;
  *) exit 1 ;;
esac
EOF
cat > "$data/wg" <<'EOF'
#!/bin/sh
# An unrelated UP link has the same name as an old config.
[ "$1" = show ] && [ "$2" != wg5 ]
EOF
cat > "$data/wgksu" <<'EOF'
#!/bin/sh
root="$WGKSU_TEST_BOOT"
[ -f "$root/ready" ] || echo "premature $*" >> "$root/errors"
[ -z "${ASH_STANDALONE:-}" ] || echo "standalone inherited by $*" >> "$root/errors"
[ ! -e /proc/$$/fd/9 ] || echo "fd 9 leaked to $*" >> "$root/errors"
printf '%s\n' "$*" >> "$root/events"
case "$1" in
  resolve-endpoint) echo 192.0.2.3 ;;
  notif-ensure)
    [ ! -e "$root/data/.notification_state" ] || echo "stale notification" >> "$root/errors"
    if [ ! -e "$root/daemon" ]; then
      /bin/sleep 60 </dev/null >/dev/null 2>&1 &
      echo "$!" > "$root/daemon"
    fi ;;
esac
exit 0
EOF
chmod 755 "$tmp/bin/"* "$data/wg" "$data/wgksu"

# Use real /proc start times of live processes, with controlled pidof results.
echo "$$" > "$tmp/system_server"
echo "$PPID" > "$tmp/netd"
echo 'Endpoint = example.test:51820' > "$data/wg0.conf"
echo 'AUTO_START=0' > "$data/autostart.wg1"
touch "$data/wg1.conf" "$data/.notification_state"
: > "$events"

# Preserve the stage's absolute $0, running from / as on Magisk. Wait only
# in this test harness for the coordinator that the real entry backgrounds.
run_stage() (
  cd /
  # Functions take precedence over applets in every BusyBox build.
  # shellcheck disable=SC2016 # $0 is the stage path in the child shell.
  PATH="$tmp/bin:$PATH" ASH_STANDALONE=1 timeout 15 "$test_shell" -c '
    sleep() { "$WGKSU_TEST_BOOT/bin/sleep" "$@"; }
    pidof() { "$WGKSU_TEST_BOOT/bin/pidof" "$@"; }
    . "$0"; wait' "$tmp/module/$1"
)

expect_count() {
  hits=$(grep -Fxc "$1" "$events" || true)
  [ "$hits" = "$2" ] || fail "expected $2 calls of '$1', got $hits"
}

# Compare the same files with the function used by wgksu status, including
# the migration case where an existing per-interface file is just comments.
sed -n '/^read_setting() {/,/^}/p; /^get_autostart() {/,/^}/p' "$repo_dir/wgksu" > "$tmp/get-autostart"
# shellcheck disable=SC1091
. "$tmp/get-autostart"
export wg_data="$data" autostart_file="$data/autostart"
expect_setting() {
  [ "$(get_autostart "$1")" = "$2" ] || fail "wgksu reports the wrong autostart setting for $1"
}

expect_cycle() {
  recover_count=${1:-1}
  ensure_count=${2:-1}
  for action in recover-dns recover-tether cleanup-route-locks; do expect_count "$action" "$recover_count"; done
  [ "$(head -3 "$events")" = "$(printf 'recover-dns\nrecover-tether\ncleanup-route-locks')" ] ||
    fail "recovery did not precede startup"
  expect_count auto-tunnel-ensure "$ensure_count"
  expect_count notif-ensure "$ensure_count"
  [ ! -s "$tmp/errors" ] || fail "a boot child inherited the wrong environment"
  kill -0 "$(cat "$tmp/daemon")" || fail "fake long-lived worker quit"
  flock -n "$lock" true || fail "a daemon inherited the coordinator lock"
}

echo "Magisk: service alone waits for boot, starts default-on and skips disabled"
run_stage service.sh
[ -e "$tmp/polled" ] || fail "service did not wait for boot"
[ -s "$marker" ] || fail "service did not finish the boot cycle"
expect_cycle
expect_setting wg0 1
expect_setting wg1 0
expect_count 'start wg0' 1
expect_count 'resolve-endpoint example.test' 1
expect_count 'start wg1' 0
expect_count 'repair-routes wg1' 1
first_cycle=$(cat "$marker")

echo "KernelSU/APatch: concurrent and delayed stages share a framework generation"
# A new framework process with the same kernel boot ID must run recovery.
echo "$PPID" > "$tmp/system_server"
echo 'AUTO_START=0' > "$data/autostart"
echo 'AUTO_START=1' > "$data/autostart.wg0"
echo 'AUTO_START=0' > "$data/autostart.wg_new"
echo 'AUTO_START=1' > "$data/autostart.wg2"
echo 'AUTOTUNNEL_ENABLED=1' > "$data/autotunnel.wg2"
echo '# inherit the global value' > "$data/autostart.wg3"
touch "$data/wg2.conf" "$data/wg3.conf" "$data/wg4.conf" "$data/wg5.conf" "$data/wg6.conf" "$data/wg_new.conf"
touch "$data/.starting.wg6" "$data/.notification_state" "$tmp/hold-network"
: > "$events"
run_stage service.sh &
stage_pid=$!
tries=0
while [ ! -f "$tmp/network-waiting" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 250 ] || fail "G1 never reached the simulated network wait"
  sleep 0.02
done
if flock -n "$lock" true; then fail "coordinator unlocked before wgksu start completed"; fi
g2_pid=$(cat "$tmp/daemon")
echo "$g2_pid" > "$tmp/system_server"
echo 'AUTO_START=0' > "$data/autostart.wg0"
echo 'AUTO_START=1' > "$data/autostart.wg_new"
run_stage boot-completed.sh &
queued_pid=$!
sleep 0.1
kill -0 "$queued_pid" 2>/dev/null || fail "G2 did not block behind G1's network wait"
touch "$tmp/network-ready"
wait "$stage_pid"
stage_pid=""
wait "$queued_pid"
queued_pid=""
expect_cycle 2 2
[ "$first_cycle" != "$(cat "$marker")" ] || fail "framework restart did not change the cycle"
case " $(cat "$marker") " in *" $g2_pid:"*) ;; *) fail "done marker was not written by the newest framework generation" ;; esac
expect_setting wg0 0
expect_setting wg_new 1
expect_setting wg3 0
expect_setting wg4 0
expect_count 'start wg0' 1
expect_count 'start wg_new' 1
for iface in wg1 wg2 wg3 wg4 wg5 wg6; do expect_count "start $iface" 0; done
for iface in wg1 wg2 wg4; do expect_count "repair-routes $iface" 2; done
for iface in wg0 wg3 wg5 wg6 wg_new; do expect_count "repair-routes $iface" 0; done
echo "Same generation: queued duplicate runs only ensure after the owner exits"
rm -f "$marker"
echo 'Endpoint = example.test:51820' > "$data/wg_new.conf"
rm -f "$tmp/network-ready" "$tmp/network-waiting"
touch "$tmp/hold-network"
: > "$events"
run_stage service.sh &
stage_pid=$!
tries=0
while [ ! -f "$tmp/network-waiting" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 250 ] || fail "same-generation owner never reached the network wait"
  sleep 0.02
done
run_stage boot-completed.sh &
queued_pid=$!
sleep 0.1
kill -0 "$queued_pid" 2>/dev/null || fail "same-generation duplicate did not queue"
touch "$tmp/network-ready"
wait "$stage_pid"
stage_pid=""
wait "$queued_pid"
queued_pid=""
expect_cycle 1 2
expect_count 'start wg_new' 1

echo "netd-only restart: global enable, interface disable and Auto-Tunnel"
second_cycle=$(cat "$marker")
echo "$$" > "$tmp/netd"
echo 'AUTO_START=1' > "$data/autostart"
echo 'AUTO_START=0' > "$data/autostart.wg4"
: > "$events"
run_stage boot-completed.sh
expect_cycle
[ "$second_cycle" != "$(cat "$marker")" ] || fail "netd restart did not change the cycle"
expect_setting wg1 0
expect_setting wg3 1
expect_setting wg4 0
for iface in wg3 wg5 wg6 wg_new; do expect_count "start $iface" 1; done
expect_count 'start wg0' 0
expect_count 'start wg4' 0
for iface in wg1 wg2; do
  expect_count "start $iface" 0
  expect_count "repair-routes $iface" 1
done

echo "Unavailable PID: bounded fallback without caching a partial generation"
: > "$tmp/netd"
: > "$tmp/sleeps"
: > "$events"
rm -f "$marker" "$data/autostart.wg0" "$data/autotunnel.wg2" "$data/autostart.wg2" "$data/autostart.wg_new"
echo 'AUTO_START=0' > "$data/autostart"
run_stage service.sh
expect_cycle
! grep -q '^start ' "$events" || fail "global disable was ignored"
expect_count status 1
[ ! -e "$marker" ] || fail "stored an incomplete boot ID"
[ "$(wc -l < "$tmp/sleeps")" = 5 ] || fail "incorrect PID retry bound"
grep -q 'timed out after 5s identifying system_server/netd' "$data/error.log" ||
  fail "missing PID timeout diagnostic"
echo "boot stage tests passed"
