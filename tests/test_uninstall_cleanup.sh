#!/bin/sh
# shellcheck disable=SC2016 # single-quoted bodies are run by "$test_shell" -c

set -eu
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
# Run product scripts under the shell being tested (defaults to sh).
test_shell=${WGKSU_TEST_SHELL:-sh}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' 0 1 2 15
fail() { echo "FAIL: $*" >&2; cat "$tmp/calls" >&2 2>/dev/null || true; exit 1; }
data="$tmp/data"
export WGKSU_TEST_ROOT="$tmp"

# Only the data directory differs from the script a root manager runs.
sed "s|/data/adb/wireguard|$data|g" "$repo_dir/uninstall.sh" > "$tmp/uninstall.sh"
mkdir "$tmp/bin"
cat > "$tmp/bin/getprop" <<'EOF'
#!/bin/sh
cat "$WGKSU_TEST_ROOT/booted" 2>/dev/null
EOF
# Android services: "down" makes every call fail, as during post-fs-data.
cat > "$tmp/bin/settings" <<'EOF'
#!/bin/sh
echo "settings $*" >> "$WGKSU_TEST_ROOT/calls"
[ -f "$WGKSU_TEST_ROOT/booted" ] && [ ! -f "$WGKSU_TEST_ROOT/down" ] || exit 1
file="$WGKSU_TEST_ROOT/global.$3"
case "$1" in
  get) cat "$file" 2>/dev/null || echo null ;;
  put) echo "$4" > "$file" ;;
  delete) rm -f "$file" ;;
esac
EOF
cat > "$tmp/bin/pm" <<'EOF'
#!/bin/sh
echo "pm $*" >> "$WGKSU_TEST_ROOT/calls"
[ -f "$WGKSU_TEST_ROOT/booted" ] && [ ! -f "$WGKSU_TEST_ROOT/down" ] || exit 1
case "$1" in
  list) echo package:android; [ ! -f "$WGKSU_TEST_ROOT/companion" ] || echo package:io.github.pengdingkang.wgstatus ;;
  uninstall) rm "$WGKSU_TEST_ROOT/companion" ;;
esac
EOF
# Compress the job's waiting time, and let a test act between two attempts.
cat > "$tmp/bin/sleep" <<'EOF'
#!/bin/sh
echo "$1" >> "$WGKSU_TEST_ROOT/sleeps"
if [ -x "$WGKSU_TEST_ROOT/on-sleep" ]; then "$WGKSU_TEST_ROOT/on-sleep" "$1"; fi
EOF
# Run the detached job to completion, so that its result can be checked.
cat > "$tmp/bin/setsid" <<'EOF'
#!/bin/sh
"$@"
echo "$?" > "$WGKSU_TEST_ROOT/job-rc"
EOF
chmod 755 "$tmp/bin/"*

reset() {
  rm -rf "$data" "$tmp"/global.* "$tmp/booted" "$tmp/down" "$tmp/on-sleep" "$tmp/job-rc" "$tmp/signals" "$tmp/calls" "$tmp/sleeps" \
    "$tmp/links" "$tmp/stops-needed" "$tmp/cli-gone"
  mkdir -p "$data/run"
  printf '#!/bin/sh\necho "wgksu $*" >> "$WGKSU_TEST_ROOT/calls"\n' > "$data/wgksu"
  echo 1 > "$tmp/global.tether_offload_disabled"
  echo 0 > "$data/tether_offload.backup"
  echo off > "$tmp/global.private_dns_mode"
  echo hostname > "$data/private_dns.backup"
  : > "$tmp/companion"
}
run_uninstall() {
  SIGNALS="$tmp/signals" PATH="$tmp/bin:$PATH" "$test_shell" -c '
    kill() { echo "$*" >> "$SIGNALS"; }; . "$1"; wait' sh "$tmp/uninstall.sh"
  [ ! -e "$tmp/signals" ] || fail "uninstall signalled a PID of the previous boot"
}
expect_restored() {
  [ "$(cat "$tmp/job-rc")" = 0 ] || fail "restore job failed"
  [ "$(cat "$tmp/global.tether_offload_disabled" 2>/dev/null)" = 0 ] || fail "tethering offload not restored"
  [ "$(cat "$tmp/global.private_dns_mode" 2>/dev/null)" = hostname ] || fail "Private DNS not restored"
  [ ! -e "$tmp/companion" ] || fail "companion was not uninstalled"
  if [ -e "$data/tether_offload.backup" ] || [ -e "$data/private_dns.backup" ]; then fail "restored backups were kept"; fi
}

