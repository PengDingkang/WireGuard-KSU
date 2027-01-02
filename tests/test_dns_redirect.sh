#!/bin/sh

set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
# Run product scripts under the shell being tested (defaults to sh).
test_shell=${WGKSU_TEST_SHELL:-sh}
test_tmp=$(mktemp -d)
test_data="$test_tmp/data"
test_module="$test_tmp/modules/WireGuard-KSU"
test_bin="$test_tmp/bin"
test_state="$test_tmp/state"
test_wgksu="$test_tmp/wgksu"

cleanup() {
  rm -rf "$test_tmp"
}
trap cleanup 0 1 2 15

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$test_data" "$test_module" "$test_bin" "$test_state/ifaces"
cp -R "$repo_dir/translations" "$test_module/"
cp "$repo_dir/tests/helpers/busybox" "$test_bin/busybox"
chmod 755 "$test_bin/busybox"

cat > "$test_data/wg" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
cmd="${1:-}"
shift || true
case "$cmd" in
  setconf) cp "$2" "$state/ifaces/$1.wgconf" ;;
  set) : ;;
  show)
    if [ "${1:-}" = "interfaces" ]; then
      for f in "$state/ifaces"/*.exists; do
        [ -f "$f" ] || continue
        [ -f "${f%.exists}.foreign" ] || basename "$f" .exists
      done
      exit 0
    fi
    case "${2:-}" in
      allowed-ips) printf 'pub0\t%s\n' "$(cat "$state/allowed" 2>/dev/null || echo '0.0.0.0/0 ::/0')" ;;
      endpoints) printf 'pub0\t198.51.100.10:51820\n' ;;
    esac
    ;;
esac
EOF
chmod 755 "$test_data/wg"

cat > "$test_bin/ip" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
printf 'ip %s\n' "$*" >> "$state/ip.log"
if [ -f "$state/reject-ip-prefix" ]; then
  case "$*" in "$(cat "$state/reject-ip-prefix")"*) exit 1 ;; esac
fi
family=4
case "${1:-}" in
  -4) family=4; shift ;;
  -6) family=6; shift ;;
esac
obj="${1:-}"; shift || true
case "$obj" in
  link)
    act="${1:-}"; shift || true
    case "$act" in
      show) [ -f "$state/ifaces/$1.exists" ] || exit 1; printf '10: %s: <UP> mtu 1420\n' "$1" ;;
      add) : > "$state/ifaces/$1.exists" ;;
      set)
        iface="$1"; shift || true
        case "${1:-}" in
          up) : > "$state/ifaces/$iface.up" ;;
          down) rm -f "$state/ifaces/$iface.up" ;;
        esac
        ;;
      del) rm -f "$state/ifaces/$1.exists" "$state/ifaces/$1.up" "$state/ifaces/$1.addr4" "$state/ifaces/$1.addr6" ;;
    esac
    ;;
  addr)
    act="${1:-}"; shift || true
    case "$act" in
      add)
        if [ "$family" = "6" ]; then
          printf '    inet6 %s scope global %s\n' "$1" "$3" >> "$state/ifaces/$3.addr6"
        else
          printf '    inet %s scope global %s\n' "$1" "$3" >> "$state/ifaces/$3.addr4"
        fi
        ;;
      show)
        iface=""
        for a in "$@"; do
          case "$a" in dev|scope|global) ;; *) iface="$a"; break ;; esac
        done
        if [ -n "$iface" ]; then
          cat "$state/ifaces/$iface.addr${family}" 2>/dev/null || true
        else
          for file in "$state/ifaces/"*.addr"$family"; do
            [ ! -f "$file" ] || cat "$file"
          done
        fi
        ;;
    esac
    ;;
  route)
    act="${1:-}"; shift || true
    mf="$state/routes${family}.main"
    case "$act" in
      show)
        if [ "${1:-}" = "table" ] && [ "${2:-}" = "wlan0" ]; then
          [ "$family" = "4" ] && printf 'default via 192.168.1.1 dev wlan0\n'
          [ "$family" = "6" ] && printf 'default via fe80::1 dev wlan0\n'
        elif [ "${1:-} ${2:-} ${3:-}" = "table 97 dev" ]; then
          cat "$state/local_network.$family.$4" 2>/dev/null || true
        elif [ "${1:-} ${2:-} ${3:-}" = "table all dev" ]; then
          cat "$state/all_routes.$family.$4" 2>/dev/null || true
        elif [ "${1:-}" = "table" ] && [ "${2:-}" = "main" ]; then
          shift 2
          [ -f "$mf" ] || exit 0
          if [ -n "${1:-}" ]; then
            awk -v p="$1" -v bare="${1%/*}" '$1==p || $1==bare' "$mf"
          else cat "$mf"; fi
        fi
        ;;
      replace|add)
        dst="$1"; shift || true
        touch "$mf"
        grep -v -E "^(${dst}|${dst%/*}) " "$mf" > "$mf.tmp" || true
        printf '%s %s\n' "$dst" "$*" >> "$mf.tmp"
        mv "$mf.tmp" "$mf"
        ;;
      del)
        [ -f "$mf" ] || exit 0
        grep -v -E "^(${1}|${1%/*}) " "$mf" > "$mf.tmp" || true
        mv "$mf.tmp" "$mf"
        ;;
    esac
    ;;
  rule)
    act="${1:-}"; shift || true
    rf="$state/rules${family}"
    touch "$rf"
    case "$act" in
      show)
        printf '0:\tfrom all lookup local\n'
        cat "$rf"
        printf '22000:\tfrom all fwmark 0x0/0xffff iif lo lookup wlan0\n'
        ;;
      add|del)
        case "$*" in
          'from all iif '*" lookup main pref 1"|'from all fwmark 0x0/0x20000 iif lo lookup main pref 1'|'from all to '*' iif '*' lookup main pref 1')
            row=$(printf '1:\t%s' "${*% pref 1}" | sed 's|/32 iif| iif|;s|/128 iif| iif|') ;;
          'from all lookup main pref 1') row=$(printf '1:\tfrom all lookup main') ;;
          'from all fwmark 0x0/0x20000 lookup main pref 1') row=$(printf '1:\tfrom all fwmark 0x0/0x20000 lookup main') ;;
          'from all to '*' lookup main pref 1') row=$(printf '1:\tfrom all to %s lookup main' "$4") ;;
          'pref 0 to '*' lookup 97')
            row=$(printf '0:\tfrom all to %s lookup local_network' "$4") ;;
          'pref 0 to '*' lookup '*)
            row=$(printf '0:\tfrom all to %s lookup %s' "$4" "$6") ;;
          *) exit 1 ;;
        esac
        if [ "$act" = add ]; then printf '%s\n' "$row" >> "$rf"; else
          grep -Fvx "$row" "$rf" > "$rf.tmp" || true
          mv "$rf.tmp" "$rf"
        fi
        ;;
    esac
    ;;
esac
EOF

# Stateful mock iptables / ip6tables storing rules per (family, table)
for bin in iptables ip6tables iptables-restore ip6tables-restore; do
  cp "$repo_dir/tests/helpers/mock-xtables.py" "$test_bin/$bin"
done

cat > "$test_bin/ndc" <<'EOF'
#!/bin/sh
printf 'ndc %s\n' "$*" >> "$WGKSU_TEST_STATE/ndc.log"
exit 0
EOF


cat > "$test_bin/cmd" <<'EOF'
#!/bin/sh
printf 'cmd %s\n' "$*" >> "$WGKSU_TEST_STATE/cmd.log"
exit 0
EOF

cat > "$test_bin/dumpsys" <<'EOF'
#!/bin/sh
if [ "${1:-}" = tethering ] && [ -f "$WGKSU_TEST_STATE/dumpsys.tethering" ]; then
  cat "$WGKSU_TEST_STATE/dumpsys.tethering"
fi
if [ "${1:-}" = "connectivity" ] && [ -f "$WGKSU_TEST_STATE/dumpsys.connectivity" ]; then
  cat "$WGKSU_TEST_STATE/dumpsys.connectivity"
fi
if [ "${1:-}" = "dnsresolver" ]; then
  exec "$(dirname "$0")/render-resolver"
fi
if [ "${1:-}" = "connectivity" ] && [ ! -f "$WGKSU_TEST_STATE/dumpsys.connectivity" ]; then
  echo 'Active default network: 100'
  echo 'NetworkAgentInfo{network{100} lp{InterfaceName: wlan0} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN&VALIDATED ]}}'
fi
exit 0
EOF


cp "$repo_dir/tests/helpers/mock-resolver.py" "$test_bin/service"
cp "$repo_dir/tests/helpers/render-resolver.py" "$test_bin/render-resolver"
cp "$repo_dir/tests/helpers/mock-settings" "$test_bin/settings"

chmod 755 "$test_bin/"*

sed -e "s|^wg_data=.*|wg_data=\"$test_data\"|" \
    -e "s|^wg_module=.*|wg_module=\"$test_module\"|" \
    "$repo_dir/wgksu" > "$test_wgksu"
chmod 755 "$test_wgksu"

run_wgksu() {
  PATH="$test_bin:$PATH" \
    WGKSU_SELF="$test_wgksu" \
    WGKSU_NO_DAEMON=1 \
    WGKSU_TEST_STATE="$test_state" \
    WGKSU_TEST_PDNS="${WGKSU_TEST_PDNS:-opportunistic}" \
    WGKSU_TEST_NO_IP6_NAT="${WGKSU_TEST_NO_IP6_NAT:-0}" \
    "$test_shell" "$test_wgksu" "$@"
}

echo "1. Dual-stack DNS = 10.10.10.1, fd42::1 installs v4+v6 DNAT, SNAT, DNS host routes, DoT guard, and flushes netd cache"
printf '1:\tfrom all to fd42::9 lookup main\n1:\tfrom all to fd42::1 iif lo lookup main\n' > "$test_tmp/foreign.rules"
cp "$test_tmp/foreign.rules" "$test_state/rules6"
cat > "$test_data/wg0.conf" <<'EOF'
[Interface]
PrivateKey = priv0
Address = 10.10.10.4/32, fd42::2/128
DNS = 10.10.10.1, fd42::1

[Peer]
PublicKey = pub0
Endpoint = 198.51.100.10:51820
AllowedIPs = 0.0.0.0/0, ::/0
EOF
printf 'STRICT_DNS=1\n' > "$test_data/strictdns.wg0"
printf 'SHARE_TETHER=1\n' > "$test_data/sharetether.wg0"

run_wgksu start wg0 >/dev/null

offload_setting="$test_state/settings/global.tether_offload_disabled"
[ "$(cat "$offload_setting")" = 1 ] || fail "hardware tethering offload still enabled"
grep -q '^10.10.10.1/32 dev wg0' "$test_state/routes4.main" || fail "missing IPv4 DNS host route via wg0"
grep -q '^fd42::1/128 dev wg0 metric 50' "$test_state/routes6.main" || fail "missing IPv6 DNS host route via wg0"
grep -q '^WGKSU_DNS -p udp --dport 53 -j DNAT --to-destination 10.10.10.1$' "$test_state/ipt4.nat" || fail "missing IPv4 UDP DNS DNAT"
grep -q '^WGKSU_DNS -p tcp --dport 53 -j DNAT --to-destination 10.10.10.1$' "$test_state/ipt4.nat" || fail "missing IPv4 TCP DNS DNAT"
grep -q '^WGKSU_DNS_POST -o wg0 -p udp --dport 53 -j SNAT --to-source 10.10.10.4$' "$test_state/ipt4.nat" || fail "missing IPv4 DNS SNAT on wg0"
grep -q '^WGKSU_DNS -p udp --dport 53 -j DNAT --to-destination fd42::1$' "$test_state/ipt6.nat" || fail "missing IPv6 UDP DNS DNAT"
grep -q '^WGKSU_DNS_POST -o wg0 -p udp --dport 53 -j SNAT --to-source fd42::2$' "$test_state/ipt6.nat" || fail "missing IPv6 DNS SNAT on wg0"
grep -q '^WGKSU_DNS_BLOCK -p udp --dport 53 -j REJECT$' "$test_state/ipt6.filter" || fail "missing IPv6 DNS catch-all reject"
grep -q '^WGKSU_DNS_BLOCK -p tcp --dport 853 -j REJECT' "$test_state/ipt4.filter" || fail "missing opportunistic DoT 853 guard"
grep -q 'ndc resolver flushdefaultif' "$test_state/ndc.log" || fail "did not flush netd DNS cache"

dns_st=$(run_wgksu dns-status)
echo "$dns_st" | grep -qx 'V4_NAT=1' || fail "dns-status V4_NAT not 1: $dns_st"
echo "$dns_st" | grep -qx 'V6_MODE=nat' || fail "dns-status V6_MODE not nat: $dns_st"

echo "1a. Late Wi-Fi and USB tethering: bidirectional forwarding, source NAT and gateway DNS"
cat > "$test_state/dumpsys.tethering" <<'EOF'
Tether state:
  wlan1 - TetheredState - lastError = 0
  rndis0 - TetheredState - lastError = 0
  wlan2 - LocalHotspotState - lastError = 0
  usb0 - AvailableState - lastError = 0
Current upstream interface(s): [wlan0]
EOF
for spec in wlan1:43 rndis0:42; do
  down=${spec%:*}; n=${spec#*:}
  printf '    inet 192.168.%s.1/24 scope global %s\n' "$n" "$down" > "$test_state/ifaces/$down.addr4"
  printf '    inet6 fd00:%s::1/64 scope global\n' "$n" > "$test_state/ifaces/$down.addr6"
  printf '    inet 192.168.%s.2/24 scope global secondary %s\n' "$n" "$down" >> "$test_state/ifaces/$down.addr4"
  printf '    inet6 fd00:%s::2/64 scope global temporary\n' "$n" >> "$test_state/ifaces/$down.addr6"
  # With a dev filter, iproute2 can omit the redundant device name.
  printf '192.168.%s.0/24 scope link\n' "$n" > "$test_state/local_network.4.$down"
  printf 'fd00:%s::/64 dev %s proto static\nfe80::/64 dev %s\n' "$n" "$down" "$down" > "$test_state/local_network.6.$down"
done
# A non-tether interface may have a phone-owned host address inside an
# overlapping tether prefix. Per-downstream gateway exemptions are not enough.
printf '    inet 192.168.43.17/32 scope global dummy0\n' > "$test_state/ifaces/dummy0.addr4"
printf '    inet6 fd00:43::17/128 scope global\n' > "$test_state/ifaces/dummy0.addr6"
for f in 4 6; do echo 'FORWARD -j DROP' >> "$test_state/ipt$f.filter"; done
# A pre-existing route policy for the very same downstream is not ours.
existing_rule=$(printf '0:\tfrom all to 192.168.42.0/24 lookup local_network')
printf '%s\n' "$existing_rule" >> "$test_state/rules4"
run_wgksu repair-routes wg0 >/dev/null
python3 "$repo_dir/tests/helpers/check-dns-packets.py" "$test_state" tether
for n in 42 43; do
  # No iif restriction: both decapsulated replies and DNS/DHCP from the
  # phone's own gateway socket must reach the downstream before main.
  grep -qx "0:[[:space:]]*from all to 192\.168\.$n\.0/24 lookup local_network" "$test_state/rules4" || fail "missing IPv4 client return path"
  if grep -q "from all to fd00:$n::/64" "$test_state/rules6"; then fail "installed IPv6 client return path"; fi
done
python3 "$repo_dir/tests/helpers/check-dns-packets.py" "$test_state" tether-block6
if grep -q WGKSU_TETHER "$test_state/ipt6.nat"; then fail "installed IPv6 tether NAT"; fi

echo "2. Stopping wg0 cleanly removes ALL iptables/ip6tables DNS chains and rules"
run_wgksu stop wg0 >/dev/null
[ ! -e "$offload_setting" ] || fail "stop did not restore unset offload preference"
for f in 4 6; do
  [ "$(cat "$test_state/ipt$f.filter")" = 'FORWARD -j DROP' ] || fail "stop did not restore original IPv$f filter"
  : > "$test_state/ipt$f.filter"
done
[ "$(cat "$test_state/rules4")" = "$existing_rule" ] || fail "deleted Android's return policy or left stale IPv4 rules"
cmp -s "$test_state/rules6" "$test_tmp/foreign.rules" || fail "changed foreign IPv6 policy rules: $(cat "$test_state/rules6")"
: > "$test_state/rules6"
: > "$test_state/rules4"
[ ! -s "$test_state/ipt4.nat" ] || fail "leftover IPv4 nat rules after stop: $(cat "$test_state/ipt4.nat")"
[ ! -s "$test_state/ipt6.nat" ] || fail "leftover IPv6 nat rules after stop: $(cat "$test_state/ipt6.nat")"
[ ! -s "$test_state/ipt4.filter" ] || fail "leftover IPv4 filter rules after stop"
[ ! -s "$test_state/ipt6.filter" ] || fail "leftover IPv6 filter rules after stop"

echo "2a. No NAT66: a full tunnel blocks IPv6 forwards even if Android would permit them; a split tunnel leaves them alone"
# With only a DROP default in the fixture a missing block could appear to pass.
printf '%s\n' 'FORWARD -j ACCEPT' > "$test_tmp/netd.filter"
cp "$test_tmp/netd.filter" "$test_state/ipt6.filter"
WGKSU_TEST_NO_IP6_NAT=1 run_wgksu start wg0 >/dev/null
python3 "$repo_dir/tests/helpers/check-dns-packets.py" "$test_state" tether-block6
grep -Fq 'IPv6 blocked' "$test_data/tether.active" || fail "no explicit IPv4-only status"
grep -Fq 'WGKSU_TETHER_FWD -i rndis0 -o wg0 -j ACCEPT' "$test_state/ipt4.filter" || fail "IPv6 block broke IPv4"
grep -Fq 'WGKSU_TETHER_POST -s 192.168.42.1/24 -o wg0 -j MASQUERADE' "$test_state/ipt4.nat" || fail "lost USB IPv4 NAT"
# The /128 is only the DNS host, not a default route.
echo '10.10.10.0/24 fd42::1/128' > "$test_state/allowed"
WGKSU_TEST_NO_IP6_NAT=1 run_wgksu repair-routes wg0 >/dev/null
grep -v WGKSU_DNS "$test_state/ipt6.filter" > "$test_tmp/no-dns.filter"
cmp -s "$test_tmp/netd.filter" "$test_tmp/no-dns.filter" || fail "split tunnel changed the clients' IPv6: $(cat "$test_state/ipt6.filter")"
grep -Fq 'IPv6 unchanged' "$test_data/tether.active" || fail "split tunnel reports an IPv6 block"
if grep -Eq 'WGKSU_TETHER_FWD -i [a-z0-9]+ -j REJECT' "$test_state/ipt4.filter"; then fail "split tunnel cut the clients' own Internet access"; fi
WGKSU_TEST_NO_IP6_NAT=1 run_wgksu stop wg0 >/dev/null
cmp -s "$test_tmp/netd.filter" "$test_state/ipt6.filter" || fail "did not restore native Android IPv6 FORWARD"
[ ! -e "$test_data/tether.active" ] || fail "tethering still marked active after stop"
rm "$test_state/allowed"
: > "$test_state/ipt6.filter"

echo "2b. Without DNS=, the local gateway keeps serving DNS while the tunnel carries forwarded traffic"
sed -i '/^DNS =/d' "$test_data/wg0.conf"
echo '10.10.10.0/24' > "$test_state/allowed" # No IPv6 AllowedIPs, not even a full IPv4 route
run_wgksu start wg0 >/dev/null
for f in 4 6; do
  if grep -Eq -- 'DNAT|--dport 53' "$test_state/ipt$f.nat" "$test_state/ipt$f.filter"; then fail "took over DNS without DNS= configured"; fi
done
grep -q '^WGKSU_TETHER_FWD -i rndis0 -o wg0 -j ACCEPT' "$test_state/ipt4.filter" || fail "no DNS-free IPv4 forwarding"
[ ! -s "$test_state/ipt6.filter" ] || fail "split tunnel blocked the clients' IPv6"
grep -q 'from all to 192.168.42.0/24 lookup local_network' "$test_state/rules4" || fail "gateway DNS replies would enter wg0 instead of USB"
printf 'Tether state:\n  rndis0 - AvailableState - lastError = 0\n' > "$test_state/dumpsys.tethering"
run_wgksu repair-routes wg0 >/dev/null
for f in 4 6; do
  if grep -q local_network "$test_state/rules$f"; then fail "detached downstream still owns return routes"; fi
  if grep -q WGKSU_TETHER "$test_state/ipt$f.filter" "$test_state/ipt$f.nat"; then fail "detached downstream still owns firewall rules"; fi
done
run_wgksu stop wg0 >/dev/null
rm "$test_state/dumpsys.tethering" "$test_state/allowed"

echo "3. IPv4-only DNS = 10.10.10.1 blocks IPv6 port 53 so Android netd never leaks to ISP IPv6 DNS"
cat > "$test_data/wg0.conf" <<'EOF'
[Interface]
PrivateKey = priv0
Address = 10.10.10.4/32, fd42::2/128
DNS = 10.10.10.1

[Peer]
PublicKey = pub0
Endpoint = 198.51.100.10:51820
AllowedIPs = 0.0.0.0/0, ::/0
EOF

run_wgksu start wg0 >/dev/null
grep -q '^WGKSU_DNS -p udp --dport 53 -j DNAT --to-destination 10.10.10.1$' "$test_state/ipt4.nat" || fail "missing IPv4 DNS DNAT"
grep -q '^WGKSU_DNS_BLOCK -p udp --dport 53 -j REJECT$' "$test_state/ipt6.filter" || fail "IPv6 port 53 was not rejected when only IPv4 DNS configured"
dns_st2=$(run_wgksu dns-status)
echo "$dns_st2" | grep -qx 'V6_MODE=block' || fail "dns-status V6_MODE not block: $dns_st2"

echo "4. Strict Private DNS is temporarily disabled and both DoT/DoQ are blocked"
# The user changed the originally unset preference while this tunnel was up.
printf '0\n' > "$offload_setting"
run_wgksu stop wg0 >/dev/null
[ "$(cat "$offload_setting")" = 0 ] || fail "overwrote the user's offload preference"
printf 'hostname\n' > "$test_state/settings/global.private_dns_mode"
WGKSU_TEST_PDNS=hostname run_wgksu start wg0 >/dev/null
grep -q -- '-p tcp --dport 853 -j REJECT' "$test_state/ipt4.filter" || fail "strict DoT bypassed policy"
grep -q -- '-p udp --dport 853 -j REJECT' "$test_state/ipt6.filter" || fail "DoQ bypassed policy"
[ "$(cat "$test_state/settings/global.private_dns_mode")" = off ] || fail "private DNS was not disabled"
run_wgksu stop wg0 >/dev/null
[ "$(cat "$test_state/settings/global.private_dns_mode")" = hostname ] || fail "private DNS mode was not restored"
run_wgksu start wg0 >/dev/null

echo "5. repair-routes self-heals flushed iptables DNS rules"
: > "$test_state/ipt4.nat"
: > "$test_state/ipt4.nat.chains"
run_wgksu repair-routes wg0 >/dev/null
grep -q '^WGKSU_DNS -p udp --dport 53 -j DNAT --to-destination 10.10.10.1$' "$test_state/ipt4.nat" || fail "repair-routes did not restore flushed DNS DNAT rules"

run_wgksu stop wg0 >/dev/null

echo "6. Android 10-16 dnsresolver flush & Pixel NetworkMonitor revalidation targets ONLY unvalidated physical Internet netIds"
cat > "$test_state/dumpsys.connectivity" <<'EOF'
Active default network: 100
Current Networks:
  NetworkAgentInfo{network{100}  handle{432902426637}  ni{[type: WIFI[], state: CONNECTED/CONNECTED]} created=2026-11-27T05:00:00Z  lp{InterfaceName: wlan0}  nc{[ Transports: WIFI Capabilities: NOT_METERED&INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VPN&FOREGROUND ]}}
  NetworkAgentInfo{network{101}  handle{437197393933}  ni{[type: MOBILE[5G], state: CONNECTED/CONNECTED]} created=2026-11-27T05:00:00Z lastValidated 2026-11-27T05:00:02Z  lp{InterfaceName: rmnet_data2}  nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_RESTRICTED&TRUSTED&NOT_VPN&VALIDATED ]}}
  NetworkAgentInfo{network{102}  handle{441492361229}  ni{[type: MOBILE_IMS[LTE], state: CONNECTED/CONNECTED]} created=2026-11-27T05:00:00Z  lp{InterfaceName: rmnet_data0}  nc{[ Transports: CELLULAR Capabilities: IMS&NOT_RESTRICTED&TRUSTED&NOT_VPN ]}}
  NetworkAgentInfo{network{103}  handle{445787328525}  ni{[type: WIFI[], state: CONNECTED/CONNECTED]} created=2026-11-27T05:00:00Z lingering  lp{InterfaceName: wlan1}  nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN ]}}
  NetworkAgentInfo{network{104}  handle{450082295821}  ni{[type: VPN[], state: CONNECTED/CONNECTED]} created=2026-11-27T05:00:00Z  lp{InterfaceName: tun0}  nc{[ Transports: VPN Capabilities: INTERNET&NOT_RESTRICTED ]}}
EOF
cat > "$test_state/dumpsys.dnsresolver" <<'EOF'
NetId: 100
  DNS servers:
    192.168.1.1 <no stats>
  Interface names: [wlan0]
NetId: 101
  DNS servers:
    2001:db8::53 <no stats>
  Interface names: [rmnet_data2]
EOF
: > "$test_state/service.log"
: > "$test_state/cmd.log"

run_wgksu start wg0 >/dev/null
grep -qx 'service call dnsresolver 11 i32 100' "$test_state/service.log" || fail "did not flush Android 10+ dnsresolver cache for netId 100: $(cat "$test_state/service.log")"
grep -qx 'service call dnsresolver 11 i32 101' "$test_state/service.log" || fail "did not flush Android 10+ dnsresolver cache for netId 101"
grep -qx 'cmd connectivity reevaluate 100' "$test_state/cmd.log" || fail "did not trigger reevaluate for unvalidated netId 100: $(cat "$test_state/cmd.log")"
for skip_id in 101 102 103 104; do
  if grep -qx "cmd connectivity reevaluate ${skip_id}" "$test_state/cmd.log"; then
    fail "should NOT reevaluate netId ${skip_id} (validated/IMS/lingering/VPN)"
  fi
done

run_wgksu stop wg0 >/dev/null

echo "7. Network with historical lastValidated but missing VALIDATED capability is still revalidated"
cat > "$test_state/dumpsys.connectivity" <<'EOF'
Active default network: 105
  NetworkAgentInfo{network{105} ni{MOBILE[LTE] CONNECTED extra: ctlte} created 24386 lastValidated 25000 partialConnectivity 245822 lp{InterfaceName: rmnet1} nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_VPN&PARTIAL_CONNECTIVITY ]}}
EOF
: > "$test_state/cmd.log"
run_wgksu revalidate-net >/dev/null
grep -qx 'cmd connectivity reevaluate 105' "$test_state/cmd.log" || fail "failed to revalidate netId 105 with historical lastValidated: $(cat "$test_state/cmd.log")"

echo "8. All physical Internet networks get the entire configured DNS list; IMS/VPN stay untouched"
cat > "$test_state/dumpsys.connectivity" <<'EOF'
Active default network: 101
  NetworkAgentInfo{network{101} ni{MOBILE[NR] CONNECTED} lp{InterfaceName: rmnet1} nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_VPN ]}}
  NetworkAgentInfo{network{102} lp{InterfaceName: rmnet16} nc{[ Transports: CELLULAR Capabilities: IMS&NOT_VPN ]}}
  NetworkAgentInfo{network{103} lp{InterfaceName: wlan0} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN ]}}
  NetworkAgentInfo{network{104} lp{InterfaceName: tun0} nc{[ Transports: VPN Capabilities: INTERNET ]}}
EOF
cat > "$test_state/dumpsys.dnsresolver" <<'EOF'
NetId: 101
  DNS servers:
    211.136.17.107 <no stats>
  Interface names: [rmnet1]
  search domains: carrier.example
NetId: 102
  No DNS servers defined
  Interface names: [rmnet16]
NetId: 103
  No DNS servers defined
  Interface names: [wlan0]
NetId: 104
  DNS servers:
    10.99.0.1 <no stats>
  Interface names: [tun0]
EOF
: > "$test_state/service.log"
run_wgksu start wg0 >/dev/null
for nid in 101 103; do
  python3 - "$test_state/resolver-applied.$nid.json" <<'CHECK'
import json,sys
r=json.load(open(sys.argv[1]))
assert r["servers"] == ["10.10.10.1"], r
CHECK
done
for nid in 102 104; do
  if grep -q "dnsresolver 3 i32 1 i32 [0-9]* i32 $nid " "$test_state/service.log"; then fail "overrode IMS/VPN network $nid"; fi
done
grep -Eq '^v2 101 [^ ]+ rmnet1 211.136.17.107 carrier.example 10.10.10.1 ' "$test_data/underlay_dns.injected" || fail "carrier DNS not saved"
grep -Eq '^v2 103 [^ ]+ wlan0 - - 10.10.10.1 ' "$test_data/underlay_dns.injected" || fail "empty original DNS not saved"

echo "9. Stop restores original carrier DNS, search domains and empty resolver state"
: > "$test_state/service.log"
run_wgksu stop wg0 >/dev/null
grep -q 'i32 101 .*s16 211.136.17.107 i32 1 s16 carrier.example' "$test_state/service.log" || fail "original carrier DNS/search domains not restored"
python3 - "$test_state/resolver-applied.103.json" <<'CHECK'
import json,sys
assert json.load(open(sys.argv[1]))["servers"] == []
CHECK
[ ! -f "$test_data/underlay_dns.injected" ] || fail "left resolver backup"

echo "10. Resolver configuration errors fail startup and never claim DNS protection"
if WGKSU_TEST_SETCFG_FAIL=1 run_wgksu start wg0 > "$test_tmp/failed" 2>&1; then fail "resolver error was ignored"; fi
[ ! -f "$test_state/ifaces/wg0.exists" ] || fail "failed DNS start left interface"
[ ! -f "$test_data/run/dns-active" ] || fail "failed DNS setup advertised success"
# A failed restore keeps its backup/guard for retry rather than leaking DNS.
run_wgksu stop wg0 >/dev/null
rm -f "$test_state/dumpsys.dnsresolver" "$test_state/dumpsys.connectivity"

echo "12. IPv6-only DNS uses IPv6 and blocks all IPv4 DNS"
sed -i 's/DNS = 10.10.10.1/DNS = fd42::1/' "$test_data/wg0.conf"
run_wgksu start wg0 >/dev/null
grep -q -- '-p udp --dport 53 -j DNAT --to-destination fd42::1' "$test_state/ipt6.nat" || fail "IPv6-only redirect absent"
grep -qx 'WGKSU_DNS_BLOCK -p udp --dport 53 -j REJECT' "$test_state/ipt4.filter" || fail "IPv4 DNS was not blocked"
run_wgksu stop wg0 >/dev/null

echo "13. Multiple DNS servers are all routed/preserved and sent to netd in config order"
sed -i 's/DNS = fd42::1/DNS = 10.10.10.1, fd42::1, 10.10.10.2, fd42::3/' "$test_data/wg0.conf"
run_wgksu start wg0 >/dev/null
for server in 10.10.10.1 10.10.10.2; do
  grep -qx "WGKSU_DNS -d $server -j RETURN" "$test_state/ipt4.nat" || fail "configured secondary v4 DNS was rewritten"
done
for server in fd42::1 fd42::3; do
  grep -qx "WGKSU_DNS -d $server -j RETURN" "$test_state/ipt6.nat" || fail "configured secondary v6 DNS was rewritten"
done
run_wgksu dns-status | grep -qx 'DNS_SERVERS=10.10.10.1,fd42::1,10.10.10.2,fd42::3' || fail "full DNS list missing"
python3 "$repo_dir/tests/helpers/check-dns-packets.py" "$test_state" nat
# Existing connections bypass NAT: the filter must still reject foreign DNS.
python3 "$repo_dir/tests/helpers/check-dns-packets.py" "$test_state" direct

echo "14. Repair detects missing interior rules and POSTROUTING, and leaves healthy chains intact"
: > "$test_state/ipt.log"
run_wgksu repair-routes wg0 >/dev/null
if grep -q -- '-F WGKSU_DNS' "$test_state/ipt.log"; then fail "healthy DNS was rebuilt on repair"; fi
sed -i '/WGKSU_DNS -p udp --dport 53/d' "$test_state/ipt6.nat"
run_wgksu repair-routes wg0 >/dev/null
grep -q -- 'WGKSU_DNS -p udp --dport 53 -j DNAT' "$test_state/ipt6.nat" || fail "interior DNAT deletion went unnoticed"
sed -i '/POSTROUTING -j WGKSU_DNS_POST/d' "$test_state/ipt6.nat"
run_wgksu repair-routes wg0 >/dev/null
grep -qx 'POSTROUTING -j WGKSU_DNS_POST' "$test_state/ipt6.nat" || fail "IPv6 SNAT hook not repaired"
run_wgksu stop wg0 >/dev/null

echo "15. IPv6 NAT-less devices run direct, guarded DNS (not a blanket IPv6 block)"
WGKSU_TEST_NO_IP6_NAT=1 run_wgksu start wg0 >/dev/null || fail "no direct IPv6 DNS on NAT-less kernel"
WGKSU_TEST_NO_IP6_NAT=1 run_wgksu dns-status | grep -qx V6_MODE=direct || fail "direct mode hidden"
grep -q '^fd42::1/128 dev wg0 metric 50 src fd42::2' "$test_state/routes6.main" || fail "direct IPv6 route lacks tunnel source"
grep -qx 'WGKSU_DNS_BLOCK -o wg0 -d fd42::1 -p udp --dport 53 -j RETURN' "$test_state/ipt6.filter" || fail "direct DNS not permitted via wg0"
grep -qx 'WGKSU_DNS_BLOCK -p udp --dport 53 -j REJECT' "$test_state/ipt6.filter" || fail "foreign IPv6 DNS could escape"
WGKSU_TEST_NO_IP6_NAT=1 run_wgksu stop wg0 >/dev/null

echo "16. DNS route, DNAT, SNAT, filter and OUTPUT failures all abort the transaction"
for reject in \
  'ipt4 -t nat -A WGKSU_DNS -p udp' \
  'ipt6 -t nat -A WGKSU_DNS_POST' \
  'ipt4 -t filter -A WGKSU_DNS_BLOCK -p udp --dport 53' \
  'ipt6 -t filter -I OUTPUT 1 -j WGKSU_DNS_BLOCK'; do
  printf '%s\n' "$reject" > "$test_state/reject-ipt"
  if run_wgksu start wg0 > "$test_tmp/failed" 2>&1; then fail "ignored $reject"; fi
  [ ! -f "$test_state/ifaces/wg0.exists" ] || fail "failed rule left running interface"
  [ ! -f "$test_data/run/dns-active" ] || fail "failed rule reported success"
  rm "$test_state/reject-ipt"
  run_wgksu stop wg0 >/dev/null
done

echo "17. Endpoints and loopback/link-local DNS have no blanket bypass"
run_wgksu start wg0 >/dev/null
for f in 4 6; do
  if [ "$f" = 4 ]; then multicast=224.0.0.0/4; else multicast=ff00::/8; fi
  for exempt in '-o lo' '-o tun+' "-d $multicast"; do
    grep -Fxq -- "WGKSU_DNS_BLOCK $exempt -j RETURN" "$test_state/ipt$f.filter" || fail "IPv$f DNS policy lacks the exemption $exempt"
  done
done
if grep -Eq -- '-d (198\.51\.100\.10|127\.|::1|fe80:)' "$test_state/ipt4.nat" "$test_state/ipt6.nat" "$test_state/ipt4.filter" "$test_state/ipt6.filter"; then fail "blanket endpoint/link-local bypass found"; fi
run_wgksu stop wg0 >/dev/null

echo "18. DNS route failures and missing address families abort and clean up"
printf '%s\n' '-6 route replace fd42::1/128' > "$test_state/reject-ip-prefix"
if run_wgksu start wg0 >/dev/null 2>&1; then fail "DNS route failure ignored"; fi
[ ! -f "$test_state/ifaces/wg0.exists" ] || fail "DNS route failure left interface"
rm "$test_state/reject-ip-prefix"
sed -i 's/Address = 10.10.10.4\/32, fd42::2\/128/Address = 10.10.10.4\/32/' "$test_data/wg0.conf"
if run_wgksu start wg0 >/dev/null 2>&1; then fail "IPv6 DNS accepted with no IPv6 tunnel address"; fi
sed -i 's/Address = 10.10.10.4\/32/Address = 10.10.10.4\/32, fd42::2\/128/' "$test_data/wg0.conf"

echo "19. Restore preserves unrelated Android rules, and repair restores first OUTPUT priority"
run_wgksu start wg0 >/dev/null
{ printf 'OUTPUT -j ACCEPT\n'; cat "$test_state/ipt6.filter"; } > "$test_state/filter.tmp"
mv "$test_state/filter.tmp" "$test_state/ipt6.filter"
run_wgksu dns-status | grep -qx DOT_GUARD=0 || fail "shadowed DNS rule reported healthy"
run_wgksu repair-routes wg0 >/dev/null
[ "$(head -n 1 "$test_state/ipt6.filter")" = 'OUTPUT -j WGKSU_DNS_BLOCK' ] || fail "DNS jump not restored to first priority"
grep -qx 'OUTPUT -j ACCEPT' "$test_state/ipt6.filter" || fail "netd rule was removed"
run_wgksu stop wg0 >/dev/null
grep -qx 'OUTPUT -j ACCEPT' "$test_state/ipt6.filter" || fail "stop clobbered netd rule"
: > "$test_state/ipt6.filter"

echo "20. System resolver receives all DNS servers in order, including IPv6-only policy"
cat > "$test_state/dumpsys.connectivity" <<'EOF'
Active default network: 100
NetworkAgentInfo{network{100} lp{InterfaceName: wlan0} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN ]}}
EOF
cat > "$test_state/dumpsys.dnsresolver" <<'EOF'
NetId: 100
  DNS servers:
    192.168.1.1 <no data>
  Interface names: [wlan0]
EOF
run_wgksu start wg0 >/dev/null
python3 - "$test_state/resolver-applied.100.json" <<'PY_CHECK'
import json,sys
r=json.load(open(sys.argv[1]))
assert r["servers"] == ["10.10.10.1", "fd42::1", "10.10.10.2", "fd42::3"], r
assert not r["tls_name"] and not r["tls_servers"], r
PY_CHECK
run_wgksu stop wg0 >/dev/null
sed -i 's/DNS = .*/DNS = fd42::1/' "$test_data/wg0.conf"
WGKSU_TEST_NO_IP6_NAT=1 run_wgksu start wg0 >/dev/null
python3 - "$test_state/resolver-applied.100.json" <<'PY_CHECK'
import json,sys
assert json.load(open(sys.argv[1]))["servers"] == ["fd42::1"]
PY_CHECK
run_wgksu stop wg0 >/dev/null

