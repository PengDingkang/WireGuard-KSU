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
ip_log="$test_tmp/ip.log"
description_file="$test_tmp/description"

cleanup() {
  rm -rf "$test_tmp"
}
trap cleanup 0 1 2 15

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$test_data/run" "$test_module" "$test_bin" "$test_state/ifaces"
cp -R "$repo_dir/translations" "$test_module/"
cp "$repo_dir/tests/helpers/busybox" "$test_bin/busybox"
chmod 755 "$test_bin/busybox"

# Mock wg binary installed at $wg_data/wg
cat > "$test_data/wg" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
cmd="${1:-}"
shift || true
case "$cmd" in
  set) printf 'wg set %s\n' "$*" >> "$WGKSU_TEST_IP_LOG" ;;
  setconf)
    iface="$1"
    conf="$2"
    if [ -f "$state/fail-slow-setconf" ]; then
      rm "$state/fail-slow-setconf"
      : > "$state/inside-setconf"
      n=0
      while [ ! -f "$state/release-setconf" ]; do
        n=$((n + 1)); [ "$n" -lt 200 ] || exit 1
        sleep 0.05
      done
      exit 1
    fi
    cp "$conf" "$state/ifaces/$iface.wgconf"
    ;;
  show)
    if [ "${1:-}" = "interfaces" ]; then
      for f in "$state/ifaces"/*.exists; do
        [ -f "$f" ] || continue
        basename "$f" .exists
      done
      exit 0
    fi
    iface="$1"
    sub="${2:-}"
    [ -f "$state/ifaces/$iface.exists" ] || exit 1
    [ -n "$sub" ] || exit 0
    conf="$state/ifaces/$iface.wgconf"
    [ -f "$conf" ] || exit 1
    case "$sub" in
      allowed-ips)
        awk '
          { gsub(/\r/, ""); sub(/#.*$/, ""); low = tolower($0) }
          low ~ /^[[:space:]]*\[peer\]/ { if (pk != "") print pk "\t" aips; pk=""; aips=""; next }
          low ~ /^[[:space:]]*publickey[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); pk=$0 }
          low ~ /^[[:space:]]*allowedips[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); gsub(/,/, " "); gsub(/[[:space:]]+/, " "); sub(/^ /, ""); sub(/ $/, ""); aips=$0 }
          END { if (pk != "") print pk "\t" (aips != "" ? aips : "(none)") }
        ' "$conf"
        ;;
      endpoints)
        awk '
          { gsub(/\r/, ""); sub(/#.*$/, ""); low = tolower($0) }
          low ~ /^[[:space:]]*\[peer\]/ { if (pk != "") print pk "\t" (ep != "" ? ep : "(none)"); pk=""; ep=""; next }
          low ~ /^[[:space:]]*publickey[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); pk=$0 }
          low ~ /^[[:space:]]*endpoint[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*$/, ""); ep=$0 }
          END { if (pk != "") print pk "\t" (ep != "" ? ep : "(none)") }
        ' "$conf"
        ;;
    esac
    ;;
esac
EOF
chmod 755 "$test_data/wg"

# Mock ip binary tracking links, addresses, main-table routes, underlay tables, and IPv4/IPv6 policy rules.
cat > "$test_bin/ip" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
log="$WGKSU_TEST_IP_LOG"
printf 'ip %s\n' "$*" >> "$log"
if [ -f "$state/reject-ip-prefix" ]; then
  case "$*" in
    "$(cat "$state/reject-ip-prefix")"*) echo "RTNETLINK answers: Network is down" >&2; exit 2 ;;
  esac
fi

family=4
case "${1:-}" in
  -4) family=4; shift ;;
  -6) family=6; shift ;;
esac

obj="${1:-}"
shift || true

case "$obj" in
  link)
    act="${1:-}"
    shift || true
    case "$act" in
      show)
        iface="$1"
        [ -f "$state/ifaces/$iface.exists" ] || exit 1
        up_flag=""
        [ ! -f "$state/ifaces/$iface.up" ] || up_flag=",UP"
        printf '10: %s: <POINTOPOINT,NOARP%s> mtu 1420\n' "$iface" "$up_flag"
        ;;
      add)
        iface="$1"
        [ ! -f "$state/ifaces/$iface.exists" ] || exit 2
        : > "$state/ifaces/$iface.exists"
        ;;
      set)
        iface="$1"
        shift || true
        case "${1:-}" in
          up) : > "$state/ifaces/$iface.up" ;;
          down) rm -f "$state/ifaces/$iface.up" ;;
        esac
        ;;
      del)
        iface="$1"
        rm -f "$state/ifaces/$iface.exists" "$state/ifaces/$iface.up" \
          "$state/ifaces/$iface.addr4" "$state/ifaces/$iface.addr6" "$state/ifaces/$iface.wgconf"
        for rf in "$state/routes4.main" "$state/routes6.main"; do
          [ -f "$rf" ] || continue
          grep -v " dev $iface" "$rf" > "$rf.tmp" || true
          mv "$rf.tmp" "$rf"
        done
        ;;
    esac
    ;;
  addr)
    act="${1:-}"
    shift || true
    case "$act" in
      add|replace)
        addr="$1"
        iface="$3"
        if [ "$family" = "6" ]; then
          printf '    inet6 %s scope global %s\n' "$addr" "$iface" >> "$state/ifaces/$iface.addr6"
          # Simulate kernel connected route for non-/128 prefix
          case "$addr" in
            */128) ;;
            */*) printf '%s dev %s proto kernel metric 256\n' "${addr%/*}/${addr#*/}" "$iface" >> "$state/routes6.main" ;;
          esac
        else
          printf '    inet %s scope global %s\n' "$addr" "$iface" >> "$state/ifaces/$iface.addr4"
          case "$addr" in
            */32) ;;
            */24)
              net=$(printf '%s' "${addr%/*}" | awk -F. '{printf "%s.%s.%s.0/24", $1, $2, $3}')
              printf '%s dev %s proto kernel scope link src %s\n' "$net" "$iface" "${addr%/*}" >> "$state/routes4.main"
              ;;
          esac
        fi
        ;;
      show)
        iface=""
        for arg in "$@"; do
          case "$arg" in
            dev|scope|global) ;;
            *) iface="$arg"; break ;;
          esac
        done
        afile="$state/ifaces/$iface.addr$family"
        [ -f "$afile" ] || exit 0
        if [ "${3:-}" = to ]; then
          # The real ip compares binary addresses, not the config's spelling.
          python3 - "$afile" "$4" <<'PY'
