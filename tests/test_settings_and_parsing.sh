#!/bin/sh
# shellcheck disable=SC2034,SC2154,SC2317,SC2329 # Fakes and settings are used by the sourced library.
set -eu
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' 0 1 2 15
fail() { echo "FAIL: $*" >&2; exit 1; }
awk '$0 == "case \"$1\" in" {exit} {print}' "$repo_dir/wgksu" > "$work/lib"
# wgksu itself does not run under set -eu.
set +eu
# shellcheck disable=SC1091
. "$work/lib"
wg_data="$work/data"
log_file="$wg_data/error.log"
reresolve_log="$wg_data/reresolve.log"
WG=mock_wg
WGKSU_TEST_STATE="$work/state"
export wg_data log_file reresolve_log WG WGKSU_TEST_STATE
mkdir -p "$wg_data/run" "$WGKSU_TEST_STATE" "$work/bin"

echo "Settings are data: a Wi-Fi list or a damaged file never runs as root"
cat > "$wg_data/autotunnel.wg0.ssids" <<SSIDS
AUTOTUNNEL_ENABLED=1
touch $work/executed
\$(touch $work/executed)
SSIDS
# An old tunnel named "wg0.ssids" would use the list above as its settings.
is_autotunnel_enabled_for wg0.ssids
printf 'RERESOLVE_INTERVAL=30;touch %s\n' "$work/executed" > "$wg_data/reresolve.wg0"
read_setting "$wg_data/reresolve.wg0" RERESOLVE_INTERVAL 120
[ "$setting_value" = 30 ] || fail "read a setting as '$setting_value'"
printf 'AUTO_START=0\ntouch %s\n' "$work/executed" > "$wg_data/autostart.wg0"
[ "$(get_autostart wg0)" = 0 ] || fail "per-interface autostart was not read"
[ ! -e "$work/executed" ] || fail "executed a settings file"
for name in conf log wg0.conf wg0.ssids; do
  reserved_iface_name "$name" || fail "$name would collide with another file"
done
for name in wg0 dns mtu us.nyc confs; do
  if reserved_iface_name "$name"; then fail "refused the harmless name $name"; fi
done
msg_error_reserved_name='reserved: '
printf 'keep me\n' > "$wg_data/autostart.conf"
printf 'keep me\n' > "$wg_data/stayawake.conf"
printf '4 192.0.2.9\n' > "$wg_data/endpoint-routes.conf"
if set_autostart 1 conf 2>"$work/refused"; then fail "wrote autostart.conf"; fi
grep -qx 'reserved: conf' "$work/refused" || fail "did not explain the refused name"
if set_stay_awake 1 conf 2>/dev/null; then fail "wrote stayawake.conf"; fi
(
  ip() { :; }
  acquire_endpoint_routes_lock() { return 0; }
  release_endpoint_routes_lock() { return 0; }
  remove_endpoint_routes conf
)
[ "$(cat "$wg_data/autostart.conf" "$wg_data/stayawake.conf" "$wg_data/endpoint-routes.conf")" = "$(printf 'keep me\nkeep me\n4 192.0.2.9')" ] ||
  fail "a tunnel named conf changed another tunnel's config"