echo "21. A partial multi-network failure restores the original servers, not the tunnel servers"
cat >> "$test_state/dumpsys.connectivity" <<'EOF'
NetworkAgentInfo{network{101} lp{InterfaceName: rmnet1} nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_VPN ]}}
EOF
cat >> "$test_state/dumpsys.dnsresolver" <<'EOF'
NetId: 101
  DNS servers:
    2001:db8::53 <no data>
  Interface names: [rmnet1]
EOF
printf '101\n' > "$test_state/reject-resolver"
if run_wgksu start wg0 >/dev/null 2>&1; then fail "partial resolver failure was ignored"; fi
python3 - "$test_state/resolver-applied.100.json" <<'CHECK'
import json,sys
r=json.load(open(sys.argv[1]))
assert r["servers"] == ["192.168.1.1"], r
CHECK
[ ! -f "$test_data/run/dns-active" ] || fail "partial network setup reported healthy"
rm "$test_state/reject-resolver"
run_wgksu stop wg0 >/dev/null

echo "22. Expanded IPv6 spelling is accepted when Android canonicalizes its dump"
sed -i 's/DNS = .*/DNS = FD42:0000:0000:0000:0000:0000:0000:0001/' "$test_data/wg0.conf"
run_wgksu start wg0 >/dev/null
run_wgksu stop wg0 >/dev/null