import ipaddress, sys
net = ipaddress.ip_network(sys.argv[2], strict=False)
with open(sys.argv[1]) as rows:
    for row in rows:
        if ipaddress.ip_interface(row.split()[1]).ip in net:
            print(row, end="")
PY
        else
          cat "$afile"
        fi
        ;;
    esac
    ;;
  route)
    act="${1:-}"
    shift || true
    main_file="$state/routes${family}.main"
    underlay_file="$state/underlay${family}"
    case "$act" in
      show)
        if [ "${1:-}" = "table" ] && [ "${2:-}" = "all" ]; then
          cat "$main_file" 2>/dev/null || true
          cat "$underlay_file" 2>/dev/null || true
        elif [ "${1:-}" = "table" ] && [ "${2:-}" = "main" ]; then
          shift 2
          prefix="${1:-}"
          dev_filter=""
          if [ "${2:-}" = "dev" ]; then
            dev_filter="${3:-}"
          fi
          [ -f "$main_file" ] || exit 0
          if [ -n "$prefix" ]; then
            bare="${prefix%/*}"
            awk -v p="$prefix" -v b="$bare" -v d="$dev_filter" '
              ($1 == p || $1 == b) && (d == "" || index($0, " dev " d) > 0) { print }
            ' "$main_file"
          else
            cat "$main_file"
          fi
        else
          cat "$main_file" 2>/dev/null || true
        fi
        ;;
      replace|add)
        dst="$1"
        shift || true
        touch "$main_file"
        bare="${dst%/*}"
        grep -v -E "^(${dst}|${bare}) " "$main_file" > "$main_file.tmp" || true
        printf '%s %s\n' "$dst" "$*" >> "$main_file.tmp"
        mv "$main_file.tmp" "$main_file"
        ;;
      del)
        dst="$1"
        [ -f "$main_file" ] || exit 0
        bare="${dst%/*}"
        # A qualified delete only matches a route with that protocol.
        proto=""
        case " $* " in *" proto "*) proto="${*##*proto }"; proto=" proto ${proto%% *}" ;; esac
        grep -E "^(${dst}|${bare}) .*$proto( |\$)" "$main_file" >/dev/null || exit 2
        grep -v -E "^(${dst}|${bare}) .*$proto( |\$)" "$main_file" > "$main_file.tmp" || true
        mv "$main_file.tmp" "$main_file"
        ;;
    esac
    ;;
  rule)
    act="${1:-}"
    shift || true
    rule_file="$state/rules${family}"
    touch "$rule_file"
    case "$act" in
      show)
        printf '0:\tfrom all lookup local\n'
        cat "$rule_file"
        printf '22000:\tfrom all fwmark 0x0/0xffff iif lo lookup wlan0\n'
        ;;
      add)
        case "$*" in *' pref 1') ;; *) exit 1 ;; esac
        # As the kernel lists it: a /128 destination prints without its length.
        printf '1:\t%s\n' "$*" | sed 's| pref 1$||; s|/128 iif| iif|' >> "$rule_file"
        ;;
      del)
        case "$*" in *' pref 1') ;; *) exit 1 ;; esac
        # Like the kernel, compare only the selectors that the delete names,
        # and remove the first rule that has them all.
        awk -v want="$*" '
          function parse(text, sel,   n, t, i) {
            n = split(text, t, /[[:space:]]+/)
            for (i = 1; i < n; i++)
              if (t[i] ~ /^(to|fwmark|iif|uidrange|lookup)$/) sel[t[i]] = t[i + 1]
          }
          BEGIN { parse(want, w); if ("to" in w) sub(/\/128$/, "", w["to"]) }
          !done {
            split("", r); parse($0, r); hit = 1
            for (k in w) {
              if (k != "fwmark") { if (w[k] != r[k]) hit = 0; continue }
              split(w[k], wm, "/"); split(r[k], rm, "/")
              if ((wm[1] !~ /^(0|0x0)$/ && wm[1] != rm[1]) || wm[2] != rm[2]) hit = 0
            }
            if (hit) { done = 1; next }
          }
          { print }
          END { exit !done }
        ' "$rule_file" > "$rule_file.tmp" || { rm -f "$rule_file.tmp"; exit 2; }
        mv "$rule_file.tmp" "$rule_file"
        ;;
    esac
    ;;
esac
EOF

cat > "$test_bin/ksud" <<'EOF'
#!/bin/sh
printf '%s\n' "$5" > "$WGKSU_TEST_DESCRIPTION_FILE"
EOF


cat > "$test_bin/ndc" <<'EOF'
#!/bin/sh
exit 1
EOF

cat > "$test_bin/setprop" <<'EOF'
#!/bin/sh
printf '%s=%s\n' "$1" "$2" >> "$WGKSU_TEST_STATE/props"
EOF

for bin in iptables ip6tables iptables-restore ip6tables-restore; do
  cp "$repo_dir/tests/helpers/mock-xtables.py" "$test_bin/$bin"
done

cp "$repo_dir/tests/helpers/mock-resolver.py" "$test_bin/service"
cp "$repo_dir/tests/helpers/render-resolver.py" "$test_bin/render-resolver"
cp "$repo_dir/tests/helpers/mock-settings" "$test_bin/settings"

cat > "$test_bin/dumpsys" <<'SH'
#!/bin/sh
case "$1" in
  connectivity)
    echo 'Active default network: 100'
    echo 'NetworkAgentInfo{network{100} lp{InterfaceName: wlan0} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN&VALIDATED ]}}'
    ;;
  dnsresolver) exec "$(dirname "$0")/render-resolver" ;;
esac
SH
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
    WGKSU_TEST_IP_LOG="$ip_log" \
    WGKSU_TEST_DESCRIPTION_FILE="$description_file" \
    "$test_shell" "$test_wgksu" "$@"
}

# Set up dual-stack Android underlay tables (wlan0)
printf 'default via 192.168.1.1 dev wlan0 table wlan0\n' > "$test_state/underlay4"
printf 'default via fe80::1 dev wlan0 table wlan0 proto ra metric 1024\n' > "$test_state/underlay6"