echo "During post-fs-data nothing is asked of Android until the boot has completed"
reset
# Every name here looked like runtime state to a wildcard of an older script.
configs="wg0.conf tether6-auto.conf manual_pause.conf dns.conf mtu.conf conf.conf dns.foo.conf"
settings="notification reresolve.wg0 strictdns.wg0 sharetether.wg0 autostart.wg0 autotunnel.wg0 autotunnel.wg0.ssids"
runtime=".boot_autostart.lock .boot_autostart.done .autotunnel_wake.pid .autotunnel_wake.pid.tmp.45
.reresolve_last.wg0 .companion_install_retry .companion_install_failure_logged .companion_install.lock
.companion_pending.apk .companion_pending.apk.tmp.46 .companion_ver .notification_state .notification_blocked
.notification_blocked_retry .notif_start_err.47 .notif-events.48 .dns-pending .starting.wg0 .wg_wg0.Abc123 .wg_wg0.Abc123.raw .wg_wg0.Abc123.added
tether.active tether.rules tether.4.filter tether.4.nat tether.6.filter wg wgksu-policy tether-check.sh"
for name in $configs $settings $runtime run/dns.wg0 run/autotunnel.pid; do echo 12345 > "$data/$name"; done
mkdir "$data/run/autotunnel.pid.claim.lock"
cat > "$tmp/on-sleep" <<'EOF'
#!/bin/sh
[ "$(wc -l < "$WGKSU_TEST_ROOT/sleeps")" -lt 3 ] || echo 1 > "$WGKSU_TEST_ROOT/booted"
[ ! -s "$WGKSU_TEST_ROOT/calls" ] || echo early > "$WGKSU_TEST_ROOT/early"
EOF
chmod 755 "$tmp/on-sleep"
run_uninstall
[ ! -e "$tmp/early" ] || fail "used Android services before the boot completed"
expect_restored
for name in $configs $settings; do [ "$(cat "$data/$name")" = 12345 ] || fail "removed the user's $name"; done
for name in $runtime run wgksu; do [ ! -e "$data/$name" ] || fail "retained $name"; done
if grep -q '^wgksu' "$tmp/calls"; then fail "ran wgksu during post-fs-data"; fi

echo "A settings service that comes up late is retried"
reset
echo 1 > "$tmp/booted"
: > "$tmp/down"
rm "$data/wgksu"
printf '#!/bin/sh\n[ "$(wc -l < "$WGKSU_TEST_ROOT/sleeps")" -lt 2 ] || rm -f "$WGKSU_TEST_ROOT/down"\n' > "$tmp/on-sleep"
chmod 755 "$tmp/on-sleep"
run_uninstall
expect_restored

echo "If settings never works, the job ends and keeps the backups for a reinstall"
reset
echo 1 > "$tmp/booted"
: > "$tmp/down"
rm "$data/wgksu"
run_uninstall
[ "$(cat "$tmp/job-rc")" = 1 ] || fail "claimed that settings were restored"
[ "$(cat "$data/private_dns.backup")" = hostname ] || fail "lost the Private DNS backup"
[ "$(cat "$data/tether_offload.backup")" = 0 ] || fail "lost the offload backup"
[ "$(wc -l < "$tmp/sleeps")" = 12 ] || fail "retries are not bounded"

echo "A value the user chose meanwhile wins, and an unset one is deleted again"
reset
echo 1 > "$tmp/booted"
rm "$data/wgksu"
echo opportunistic > "$tmp/global.private_dns_mode"
echo null > "$data/tether_offload.backup"
run_uninstall
[ "$(cat "$tmp/global.private_dns_mode")" = opportunistic ] || fail "overwrote the user's Private DNS mode"
[ ! -e "$tmp/global.tether_offload_disabled" ] || fail "did not unset the offload preference"