echo "23. A host route cannot substitute for missing WireGuard peer AllowedIPs"
printf '10.10.10.0/24 fd41::/64\n' > "$test_state/allowed"
if run_wgksu start wg0 >/dev/null 2>&1; then fail "DNS not covered by any peer was accepted"; fi
grep -q "must be covered by this tunnel.s peer AllowedIPs" "$test_data/error.log" || fail "no AllowedIPs diagnostic"
rm "$test_state/allowed"

echo "24. Resolver interface versions 4 to 8 get the short parcel"
printf '[Interface]\nPrivateKey = priv0\nAddress = 10.10.10.4/32, fd42::2/128\nDNS = 10.10.10.1, corp.example, 10.10.10.2\n\n[Peer]\nPublicKey = pub0\nEndpoint = 198.51.100.10:51820\nAllowedIPs = 0.0.0.0/0, ::/0\n' > "$test_data/wg0.conf"
cat > "$test_state/dumpsys.connectivity" <<'EOF'
Active default network: 100
NetworkAgentInfo{network{100} lp{InterfaceName: wlan0} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN ]}}
EOF
cat > "$test_state/dumpsys.dnsresolver" <<'EOF'
NetId: 100
  DNS servers:
    192.168.1.1 <no data>
  Interface names: [wlan0]