echo "1. Dual-stack CRLF + multiline Address config pins IPv6 endpoint and adds IPv6 policy rule"
printf '[Interface]\r\nPrivateKey = priv0\r\nAddress = 10.0.0.2/32 # v4\r\nAddress = fd00:1234::2/128 # v6\r\nDNS = 1.1.1.1, 2606:4700:4700::1111\r\nMTU = 1380 # custom\r\n\r\n[Peer]\r\nPublicKey = pub0\r\nEndpoint = [2001:db8::1]:51820\r\nAllowedIPs = 0.0.0.0/0, ::/0\r\n' > "$test_data/wg0.conf"

printf 'STRICT_DNS=1\n' > "$test_data/strictdns.wg0"
# The general rules, without the ones for the tunnel's own IPv6 DNS servers.
policy_rules() {
  case "$1" in
    4) grep -c '^1:.from all iif lo lookup main$' "$test_state/rules4" || true ;;
    6) grep -c '^1:.from all fwmark 0x0/0x20000 iif lo lookup main$' "$test_state/rules6" || true ;;
  esac
}
printf '1:\tfrom all lookup main\n' > "$test_state/rules4"
printf '1:\tfrom all fwmark 0x0/0x20000 lookup main\n' > "$test_state/rules6"
run_wgksu start wg0 >/dev/null
if grep -Eq '^1:[[:space:]]+from all (fwmark 0x0/0x20000 )?lookup main$' "$test_state"/rules[46]; then
  fail "left a legacy unscoped policy"
fi

grep -q 'ip -4 addr add 10.0.0.2/32 dev wg0' "$ip_log" || fail "missing IPv4 address add"
grep -q 'ip -6 addr add fd00:1234::2/128 dev wg0' "$ip_log" || fail "missing IPv6 address add (CRLF/multiline broken)"
grep -q 'ip link set wg0 mtu 1380' "$ip_log" || fail "missing MTU setting"
grep -q '^2001:db8::1/128 via fe80::1 dev wlan0' "$test_state/routes6.main" || fail "IPv6 endpoint /128 was not pinned in main table"
grep -q '^0.0.0.0/0 dev wg0' "$test_state/routes4.main" || fail "missing IPv4 default route on wg0"
grep -q '^::/0 dev wg0 metric 50' "$test_state/routes6.main" || fail "missing IPv6 default route with metric 50 on wg0"
[ "$(policy_rules 4)" -eq 1 ] || fail "expected exactly 1 IPv4 pref 1 rule"
[ "$(policy_rules 6)" -eq 1 ] || fail "expected exactly 1 IPv6 pref 1 rule"
grep -Fxq 'DNS_SERVERS=1.1.1.1,2606:4700:4700::1111' "$test_data/run/dns-active" || fail "missing dual-stack tunnel DNS"
grep -q '^1:.from all to 2606:4700:4700::1111 iif lo lookup main$' "$test_state/rules6" || fail "Android's marked resolver sockets skip the tunnel DNS"

echo "1-old. An old rule behind other pref 1 rules is left alone"
# The legacy delete names no iif, so the kernel removes the first pref 1
# rule with that table: here ours, then a rule of another module.
cp "$test_state/rules4" "$test_tmp/rules4.before"
cp "$test_state/rules6" "$test_tmp/rules6.before"
printf '1:\tfrom all uidrange 100-199 lookup main\n1:\tfrom all lookup main\n' >> "$test_state/rules4"
printf '1:\tfrom all fwmark 0x0/0x20000 lookup main\n' >> "$test_state/rules6"
cp "$test_state/rules4" "$test_tmp/rules4.seeded"
cp "$test_state/rules6" "$test_tmp/rules6.seeded"
for _ in 1 2; do
  run_wgksu repair-routes wg0 >/dev/null || fail "repair failed next to an old rule"
  cmp -s "$test_state/rules4" "$test_tmp/rules4.seeded" || fail "deleted another IPv4 pref 1 rule"
  cmp -s "$test_state/rules6" "$test_tmp/rules6.seeded" || fail "deleted another IPv6 pref 1 rule"
done
[ "$(grep -c 'left the old rule without iif at pref 1' "$test_data/error.log")" -eq 2 ] ||
  fail "kept old rules were not logged once per family"
cp "$test_tmp/rules4.before" "$test_state/rules4"
cp "$test_tmp/rules6.before" "$test_state/rules6"

echo "1a. Both soft-reboot paths recover a live link after netd flushes routes and policy"
# The second flush models netd resetting the same tables after boot startup.
for action in start repair-routes; do
  for family in 4 6; do
    : > "$test_state/routes$family.main"
    : > "$test_state/rules$family"
    : > "$test_state/ifaces/wg0.addr$family"
  done
  : > "$ip_log"
  run_wgksu "$action" wg0 >/dev/null || fail "$action failed on an existing link"
  grep -Fxq '0.0.0.0/0 dev wg0' "$test_state/routes4.main" || fail "$action lost the IPv4 default"
  grep -Fxq '::/0 dev wg0 metric 50' "$test_state/routes6.main" || fail "$action lost the IPv6 default"
  grep -Fq '2001:db8::1/128 via fe80::1 dev wlan0' "$test_state/routes6.main" || fail "$action lost the endpoint"
  for family in 4 6; do
    [ "$(policy_rules "$family")" -eq 1 ] || fail "$action lost IPv$family policy"
  done
  awk '
    / addr replace / { addr=NR }
    / route add 2001:db8::1\/128 / { pin=NR }
    / route add (0.0.0.0|::)\/0 / { if (!first) first=NR; last=NR }
    / rule add / && !rule { rule=NR }
    END { exit !(addr && addr < pin && pin < first && last < rule) }
  ' "$ip_log" || fail "$action must restore addresses, endpoint, AllowedIPs and policy in order"
  if grep -Eq 'ip link (add|del)|ip link set wg0 (up|down)' "$ip_log"; then fail "$action restarted wg0"; fi
done

