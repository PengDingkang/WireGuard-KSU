#!/bin/sh
# shellcheck disable=SC1091,SC2034,SC2317,SC2329
set -eu
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' 0
fail() { echo "FAIL: $*" >&2; exit 1; }

# Redirect all four Android paths. Never operate on host cgroups.
sed -e "s|/sys/fs/cgroup|$tmp/unified|g" -e "s|/acct|$tmp/acct|g" \
    -e "s|/dev/cg2_bpf|$tmp/bpf|g" -e "s|/dev/memcg/apps|$tmp/apps|g" \
    -e "s|^wg_data=.*|wg_data=\"$tmp/data\"|" "$repo_dir/wgksu" |
  awk '$0=="case \"$1\" in" {exit} {print}' > "$tmp/lib"
busybox=busybox
. "$tmp/lib"
wg_data="$tmp/data"
mkdir -p "$wg_data"

echo "Workers detach before acquiring locks, and lifecycle waits are bounded"
clear_groups() {
  for group in unified acct apps bpf; do
    mkdir -p "$tmp/$group"
    : > "$tmp/$group/cgroup.procs"
  done
}
check_groups() {
  for group in unified acct apps bpf; do
    [ "$(cat "$tmp/$group/cgroup.procs")" = "$$" ] || fail "worker did not move to $group"
  done
}
notif_inotifyd_available() { return 0; }
# A daemon outlives its caller's TMPDIR: ksud removes /dev/tmp after an install.
daemon_claim_pidfile() {
  check_groups
  [ "$TMPDIR" = "$wg_data/run" ] || fail "worker kept the caller's TMPDIR ($TMPDIR)"
  return 1
}
for worker in auto_tunnel_watch notif_watch; do
  clear_groups
  TMPDIR="$tmp/installer-tmp"
  "$worker"
  check_groups
done
wg_log() { echo "$*" >> "$tmp/timeouts"; }
sleep() { delays=$((delays + 1)); [ "$delays" -le "$max_delays" ] || fail "unbounded lifecycle wait"; }
dispatch_tunnel_operation() { fail "dispatched without lock"; }
flock() {
  [ "$*" = '-n 8' ] || fail "blocking flock"
  [ "$delays" != 0 ] || check_groups
  return 1
}
blocked_flock() { [ "$1" = flock ] || fail "unexpected applet"; shift; flock "$@"; }
for backend in system busybox; do
  clear_groups
  delays=0
  busybox=blocked_flock
  max_delays=15
  if locked_tunnel_operation "$backend" repair wg0 2>"$tmp/busy"; then fail "timed-out lifecycle operation succeeded"; fi
  grep -q 'another tunnel operation' "$tmp/busy" || fail "repair failed for another reason: $(cat "$tmp/busy")"
  [ "$delays" -gt 0 ] || fail "no retries on a busy lifecycle lock"
  # A request from the user waits longer, and says why it gave up.
  clear_groups
  delays=0 max_delays=40
  if locked_tunnel_operation "$backend" stop wg0 manual 2>"$tmp/busy"; then fail "timed-out stop succeeded"; fi
  [ "$delays" -ge 30 ] || fail "stop gave up after $delays s"
  grep -q 'another tunnel operation' "$tmp/busy" || fail "timed-out stop gave no reason: $(cat "$tmp/busy")"
done
[ "$(grep -c 'timed out' "$tmp/timeouts")" -eq 4 ] || fail "timeout not logged"

echo "A command from the WebUI detaches as soon as it starts, a query does not"
sed -e "s|/sys/fs/cgroup|$tmp/unified|g" -e "s|/acct|$tmp/acct|g" \
    -e "s|/dev/cg2_bpf|$tmp/bpf|g" -e "s|/dev/memcg/apps|$tmp/apps|g" \
    -e "s|^wg_data=.*|wg_data=\"$tmp/data\"|" "$repo_dir/wgksu" > "$tmp/wgksu"
for command in 'notification status' 'mount status'; do
  clear_groups
  # shellcheck disable=SC2086 # Split the command into its arguments.
  sh -c 'echo "$$" > "$1"; shift; exec sh "$@"' sh "$tmp/launcher.pid" "$tmp/wgksu" $command \
    >/dev/null 2>"$tmp/launcher.err" || fail "wgksu $command failed: $(cat "$tmp/launcher.err")"
  expected=""
  [ "$command" = 'mount status' ] || expected=$(cat "$tmp/launcher.pid")
  for group in unified acct apps bpf; do
    [ "$(cat "$tmp/$group/cgroup.procs")" = "$expected" ] || fail "wgksu $command: wrong process in $group"
  done
done

echo "An UP non-WireGuard link cannot trigger repair or policy"
for dev in wlan0 all interfaces wg1; do : > "$wg_data/$dev.conf"; done
devices="wg10 wg1
wg2 wg3"
WG=wg_probe
wg_probe() {
  case "$*" in
    'show interfaces') echo wg >> "$tmp/probes"; echo "$devices" ;;
    *) return 1 ;;
  esac
}
ip() {
  case "$*" in
    '-o link show')
      echo ip >> "$tmp/probes"
      echo '1: wlan0: <BROADCAST,UP,LOWER_UP> mtu 1500
2: wg1: <POINTOPOINT,NOARP,LOWER_UP> mtu 1420
3: wg10: <UP> mtu 1420
4: wg2: <POINTOPOINT,UP,LOWER_UP> mtu 1420
5: wg3: <NOARP,UP> mtu 1420' ;;
    'link show '*) echo "1: $3: <UP> mtu 1500" ;;
    *) fail "unexpected network change: $*" ;;
  esac
}
iface_cache_enabled=0
if iface_running wlan0; then fail "one-shot check accepted a foreign link"; fi
: > "$tmp/probes"
iface_cache_enabled=1
iface_uses_family() { return 0; }
if any_running || any_running_uses_family 4; then fail "treated foreign or DOWN link as managed"; fi
for dev in wg10 wg2 wg3; do iface_running "$dev" || fail "missed UP WireGuard link $dev"; done
[ "$(cat "$tmp/probes")" = "wg
ip" ] || fail "repeated probes in a single pass"
: > "$wg_data/.starting.wg2"
if iface_running wg2; then fail "ignored interrupted start"; fi
iface_cache_valid=0
devices=""
: > "$tmp/probes"
cleanup_endpoint_dns_bypass() { :; }
repair_iface_addresses() { fail "repaired foreign link $1"; }
sync_policy_rules() { :; }
sync_mss_clamping() { :; }
repair_dns_and_tethering() { :; }
if repair_endpoint_routes_locked '' 1; then fail "repair succeeded without managed tunnels"; fi
[ "$(cat "$tmp/probes")" = "wg" ] || fail "did not refresh WireGuard list before repair"
iface_cache_valid=0
if iface_running wg10; then fail "used previous pass after interface disappeared"; fi
echo "worker safety tests passed"