EOF
resolver_servers() {
  python3 -c 'import json,sys; print(",".join(json.load(open(sys.argv[1]))["servers"]))' "$test_state/resolver-applied.100.json"
}
: > "$test_data/error.log"
for version in 4 8 9; do
  WGKSU_TEST_RESOLVER_VERSION=$version run_wgksu start wg0 >/dev/null || fail "resolver version $version rejected the parcel"
  [ "$(resolver_servers)" = 10.10.10.1,10.10.10.2 ] || fail "resolver version $version got $(resolver_servers)"
  WGKSU_TEST_RESOLVER_VERSION=$version run_wgksu stop wg0 >/dev/null
  [ "$(resolver_servers)" = 192.168.1.1 ] || fail "resolver version $version was not restored"
done

echo "25. Search domains in DNS = are ignored with a warning"
grep -q 'search domains in DNS are not supported and were ignored: corp.example' "$test_data/error.log" || fail "no warning about search domains"

echo "26. A resolver that keeps only part of the list fails the start and is restored"
if WGKSU_TEST_RESOLVER_KEEPS=1 run_wgksu start wg0 >/dev/null 2>&1; then fail "accepted a truncated DNS list"; fi
[ ! -f "$test_state/ifaces/wg0.exists" ] || fail "truncated DNS list left the interface"
[ "$(resolver_servers)" = 192.168.1.1 ] || fail "Android still uses the tunnel DNS: $(resolver_servers)"
[ ! -e "$test_data/underlay_dns.injected" ] || fail "restored resolver kept its journal"
for f in 4 6; do
  if grep -q WGKSU_DNS "$test_state/ipt$f.filter" "$test_state/ipt$f.nat"; then fail "failed start left DNS rules"; fi