assert_quiet_repair() {
  : > "$ip_log"
  cp "$test_data/error.log" "$test_tmp/before-repair"
  run_wgksu repair-routes wg0 >/dev/null || fail "healthy repair failed"
  if grep -Eq ' (route|rule) (add|replace|del) |^wg set ' "$ip_log"; then fail "healthy repair rewrote routes, policy or peer endpoints"; fi
  cmp -s "$test_data/error.log" "$test_tmp/before-repair" || fail "healthy repair was noisy"
}

echo "An edited config does not change the running address snapshot"
sed -i 's/10\.0\.0\.2\/32/10.0.0.9\/32/' "$test_data/wg0.conf"
: > "$test_state/ifaces/wg0.addr4"
run_wgksu repair-routes wg0 >/dev/null
grep -Fq 'inet 10.0.0.2/32' "$test_state/ifaces/wg0.addr4" || fail "did not restore started address"
if grep -q '10.0.0.9' "$test_state/ifaces/wg0.addr4"; then fail "applied pending address edit"; fi
sed -i 's/10\.0\.0\.9\/32/10.0.0.2\/32/' "$test_data/wg0.conf"

echo "1b. A late physical default does not duplicate a live WG default"
printf 'default via 192.168.1.1 dev wlan0 metric 500\n' >> "$test_state/routes4.main"
assert_quiet_repair
sed -i '/^default via /d' "$test_state/routes4.main"

echo "1c. No route may capture an endpoint that could not be pinned"
cat >> "$test_state/ifaces/wg0.wgconf" <<'EOF'
[Peer]
PublicKey = pubSplit
AllowedIPs = 2001:db8::/32, fd11::/64
EOF
: > "$test_state/routes4.main"
: > "$test_state/routes6.main"
printf '%s\n' '-6 route add 2001:db8::1/128' > "$test_state/reject-ip-prefix"
if run_wgksu repair-routes wg0 >/dev/null; then fail "ignored failed endpoint pin"; fi
if grep -Fxq '::/0 dev wg0 metric 50' "$test_state/routes6.main"; then fail "unprotected IPv6 full tunnel after failed pin"; fi
if grep -Fq '2001:db8::/32 dev wg0' "$test_state/routes6.main"; then fail "unsafe subnet covers an unpinned endpoint"; fi
grep -Fxq 'fd11::/64 dev wg0 metric 50' "$test_state/routes6.main" || fail "pin failure blocked an unrelated subnet"
grep -Fxq '6 2001:db8::1' "$test_data/endpoint-routes.wg0" || fail "discarded the endpoint journal"
rm "$test_state/reject-ip-prefix"
run_wgksu repair-routes wg0 >/dev/null
grep -Fxq '::/0 dev wg0 metric 50' "$test_state/routes6.main" || fail "no recovery after pin retry"
grep -Fxq '2001:db8::/32 dev wg0 metric 50' "$test_state/routes6.main" || fail "no subnet recovery after pin retry"

echo "2. Multi-interface startup stays idempotent and stopping second interface keeps wg0 rules"
cat > "$test_data/wg1.conf" <<'EOF'
[Interface]
PrivateKey = priv1
Address = 10.10.0.2/24
MTU = 1000

[Peer]
PublicKey = pub1
Endpoint = 198.51.100.10:51820
AllowedIPs = 10.10.0.0/24, 10.20.0.0/24
EOF

run_wgksu start wg1 >/dev/null
[ "$(grep -c 'ip link set wg1 mtu 1000' "$ip_log")" -ge 1 ] || fail "IPv4-only tunnel MTU below 1280 was incorrectly clamped"
[ "$(policy_rules 4)" -eq 1 ] || fail "duplicate IPv4 pref 1 rule added on second interface"
[ "$(policy_rules 6)" -eq 1 ] || fail "duplicate IPv6 pref 1 rule added on second interface"
grep -q '^198.51.100.10/32 via 192.168.1.1 dev wlan0' "$test_state/routes4.main" || fail "IPv4 endpoint /32 was not pinned in main table"
grep -q '^10.10.0.0/24 dev wg1 proto kernel scope link src 10.10.0.2' "$test_state/routes4.main" || fail "connected kernel subnet route was clobbered"

echo "2a. A conflicting prefix does not block other prefixes, peers or interfaces"
# Change the live peers only. Repair must follow wg show, not unsaved or stale files.
cat >> "$test_state/ifaces/wg0.wgconf" <<'EOF'
[Peer]
PublicKey = pubExtra
AllowedIPs = 10.100.0.0/24, 10.101.0.0/24
[Peer]
PublicKey = pubOther
AllowedIPs = fd10::/64
EOF
conflict='10.100.0.0/24 dev other0 proto static'
printf '%s\n' "$conflict" >> "$test_state/routes4.main"
sed -i '/^10\.20\.0\.0\/24 dev wg1/d' "$test_state/routes4.main"
if run_wgksu repair-routes >/dev/null; then fail "reported success despite a conflict"; fi
grep -Fxq "$conflict" "$test_state/routes4.main" || fail "overwrote the foreign prefix"
grep -Fxq '10.101.0.0/24 dev wg0' "$test_state/routes4.main" || fail "skipped next prefix"
grep -Fxq 'fd10::/64 dev wg0 metric 50' "$test_state/routes6.main" || fail "skipped next peer"
grep -Fxq '10.20.0.0/24 dev wg1' "$test_state/routes4.main" || fail "skipped next interface"
grep -Fq '10.10.0.0/24 dev wg1 proto kernel' "$test_state/routes4.main" || fail "repair clobbered connected route"
: > "$test_data/run/manual_pause.wg0"
rc=0
run_wgksu start wg0 >/dev/null 2>"$test_tmp/repair-failed" || rc=$?
[ "$rc" = 3 ] || fail "expected incomplete repair status 3, got $rc"
grep -Fq 'tunnel is still running, but some routes could not be restored' "$test_tmp/repair-failed" ||
  fail "missing live-tunnel diagnostic"
