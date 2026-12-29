#!/bin/sh
# Test real rule construction/removal with isolated, unprivileged xtables.
# shellcheck disable=SC2034,SC2317 # Mock callbacks are invoked by wgksu.
set -e
repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '$0=="case \"$1\" in" {exit} /^load_status_strings$/ {next} {print}' "$repo/wgksu" > "$tmp/lib"
# shellcheck disable=SC1091
. "$tmp/lib"
wg_data=$tmp/data; log_file=$wg_data/error.log
WGKSU_TEST_STATE=$tmp/kernel; WGKSU_TEST_NO_IP6_NAT=1
export WGKSU_TEST_STATE WGKSU_TEST_NO_IP6_NAT
mkdir "$wg_data" "$tmp/bin" "$WGKSU_TEST_STATE"
for x in iptables iptables-restore ip6tables ip6tables-restore; do
  cp "$repo/tests/helpers/mock-xtables.py" "$tmp/bin/$x"
  chmod +x "$tmp/bin/$x"
done
PATH="$tmp/bin:$PATH"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
any_running() { [ -f "$tmp/another-tunnel" ]; }
any_shared_running() { [ -f "$tmp/shared-tunnel" ]; }
disable_tether_offload() { :; }
sync_dns_redirect() { echo DNS >> "$tmp/calls"; }
restore_tether_offload() { echo offload >> "$tmp/calls"; }
sync_tethering() { echo still-tunneled >> "$tmp/calls"; }
ip() {
  case "$*" in
    '-4 rule show') cat "$tmp/rules";;
    '-4 rule del pref 0 to 192.168.42.0/24 lookup 97')
      [ ! -f "$tmp/deny-delete" ] || return 1
      grep -vF '192.168.42.0/24' "$tmp/rules" > "$tmp/remaining"
      mv "$tmp/remaining" "$tmp/rules";;
    *) fail "unexpected IP operation: $*";;
  esac
}
nativefilter='FORWARD -j tetherctrl_FORWARD
tetherctrl_FORWARD -i ncm0 -o rmnet1 -j ACCEPT'
nativenat='POSTROUTING -j tetherctrl_nat_POSTROUTING
tetherctrl_nat_POSTROUTING -o rmnet1 -j MASQUERADE'
native6='FORWARD -j tetherctrl_FORWARD'
seed_rules() {
  printf 'FORWARD -j WGKSU_TETHER_FWD\n%s\nWGKSU_TETHER_FWD -i ncm0 -j REJECT\n' "$nativefilter" > "$WGKSU_TEST_STATE/ipt4.filter"
  printf 'WGKSU_TETHER_FWD\ntetherctrl_FORWARD\n' > "$WGKSU_TEST_STATE/ipt4.filter.chains"
  printf 'PREROUTING -j WGKSU_TETHER_PRE\nPOSTROUTING -j WGKSU_TETHER_POST\n%s\nWGKSU_TETHER_PRE -i ncm0 -p udp --dport 53 -j DNAT --to-destination 10.0.0.1\nWGKSU_TETHER_POST -o wg0 -j MASQUERADE\n' "$nativenat" > "$WGKSU_TEST_STATE/ipt4.nat"
  printf 'WGKSU_TETHER_PRE\nWGKSU_TETHER_POST\ntetherctrl_nat_POSTROUTING\n' > "$WGKSU_TEST_STATE/ipt4.nat.chains"
  printf 'FORWARD -j WGKSU_TETHER_FWD\n%s\nWGKSU_TETHER_FWD -i ncm0 -j REJECT\n' "$native6" > "$WGKSU_TEST_STATE/ipt6.filter"
  printf 'WGKSU_TETHER_FWD\ntetherctrl_FORWARD\n' > "$WGKSU_TEST_STATE/ipt6.filter.chains"
}
seed_rules
native_rule='18000: from all iif ncm0 lookup rmnet1'
printf '0: from all to 192.168.42.0/24 lookup 97\n%s\n' "$native_rule" > "$tmp/rules"
printf '4 192.168.42.0/24 97\n' > "$wg_data/tether.rules"
# Simulate a damaged/incomplete route cleanup while USB stays UP and the
# previous status file is missing. The old setup routine would exit early
# with a catch-all REJECT to ncm0 and tunnel DNS DNAT still live.
touch "$tmp/deny-delete"
if sync_stopped_network; then fail 'hid the partial cleanup'; fi
[ "$(cat "$WGKSU_TEST_STATE/ipt4.filter")" = "$nativefilter" ] || fail 'did not return USB to Android forwarding'
[ "$(cat "$WGKSU_TEST_STATE/ipt4.nat")" = "$nativenat" ] || fail 'tunnel NAT or DNS remained'
[ "$(cat "$WGKSU_TEST_STATE/ipt6.filter")" = "$native6" ] || fail 'left the IPv6 block after last stop'
grep -q 'IPv4-policy' "$wg_data/tether.active" || fail 'no retry marker'
[ "$(cat "$tmp/calls")" = "$(printf 'DNS\noffload')" ] || fail 'failed to attempt DNS or offload recovery'
rm "$tmp/deny-delete"
sync_stopped_network
if [ -e "$wg_data/tether.active" ] || [ -e "$wg_data/tether.rules" ]; then fail 'failed to clean journals on retry'; fi
[ "$(cat "$tmp/rules")" = "$native_rule" ] || fail 'changed native tether policy'
# Even without *any* local journals the reserved live hooks must be released.
seed_rules
sync_stopped_network
[ "$(cat "$WGKSU_TEST_STATE/ipt4.filter")" = "$nativefilter" ] || fail 'markerless stop left a WG reject rule'
# A failed -X in an atomic batch rolls back the preceding hook deletions.
# The direct fallback must unblock netd now, retaining the journal for retry.
seed_rules
printf '%s\n' 'ipt4 -t filter -X WGKSU_TETHER_FWD' > "$WGKSU_TEST_STATE/reject-ipt"
if sync_stopped_network; then fail 'reported an undeleted chain as gone'; fi
[ "$(cat "$WGKSU_TEST_STATE/ipt4.filter")" = "$nativefilter" ] || fail 'failed -X stranded the USB reject hook'
rm "$WGKSU_TEST_STATE/reject-ipt"
sync_stopped_network
seed_rules
cp "$WGKSU_TEST_STATE/ipt4.filter" "$tmp/before"
touch "$tmp/another-tunnel" "$tmp/shared-tunnel"
: > "$tmp/calls"
sync_stopped_network
cmp -s "$tmp/before" "$WGKSU_TEST_STATE/ipt4.filter" || fail 'partial stop dismantled live tunnel state'
[ "$(cat "$tmp/calls")" = "$(printf 'DNS\nstill-tunneled')" ] || fail 'did not reconcile the remaining tunnel'
# The remaining tunnel is not shared: the sharing rules must go away.
rm "$tmp/shared-tunnel"
echo sharing > "$wg_data/tether.active"
printf '0: from all to 192.168.42.0/24 lookup 97\n%s\n' "$native_rule" > "$tmp/rules"
printf '4 192.168.42.0/24 97\n' > "$wg_data/tether.rules"
: > "$tmp/calls"
sync_stopped_network
[ "$(cat "$WGKSU_TEST_STATE/ipt4.filter")" = "$nativefilter" ] || fail 'kept sharing rules for an unshared tunnel'
[ "$(cat "$tmp/rules")" = "$native_rule" ] || fail 'kept the return route for an unshared tunnel'
[ "$(cat "$tmp/calls")" = "$(printf 'DNS\noffload')" ] || fail 'did not restore offload for an unshared tunnel'
echo 'active USB last-tunnel Android handoff, interrupted cleanup and partial stop tests passed'