done

echo "27. Off by default: DNS = is ignored, even if it could not work"
rm "$test_data/strictdns.wg0"
printf 'opportunistic\n' > "$test_state/settings/global.private_dns_mode"
sed -i 's/^DNS = .*/DNS = 8.8.8.8, corp.example/; s/^AllowedIPs = .*/AllowedIPs = 10.10.10.0\/24/' "$test_data/wg0.conf"
echo '10.10.10.0/24' > "$test_state/allowed"
: > "$test_state/service.log"
run_wgksu start wg0 >/dev/null || fail "an ignored DNS = stopped the tunnel from starting"
for f in 4 6; do
  if grep -q WGKSU_DNS "$test_state/ipt$f.filter" "$test_state/ipt$f.nat"; then fail "took over DNS without opt-in"; fi
done
if grep -q 'dnsresolver 3 ' "$test_state/service.log"; then fail "changed Android's resolver without opt-in"; fi

echo "28. Changing the setting or the config of a running tunnel waits for the next start"
printf 'STRICT_DNS=1\n' > "$test_data/strictdns.wg0"
run_wgksu repair-routes wg0 >/dev/null
for f in 4 6; do
  if grep -q WGKSU_DNS "$test_state/ipt$f.filter"; then fail "repair enforced a DNS that was never validated"; fi