[ ! -f "$test_data/run/manual_pause.wg0" ] || fail "accepted start did not clear manual pause"
echo "A simultaneous route and DNS repair failure returns ordinary failure"
: > "$test_data/run/manual_pause.wg0"
printf '%s\n' 'ipt4 -t filter -I OUTPUT 1 -j WGKSU_DNS_BLOCK' > "$test_state/reject-ipt"
: > "$test_state/ipt4.filter"
rc=0
run_wgksu start wg0 >/dev/null 2>"$test_tmp/dns-and-route-failed" || rc=$?
[ "$rc" = 1 ] || fail "route plus DNS failure was misreported as code $rc"
[ -f "$test_state/ifaces/wg0.up" ] || fail "DNS failure stopped the tunnel"
[ -f "$test_data/run/manual_pause.wg0" ] || fail "failed DNS repair cleared manual pause"
rm "$test_state/reject-ipt" "$test_data/run/manual_pause.wg0"
if run_wgksu repair-routes wg0 >/dev/null; then fail "second repair swallowed conflict"; fi
for iface in wg0 wg1; do
  [ -f "$test_state/ifaces/$iface.up" ] || fail "conflict stopped $iface"
done
[ "$(grep -Fc 'refusing to replace existing IPv4 route for AllowedIPs 10.100.0.0/24' "$test_data/error.log")" -eq 1 ] ||
  fail "missing or repeated conflict diagnostic"
sed -i 's/dev other0/dev other1/' "$test_state/routes4.main"
if run_wgksu repair-routes wg0 >/dev/null; then fail "ignored new conflict owner"; fi
grep -Fq 'AllowedIPs 10.100.0.0/24 (dev other1)' "$test_data/error.log" || fail "new owner was not logged"
sed -i '/^10\.100\.0\.0\/24 dev other1/d' "$test_state/routes4.main"
run_wgksu repair-routes wg0 >/dev/null
grep -Fxq '10.100.0.0/24 dev wg0' "$test_state/routes4.main" || fail "did not retry after conflict cleared"
sed -i 's|^10\.100\.0\.0/24 dev wg0$|10.100.0.0/24 dev other1|' "$test_state/routes4.main"
if run_wgksu repair-routes wg0 >/dev/null; then fail "ignored recurring conflict"; fi
[ "$(grep -Fc 'AllowedIPs 10.100.0.0/24 (dev other1)' "$test_data/error.log")" -eq 2 ] ||
  fail "recurring conflict did not log again"
sed -i '/^10\.100\.0\.0\/24 dev other1/d' "$test_state/routes4.main"

run_wgksu stop wg1 >/dev/null
[ "$(policy_rules 4)" -eq 1 ] || fail "stopping wg1 dropped IPv4 rule while wg0 is still running"
[ "$(policy_rules 6)" -eq 1 ] || fail "stopping wg1 dropped IPv6 rule while wg0 is still running"
if grep -q '^198.51.100.10/32' "$test_state/routes4.main"; then
  fail "stopping wg1 left stale IPv4 endpoint route"
fi

[ ! -e "$test_data/run/addr.wg1" ] || fail "stop left start-time address state"
echo "Shared endpoint pins survive until the last tunnel stops"
sed -i 's/198.51.100.10:51820/[2001:db8::1]:51820/' "$test_data/wg1.conf"
run_wgksu start wg1 >/dev/null
run_wgksu stop wg1 >/dev/null
grep -Fq '2001:db8::1/128 via fe80::1 dev wlan0' "$test_state/routes6.main" || fail "removed shared endpoint"

echo "2a. Pins of a tunnel started before an upgrade are taken over, not orphaned"
# Earlier releases neither tagged their pins nor recorded the Address.
make_old_pin() {
  run_wgksu start wg1 >/dev/null
  rm "$test_data/run/addr.wg1"
  sed -i "s|^198\\.51\\.100\\.10/32 .*|198.51.100.10 $1|" "$test_state/routes4.main"
}
sed -i 's/\[2001:db8::1\]:51820/198.51.100.10:51820/' "$test_data/wg1.conf"
make_old_pin 'via 192.168.1.254 dev wlan0'
run_wgksu repair-routes wg1 >/dev/null || fail "could not repair an old pin"
grep -Eq '^198\.51\.100\.10/32 via 192\.168\.1\.1 dev wlan0 proto 242' "$test_state/routes4.main" ||
  fail "old pin did not follow the network"
run_wgksu stop wg1 >/dev/null
make_old_pin 'via 192.168.1.254 dev wlan0'
run_wgksu stop wg1 >/dev/null
if grep -q '^198\.51\.100\.10' "$test_state/routes4.main"; then fail "stop orphaned an old pin"; fi
# The same address through another tunnel, or of a new tunnel, is not ours.
make_old_pin 'dev wg0'
run_wgksu stop wg1 >/dev/null
grep -Fxq '198.51.100.10 dev wg0' "$test_state/routes4.main" || fail "removed another tunnel's route"
sed -i '/^198\.51\.100\.10 /d' "$test_state/routes4.main"
run_wgksu start wg1 >/dev/null
sed -i 's|^198\.51\.100\.10/32 .*|198.51.100.10 via 192.168.1.254 dev wlan0|' "$test_state/routes4.main"
run_wgksu stop wg1 >/dev/null
grep -Fxq '198.51.100.10 via 192.168.1.254 dev wlan0' "$test_state/routes4.main" || fail "removed a foreign route"
sed -i '/^198\.51\.100\.10 /d' "$test_state/routes4.main"

# The kernel removes the link and its routes. Files and other pins stay.
vanish_link() {
  WGKSU_TEST_STATE="$test_state" WGKSU_TEST_IP_LOG="$ip_log" "$test_bin/ip" link del "$1"
}
echo "A start takes over its own pin, left by an earlier release when the link vanished"
make_old_pin 'via 192.168.1.254 dev wlan0'
vanish_link wg1
run_wgksu start wg1 >/dev/null || fail "its own old pin blocked the start"
grep -Eq '^198\.51\.100\.10/32 via 192\.168\.1\.1 dev wlan0 proto 242' "$test_state/routes4.main" ||
  fail "start did not take over its own old pin"
run_wgksu stop wg1 >/dev/null
if grep -q '^198\.51\.100\.10' "$test_state/routes4.main"; then fail "stop left the pin taken over at start"; fi

echo "A journal from an earlier boot never claims a foreign route, even on a retry"
run_wgksu start wg1 >/dev/null
# A reboot keeps the journal and the Address record, but no link or pin.
vanish_link wg1
sed -i '/^198\.51\.100\.10/d' "$test_state/routes4.main"
foreign='198.51.100.10 via 192.168.1.254 dev wlan0'
printf '%s\n' "$foreign" >> "$test_state/routes4.main"
for attempt in 1 2; do
  if run_wgksu start wg1 >/dev/null 2>&1; then fail "start $attempt took over a foreign endpoint route"; fi
  grep -Fxq "$foreign" "$test_state/routes4.main" || fail "start $attempt changed a foreign endpoint route"
