#!/bin/sh

set -e
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
awk '$0 == "case \"$1\" in" {exit} /^load_status_strings$/ {next} {print}' "$repo_dir/wgksu" > "$work/lib"
# shellcheck disable=SC1091
. "$work/lib"

fail() { echo "FAIL: $*" >&2; exit 1; }

# Isolate wg_up_locked (the transaction inside the process lock); no real
# network, resolver, sysctl, rules or Android services are used.
export WGKSU_NO_DAEMON=1
acquire_endpoint_routes_lock() { :; }
release_endpoint_routes_lock() { :; }
sync_tunnel_mtu() { :; }
sync_mss_clamping() { :; }
sync_policy_rules() { :; }
sync_dns_redirect() { [ "${1:-}" != 0 ] || echo published >> "$events"; }
revalidate_unvalidated_networks() { :; }
set_manual_pause() { :; }
get_underlay_default_route() {
  [ "$mode" != passive ] || return 0
  echo '30 - rmnet1'
}
resolve_host() {
  [ ! -f "$link" ] || echo 'resolver saw partially created link' >> "$events"
  echo lookup >> "$events"
  [ "$mode" = system ] || return 1
  echo 192.0.2.15
}

ip() {
  case "$*" in
    "link show $name") [ -f "$link" ] ;;
    "link add $name type wireguard") touch "$link" ;;
    "link del $name") rm -f "$link" ;;
    "link set $name up") [ "$mode" != shared_link_fail ] || return 1; echo up >> "$events" ;;
    "-4 route show table main 192.0.2.15/32")
      case "$mode" in shared_*) echo "192.0.2.15 dev rmnet1" ;; esac
      ;;
    *" route show "*) : ;;
    "-6 route add "*) case "$mode" in *route_fail) return 1 ;; esac; echo "$*" >> "$events" ;;
    "-4 route add "*|*" route del "*) echo "$*" >> "$events" ;;
    *) fail "unexpected ip: $*" ;;
  esac
}
mock_wg() {
  case "$1:$3" in
    setconf:*)
      [ -f "$link" ] || return 1
      echo "setconf(retries=${WG_ENDPOINT_RESOLUTION_RETRIES:-unset})" >> "$events"
      [ "$(stat -c %a "$3")" = 600 ] || return 1
      case "$mode" in
        system) grep -qx 'Endpoint = 192.0.2.15:5555' "$3" || return 1 ;;
        dns_fail) return 1 ;;
        passive) : ;;
        *) grep -q 'mobile\.invalid:5555' "$3" || return 1 ;;
      esac ;;
    show:endpoints)
      printf 'listener\t(none)\n'
      [ "$mode" != passive ] || return 0
      printf 'peer+one=\t192.0.2.15:5555\n'
      if [ "$mode" = missing ]; then printf 'two/=\t(none)\n'
      else printf 'two/=\t[2001:db8::2]:5555\n'; fi ;;
    show:allowed-ips) printf 'listener\t(none)\n' ;;
    *) return 1 ;;
  esac
}

test_case() (
  mode="$1"
  wg_data="$work/$mode"
  wg_module="$repo_dir"
  log_file="$wg_data/error.log"
  name="wgksutestdns"
  link="$wg_data/link"
  events="$wg_data/events"
  WG=mock_wg
  export wg_module log_file WG
  mkdir "$wg_data"
  : > "$events"
  cfg="$wg_data/$name.conf"
  cat > "$cfg" <<'EOF'
[Interface]
PrivateKey = dummy
[Peer]
PublicKey = listener
EOF
  if [ "$mode" != passive ]; then
    cat >> "$cfg" <<'EOF'
[Peer]
PublicKey = peer+one=
eNdPoInT = mobile.invalid:5555 # handoff
[Peer]
Endpoint=[2001:db8::2]:5555
PublicKey = two/=
EOF
  fi
  rc=0
  wg_up_locked "$cfg" "$name" >/dev/null 2>&1 || rc=$?
  if grep -q 'partially created link' "$events"; then fail "DNS resolution happened after link creation"; fi
  grep -Fqx 'setconf(retries=0)' "$events" || fail "$mode: native DNS retries weren't disabled"
  [ -z "$(find "$wg_data" -name '.wg_*' -print)" ] || fail "left key-bearing temp config after $mode"
  case "$mode" in
    dns_fail|missing|*route_fail|shared_link_fail)
      [ "$rc" != 0 ] || fail "$mode: start should have failed"
      [ ! -e "$link" ] || fail "$mode: failed start left an interface"
      if grep -Eq '^(up|published)$' "$events"; then fail "$mode: published an incomplete tunnel"; fi
      if [ "$mode" = shared_link_fail ]; then
        grep -qx -- '-6 route del 2001:db8::2/128 proto 242' "$events" || fail "left newly added route after link-up failed"
      fi
      case "$mode" in
        shared_*) if grep -q -- '-4 route del' "$events"; then fail "$mode: deleted pre-existing IPv4 host route"; fi ;;
      esac
      if [ "$mode" = route_fail ]; then
        grep -qx -- '-4 route del 192.0.2.15/32 proto 242' "$events" || fail 'first peer route leaked when second failed'
      fi
      ;;
    system|native|passive)
      [ "$rc" = 0 ] || fail "$mode: start failed"
      [ -e "$link" ] || fail "$mode: missing link"
      grep -qx up "$events" || fail "$mode: not brought up"
      if [ "$mode" != passive ]; then
        grep -qx -- '-4 route add 192.0.2.15/32 dev rmnet1 proto 242' "$events" || fail "$mode: missing IPv4 route"
        grep -qx -- '-6 route add 2001:db8::2/128 dev rmnet1 proto 242' "$events" || fail "$mode: missing IPv6 route"
        [ "$(grep -c '^lookup$' "$events")" = 1 ] || fail "$mode: resolved domain again after setconf"
      fi
      ;;
  esac
)
for scenario in dns_fail system native missing route_fail shared_route_fail shared_link_fail passive; do
  test_case "$scenario"
done

echo "A name that a link of another kind already has is reported as such"
# shellcheck disable=SC2034,SC2329 # Used by the sourced wg_up_locked.
(
  wg_data="$work/name_in_use"
  wg_module="$repo_dir"
  log_file="$wg_data/error.log"
  mkdir "$wg_data"
  printf '[Interface]\nPrivateKey = dummy\n[Peer]\nPublicKey = peer\n' > "$wg_data/tun0.conf"
  ip() {
    [ "$*" = "link show tun0" ] || fail "unexpected ip: $*"
  }
  mock_wg() { [ "$*" = "show interfaces" ] && echo wg0; }
  settings() { echo en-US; }
  WG=mock_wg
  # Sourcing the library loaded strings without a module directory.
  status_locale_loaded=0
  if wg_up_locked "$wg_data/tun0.conf" tun0 >/dev/null 2>"$wg_data/err"; then fail "started over a link of another kind"; fi
  expected="$(sed -n 's/^msg_error_name_in_use="\(.*\)"$/\1/p' "$repo_dir/translations/en/strings.sh")tun0"
  grep -Fxq "$expected" "$wg_data/err" || fail "wrong reason for a name in use: $(cat "$wg_data/err")"
)
echo 'all startup endpoint tests passed'