done
run_wgksu stop wg0 >/dev/null
if run_wgksu start wg0 >/dev/null 2>&1; then fail "accepted a DNS server outside AllowedIPs"; fi
for f in 4 6; do
  if grep -q WGKSU_DNS "$test_state/ipt$f.filter"; then fail "rejected DNS left its filters"; fi
done

echo "29. Private DNS in automatic mode stays on"
rm "$test_state/allowed"
sed -i 's/^DNS = .*/DNS = 10.10.10.1/; s/^AllowedIPs = .*/AllowedIPs = 0.0.0.0\/0, ::\/0/' "$test_data/wg0.conf"
run_wgksu start wg0 >/dev/null
[ "$(cat "$test_state/settings/global.private_dns_mode")" = opportunistic ] || fail "changed automatic Private DNS"
run_wgksu stop wg0 >/dev/null

echo "30. More than four servers and reserved names are refused before anything changes"
sed -i 's/^DNS = .*/DNS = 10.10.10.1, 10.10.10.2, 10.10.10.3, 10.10.10.5, 10.10.10.6/' "$test_data/wg0.conf"
: > "$test_state/service.log"
if run_wgksu start wg0 > "$test_tmp/failed" 2>&1; then fail "accepted five DNS servers"; fi
grep -q 'at most 4 DNS servers' "$test_tmp/failed" || fail "no explanation for five DNS servers: $(cat "$test_tmp/failed")"
if grep -q 'dnsresolver 3 ' "$test_state/service.log"; then fail "applied a refused DNS list"; fi
cp "$test_data/wg0.conf" "$test_data/conf.conf"
printf 'keep me\n' > "$test_data/mtu.conf"
if run_wgksu start conf > "$test_tmp/failed" 2>&1; then fail "started a tunnel with a reserved name"; fi
grep -q 'reserved' "$test_tmp/failed" || fail "no explanation for a reserved name"
[ "$(cat "$test_data/mtu.conf")" = 'keep me' ] || fail "overwrote another tunnel's config"