done
sed -i '/^198\.51\.100\.10 /d' "$test_state/routes4.main"
run_wgksu stop wg1 >/dev/null

echo "Stopping a tunnel from before an upgrade whose link vanished removes its pin"
make_old_pin 'via 192.168.1.254 dev wlan0'
vanish_link wg1
run_wgksu stop wg1 >/dev/null
if grep -q '^198\.51\.100\.10' "$test_state/routes4.main"; then fail "orphaned the old pin of a vanished link"; fi

echo "A tunnel that shares the endpoint of one from before an upgrade takes over its pin"
cat > "$test_data/wg4.conf" <<'EOF'
[Interface]
PrivateKey = priv4
Address = 10.40.0.2/32

[Peer]
PublicKey = pub4
Endpoint = 198.51.100.10:51820
AllowedIPs = 10.40.0.0/24
EOF
make_old_pin 'via 192.168.1.1 dev wlan0'
run_wgksu start wg4 >/dev/null || fail "could not start next to an old pin"
grep -Eq '^198\.51\.100\.10/32 via 192\.168\.1\.1 dev wlan0 proto 242' "$test_state/routes4.main" ||
  fail "did not take over the shared old pin"
grep -Fxq '4 198.51.100.10' "$test_data/endpoint-routes.wg4" || fail "did not record the shared old pin"
run_wgksu stop wg1 >/dev/null
grep -q '^198\.51\.100\.10/32 ' "$test_state/routes4.main" || fail "stopping the old tunnel removed a shared pin"
run_wgksu stop wg4 >/dev/null
if grep -q '^198\.51\.100\.10' "$test_state/routes4.main"; then fail "the last stop left the shared pin"; fi
rm "$test_data/wg4.conf"

echo "A tunnel named like a temporary file of another keeps its own journal"
cat > "$test_data/wg0.tmp.conf" <<'EOF'
[Interface]
PrivateKey = privtmp
Address = 10.50.0.2/32

[Peer]
PublicKey = pubtmp
Endpoint = 198.51.100.50:51820
AllowedIPs = 10.50.0.0/24
EOF
run_wgksu start wg0.tmp >/dev/null || fail "could not start wg0.tmp"
run_wgksu repair-routes wg0 >/dev/null || fail "repair of wg0 failed next to wg0.tmp"
grep -Fxq '4 198.51.100.50' "$test_data/endpoint-routes.wg0.tmp" || fail "a repair of wg0 replaced the journal of wg0.tmp"
run_wgksu stop wg0.tmp >/dev/null
if grep -q '^198\.51\.100\.50' "$test_state/routes4.main"; then fail "stopping wg0.tmp left its pin"; fi
rm "$test_data/wg0.tmp.conf"

echo "2b. An AllowedIPs route never replaces a same-prefix route owned by another interface"
cat > "$test_data/wg2.conf" <<'EOF'
[Interface]
PrivateKey = priv2
Address = 10.20.0.2/32

[Peer]
PublicKey = pub2
Endpoint = 198.51.100.20:51820
AllowedIPs = 10.10.0.0/24
EOF
printf '10.10.0.0/24 dev other0 proto static\n' >> "$test_state/routes4.main"
if run_wgksu start wg2 >/dev/null 2>&1; then fail "same-prefix AllowedIPs stole another interface route"; fi
grep -Fxq '10.10.0.0/24 dev other0 proto static' "$test_state/routes4.main" || fail "conflicting route was overwritten"
! grep -q '^10.10.0.0/24 dev wg2' "$test_state/routes4.main" || fail "conflicting WG route was partially installed"
run_wgksu stop wg2 >/dev/null 2>&1 || true
sed -i '/^10\.10\.0\.0\/24 dev other0 proto static$/d' "$test_state/routes4.main"

echo "3. repair-routes restores dropped IPv6 policy rule and repairs endpoint route after network switch"
: > "$test_state/rules6"
printf '::/0 dev rmnet_data0 table rmnet_data0 proto ra metric 1024\n' > "$test_state/underlay6"
run_wgksu repair-routes wg0 >/dev/null
[ "$(policy_rules 6)" -eq 1 ] || fail "repair-routes did not restore missing IPv6 policy rule"
grep -q '^2001:db8::1/128 dev rmnet_data0' "$test_state/routes6.main" || fail "repair-routes did not update IPv6 endpoint route to rmnet_data0"

echo "3a. Partial endpoint repair tracks both the old and newly pinned hosts for stop"
cat >> "$test_state/ifaces/wg0.wgconf" <<'EOF'
[Peer]
PublicKey = pubNew
Endpoint = 198.51.100.31:51820
EOF
sed -i 's/2001:db8::1]/2001:db8::2]/' "$test_state/ifaces/wg0.wgconf"
printf '%s\n' '-6 route add 2001:db8::2/128' > "$test_state/reject-ip-prefix"
if run_wgksu repair-routes wg0 >/dev/null; then fail "partial endpoint failure reported success"; fi
rm "$test_state/reject-ip-prefix"
grep -Fq '198.51.100.31/32 via 192.168.1.1 dev wlan0' "$test_state/routes4.main" || fail "second endpoint not pinned"
grep -Fxq '6 2001:db8::1' "$test_data/endpoint-routes.wg0" || fail "old endpoint lost after partial repair"
[ "$(grep -Fxc '4 198.51.100.31' "$test_data/endpoint-routes.wg0")" -eq 1 ] || fail "new pin missing or duplicated"

grep -Fq '2001:db8::1/128 dev rmnet_data0' "$test_state/routes6.main" || fail "partial repair deleted the old pin"

