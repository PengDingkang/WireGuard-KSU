#!/bin/sh
set -e
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' 0 1 2 15
awk '$0 == "case \"$1\" in" {exit} /^case "\${1:-}" in$/ {exit} {print}' "$repo_dir/wgksu" > "$work/lib"
# shellcheck disable=SC1091
. "$work/lib"
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "endpoint lookup has a five-second deadline"
cat > "$work/slow-resolver" <<'SCRIPT'
echo began > "$2"
exec sleep 20
SCRIPT
lookup_deadline=$(($(date +%s) + 5))
export lookup_deadline
rc=0
endpoint_lookup sh "$work/slow-resolver" test "$work/began" >/dev/null 2>&1 || rc=$?
[ "$rc" = 124 ] || [ "$rc" = 143 ] || fail "resolver had no timeout ($rc)"
[ -f "$work/began" ] || fail "deadline test never reached resolver"

echo "endpoint re-resolution pins exactly one answer before publishing it"
wg_data="$work/data"
log_file="$wg_data/error.log"
reresolve_log="$wg_data/reresolve.log"
WG=mock_wg
export wg_data log_file reresolve_log WG
mkdir "$wg_data" "$wg_data/run"
cat > "$wg_data/wg0.conf" <<'CFG'
[Interface]
PrivateKey = dummy
[Peer]
PublicKey = peer+one=
Endpoint = mobile.invalid:5555
CFG
printf '4 192.0.2.1\n' > "$wg_data/endpoint-routes.wg0"
iface_running() { return 0; }
acquire_endpoint_routes_lock() { return 0; }
release_endpoint_routes_lock() { return 0; }
get_underlay_default_route() { echo '30 - wlan0'; }
resolve_host() {
  echo query >> "$work/events"
  echo 192.0.2.2
}
# shellcheck disable=SC2317,SC2329
ip() {
  case "$*" in
    '-4 route show table main 192.0.2.2/32') : ;;
    '-4 route add 192.0.2.2/32 dev wlan0 proto 242') echo pinned >> "$work/events" ;;
    '-4 route del 192.0.2.1/32 proto 242') echo removed-old >> "$work/events" ;;
    '-4 route del 192.0.2.2/32 proto 242') echo rollback-new >> "$work/events" ;;
    *) fail "unexpected ip $*" ;;
  esac
}
mock_wg() {
  case "$1:$3" in
    show:endpoints)
      if [ -f "$work/updated" ]; then printf 'peer+one=\t192.0.2.2:5555\n'
      else printf 'peer+one=\t192.0.2.1:5555\n'; fi ;;
    set:peer)
      grep -q '^pinned$' "$work/events" || fail "wg endpoint changed before pinning"
      [ "$mode" != reject ] || return 1
      : > "$work/updated"
      echo updated >> "$work/events" ;;
    *) fail "unexpected wg $*" ;;
  esac
}
mode=success
reresolve_dns_locked wg0 >/dev/null
[ "$(grep -c '^query$' "$work/events")" = 1 ] || fail "endpoint was resolved twice"
grep -qx '4 192.0.2.2' "$wg_data/endpoint-routes.wg0" || fail "new endpoint not journaled"
grep -qx removed-old "$work/events" || fail "old route not removed"

echo "failed wg endpoint updates roll back newly created physical routes"
mode=reject
rm "$work/updated"
: > "$work/events"
printf '4 192.0.2.1\n' > "$wg_data/endpoint-routes.wg0"
if reresolve_dns_locked wg0 >/dev/null; then fail "hid a rejected endpoint update"; fi
grep -qx rollback-new "$work/events" || fail "new route left after wg rejected update"
grep -qx '4 192.0.2.1' "$wg_data/endpoint-routes.wg0" || fail "old journal changed on rejection"

echo "non-strict fallback uses only a temporary root policy, never main or xtables"
# shellcheck disable=SC2317,SC2329 # Mocks used by the sourced functions.
(
  resolve_host() { return 1; }
  mock_wg() { printf 'peer\t0.0.0.0/0\n'; }
  underlay_dns_servers() { echo 192.168.1.1; }
  get_android_rule_table() { echo wlan0; }
  endpoint_lookup() { printf 'Name: example.invalid\nAddress: 198.51.100.33\n'; }
  ip() {
    echo "$*" >> "$work/fallback"
    # A worker killed right after this command must have journaled the rule.
    case "$*" in
      *'rule add'*) grep -qx 'uidlo4|192.168.1.1/32|wlan0' "$wg_data"/.endpoint-dns-route.* || echo unjournaled >> "$work/fallback" ;;
    esac
  }
  iptables() { echo iptables >> "$work/fallback"; return 1; }
  ip6tables() { echo ip6tables >> "$work/fallback"; return 1; }
  [ "$(resolve_endpoint_host example.invalid)" = 198.51.100.33 ] || fail "no physical fallback"
  cleanup_endpoint_dns_bypass
  cat > "$work/wanted" <<'RULES'
