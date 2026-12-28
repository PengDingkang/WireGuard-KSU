#!/bin/sh
# Hotspot sharing is an opt-in per tunnel, and what it blocks depends on
# whether that tunnel is a full one.
# shellcheck disable=SC2034,SC2317,SC2329 # Used by the sourced functions.
set -e
repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '$0=="case \"$1\" in" {exit} /^load_status_strings$/ {next} {print}' "$repo/wgksu" > "$tmp/lib"
# shellcheck disable=SC1091
. "$tmp/lib"
wg_data=$tmp/data; log_file=$wg_data/error.log; WG=mock_wg
WGKSU_TEST_STATE=$tmp/kernel
export WGKSU_TEST_STATE
mkdir -p "$wg_data/run" "$tmp/bin" "$WGKSU_TEST_STATE"
for x in iptables iptables-restore ip6tables ip6tables-restore; do
  cp "$repo/tests/helpers/mock-xtables.py" "$tmp/bin/$x"
done
cp "$repo/tests/helpers/mock-settings" "$tmp/bin/settings"
chmod +x "$tmp/bin/"*
PATH="$tmp/bin:$PATH"
fail() { echo "FAIL: $*" >&2; cat "$log_file" >&2 2>/dev/null || true; exit 1; }
iface_running() { return 0; }
mock_wg() { printf 'peer\t%s\n' "$(cat "$tmp/allowed.$2")"; }
dumpsys() {
  echo "$1" >> "$tmp/dumps"
  [ "$1" = tethering ] && [ ! -e "$tmp/unplugged" ] && printf 'Tether state:\n  rndis0 - TetheredState - lastError = 0\n'
}
ip() {
  case "$*" in
    '-4 addr show dev rndis0 scope global'|'-4 addr show') echo '    inet 192.168.42.1/24 scope global rndis0' ;;
    '-4 route show table 97 dev rndis0') echo '192.168.42.0/24 scope link' ;;
    '-4 rule show')
      # Like iproute2, flag rules whose interface does not exist right now.
      flag=''; [ ! -e "$tmp/unplugged" ] || flag=' [detached]'
      cat "$tmp/rules" 2>/dev/null || true
      sed "s/iif rndis0/&$flag/" "$tmp/forward" 2>/dev/null || true ;;
    '-4 rule add from all '*|'-4 rule del from all '*)
      action=$3; shift 3
      args="$*"; row="1: ${args% pref 1}"
      if [ "$action" = add ]; then echo "$row" >> "$tmp/forward"
      else
        grep -Fxv "$row" "$tmp/forward" > "$tmp/next" || :
        mv "$tmp/next" "$tmp/forward"
      fi ;;
    '-4 rule add pref 0 to 192.168.42.0/24 lookup 97') echo '0: from all to 192.168.42.0/24 lookup 97' > "$tmp/rules" ;;
    '-4 rule del pref 0 to 192.168.42.0/24 lookup 97') rm "$tmp/rules" ;;
    *' addr show'*|*' route show'*) : ;;
    *) fail "unexpected ip $*" ;;
  esac
}
offload=$WGKSU_TEST_STATE/settings/global.tether_offload_disabled
fwd4() { grep -Fxq "WGKSU_TETHER_FWD $1" "$WGKSU_TEST_STATE/ipt4.filter"; }
blocked6() { grep -Fxq 'WGKSU_TETHER_FWD -i rndis0 -j REJECT' "$WGKSU_TEST_STATE/ipt6.filter" 2>/dev/null; }
: > "$wg_data/wg0.conf"
: > "$wg_data/wg1.conf"
echo '0.0.0.0/0' > "$tmp/allowed.wg0"
echo '10.9.0.0/24' > "$tmp/allowed.wg1"

echo 'Without opting in, a running full tunnel does not touch tethering at all'
sync_sharing
if [ -e "$WGKSU_TEST_STATE/ipt.log" ] || [ -e "$offload" ] || [ -e "$tmp/rules" ] || [ -e "$tmp/dumps" ]; then
  fail 'changed or queried tethering without opt-in'
fi

echo 'A shared full tunnel confines both families of its clients'
echo 'SHARE_TETHER=1' > "$wg_data/sharetether.wg0"
sync_sharing
[ "$(cat "$offload")" = 1 ] || fail 'hardware offload would bypass the rules'
fwd4 '-i rndis0 -o wg0 -j ACCEPT' || fail 'clients cannot reach the tunnel'
fwd4 '-i rndis0 -j REJECT' || fail 'IPv4 can bypass the full tunnel'
blocked6 || fail 'IPv6 can bypass the full tunnel'
grep -Fxq '1: from all iif rndis0 lookup main' "$tmp/forward" || fail 'no full downstream policy'

if grep -q 'wg1' "$WGKSU_TEST_STATE/ipt4.filter"; then fail 'exposed a tunnel that is not shared'; fi
grep -Fq 'IPv6 blocked' "$wg_data/tether.active" || fail 'status hides the IPv6 block'

echo 'An IPv6-only default route does not confine the IPv4 of the clients'
echo '10.8.0.0/24 ::/0' > "$tmp/allowed.wg0"
sync_sharing
blocked6 || fail 'IPv6 can bypass a ::/0 tunnel'
if fwd4 '-i rndis0 -j REJECT'; then fail 'IPv4 was cut off without a tunnel default route'; fi

echo 'A split tunnel leaves the clients on Android for everything else'
echo '10.8.0.0/24 fd00:8::/64' > "$tmp/allowed.wg0"
sync_sharing
fwd4 '-i rndis0 -o wg0 -j ACCEPT' || fail 'split tunnel is not reachable'
if fwd4 '-i rndis0 -j REJECT' || blocked6; then fail 'split tunnel cut off direct traffic'; fi
grep -Fq 'IPv6 unchanged' "$wg_data/tether.active" || fail 'status claims an IPv6 block'

# An unshared full tunnel alongside this shared split must not catch the rest.
echo 'SHARE_TETHER=0' > "$wg_data/sharetether.wg0"
echo '0.0.0.0/0' > "$tmp/allowed.wg0"
echo 'SHARE_TETHER=1' > "$wg_data/sharetether.wg1"
sync_sharing
sync_sharing
[ "$(cat "$tmp/forward")" = '1: from all to 10.9.0.0/24 iif rndis0 lookup main' ] || fail 'shared split leaked other destinations'
echo 'SHARE_TETHER=0' > "$wg_data/sharetether.wg1"
echo 'Turning sharing off returns everything to Android'
sync_sharing
[ ! -e "$offload" ] || fail 'offload preference was not restored'
[ ! -e "$tmp/rules" ] || fail 'left a return rule'
[ ! -s "$tmp/forward" ] || fail 'left a downstream rule'

echo 'A downstream that disappears first does not leave its rule behind'
for shared in wg0 wg1; do
  echo 'SHARE_TETHER=1' > "$wg_data/sharetether.$shared"
  sync_sharing
  [ -s "$tmp/forward" ] || fail "no downstream rule for $shared"
  : > "$tmp/unplugged"
  echo 'SHARE_TETHER=0' > "$wg_data/sharetether.$shared"
  sync_sharing
  [ ! -s "$tmp/forward" ] || fail "leaked a detached downstream rule of $shared"
  [ ! -e "$wg_data/run/tether-forward" ] || fail 'left the rule journal'
  rm "$tmp/unplugged"
done

[ ! -e "$wg_data/tether.active" ] || fail 'left the active marker'
if grep -q WGKSU "$WGKSU_TEST_STATE"/ipt[46].*; then fail 'left firewall rules'; fi
echo 'tethering opt-in and scope tests passed'