echo "3b. Repair without a previous journal supports stop and later peer changes"
cat > "$test_data/wg3.conf" <<'EOF'
[Interface]
PrivateKey = priv3
Address = 10.30.0.2/32
[Peer]
PublicKey = pub30
AllowedIPs = 10.30.0.0/24
[Peer]
PublicKey = pub31
AllowedIPs = fd30::/64
EOF
for next_action in stop refresh; do
  run_wgksu start wg3 >/dev/null
  rm "$test_data/endpoint-routes.wg3"
  # Listener peers acquired their endpoints after startup.
  sed -i 's/^PublicKey = pub30$/&\nEndpoint = 198.51.100.30:51820/; s/^PublicKey = pub31$/&\nEndpoint = [2001:db8::30]:51820/' "$test_state/ifaces/wg3.wgconf"
  printf '%s\n' '-6 route add 2001:db8::30/128' > "$test_state/reject-ip-prefix"
  if run_wgksu repair-routes wg3 >/dev/null; then fail "partial endpoint repair reported success"; fi
  rm "$test_state/reject-ip-prefix"
  grep -Fxq '4 198.51.100.30' "$test_data/endpoint-routes.wg3" || fail "missing first partial journal"
  grep -Fq '198.51.100.30/32 via' "$test_state/routes4.main" || fail "missing first partial pin"
  if [ "$next_action" = refresh ]; then
    sed -i 's/198\.51\.100\.30/198.51.100.32/' "$test_state/ifaces/wg3.wgconf"
    run_wgksu repair-routes wg3 >/dev/null
    if grep -Fq '198.51.100.30' "$test_state/routes4.main" "$test_data/endpoint-routes.wg3"; then
      fail "complete refresh kept a stale partial pin"
    fi
    grep -Fxq '4 198.51.100.32' "$test_data/endpoint-routes.wg3" || fail "missing replacement pin"
  fi
  run_wgksu stop wg3 >/dev/null
  if grep -Eq '^198\.51\.100\.(30|32)/32 ' "$test_state/routes4.main"; then fail "endpoint leaked after stop"; fi
done

echo "4. Stopping final interface cleans up both IPv4 and IPv6 policy rules and endpoint routes"
# Ours goes first: then an old rule behind it is the first match and goes too.
printf '1:\tfrom all lookup main\n' >> "$test_state/rules4"
printf '1:\tfrom all fwmark 0x0/0x20000 lookup main\n' >> "$test_state/rules6"
run_wgksu stop wg0 >/dev/null
if grep -Fq '198.51.100.31/32' "$test_state/routes4.main"; then fail "partial endpoint leaked after stop"; fi
[ "$(wc -l < "$test_state/rules4")" -eq 0 ] || fail "IPv4 policy rule was not removed after stopping all interfaces"
[ "$(wc -l < "$test_state/rules6")" -eq 0 ] || fail "IPv6 policy rule was not removed after stopping all interfaces"
if grep -q '^2001:db8::1/128' "$test_state/routes6.main"; then
  fail "IPv6 endpoint route was not removed on wg_down"
fi

echo "4a. Android main-table uplink default survives a WG full-tunnel round trip"
native='default via 192.168.1.1 dev wlan0'
printf '%s\n' "$native" > "$test_state/routes4.main"
run_wgksu start wg0 >/dev/null
grep -Fxq "$native" "$test_state/routes4.main" || fail "clobbered native uplink"
for half in 0.0.0.0/1 128.0.0.0/1; do
  grep -Fxq "$half dev wg0" "$test_state/routes4.main" || fail "missing WG override for $half"
done
echo "4b. Repair restores only the missing half and keeps both halves if the uplink moves"
sed -i '/^128\.0\.0\.0\/1 dev wg0/d' "$test_state/routes4.main"
: > "$ip_log"
run_wgksu repair-routes wg0 >/dev/null
[ "$(grep -E ' route (add|replace|del) ' "$ip_log")" = 'ip -4 route add 128.0.0.0/1 dev wg0' ] ||
  fail "partial split repair touched other routes"
if grep -q '^wg set ' "$ip_log"; then fail "AllowedIPs-only repair reset the endpoint cache"; fi
assert_quiet_repair
sed -i '/^default via /d' "$test_state/routes4.main"
assert_quiet_repair
printf '%s\n' "$native" >> "$test_state/routes4.main"
sed -i 's|^0.0.0.0/1 dev wg0$|0.0.0.0/1 dev other0|' "$test_state/routes4.main"
sed -i '/^128\.0\.0\.0\/1 dev wg0/d' "$test_state/routes4.main"
if run_wgksu repair-routes wg0 >/dev/null; then fail "ignored conflicting split route"; fi
grep -Fxq '0.0.0.0/1 dev other0' "$test_state/routes4.main" || fail "overwrote a foreign half"
grep -Fxq '128.0.0.0/1 dev wg0' "$test_state/routes4.main" || fail "first-half conflict blocked the other half"
[ -f "$test_state/ifaces/wg0.up" ] || fail "split conflict stopped the tunnel"
sed -i '/^0\.0\.0\.0\/1 dev other0/d' "$test_state/routes4.main"
run_wgksu stop wg0 >/dev/null
[ ! -f "$test_data/.allowed-route-errors.wg0" ] || fail "stop left stale conflict state"
[ "$(cat "$test_state/routes4.main")" = "$native" ] || fail "did not leave native default intact"
: > "$test_state/routes4.main"

echo "5. IPv6-only interface adds only IPv6 policy rule and reports IPv6 in KSU description"
rm -f "$test_data/wg0.conf" "$test_data/wg1.conf"
cat > "$test_data/wg6.conf" <<'EOF'
[Interface]
PrivateKey = priv6
Address = 2001:db8:cafe::2/64

[Peer]
PublicKey = pub6
Endpoint = [2001:db8::9]:51820
AllowedIPs = ::/0
EOF

run_wgksu start wg6 >/dev/null
[ "$(wc -l < "$test_state/rules4")" -eq 0 ] || fail "IPv6-only interface unexpectedly added IPv4 rule"
[ "$(policy_rules 6)" -eq 1 ] || fail "IPv6-only interface did not add IPv6 rule"
[ "$(cat "$description_file")" = "✅ Running | wg6: 2001:db8:cafe::2" ] || fail "KSU description did not fall back to IPv6 address: $(cat "$description_file")"

run_wgksu stop wg6 >/dev/null
[ "$(wc -l < "$test_state/rules6")" -eq 0 ] || fail "IPv6-only stop left IPv6 policy rule behind"