-4 rule add pref 0 uidrange 0-0 iif lo to 192.168.1.1/32 lookup wlan0
-4 rule del pref 0 uidrange 0-0 iif lo to 192.168.1.1/32 lookup wlan0
-4 rule show
RULES
  cmp -s "$work/fallback" "$work/wanted" || fail "fallback traffic not limited to local root sockets: $(cat "$work/fallback")"
  # Journals of earlier builds name the rule without iif lo.
  printf 'root|%s\nuid4|192.168.1.1/32|wlan0\n' "$(cat /proc/sys/kernel/random/boot_id)" > "$wg_data/.endpoint-dns-route.stale"
  cleanup_endpoint_dns_bypass
  [ "$(grep -c 'rule del' "$work/fallback")" -eq 2 ] || fail "stale rule not cleaned"
  grep -qx -- '-4 rule del pref 0 uidrange 0-0 to 192.168.1.1/32 lookup wlan0' "$work/fallback" || fail "legacy selector not used for an old journal"
  [ ! -e "$wg_data/.endpoint-dns-route.stale" ] || fail "kept a cleaned journal"
)

echo "a resolver exception that could not be deleted keeps its journal for a retry"
# shellcheck disable=SC2317,SC2329 # Mocks used by the sourced functions.
(
  printf '0:\tfrom all to 192.168.1.1 iif lo uidrange 0-0 lookup wlan0\n' > "$work/rules4"
  ip() {
    case "$*" in
      '-4 rule show') cat "$work/rules4" ;;
      '-4 rule del pref 0 uidrange 0-0 iif lo to 192.168.1.1/32 lookup wlan0')
        [ -f "$work/del-ok" ] || return 2
        : > "$work/rules4" ;;
      *) fail "unexpected ip $*" ;;
    esac
  }
  printf 'root|%s\nuidlo4|192.168.1.1/32|wlan0\n' "$(cat /proc/sys/kernel/random/boot_id)" > "$wg_data/.endpoint-dns-route.left"
  if cleanup_endpoint_dns_bypass; then fail "reported a failed delete as clean"; fi
  [ -f "$wg_data/.endpoint-dns-route.left" ] || fail "dropped the journal of a rule that is still installed"
  interrupted_operation || fail "a leftover exception does not keep recovery running"
  : > "$work/del-ok"
  cleanup_endpoint_dns_bypass || fail "the retry failed"
  [ ! -e "$wg_data/.endpoint-dns-route.left" ] || fail "kept the journal after the rule was removed"
)

echo "a strict bypass left behind by an xtables lock timeout is retried"
# shellcheck disable=SC2317,SC2329 # Mocks used by the sourced functions.
(
  ip() { :; }
  : > "$work/xt-dirty.nat"
  : > "$work/xt-dirty.filter"
  xt_mock() {
    [ -f "$work/xt-ok" ] || { echo 'Another app is currently holding the xtables lock.' >&2; return 4; }
    case "$5" in
      -S) [ ! -f "$work/xt-dirty.$4" ] || echo '-A OUTPUT -j WGKSU_ENDPOINT_DNS' ;;
      -D) return 1 ;;
      -X) rm -f "$work/xt-dirty.$4" ;;
    esac
  }
  iptables() { xt_mock "$@"; }
  # This kernel has no IPv6 nat table.
  ip6tables() {
    if [ "$4" = nat ]; then
      echo "ip6tables v1.8.7 (legacy): can't initialize ip6tables table \`nat': Table does not exist" >&2
      return 3
    fi
    [ "$5" != -D ] || return 1
  }
  printf 'strict|%s\n' "$(cat /proc/sys/kernel/random/boot_id)" > "$wg_data/.endpoint-dns-route.strict"
  if cleanup_endpoint_dns_bypass; then fail "reported a bypass as removed during a lock timeout"; fi
  [ -f "$wg_data/.endpoint-dns-route.strict" ] || fail "dropped the journal of a bypass that is still installed"
  : > "$work/xt-ok"
  cleanup_endpoint_dns_bypass || fail "the retry failed"
  [ ! -e "$wg_data/.endpoint-dns-route.strict" ] || fail "kept the journal after the bypass was removed"
  if [ -e "$work/xt-dirty.nat" ] || [ -e "$work/xt-dirty.filter" ]; then fail "did not remove the bypass chains"; fi
)