rm "$wg_data"/*.conf
rm -f "$wg_data"/autotunnel.* "$wg_data"/reresolve.* "$wg_data"/autostart.*

echo "The Wi-Fi name is read from dumpsys without the BSSID"
wifi_line=""
cmd() { return 1; } # Android 9 and 10 have no 'cmd wifi status'.
dumpsys() { [ "$1" != wifi ] || printf '%s\n' "$wifi_line"; }
check_ssid() {
  wifi_line=$1
  got=$(detect_wifi_ssid "")
  [ "$got" = "$2" ] || fail "read '$got' instead of '$2' from: $1"
}
check_ssid 'mWifiInfo SSID: "Home", BSSID: aa:bb:cc:dd:ee:ff, MAC: 02:00:00:00:00:00, IP: /192.0.2.5' Home
check_ssid 'mWifiInfo SSID: Home, BSSID: aa:bb:cc:dd:ee:ff, MAC: 02:00:00:00:00:00' Home
check_ssid '  mWifiInfo SSID: "Cafe, 2nd floor", BSSID: aa:bb:cc:dd:ee:ff, Supplicant state: COMPLETED' 'Cafe, 2nd floor'
check_ssid 'mWifiInfo SSID: <unknown ssid>, BSSID: 02:00:00:00:00:00, Supplicant state: COMPLETED' ''
check_ssid 'mWifiInfo SSID: "Old", BSSID: aa:bb:cc:dd:ee:ff, Supplicant state: DISCONNECTED' ''

echo "Root wifi status prefers the primary client and ignores an idle secondary"
cmd() { printf '%s\n' "$wifi_status_fixture"; }
wifi_status_fixture='==== ClientModeManager instance: ConcreteClientModeManager{id=1 iface=wlan1 role=ROLE_CLIENT_LOCAL_ONLY} ====
Wifi is connected to "Local"
==== ClientModeManager instance: ConcreteClientModeManager{id=2 iface=wlan0 role=ROLE_CLIENT_PRIMARY} ====
Wifi is connected to " Home WiFi "
==== ClientModeManager instance: ConcreteClientModeManager{id=3 iface=wlan2 role=ROLE_CLIENT_SECONDARY_TRANSIENT} ====
Wifi is not connected'
[ "$(detect_wifi_ssid "")" = ' Home WiFi ' ] || fail "missed the connected primary"
wifi_status_fixture='Wifi is not connected
Wifi is connected to "Office"'
[ "$(detect_wifi_ssid "")" = Office ] || fail "missed the connected client"

echo "Saved networks lose their security type, also a combined or multiword one"
wifi_config_stores="$work/missing/WifiConfigStore.xml"
# Java pads to 32 UTF-16 units: "你好" (6 bytes) gets 30 spaces, "🏠🏠" (8 bytes) 28.
cmd() {
  echo 'Network Id      SSID                         Security type'
  printf '%-12d %-32s %-4s\n' 0 Home wpa2 1 'Home 5G' 'wpa2-psk/wpa3-sae^' \
    2 'Guest open' open 3 Office 'wpa3 enterprise 192-bit' \
    4 '  Hotel' 'passpoint r1/r2' 5 '01234567890123456789012345678901' dpp \
    6 '0123456789abcdef0123456789abcdef01234567' wpa2
  printf '%-12d %s%30s %s\n' 7 '你好' '' wpa2
  printf '%-12d %s%28s %s\n' 8 '🏠🏠' '' 'wpa2 wpa3'
}
[ "$(list_saved_wifi_ssids)" = "$(printf 'Home\nHome 5G\nGuest open\nOffice\n  Hotel\n01234567890123456789012345678901\n你好\n🏠🏠\n0123456789abcdef0123456789abcdef01234567')" ] ||
  fail "saved networks: $(list_saved_wifi_ssids)"

echo "WifiConfigStore.xml comes first: it keeps spaces at the end"
mkdir -p "$work/store"
cat > "$work/store/WifiConfigStore.xml" <<'XML'
<WifiConfigStoreData>
<NetworkList>
<Network>
<WifiConfiguration>
<string name="ConfigKey">&quot;Cafe &quot;WPA_PSK</string>
<string name="SSID">&quot;Cafe &quot;</string>
</WifiConfiguration>
</Network>
<Network>
<WifiConfiguration>
<string name="SSID">&quot;A&amp;B &lt;5G&gt;&quot;</string>
</WifiConfiguration>
</Network>
<Network>
<WifiConfiguration>
<string name="SSID">c4e3bac3d6d0cec4</string>
</WifiConfiguration>
</Network>
</NetworkList>
</WifiConfigStoreData>
XML
wifi_config_stores="$work/missing/WifiConfigStore.xml $work/store/WifiConfigStore.xml"
[ "$(list_saved_wifi_ssids)" = "$(printf 'Cafe \nA&B <5G>\nc4e3bac3d6d0cec4')" ] ||
  fail "saved networks from the store: [$(list_saved_wifi_ssids)]"

echo "Re-resolving reports a failure, but still handles the other tunnels"
for tunnel in a b; do
  printf '[Peer]\nPublicKey = key-%s\nEndpoint = %s.invalid:5555\n' "$tunnel" "$tunnel" > "$wg_data/wg$tunnel.conf"
done
iface_running() { return 0; }
resolve_endpoint_host() { [ "$1" != a.invalid ] && echo 192.0.2.2; }
mock_wg() {
  case "$1:$3" in
    show:endpoints) printf 'key-b\t192.0.2.1:5555\n' ;;
    set:peer) echo "$*" >> "$work/wg-set" ;;
  esac
}
add_endpoint_route() { return 0; }
refresh_endpoint_routes() { return 0; }
delete_stale_endpoint_routes() { return 0; }
if reresolve_dns_locked "" >/dev/null; then fail "hid the failed lookup"; fi
grep -qx 'set wgb peer key-b endpoint 192.0.2.2:5555' "$work/wg-set" || fail "a failed tunnel stopped the next one"
reresolve_dns_locked wgb >/dev/null || fail "reported a failure for a good tunnel"

echo "DNS servers are checked against every peer, with an awk that rejects newlines in -v"
(
  # Like Android's awk, which stops with "newline in string".
  awk() {
    for awk_arg in "$@"; do
      case "$awk_arg" in
        *=*"
"*) case "$awk_arg" in *'{'*) ;; *) return 2 ;; esac ;;
      esac
    done
    command awk "$@"
  }
  two_peers() { printf 'key-a\t10.0.0.0/24\nkey-b\t10.9.0.0/24 fd00::/64\n'; }
  WG=two_peers
  validate_tunnel_dns wga '10.0.0.1,10.9.0.1,fd00::1' '10.0.0.2/32,fd00::2/128' || fail "refused DNS behind one of two peers"
  if validate_tunnel_dns wga 10.8.0.1 10.0.0.2/32; then fail "accepted DNS outside every peer"; fi
  no_peers() { return 1; }
  WG=no_peers
  if validate_tunnel_dns wga 10.0.0.1 10.0.0.2/32; then fail "hid a failing wg show"; fi
) || exit 1

echo "Without strict DNS, a dead tunnel does not block the lookup of its new endpoint"
(
  unset -f resolve_endpoint_host
  eval "$(sed -n '/^resolve_endpoint_host() {$/,/^}$/p' "$work/lib")"
  resolve_host() { [ "$1" = fine.invalid ] && echo 192.0.2.1; }
  resolve_host_via_underlay() { [ "$2" = root ] && echo 192.0.2.77; }
  peer_routes() { printf 'key-a\t%s\n' "$allowed"; }
  WG=peer_routes
  allowed=10.0.0.0/24
  [ "$(resolve_endpoint_host fine.invalid)" = 192.0.2.1 ] || fail "skipped the working system resolver"
  if resolve_endpoint_host moved.invalid; then fail "used a physical fallback for a split tunnel"; fi
  for allowed in '0.0.0.0/0' '::/0' '0.0.0.0/1 128.0.0.0/1' '::/1 8000::/1'; do
    [ "$(resolve_endpoint_host moved.invalid)" = 192.0.2.77 ] || fail "did not ask the physical network under $allowed"
  done
  iface_running() { return 1; }
  if resolve_endpoint_host moved.invalid; then fail "changed routes for a lookup without any tunnel"; fi
) || exit 1

echo "A prefix that already belongs to another tunnel is a conflict, even with our own connected route"
(
  wg_names() { echo 'wga wgb'; }
  WG=wg_names
  ip() {
    case "$*" in
      *' route show '*) printf '%s\n' "$table" ;;
      *' route add '*) echo "$*" >> "$work/local-route-actions" ;;
      *' route del '*) echo "$*" >> "$work/local-route-actions" ;;
      *) fail "changed routes: $*" ;;
    esac
  }
  ours='10.0.0.0/24 dev wgb proto kernel scope link src 10.0.0.3'
  theirs='10.0.0.0/24 dev wga proto kernel scope link src 10.0.0.2'
  wlan='10.0.0.0/24 dev wlan0 proto kernel scope link src 10.0.0.9'
  table=$ours
  add_allowed_ip_route 4 10.0.0.0/24 wgb || fail "refused the tunnel's own connected route"
  table="$theirs
$ours"
  if add_allowed_ip_route 4 10.0.0.0/24 wgb; then fail "accepted a prefix whose traffic goes to wga"; fi
  case "$route_error" in *'(dev wga)'*) ;; *) fail "names the wrong owner: $route_error" ;; esac
  add_allowed_ip_route 4 10.0.0.0/24 wga || fail "the first tunnel lost its route"
  table="$wlan
$ours"
  add_allowed_ip_route 4 10.0.0.0/24 wgb || fail "the current Wi-Fi blocked an installed route"
  table="10.0.0.0/24 dev wgb proto static
$wlan"
  : > "$work/local-route-actions"
  add_allowed_ip_route 4 10.0.0.0/24 wgb || fail "could not demote a route after Wi-Fi appeared"
  grep -Fxq -- '-4 route add 10.0.0.0/24 dev wgb metric 2000' "$work/local-route-actions" ||
    fail "did not install the local-network fallback: $(cat "$work/local-route-actions")"
  grep -Fxq -- '-4 route del 10.0.0.0/24 dev wgb metric 0' "$work/local-route-actions" ||
    fail "did not remove the winning route: $(cat "$work/local-route-actions")"
  # A second full tunnel is refused, not installed as two more specific halves.
  for table in 'default dev wga scope link' '0.0.0.0/1 dev wga scope link
128.0.0.0/1 dev wga scope link'; do
    all_rows=$table
    for cidr in $(ipv4_default_prefixes wgb); do
      table=$(printf '%s\n' "$all_rows" | grep -e "^$cidr" -e '^default' || :)
      if add_allowed_ip_route 4 "$cidr" wgb; then fail "a second full tunnel took over $cidr"; fi
      table=$all_rows
    done
  done
) || exit 1

echo "A changed MTU is logged with the value from the config"
(
  printf 'Address = 10.0.0.2/32, fd00::2/128\n' > "$wg_data/wgm.conf"
  echo 1200 > "$wg_data/run/mtu.wgm"
  WG=true
  live=1200
  get_underlay_effective_mtu() { echo 1420; }
  ip() { case "$*" in 'link show dev wgm') echo "5: wgm: <UP> mtu $live" ;; *) live=$5 ;; esac; }
  : > "$log_file"
  sync_tunnel_mtu wgm
  grep -q 'adjusted tunnel MTU to 1280 (configured 1200' "$log_file" || fail "raised an MTU silently"
  live=1280
  : > "$log_file"
  sync_tunnel_mtu wgm
  [ ! -s "$log_file" ] || fail "logs an unchanged MTU"
) || exit 1

echo "Stay Awake state of v1.3.0 is released after an upgrade"
(
  touch "$wg_data/stayawake.wakelock" "$wg_data/stayawake.wifi"
  legacy_stay_awake_wakelock_state="$wg_data/stayawake.wakelock"
  legacy_stay_awake_wifi_state="$wg_data/stayawake.wifi"
  cmd() { echo "$*" >> "$work/wifi-calls"; }
  release_stay_awake_runtime
  grep -qx 'wifi force-hi-perf-mode disabled' "$work/wifi-calls" || fail "left Wi-Fi in high-performance mode"
  [ ! -e "$wg_data/stayawake.wakelock" ] && [ ! -e "$wg_data/stayawake.wifi" ] || fail "kept the old state files"
  stay_awake_wakelock_state="$wg_data/run/stayawake.wakelock"
  stay_awake_wifi_state="$wg_data/run/stayawake.wifi"
  set_stay_awake 1 wifi
  set_stay_awake 0 wakelock
  touch "$stay_awake_wakelock_state" "$stay_awake_wifi_state"
  release_stay_awake_runtime
  [ "$(cat "$wg_data/stayawake.wifi")" = STAY_AWAKE=1 ] || fail "removed wifi preference"
  [ "$(cat "$wg_data/stayawake.wakelock")" = STAY_AWAKE=0 ] || fail "removed wakelock preference"
) || exit 1

echo "Resuming Auto-Tunnel distinguishes partial route repair from policy failure"
(
  auto_tunnel_apply() { return "$apply_status"; }
  any_running() { return 0; }
  repair_endpoint_routes() { dispatch_tunnel_operation repair "$1" 0; }
  repair_endpoint_routes_locked() { return 3; }
  apply_stay_awake_runtime() { :; }
  update_desc() { :; }
  auto_tunnel_ensure_daemon() { :; }
  notif_ensure_daemon() { :; }
  apply_status=0
  auto_tunnel_resume wga
  [ "$?" = 3 ] || fail "converted partial route repair to failure"
  apply_status=1
  auto_tunnel_resume wga
  [ "$?" = 1 ] || fail "lost the failure to apply rules"
) || exit 1

echo "Repairing or re-resolving a stopped tunnel by name is an error"
(
  load_status_strings() { :; }
  msg_iface_not_up=' is not up'
  iface_running() { [ "$1" = wga ]; }
  require_iface_up wga && require_iface_up '' || fail "refused a running tunnel"
  if require_iface_up wgb 2>"$work/refused"; then fail "accepted a stopped tunnel"; fi
  grep -qx 'wgb is not up' "$work/refused" || fail "did not say why"
) || exit 1

echo "MSS clamping is one transaction and repairs a damaged chain"
for tool in iptables ip6tables iptables-restore ip6tables-restore; do
  cp "$repo_dir/tests/helpers/mock-xtables.py" "$work/bin/$tool"
  chmod 755 "$work/bin/$tool"
done
PATH="$work/bin:$PATH"
printf 'POSTROUTING -j OEM\n' > "$WGKSU_TEST_STATE/ipt4.mangle"
printf 'OEM\n' > "$WGKSU_TEST_STATE/ipt4.mangle.chains"
clamped='WGKSU_MSS -o wga -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu'
sync_mss_clamping || fail "could not install MSS clamping"
for f in 4 6; do
  [ "$(head -n 1 "$WGKSU_TEST_STATE/ipt$f.mangle")" = 'POSTROUTING -j WGKSU_MSS' ] || fail "IPv$f MSS hook is not first"
  grep -Fxq -- "$clamped" "$WGKSU_TEST_STATE/ipt$f.mangle" || fail "IPv$f MSS rule is missing"
done
: > "$WGKSU_TEST_STATE/ipt.log"
sync_mss_clamping
if grep -v -- ' -S' "$WGKSU_TEST_STATE/ipt.log"; then fail "rewrote healthy MSS rules"; fi
# An empty chain is what an interrupted rebuild used to leave behind.
sed -i '/^WGKSU_MSS /d' "$WGKSU_TEST_STATE/ipt4.mangle"
cp "$WGKSU_TEST_STATE/ipt4.mangle" "$work/damaged"
printf 'A WGKSU_MSS -o wgb' > "$WGKSU_TEST_STATE/reject-ipt"
if sync_mss_clamping; then fail "hid a failed MSS update"; fi
cmp -s "$work/damaged" "$WGKSU_TEST_STATE/ipt4.mangle" || fail "a failed MSS update was applied in part"
grep -q 'failed to update IPv4 TCP MSS clamping' "$log_file" || fail "a failed MSS update was not logged"
rm "$WGKSU_TEST_STATE/reject-ipt"
sync_mss_clamping || fail "MSS repair failed"
grep -Fxq -- "$clamped" "$WGKSU_TEST_STATE/ipt4.mangle" || fail "MSS chain stayed empty"
iface_running() { return 1; }
sync_mss_clamping
[ "$(cat "$WGKSU_TEST_STATE/ipt4.mangle")" = 'POSTROUTING -j OEM' ] || fail "MSS cleanup changed other rules"

echo "settings, Wi-Fi parsing, re-resolve and MSS tests passed"