echo "6. Local address, link and AllowedIPs failures never publish a partial tunnel"
cat > "$test_data/wg0.conf" <<'EOF'
[Interface]
PrivateKey = priv0
Address = 10.0.0.2/32, fd00:1234::2/128
DNS = 10.0.0.1

[Peer]
PublicKey = pub0
Endpoint = 198.51.100.10:51820
AllowedIPs = 0.0.0.0/0, ::/0
EOF

assert_setup_failure() {
  printf '%s\n' "$1" > "$test_state/reject-ip-prefix"
  if run_wgksu start wg0 > "$test_tmp/failed-start" 2>&1; then
    fail "start claimed success after $1 failed"
  fi
  grep -Fq "$2" "$test_data/error.log" || fail "log didn't identify stage $2"
  [ ! -e "$test_state/ifaces/wg0.exists" ] || fail "left an incomplete interface after $1"
  if [ -e "$test_data/run/mtu.wg0" ] || [ -e "$test_data/run/dns.wg0" ]; then fail "left per-interface settings"; fi
  [ ! -e "$test_data/endpoint-routes.wg0" ] || fail "left endpoint route ownership"
  if grep -Eq '^198\.51\.100\.10/32| dev wg0( |$)' "$test_state/routes4.main" "$test_state/routes6.main"; then
    fail "left endpoint/tunnel routes after $1"
  fi
  if [ -s "$test_state/rules4" ] || [ -s "$test_state/rules6" ]; then fail "activated policy before setup completed"; fi
}
assert_setup_failure "-4 addr add 10.0.0.2/32 dev wg0" "startup failed at IPv4 Address 10.0.0.2/32"
assert_setup_failure "-6 addr add fd00:1234::2/128 dev wg0" "startup failed at IPv6 Address fd00:1234::2/128"
assert_setup_failure "link set wg0 up" "startup failed at link up"
assert_setup_failure "-4 route add 0.0.0.0/0 dev wg0" "failed to install AllowedIPs route 0.0.0.0/0"
assert_setup_failure "-6 route add ::/0 dev wg0" "failed to install AllowedIPs route ::/0"
assert_setup_failure "-6 rule add from all fwmark 0x0/0x20000 iif lo lookup main" "startup failed at policy routing"

rm -f "$test_state/reject-ip-prefix"
run_wgksu start wg0 >/dev/null || fail "could not retry after transient setup failure"
grep -Fq '10.0.0.2/32' "$test_state/ifaces/wg0.addr4" || fail "retry didn't restore IPv4"
grep -Fq 'fd00:1234::2/128' "$test_state/ifaces/wg0.addr6" || fail "retry didn't restore IPv6"

echo "7. A running tunnel recovers lost addresses without replacing healthy ones"
printf '    inet 10.0.0.99/32 scope global wg0\n' > "$test_state/ifaces/wg0.addr4"
printf '    inet6 fd00:1234:0:0:0:0:0:2/128 scope global wg0\n' > "$test_state/ifaces/wg0.addr6"
: > "$ip_log"
run_wgksu start wg0 >/dev/null
grep -Fq 'ip -4 addr replace 10.0.0.2/32 dev wg0' "$ip_log" || fail "start skipped lost IPv4 on existing interface"
if grep -Fq 'ip -6 addr replace' "$ip_log"; then fail "replaced a healthy IPv6 with an equivalent spelling"; fi
grep -Fq '10.0.0.99/32' "$test_state/ifaces/wg0.addr4" || fail "clobbered unrelated address"

: > "$test_state/ifaces/wg0.addr6"
: > "$ip_log"
run_wgksu repair-routes wg0 >/dev/null
grep -Fq 'ip -6 addr replace fd00:1234::2/128 dev wg0' "$ip_log" || fail "periodic repair didn't restore lost IPv6"
if grep -Fq 'ip -4 addr replace' "$ip_log"; then fail "periodic repair replaced a healthy IPv4"; fi
: > "$ip_log"
run_wgksu repair-routes wg0 >/dev/null
if grep -q ' addr replace ' "$ip_log"; then fail "healthy periodic repair churned interface addresses"; fi

echo "8. A failed start cannot roll back a concurrent manual restart"
run_wgksu stop wg0 >/dev/null
: > "$test_state/fail-slow-setconf"
run_wgksu start wg0 > "$test_tmp/slow-result" 2>&1 &
first_start=$!
n=0
while [ ! -f "$test_state/inside-setconf" ]; do
  n=$((n + 1)); [ "$n" -lt 100 ] || fail "slow start never entered setconf"
  sleep 0.05
done
run_wgksu status > "$test_tmp/partial-status"
grep -Fq 'wg0 is down' "$test_tmp/partial-status" || fail "bare WireGuard link advertised as up"
# Verify the worker still holds the transaction lock while wg is running,
# not merely across the link-add or journal update.
if flock -n "$test_data/tunnel-state.lock.fd" true; then fail "no lock during setconf"; fi
run_wgksu restart wg0 > "$test_tmp/restart-result" 2>&1 &
second_start=$!
: > "$test_state/release-setconf"
if wait "$first_start"; then fail "first start swallowed the setconf error"; fi
wait "$second_start" || fail "queued restart failed"
[ -f "$test_state/ifaces/wg0.up" ] || fail "old rollback removed restarted tunnel"
grep -Fq '10.0.0.2/32' "$test_state/ifaces/wg0.addr4" || fail "restarted tunnel is missing its IP"

echo "9. Starting with an interrupted (DOWN) WireGuard link rebuilds it"
rm "$test_state/ifaces/wg0.up" "$test_state/ifaces/wg0.addr4"
run_wgksu start wg0 >/dev/null
[ -f "$test_state/ifaces/wg0.up" ] || fail "partial link was mistaken for an active tunnel"
grep -Fq '10.0.0.2/32' "$test_state/ifaces/wg0.addr4" || fail "partial link not reconfigured"

echo "10. An interrupted start past link-up is not published either"
: > "$test_data/.starting.wg0"
run_wgksu status > "$test_tmp/partial-status"
grep -Fq 'wg0 is down' "$test_tmp/partial-status" || fail "interrupted transaction reported up"
run_wgksu start wg0 >/dev/null
[ ! -f "$test_data/.starting.wg0" ] || fail "interrupted start wasn't recovered"

echo "all IPv6 routing tests passed"