echo "31. Only the periodic repair skips Android's resolver"
rm -f "$test_data/conf.conf" "$test_data/mtu.conf" "$test_state/allowed"
sed -i 's/^DNS = .*/DNS = 10.10.10.1/' "$test_data/wg0.conf"
run_wgksu start wg0 >/dev/null
for depth in periodic 0 1; do
  # A new network arrives with its own servers.
  printf '{"servers": ["192.168.9.1"], "domains": []}\n' > "$test_state/resolver-applied.100.json"
  run_wgksu tunnel-operation system repair wg0 "$depth" >/dev/null || fail "repair $depth failed"
  case "$depth:$(resolver_servers)" in
    periodic:192.168.9.1|0:10.10.10.1|1:10.10.10.1) ;;
    *) fail "repair $depth left $(resolver_servers)" ;;
  esac
done
run_wgksu stop wg0 >/dev/null

echo "32. Acknowledged but truncated restore keeps the original DNS, including OEM additions"
cat > "$test_state/dumpsys.connectivity" <<'EOF'
Active default network: 100
NetworkAgentInfo{network{100} lp{InterfaceName: wlan0 DnsAddresses: [ /192.168.1.1 ] Domains: null MTU: 1500} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN ]}}
EOF
cat > "$test_state/dumpsys.dnsresolver" <<'EOF'
NetId: 100
  DNS servers:
    192.168.1.1 <no data>
    114.114.114.114 <no data>
  Interface names: [wlan0]
EOF
run_wgksu start wg0 >/dev/null
if WGKSU_TEST_RESOLVER_KEEPS=1 run_wgksu stop wg0 >/dev/null; then fail "accepted truncated DNS restore"; fi
[ -s "$test_data/underlay_dns.injected" ] || fail "lost OEM resolver backup"
run_wgksu recover-dns >/dev/null
[ "$(resolver_servers)" = 192.168.1.1,114.114.114.114 ] || fail "OEM resolver lost"
[ ! -e "$test_data/underlay_dns.injected" ] || fail "verified restore retained its backup"

echo "33. A new DHCP lease supersedes the original LinkProperties"
run_wgksu start wg0 >/dev/null
sed -i 's|/192.168.1.1|/192.168.9.1|' "$test_state/dumpsys.connectivity"
run_wgksu stop wg0 >/dev/null
[ "$(resolver_servers)" = 192.168.9.1 ] || fail "overwrote the new lease"

echo "34. An unrelated start does not reinstall or depend on another tunnel's DNS"
run_wgksu start wg0 >/dev/null
cp "$test_data/wg0.conf" "$test_data/wg1.conf"
echo '10.33.0.0/24' > "$test_state/allowed"
: > "$test_state/service.log"
WGKSU_TEST_SETCFG_FAIL=1 run_wgksu start wg1 >/dev/null || fail "unrelated start blocked by strict DNS"
if grep -q 'dnsresolver 3 ' "$test_state/service.log"; then fail "unrelated start changed the resolver"; fi
grep -qx IFACE=wg0 "$test_data/run/dns-active" || fail "lost original owner"
rm "$test_state/allowed"
run_wgksu stop wg1 >/dev/null
rm "$test_data/wg1.conf"

echo "35. Recover a killed start with an UP link but no complete tunnel"
cat /proc/sys/kernel/random/boot_id > "$test_data/.starting.wg0"
: > "$test_data/.dns-pending"
rm "$test_data/run/dns-active"
run_wgksu recover-dns >/dev/null
[ ! -e "$test_state/ifaces/wg0.exists" ] || fail "left an interrupted WireGuard link"
if [ -e "$test_data/.starting.wg0" ] || [ -e "$test_data/.dns-pending" ]; then fail "left stale transaction markers"; fi
if grep -q WGKSU_DNS "$test_state/ipt4.filter"; then fail "left strict DNS without a tunnel"; fi
[ "$(resolver_servers)" = 192.168.9.1 ] || fail "failed to recover the physical resolver"

echo "36. A DNS host route cannot displace another tunnel's host route"
echo '10.10.10.1/32 dev foreign0' > "$test_state/routes4.main"
if run_wgksu start wg0 >/dev/null 2>&1; then fail "displaced another tunnel's /32"; fi
grep -Fxq '10.10.10.1/32 dev foreign0' "$test_state/routes4.main" || fail "lost foreign host route"

echo "37. An interrupted-start marker does not remove an unrelated non-WireGuard interface"
touch "$test_state/ifaces/tun0.exists" "$test_state/ifaces/tun0.up" "$test_state/ifaces/tun0.foreign"
cat /proc/sys/kernel/random/boot_id > "$test_data/.starting.tun0"
run_wgksu recover-dns >/dev/null
if [ ! -f "$test_state/ifaces/tun0.exists" ] || [ ! -f "$test_state/ifaces/tun0.up" ]; then fail "removed unrelated interface"; fi
[ ! -e "$test_data/.starting.tun0" ] || fail "kept a stale non-WireGuard marker"