echo "active strict DNS resolves domain endpoints through the physical resolver bypass"
: > "$wg_data/run/dns-active"
rm -f "$work/updated" "$work/underlay-query"
: > "$work/events"
mode=success
printf '4 192.0.2.1\n' > "$wg_data/endpoint-routes.wg0"
# The production helper installs a temporary physical resolver exception. Use
# a deterministic stub here so this unit test does not depend on iptables or
# Android resolver binaries.
resolve_host_via_underlay() {
  : > "$work/underlay-query"
  echo 192.0.2.2
}
reresolve_dns_locked wg0 >/dev/null
[ -f "$work/underlay-query" ] || fail "physical resolver bypass was not used"
[ -f "$work/updated" ] || fail "endpoint was not updated from physical resolver"

echo "Android default-table selection prefers current priority 31000 over stale 22000"
ip() {
  [ "$1" = -4 ] && [ "$2" = rule ] || return 1
  cat <<'RULES'
0: from all lookup local
22000: from all fwmark 0x0/0xffff uidrange 10000-19999 lookup app_only
22000: from all fwmark 0x0/0xffff iif lo lookup stale_wifi
31000: from all fwmark 0x0/0xffff iif lo lookup active_mobile
RULES
}
[ "$(get_android_default_table 4)" = active_mobile ] || fail "did not prefer active 31000 default-network table"

echo "unknown transport is encoded as an empty Binder transport array"
service() {
  printf '%s\n' "$*" > "$work/service.args"
  echo 'Result: Parcel(00000000 00000000)'
}
sdk=34
export sdk
dnsresolver_set_servers 100 10.0.0.1 - - -1 1 wlan0 || fail "unknown transport resolver config failed"
grep -q 'i32 0' "$work/service.args" || fail "missing empty transport array size"
if grep -q 'i32 -1' "$work/service.args"; then fail "passed unknown transport -1 to binder"; fi
dnsresolver_set_servers 100 10.0.0.1 - - 99 1 wlan0 || fail "unsupported transport resolver config failed"
grep -q 'i32 0' "$work/service.args" || fail "missing empty transport array for unsupported type"
if grep -q 'i32 99' "$work/service.args"; then fail "passed unsupported transport 99 to binder"; fi

echo "failed readback retains injected DNS journal for subsequent recovery"
boot=$(cat /proc/sys/kernel/random/boot_id)
underlay_dns_state_file="$work/underlay_dns.injected"
wg_data="$work/data"
mkdir -p "$wg_data"
printf 'v2 100 %s wlan0 8.8.8.8 - 10.0.0.1 -\n' "$boot" > "$underlay_dns_state_file"
getprop() { [ "$1" = ro.build.version.sdk ] && echo 34; }
physical_dns_networks() { echo '100 wlan0 9.9.9.9 - 1 1'; }
dumpsys() {
  [ "$1" = dnsresolver ] || return 0
  cat <<'DNS_DUMP'
NetId: 100
  DNS servers:
    9.9.9.9 <no stats>
  Interface names: [wlan0]
DNS_DUMP
}
restore_underlay_dns || fail "restore failed unexpectedly on inconsistent readback"
[ -s "$underlay_dns_state_file" ] || fail "discarded restore journal despite inconsistent resolver readback"
grep -q '^v2 100 ' "$underlay_dns_state_file" || fail "did not preserve pending netId journal row"

echo "Private DNS readback fails closed and retains its backup"
private_dns_backup="$work/private_dns.backup"
echo hostname > "$private_dns_backup"
echo off > "$work/pdns"
settings_fail_write=1
settings() {
  case "$1" in
    get) cat "$work/pdns" ;;
    put)
      [ "$settings_fail_write" = 0 ] || return 0
      printf '%s\n' "$4" > "$work/pdns" ;;
    delete) rm -f "$work/pdns" ;;
  esac
}
if restore_private_dns; then fail "discarded unverified Private DNS write"; fi
[ -s "$private_dns_backup" ] || fail "lost Private DNS backup"
settings_fail_write=0
restore_private_dns || fail "failed to retry Private DNS restoration"
[ "$(cat "$work/pdns")" = hostname ] || fail "did not restore Private DNS"
[ ! -e "$private_dns_backup" ] || fail "retained recovered Private DNS backup"

echo "The supervisor stays alive until every interrupted start and DNS journal is cleaned"
any_running() { return 1; }
any_autotunnel_enabled() { return 1; }
notification_wanted() { return 1; }
rm -f "$wg_data/run/dns-active" "$underlay_dns_state_file"
for state in "$private_dns_backup" "$underlay_dns_state_file" "$wg_data/run/dns-active" "$wg_data/.dns-pending" "$wg_data/.starting.wg0"; do
  : > "$state"
  supervisor_has_work || fail "ignored $state"
  rm -f "$state"
done
if supervisor_has_work; then fail "supervisor remained after cleanup"; fi
echo "all endpoint DNS resolution tests passed"