echo "A reinstalled module keeps its companion and settings"
reset
printf '#!/bin/sh\necho 1 > "$WGKSU_TEST_ROOT/booted"; : > "%s/wgksu"\n' "$data" > "$tmp/on-sleep"
chmod 755 "$tmp/on-sleep"
run_uninstall
[ -e "$tmp/companion" ] || fail "removed the companion of a reinstalled module"
[ "$(cat "$tmp/global.private_dns_mode")" = off ] || fail "changed settings under a reinstalled module"

echo "On a live system the tunnels are stopped first"
reset
echo 1 > "$tmp/booted"
run_uninstall
[ "$(grep '^wgksu' "$tmp/calls")" = 'wgksu stop-workers
wgksu stop
wgksu recover-dns
wgksu recover-tether' ] || fail "did not stop the running module"
expect_restored

# wg0 stays up until the stop number $1. The others time out on the lock.
tunnel_up_until() {
  reset
  echo 1 > "$tmp/booted"
  : > "$data/wg0.conf"
  echo wg0 > "$tmp/links"
  echo "$1" > "$tmp/stops-needed"
  printf '#!/bin/sh\n[ "$*" != "show interfaces" ] || cat "$WGKSU_TEST_ROOT/links"\n' > "$data/wg"
  chmod 755 "$data/wg"
  cat > "$data/wgksu" <<'EOF'
#!/bin/sh
echo "wgksu $*" >> "$WGKSU_TEST_ROOT/calls"
[ "$1" = stop ] || exit 0
[ "$(grep -c '^wgksu stop$' "$WGKSU_TEST_ROOT/calls")" -lt "$(cat "$WGKSU_TEST_ROOT/stops-needed")" ] ||
  : > "$WGKSU_TEST_ROOT/links"
EOF
}

echo "A tunnel that is still up keeps the CLI until the job has stopped it"
tunnel_up_until 3
cat > "$tmp/on-sleep" <<'EOF'
#!/bin/sh
[ -e "$WGKSU_TEST_ROOT/data/wgksu" ] && [ -d "$WGKSU_TEST_ROOT/data/run" ] || echo gone > "$WGKSU_TEST_ROOT/cli-gone"
EOF
chmod 755 "$tmp/on-sleep"
run_uninstall
[ ! -e "$tmp/cli-gone" ] || fail "removed the CLI while a tunnel was up"
[ "$(grep -c '^wgksu stop$' "$tmp/calls")" = 3 ] || fail "did not retry the stop until the tunnel was down"
for name in run wgksu wg .uninstall-pending; do [ ! -e "$data/$name" ] || fail "retained $name once the tunnel was down"; done
[ -e "$data/wg0.conf" ] || fail "removed the user's wg0.conf"
expect_restored

echo "If the tunnel never stops, the job ends and keeps the CLI to stop it by hand"
tunnel_up_until 99
run_uninstall
[ "$(cat "$tmp/job-rc")" = 1 ] || fail "claimed success with a tunnel still up"
[ -e "$data/wgksu" ] && [ -d "$data/run" ] && [ -e "$data/.uninstall-pending" ] || fail "removed the CLI of a running tunnel"
[ "$(wc -l < "$tmp/sleeps")" = 12 ] || fail "retries are not bounded"
[ "$(cat "$tmp/global.private_dns_mode")" = off ] || fail "changed settings under a running tunnel"

echo "A reinstall while the job waits keeps the new files"
tunnel_up_until 99
cat > "$tmp/on-sleep" <<'EOF'
#!/bin/sh
rm -f "$WGKSU_TEST_ROOT/data/.uninstall-pending"
echo new > "$WGKSU_TEST_ROOT/data/wgksu"
EOF
chmod 755 "$tmp/on-sleep"
run_uninstall
[ "$(cat "$tmp/job-rc")" = 0 ] || fail "job failed after a reinstall"
[ "$(cat "$data/wgksu")" = new ] && [ -d "$data/run" ] || fail "removed files of the reinstalled module"
[ -e "$tmp/companion" ] || fail "removed the companion of a reinstalled module"
grep -Fq 'rm -f "$wg_data/.uninstall-pending"' "$repo_dir/customize.sh" || fail "an install does not stop the job"
echo 'uninstall cleanup tests passed'