# The remaining steps start from a clean resolver for netId 100.
rm -f "$test_state/routes4.main" "$test_state/ifaces/tun0."*
sed -i 's/^DNS = .*/DNS = 10.10.10.1/' "$test_data/wg0.conf"
reset_resolver() {
  rm -f "$test_state/resolver-applied.100.json" "$test_data/underlay_dns.injected"
  cat > "$test_state/dumpsys.connectivity" <<EOF
Active default network: 100
NetworkAgentInfo{network{100} lp{InterfaceName: wlan0$1 MTU: 1500} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN ]}}
EOF
  printf 'NetId: 100\n  DNS servers:\n' > "$test_state/dumpsys.dnsresolver"
  for reset_server in $2; do printf '    %s <no data>\n' "$reset_server" >> "$test_state/dumpsys.dnsresolver"; done
  printf '  Interface names: [wlan0]\n' >> "$test_state/dumpsys.dnsresolver"
}
# Android reconfigures netId 100 after our write. The dump must be newer
# than the mock's record of that write.
android_sets_resolver() {
  sleep 1
  printf 'NetId: 100\n  DNS servers:\n    %s <no data>\n  Interface names: [wlan0]\n' "$1" > "$test_state/dumpsys.dnsresolver"
}
lp_dns=' DnsAddresses: [ /192.168.1.1 ] Domains: null'

echo "38. An acknowledged restore that keeps no server is retried"
reset_resolver "$lp_dns" '192.168.1.1 114.114.114.114'
run_wgksu start wg0 >/dev/null
if WGKSU_TEST_RESOLVER_KEEPS=0 run_wgksu stop wg0 >/dev/null 2>&1; then fail "accepted a restore that kept no server"; fi
[ -z "$(resolver_servers)" ] || fail "the mock kept servers: $(resolver_servers)"
run_wgksu recover-dns >/dev/null || fail "recover-dns failed"
[ "$(resolver_servers)" = 192.168.1.1,114.114.114.114 ] || fail "left the network without DNS: $(resolver_servers)"
[ ! -e "$test_data/underlay_dns.injected" ] || fail "kept the journal after a verified restore"

echo "39. A start whose resolver keeps no server is rolled back to the original DNS"
reset_resolver "$lp_dns" 192.168.1.1
if WGKSU_TEST_RESOLVER_KEEPS=0 run_wgksu start wg0 >/dev/null 2>&1; then fail "accepted an empty resolver"; fi
run_wgksu recover-dns >/dev/null || fail "recover-dns failed"
[ "$(resolver_servers)" = 192.168.1.1 ] || fail "left the network without DNS: $(resolver_servers)"
[ ! -e "$test_data/underlay_dns.injected" ] || fail "kept the journal after a verified restore"
[ ! -e "$test_state/ifaces/wg0.exists" ] || fail "kept the interface of a failed start"

echo "40. A newer configuration that is a subset of the tunnel DNS is not overwritten"
sed -i 's/^DNS = .*/DNS = 10.10.10.1, 10.10.10.2/' "$test_data/wg0.conf"
reset_resolver '' 192.168.1.1
run_wgksu start wg0 >/dev/null
android_sets_resolver 10.10.10.2
: > "$test_state/service.log"
run_wgksu stop wg0 >/dev/null || fail "stop failed"
if grep -q 'dnsresolver 3 ' "$test_state/service.log"; then fail "overwrote a newer configuration"; fi
sed -i 's/^DNS = .*/DNS = 10.10.10.1/' "$test_data/wg0.conf"

echo "41. A network that went away during a strict session does not keep DNS recovery alive"
reset_resolver "$lp_dns" 192.168.1.1
run_wgksu start wg0 >/dev/null
# The phone leaves this Wi-Fi network; mobile data (netId 101) takes over.
cat > "$test_state/dumpsys.connectivity" <<'EOF'
Active default network: 101
NetworkAgentInfo{network{101} lp{InterfaceName: rmnet0 DnsAddresses: [ /10.0.0.53 ] Domains: null MTU: 1500} nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_VPN ]}}
EOF
sleep 1
printf 'NetId: 101\n  DNS servers:\n    10.0.0.53 <no data>\n  Interface names: [rmnet0]\n' > "$test_state/dumpsys.dnsresolver"
run_wgksu stop wg0 >/dev/null || fail "stop failed after the network went away"
[ ! -e "$test_data/underlay_dns.injected" ] || fail "kept the row of a network that is gone"
if [ -e "$test_data/.dns-pending" ] || [ -e "$test_data/run/dns-active" ]; then fail "left strict DNS state behind"; fi

echo "42. A network that got a new DNS configuration from Android is left alone and forgotten"
reset_resolver "$lp_dns" 192.168.1.1
run_wgksu start wg0 >/dev/null
sed -i 's|/192.168.1.1|/192.168.33.3|' "$test_state/dumpsys.connectivity"
android_sets_resolver 192.168.33.3
: > "$test_state/service.log"
run_wgksu stop wg0 >/dev/null || fail "stop failed"
if grep -q 'dnsresolver 3 ' "$test_state/service.log"; then fail "overwrote Android's new configuration"; fi
[ ! -e "$test_data/underlay_dns.injected" ] || fail "kept a row with nothing left to restore"

echo "43. A restore target of more than four servers is verified against the four netd keeps"
reset_resolver "$lp_dns" 192.168.1.1
run_wgksu start wg0 >/dev/null
sed -i 's|DnsAddresses: \[ /192.168.1.1 \]|DnsAddresses: [ /192.168.1.1,/192.168.1.2,/192.168.1.3,/2001:db8::1,/2001:db8::2 ]|' "$test_state/dumpsys.connectivity"
WGKSU_TEST_RESOLVER_KEEPS=4 run_wgksu stop wg0 >/dev/null || fail "a restore of five servers never verified"
[ "$(resolver_servers)" = 192.168.1.1,192.168.1.2,192.168.1.3,2001:db8::1 ] || fail "unexpected restore: $(resolver_servers)"
[ ! -e "$test_data/underlay_dns.injected" ] || fail "kept the journal after a verified restore"

echo "44. A row that is only waiting does not flush the resolver caches"
reset_resolver "$lp_dns" 192.168.1.1
run_wgksu start wg0 >/dev/null
# While handing off, the dump lists netId 100 with another interface.
sed -i 's/InterfaceName: wlan0/InterfaceName: wlan1/' "$test_state/dumpsys.connectivity"
run_wgksu stop wg0 >/dev/null
[ -s "$test_data/underlay_dns.injected" ] || fail "dropped a row during a handoff"
: > "$test_state/service.log"; : > "$test_state/ndc.log"
run_wgksu recover-dns >/dev/null || fail "recover-dns failed"
if grep -q 'dnsresolver 11 ' "$test_state/service.log" || grep -q flush "$test_state/ndc.log"; then
  fail "flushed the caches although nothing changed"
fi
sed -i 's/InterfaceName: wlan1/InterfaceName: wlan0/' "$test_state/dumpsys.connectivity"
run_wgksu recover-dns >/dev/null || fail "recover-dns failed"
[ "$(resolver_servers)" = 192.168.1.1 ] || fail "did not restore after the handoff: $(resolver_servers)"
[ ! -e "$test_data/underlay_dns.injected" ] || fail "kept the journal after a verified restore"

echo "all global tunnel DNS redirect tests passed"
