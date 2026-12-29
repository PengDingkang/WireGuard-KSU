#!/bin/sh
set -eu
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' 0 1 2 15
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/data/run" "$tmp/proc/4242" "$tmp/proc/4243" "$tmp/proc/4244" "$tmp/proc/4245"
awk '/^stop_old_notification_workers\(\) \{/ { capture=1 } capture { print } /^stop_old_notification_workers$/ { exit }' "$repo_dir/customize.sh" | sed '$d' > "$tmp/cleanup-function.sh"
[ -s "$tmp/cleanup-function.sh" ] || fail "could not extract upgrade cleanup helper"
wg_data="$tmp/data"
WGKSU_PROC_ROOT="$tmp/proc"
export wg_data WGKSU_PROC_ROOT
printf '4242\n' > "$wg_data/run/notifwatch.pid"
printf '4243\n' > "$wg_data/run/autotunnel.pid"
printf 'sh\0/data/adb/wireguard/wgksu\0notif-watch\0' > "$tmp/proc/4242/cmdline"
printf 'sh\0/data/adb/wireguard/wgksu\0auto-tunnel-watch\0' > "$tmp/proc/4243/cmdline"
printf 'sh\0/system/bin/unrelated-worker\0' > "$tmp/proc/4245/cmdline"
for pid in 4242 4243 4244 4245; do
  printf '%s (sh) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1 0 0 100\n' "$pid" > "$tmp/proc/$pid/stat"
done
kill() { printf '%s\n' "$*" >> "$tmp/killed"; }
# shellcheck disable=SC1091
. "$tmp/cleanup-function.sh"
stop_old_notification_workers
[ ! -e "$wg_data/run/notifwatch.pid" ] || fail "notification pidfile survived upgrade cleanup"
[ ! -e "$wg_data/run/autotunnel.pid" ] || fail "supervisor pidfile survived upgrade cleanup"
[ "$(grep -c '^4242$' "$tmp/killed")" = 1 ] || fail "notifwatch pid was not killed exactly once"
[ "$(grep -c '^4243$' "$tmp/killed")" = 1 ] || fail "supervisor pid was not killed exactly once"
! grep -q '^4245$' "$tmp/killed" || fail "unrelated process was killed"
if upgrade_worker_matches 4242 notif-watch 101 "$WGKSU_PROC_ROOT"; then
  fail "reused PID matched a previous generation"
fi
for path in /data/adb/modules/WireGuard-KSU/wgksu /data/adb/modules/WireGuard-KSU/system/bin/wgksu \
    /data/adb/modules_update/WireGuard-KSU/wgksu /data/adb/modules_update/WireGuard-KSU/system/bin/wgksu; do
  printf 'sh\0%s\0notif-watch\0' "$path" > "$tmp/proc/4245/cmdline"
  upgrade_worker_matches 4245 notif-watch 100 "$WGKSU_PROC_ROOT" || fail "missed $path"
done
for invalid in 'sh\0/unrelated/wgksu\0notif-watch\0' 'sh\0/system/bin/wgksu\0extra\0notif-watch\0' 'sh\0/system/bin/wgksu\0notif-watch-old\0'; do
  printf '%b' "$invalid" > "$tmp/proc/4245/cmdline"
  if upgrade_worker_matches 4245 notif-watch 100 "$WGKSU_PROC_ROOT"; then
    fail "accepted a non-worker argv"
  fi
done
rm -f "$tmp/proc/4245/cmdline"
if upgrade_worker_matches 4245 notif-watch 100 "$WGKSU_PROC_ROOT"; then
  fail "missing command line passed the upgrade check"
fi
echo "customize notification worker cleanup test passed"
