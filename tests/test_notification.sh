#!/bin/sh
# shellcheck disable=SC2030,SC2031 # Boot replay fixture isolates PATH from daemon tests.

set -eu
WGKSU_TEST_LOCALE=zh-CN
export WGKSU_TEST_LOCALE

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
test_tmp=$(mktemp -d)
test_data="$test_tmp/data"
test_module="$test_tmp/modules/WireGuard-KSU"
test_bin="$test_tmp/bin"
test_state="$test_tmp/state"
test_notif_dir="$test_tmp/app_files"
test_wgksu="$test_tmp/wgksu"
test_shell=${WGKSU_TEST_SHELL:-sh}
notif_daemon_pid=""

cleanup() {
  if [ -f "$test_state/inotify.pid" ]; then
    kill "$(cat "$test_state/inotify.pid")" 2>/dev/null || true
  fi
  if [ -n "$notif_daemon_pid" ]; then
    kill "$notif_daemon_pid" 2>/dev/null || true
    wait "$notif_daemon_pid" 2>/dev/null || true
  fi
  rm -rf "$test_tmp"
}
trap cleanup 0 1 2 15

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$test_data/run" "$test_module/companion" "$test_bin" "$test_state/ifaces" "$test_notif_dir"
cp -R "$repo_dir/translations" "$test_module/"
# The APK is built at package time, not committed. A nonempty fixture is
# sufficient here because these shell tests validate install/update plumbing.
printf 'test companion APK fixture\n' > "$test_module/companion/wgksu-status.apk"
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
      for f in "$state/ifaces"/*.up; do [ -f "$f" ] && basename "$f" .up; done
      exit 0
    fi
    case "${2:-}" in
      allowed-ips) printf 'pub0\t0.0.0.0/0 ::/0\n' ;;
      endpoints) printf 'pub0\t198.51.100.10:51820\n' ;;
    esac
    ;;
esac
EOF
chmod 755 "$test_data/wg"

cat > "$test_bin/ip" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
family=4
case "${1:-}" in
  -4) family=4; shift ;;
  -6) family=6; shift ;;
  -o)
    [ "${2:-} ${3:-}" = 'link show' ] || exit 1
    printf '1: lo: <LOOPBACK,UP> mtu 65536\n'
    [ ! -f "$state/ifaces/wg0.up" ] || printf '10: wg0: <UP> mtu 1420\n'
    exit 0
    ;;
esac
obj="${1:-}"; shift || true
case "$obj" in
  link)
    act="${1:-}"; shift || true
    case "$act" in
      show)
        [ -f "$state/ifaces/$1.exists" ] || exit 1
        mtu=$(cat "$state/ifaces/$1.mtu" 2>/dev/null || echo 1420)
        printf '10: %s: <UP> mtu %s\n' "$1" "$mtu"
        ;;
      add) : > "$state/ifaces/$1.exists" ;;
      set)
        iface="$1"; shift || true
        case "${1:-}" in
          up) : > "$state/ifaces/$iface.up" ;;
          down) rm -f "$state/ifaces/$iface.up" ;;
          mtu) printf '%s\n' "${2:-1420}" > "$state/ifaces/$iface.mtu" ;;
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
        cat "$state/ifaces/$iface.addr${family}" 2>/dev/null || true
        ;;
    esac
    ;;
  route)
    act="${1:-}"; shift || true
    mf="$state/routes${family}.main"
    case "$act" in
      show)
        if [ "$family" = "6" ] && [ "${1:-}" = "table" ] && [ "${2:-}" = "main" ] &&
            [ "${3:-}" = "::/0" ]; then
          # The Android net table must not contribute entries to main.
          grep -E '^(default|::/0) ' "$mf" 2>/dev/null || true
          exit 0
        elif [ "${1:-}" = "table" ] && [ "${2:-}" = "wlan0" ]; then
          # Android removes the Wi-Fi network table once mobile data takes over.
          [ "$(cat "$state/transport" 2>/dev/null)" != mobile ] || exit 0
          [ "$family" = "4" ] && printf 'default via 192.168.1.1 dev wlan0\n'
          [ "$family" = "6" ] && cat "$state/routes6.1017"
        elif [ "${1:-}" = "table" ] && [ "${2:-}" = "rmnet1" ]; then
          [ "$family" = "4" ] && printf 'default via 10.64.0.1 dev rmnet1\n'
        elif [ "${1:-}" = "table" ] && [ "${2:-}" = "main" ]; then
          shift 2
          [ -f "$mf" ] || exit 0
          if [ -n "${1:-}" ]; then
            grep -E "^(${1}|${1%/*}) " "$mf" || true
          else
            cat "$mf"
          fi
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
    case "$act" in
      show)
        printf '0:\tfrom all lookup local\n'
        table=wlan0
        [ "$(cat "$state/transport" 2>/dev/null)" != mobile ] || table=rmnet1
        printf '22000:\tfrom all fwmark 0x0/0xffff iif lo lookup %s\n' "$table"
        ;;
    esac
    ;;
esac
EOF

cat > "$test_bin/pm" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
printf 'pm %s\n' "$*" >> "$state/pm.log"
case "$1" in
  path)
    if [ "${2:-}" = "--user" ]; then
      [ "$3" = 0 ] || exit 1
      shift 2
    fi
    case "$2" in
      me.weishu.kernelsu) [ "${WGKSU_TEST_PM_HIDE_MANAGER:-0}" != 1 ] || exit 1; echo "package:/data/app/me.weishu.kernelsu/base.apk"; exit 0 ;;
      com.wireguard.ksu.status) [ -f "$state/legacy-companion.installed" ] && echo "package:/data/app/com.wireguard.ksu.status/base.apk" && exit 0; exit 1 ;;
      io.github.pengdingkang.wgstatus) [ -f "$state/companion.installed" ] && echo "package:$state/installed.apk" && exit 0; exit 1 ;;
      *) exit 1 ;;
    esac
    ;;
  install-existing)
    if [ "${2:-}" = --user ] && [ "${3:-}" = 0 ] &&
        [ "${4:-}" = io.github.pengdingkang.wgstatus ] &&
        [ -f "$state/companion.apk-present" ]; then
      : > "$state/companion.installed"
      exit 0
    fi
    exit 1
    ;;
  install)
    [ ! -f "$state/pm-unavailable" ] || exit 1
    if [ -f "$state/slow-install" ]; then
      : > "$state/install-started"
      sleep 2
    fi
    # The last argument is the APK. A pre-rename payload installs successfully
    # but provides only the legacy package, like it does on a device.
    for apk do :; done
    if grep -q 'legacy companion' "$apk" 2>/dev/null; then
      : > "$state/legacy-companion.installed"
      rm -f "$state/companion.installed" "$state/companion.apk-present" "$state/installed.apk"
    else
      : > "$state/companion.apk-present"
      cp "$apk" "$state/installed.apk"
      : > "$state/companion.installed"
    fi
    exit 0
    ;;
  uninstall)
    if [ "${2:-}" = --user ] && [ "${3:-}" = 0 ]; then
      [ "${4:-}" != io.github.pengdingkang.wgstatus ] || rm -f "$state/companion.installed"
    elif [ "${2:-}" = io.github.pengdingkang.wgstatus ]; then
      rm -f "$state/companion.installed" "$state/companion.apk-present" "$state/installed.apk"
    elif [ "${2:-}" = com.wireguard.ksu.status ]; then
      rm -f "$state/legacy-companion.installed"
    fi
    exit 0
    ;;
  grant) exit 0 ;;
esac
EOF

cat > "$test_bin/am" <<'EOF'
#!/bin/sh
if [ "${1:-}" = start ]; then
  printf '%s\t%s\n' "$(readlink /proc/$$/fd/0)" "$*" >> "$WGKSU_TEST_STATE/am-stdin.log"
fi
printf 'am %s\n' "$*" >> "$WGKSU_TEST_STATE/am.log"
if [ "${1:-}" = broadcast ]; then
  if [ -f "$WGKSU_TEST_STATE/no-ack" ]; then echo 'Broadcast completed: result=0'
  elif [ -f "$WGKSU_TEST_STATE/channel-blocked" ]; then
    case " $* " in
      *" --es result_protocol 2 "*) echo 'Broadcast completed: result=7137' ;;
      *) echo 'Broadcast completed: result=7136' ;;
    esac
  elif [ -f "$WGKSU_TEST_STATE/blocked" ]; then
    # The companion reports a revoked permission until it is granted again,
    # or permanently when the user blocked it in system settings.
    if [ -f "$WGKSU_TEST_STATE/blocked-by-user" ] || ! grep -q '^pm grant' "$WGKSU_TEST_STATE/pm.log" 2>/dev/null; then
      echo 'Broadcast completed: result=7136'
    else
      echo 'Broadcast completed: result=7135'
    fi
  else echo 'Broadcast completed: result=7135'; fi
  exit 0
fi
if [ "${WGKSU_TEST_CUSTOM_MANAGER:-0}" = 1 ] && [ "${1:-}" = start ]; then
  case " $* " in
    *" -n org.hidden.control/.ui.custom.WebUIActivity "*) exit 0 ;;
    *) echo "SecurityException: Permission Denial: not exported" >&2; exit 0 ;;
  esac
fi
case " $* " in
  *" --activity-new-task "*)
    echo "java.lang.IllegalArgumentException: Unknown option: --activity-new-task" >&2
    exit 1
    ;;
esac
if [ "${WGKSU_TEST_FAIL_ALL_COMP:-0}" = "1" ] && [ "${1:-}" = "start" ]; then
  case " $* " in
    *" -n "*)
      echo "SecurityException: Permission Denial: not exported" >&2
      exit 0
      ;;
  esac
fi
if [ "${WGKSU_TEST_FAIL_FIRST_AM:-0}" = "1" ] && [ "${1:-}" = "start" ]; then
  case " $* " in
    *" me.weishu.kernelsu/.ui.webui.WebUIActivity "*)
      echo "Error type 3: Activity class {me.weishu.kernelsu/me.weishu.kernelsu.ui.webui.WebUIActivity} does not exist." >&2
      exit 0
      ;;
  esac
fi
exit 0
EOF

cat > "$test_bin/appops" <<'EOF'
#!/bin/sh
printf 'appops %s\n' "$*" >> "$WGKSU_TEST_STATE/appops.log"
exit 0
EOF

cat > "$test_bin/cmd" <<'EOF'
#!/bin/sh
if [ "${WGKSU_TEST_CUSTOM_MANAGER:-0}" = 1 ] && [ "$1" = package ] && [ "$2" = query-activities ]; then
  printf '    org.hidden.control/.MainActivity\n'
  exit 0
fi
if [ "$1" = "wifi" ] && [ "$2" = "status" ]; then
  printf 'Wifi is enabled\nWifi is connected to "%s"\n' "${WGKSU_TEST_WIFI_SSID:-Coffee_Guest}"
fi
EOF

cat > "$test_bin/dumpsys" <<'EOF'
#!/bin/sh
case "$1" in
  connectivity)
    printf 'connectivity\n' >> "$WGKSU_TEST_STATE/dumpsys.log"
    case "$(cat "$WGKSU_TEST_STATE/transport" 2>/dev/null || echo wifi)" in
      wifi)
        printf 'Active default network: 100\n'
        printf 'NetworkAgentInfo{network{100} ni{[type: WIFI[], state: CONNECTED/CONNECTED]} lastValidated 100 lp{InterfaceName: wlan0} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN&VALIDATED ]}}\n'
        ;;
      mobile)
        printf 'Active default network: 101\n'
        printf 'NetworkAgentInfo{network{101} ni{MOBILE[LTE] CONNECTED} lp{InterfaceName: rmnet1} nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_VPN&VALIDATED ]}}\n'
        ;;
      none) printf 'Active default network: none\n' ;;
    esac
    ;;
  dnsresolver) exec "$(dirname "$0")/render-resolver" ;;
  package)
    if [ "${2:-}" = io.github.pengdingkang.wgstatus ]; then
      echo permission >> "$WGKSU_TEST_STATE/permission-checks"
      if [ -f "$WGKSU_TEST_STATE/permission-user-set" ]; then
        printf 'android.permission.POST_NOTIFICATIONS: granted=false, flags=[ USER_SET|USER_FIXED ]\n'
      else
        printf 'android.permission.POST_NOTIFICATIONS: granted=false, flags=[]\n'
      fi
    elif [ "${2:-}" = "me.weishu.kernelsu" ]; then
      printf '  Activity Resolver Table:\n    me.weishu.kernelsu/.ui.custom.WebUIActivity filter 1234\n'
    elif [ "${WGKSU_TEST_CUSTOM_MANAGER:-0}" = 1 ] && [ "${2:-}" = org.hidden.control ]; then
      printf '  Activity Resolver Table:\n    org.hidden.control/.ui.custom.WebUIActivity filter 5678\n'
    fi
    ;;
  deviceidle) : ;;
esac
EOF



for bin in iptables ip6tables iptables-restore ip6tables-restore; do
  cp "$repo_dir/tests/helpers/mock-xtables.py" "$test_bin/$bin"
done

cp "$repo_dir/tests/helpers/mock-resolver.py" "$test_bin/service"
cp "$repo_dir/tests/helpers/render-resolver.py" "$test_bin/render-resolver"
cp "$repo_dir/tests/helpers/mock-settings" "$test_bin/settings"

chmod 755 "$test_bin/"*

mkdir "$test_tmp/system"
cp "$test_bin/ip" "$test_tmp/system/ip"
sed -e "s|^wg_data=.*|wg_data=\"$test_data\"|" \
    -e "s|^wg_module=.*|wg_module=\"$test_module\"|" \
    -e "s|/system/bin/ip|$test_tmp/system/ip|g" \
    -e "s|busybox=\"busybox\"|busybox=\"$test_bin/busybox\"|" \
    "$repo_dir/wgksu" > "$test_wgksu"
chmod 755 "$test_wgksu"

run_wgksu() {
  PATH="$test_bin:$PATH" \
    WGKSU_SELF="$test_wgksu" \
    WGKSU_NO_DAEMON=1 \
    WGKSU_NOTIF_DIR="$test_notif_dir" \
    WGKSU_TEST_STATE="$test_state" \
    WGKSU_TEST_LOCALE=zh-CN \
    WGKSU_TEST_WIFI_SSID="${WGKSU_TEST_WIFI_SSID:-Coffee_Guest}" \
    "$test_shell" "$test_wgksu" "$@"
}

cat > "$test_state/dumpsys.dnsresolver" <<'DNS'
NetId: 100
  No DNS servers defined
  Interface names: [wlan0]
NetId: 101
  No DNS servers defined
  Interface names: [rmnet1]
DNS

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

# Model Android's existing underlay default route; full-tunnel AllowedIPs must
# be represented by split /1 routes rather than replacing that route.
printf 'default via 192.168.1.1 dev wlan0\n' > "$test_state/routes4.main"
printf 'default via fe80::1 dev wlan0\n' > "$test_state/routes6.1017"

# A separate invocation keeps the initial state and the conflict rollback
# independent of the long notification installation/daemon scenarios below.
if [ "${1:-}" = --startup ]; then
  echo "Notification START with inherited standalone ash and a shadowing ip applet"
  # In the managers' BusyBox, an unqualified ip gives this same misleading
  # IPv6 result for table main. Other calls still use the normal command fake.
  cat > "$test_bin/ip" <<'EOF'
#!/bin/sh
if [ "$*" = '-6 route show table main ::/0' ]; then
  cat "$WGKSU_TEST_STATE/routes6.1017"
  exit 0
fi
exec "$WGKSU_TEST_STATE/../system/ip" "$@"
EOF
  export ASH_STANDALONE=1 WGKSU_TEST_TUNNEL_ENV="$test_state/tunnel-env"
  apk="$test_module/companion/wgksu-status.apk"
  # Any app could own the package name. Only the APK installed by this module
  # may request something, and only while notifications are enabled.
  : > "$test_state/companion.installed"
  sha256sum "$apk" | cut -d' ' -f1 > "$test_data/.companion_ver"
  for refused in disabled foreign unknown; do
    printf 'NOTIFICATION_ENABLED=1\n' > "$test_data/notification"
    cp "$apk" "$test_state/installed.apk"
    case "$refused" in
      disabled) printf 'NOTIFICATION_ENABLED=0\n' > "$test_data/notification" ;;
      foreign) printf 'somebody else\n' > "$test_state/installed.apk" ;;
      unknown) mv "$test_data/.companion_ver" "$test_tmp/companion_ver" ;;
    esac
    printf 'start\n' > "$test_notif_dir/action.req"
    run_wgksu notif-handle
    [ ! -e "$test_state/ifaces/wg0.exists" ] || fail "obeyed a request while the companion was $refused"
    [ "$refused" != unknown ] || mv "$test_tmp/companion_ver" "$test_data/.companion_ver"
  done
  printf 'NOTIFICATION_ENABLED=1\n' > "$test_data/notification"
  cp "$apk" "$test_state/installed.apk"
  : > "$test_data/error.log"
  printf 'start\n' > "$test_notif_dir/action.req"
  run_wgksu notif-handle
  [ ! -e "$test_notif_dir/action.req" ] || fail "start request was not consumed"
  [ -f "$test_state/ifaces/wg0.up" ] || fail "notification failed to start wg0: $(cat "$test_data/error.log")"
  grep -Fxq '::/0 dev wg0 metric 50' "$test_state/routes6.main" || fail "IPv6 default missing"
  grep -q -- '--es state running.*--es iface wg0' "$test_state/am.log" || fail "missing running state"
  ! grep -q 'failed at AllowedIPs' "$test_data/error.log" || fail "false AllowedIPs rollback"
  [ "$(cat "$WGKSU_TEST_TUNNEL_ENV")" = unset ] || fail "busybox sh inherited ASH_STANDALONE"

  echo "Notification START reports an incomplete repair without stopping a live tunnel"
  cp "$test_state/routes6.1017" "$test_state/routes6.main"
  : > "$test_state/am.log"
  printf 'start\n' > "$test_notif_dir/action.req"
  run_wgksu notif-handle
  [ -f "$test_state/ifaces/wg0.up" ] || fail "repair failure stopped a running link"
  grep -q -- '--es state running.*--es toast 隧道仍在运行，部分路由未恢复' "$test_state/am.log" ||
    fail "notification omitted live state or repair diagnostic: $(cat "$test_state/am.log")"

  echo "Notification START rolls back on a real IPv6 main-table conflict"
  run_wgksu stop wg0 >/dev/null
  [ ! -e "$test_state/ifaces/wg0.exists" ] || fail "failed to reset wg0"
  cp "$test_state/routes6.1017" "$test_state/routes6.main"
  : > "$test_state/am.log"
  : > "$test_data/error.log"
  printf 'start\n' > "$test_notif_dir/action.req"
  run_wgksu notif-handle
  [ ! -e "$test_notif_dir/action.req" ] || fail "second start request was not consumed"
  [ ! -e "$test_state/ifaces/wg0.exists" ] || fail "conflicting tunnel was not rolled back"
  grep -Fq 'refusing to replace existing IPv6 route for AllowedIPs ::/0' "$test_data/error.log" ||
    fail "did not protect the real IPv6 route"
  grep -Fq 'startup failed at AllowedIPs; rolling back interface' "$test_data/error.log" ||
    fail "missing rollback diagnostic"
  cmp -s "$test_state/routes6.1017" "$test_state/routes6.main" || fail "external default was changed"
  ! grep -q -- '--es state running' "$test_state/am.log" || fail "published a failed start"
  echo "notification startup regressions passed"
  exit 0
fi

echo "1. Starting wg0 auto-installs companion APK, grants POST_NOTIFICATIONS, and broadcasts running state"
printf 'STRICT_DNS=1\n' > "$test_data/strictdns.wg0"
run_wgksu start wg0 >/dev/null
[ "$(run_wgksu notification status)" = "0" ] || fail "notifications should default to disabled"
[ ! -f "$test_state/companion.installed" ] || fail "default-disabled notifications installed companion"
if run_wgksu notification enable 2>"$test_tmp/enable-error"; then fail "enabled buttons without a listener"; fi
grep -q inotifyd "$test_tmp/enable-error" || fail "missing listener was not explained"
[ "$(run_wgksu notification status)" = 0 ] || fail "saved a broken notification setting"
printf '#!/bin/sh\nexit 1\n' > "$test_bin/inotifyd"
chmod 755 "$test_bin/inotifyd"
# A failed installation must not leave a setting that claims to work.
: > "$test_state/pm-unavailable"
if run_wgksu notification enable 2>"$test_tmp/enable-error"; then fail "enable hid a failed installation"; fi
[ -s "$test_tmp/enable-error" ] || fail "failed enable was not explained"
[ "$(run_wgksu notification status)" = 0 ] || fail "notifications were enabled without a companion"
rm "$test_state/pm-unavailable"
run_wgksu notification enable
grep -q 'pm install -r -g .*wgksu-status.apk' "$test_state/pm.log" || fail "companion APK was not auto-installed"
grep -q 'pm grant io.github.pengdingkang.wgstatus android.permission.POST_NOTIFICATIONS' "$test_state/pm.log" || fail "POST_NOTIFICATIONS not granted"
grep -q 'io.github.pengdingkang.wgstatus.UPDATE.*--es state running.*--es iface wg0.*--es ip4 10.10.10.4.*--es ip6 fd42::2.*--es dns 10.10.10.1' "$test_state/am.log" || fail "missing running notification broadcast: $(cat "$test_state/am.log")"

echo "1a. Concurrent syncs serialize companion installation"
rm -f "$test_state/companion.installed" "$test_state/companion.apk-present" "$test_state/installed.apk" "$test_data/.companion_ver" "$test_state/install-started"
: > "$test_state/pm.log"
: > "$test_state/slow-install"
run_wgksu notification sync >/dev/null &
install_pid=$!
tries=0
while [ ! -f "$test_state/install-started" ]; do
  tries=$((tries + 1))
  [ "$tries" -lt 100 ] || fail "first companion install did not start"
  sleep 0.1
done
run_wgksu notification sync >/dev/null
wait "$install_pid" || fail "first companion install failed"
rm -f "$test_state/slow-install"
run_wgksu notification sync >/dev/null
[ "$(grep -c '^pm install ' "$test_state/pm.log")" = 1 ] || fail "concurrent or repeated sync installed companion more than once"

echo "1a.1. User-0 removal is recovered from PackageManager even while split APK files remain"
rm -f "$test_state/companion.installed"
install_count_before=$(grep -c '^pm install ' "$test_state/pm.log")
run_wgksu notification sync >/dev/null
[ -f "$test_state/companion.installed" ] || fail "existing companion was not restored for user 0"
grep -q '^pm install-existing --user 0 io.github.pengdingkang.wgstatus$' "$test_state/pm.log" || fail "missing pm install-existing recovery"
[ "$(grep -c '^pm install ' "$test_state/pm.log")" = "$install_count_before" ] || fail "per-user recovery unnecessarily reinstalled the APK"

echo "1b. Companion updates with the same APK length are detected by content"
install_count=$(grep -c '^pm install ' "$test_state/pm.log")
apk_size=$(wc -c < "$test_module/companion/wgksu-status.apk")
printf 'Q' | dd of="$test_module/companion/wgksu-status.apk" bs=1 count=1 conv=notrunc 2>/dev/null
[ "$(wc -c < "$test_module/companion/wgksu-status.apk")" = "$apk_size" ] || fail "APK fixture length changed"
run_wgksu notification sync
[ "$(grep -c '^pm install ' "$test_state/pm.log")" -gt "$install_count" ] || fail "same-length companion update was skipped"

echo "1c. Same status across reboot: wait for unlock and retry dropped broadcasts until acknowledged"
(
  export WGKSU_TEST_STATE="$test_state" WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$test_notif_dir"
  PATH="$test_bin:$PATH"
  export PATH
  export busybox="$test_bin/busybox"
  awk '$0=="case \"$1\" in" {exit} {print}' "$test_wgksu" > "$test_tmp/notif-lib"
  export WGKSU_SELF="$test_wgksu"
  # shellcheck disable=SC1091
  . "$test_tmp/notif-lib"
  # Keep the payload identical throughout this test; exercise actual boot
  # cache, ordered-broadcast and backoff code with deterministic services.
  # shellcheck disable=SC2317,SC2329
  load_status_strings() { export status_locale=zh; }
  # shellcheck disable=SC2317,SC2329,SC2034
  detect_network_state() { net_transport=mobile; net_sim_slot=unknown; }
  # shellcheck disable=SC2317,SC2329
  primary_iface_name() { echo wg0; }
  # shellcheck disable=SC2317,SC2329
  iface_running() { return 1; }
  # shellcheck disable=SC2317,SC2329
  get_notif_block_label() { :; }
  # shellcheck disable=SC2317,SC2329
  getprop() { [ "$1" != sys.user.0.ce_available ] || echo "$ce"; }
  ce=true
  sync_status_notification "" initial
  notif_state_file="$test_data/.notification_state"
  sed '1s/.*/previous-boot/' "$notif_state_file" > "$test_tmp/old-state"
  cp "$test_tmp/old-state" "$notif_state_file"
  : > "$test_state/am.log"
  # shellcheck disable=SC2317,SC2329
  cmd() { echo RUNNING_UNLOCKING; }
  for ce in false:10 0:20 false:40 false:60 false:60 unknown:60; do
    expected_ce_wait=${ce#*:}
    ce=${ce%:*}
    notif_retry_seconds=0
    notif_delivered=1
    sync_status_notification "" changed
    [ "$notif_retry_seconds:$notif_delivered" = "$expected_ce_wait:0" ] || fail "unexpected locked CE retry"
    [ "${notif_skip:-0}:${notif_backoff:-0}" = 0:0 ] || fail "locked CE consumed a delivery retry"
  done
  [ ! -s "$test_state/am.log" ] || fail "UPDATE sent before unlock"
  ce=true
  : > "$test_state/no-ack"
  sync_status_notification "" changed
  [ "$(wc -l < "$test_state/am.log")" = 1 ] || fail "first unlocked tick did not broadcast"
  turn=1
  while [ "$(wc -l < "$test_state/am.log")" -lt 7 ]; do
    turn=$((turn+1)); [ "$turn" -lt 100 ] || fail "gave up retrying unchanged state"
    sync_status_notification "" changed
  done
  [ "$turn" -gt 7 ] || fail "missing backoff on lost deliveries"
  cmp -s "$test_tmp/old-state" "$notif_state_file" || fail "cached result=0 as delivered"
  rm "$test_state/no-ack"
  while cmp -s "$test_tmp/old-state" "$notif_state_file"; do
    turn=$((turn+1)); [ "$turn" -lt 130 ] || fail "did not retry after service recovered"
    sync_status_notification "" changed
  done
  [ "$(wc -l < "$test_state/am.log")" = 8 ] || fail "wrong number of actual deliveries"
  sync_status_notification "" changed
  [ "$(wc -l < "$test_state/am.log")" = 8 ] || fail "duplicate replay after ACK"
)

echo "1c.1. A live worker retries a staged update despite an old ACK, without downgrading"
(
  export WGKSU_TEST_STATE="$test_state" WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$test_notif_dir"
  export WGKSU_SELF="$test_wgksu" busybox="$test_bin/busybox"
  PATH="$test_bin:$PATH"
  export PATH
  # shellcheck disable=SC1091
  . "$test_tmp/notif-lib"
  # shellcheck disable=SC2317,SC2329
  getprop() { [ "$1" != sys.user.0.ce_available ] || echo true; }
  sync_status_notification "" initial
  [ -s "$notif_state_file" ] || fail "missing old notification ACK"
  pending="$test_data/.companion_pending.apk"
  active="$test_module/companion/wgksu-status.apk"
  printf 'new module payload\n' > "$pending"
  new_stamp=$(companion_apk_stamp "$pending")
  : > "$test_state/pm.log"
  : > "$test_state/pm-unavailable"
  notif_companion_ready=0
  notif_delivered=0
  sync_status_notification "" changed
  [ "$notif_companion_ready:$notif_delivered" = 0:0 ] || fail "old ACK masked the staged upgrade"
  # shellcheck disable=SC2154 # Set by the sourced wgksu library.
  [ -s "$notif_install_retry_file" ] || fail "failed install was not scheduled for retry"
  rm -f "$test_state/pm-unavailable"
  sync_status_notification "" changed
  [ "$notif_companion_ready" = 0 ] || fail "ignored install retry deadline"
  printf '%s 0\n' "$new_stamp" > "$notif_install_retry_file"
  retries=0
  while [ "$notif_companion_ready" != 1 ]; do
    retries=$((retries + 1)); [ "$retries" -le 10 ] || fail "same worker never retried installation"
    sync_status_notification "" changed
  done
  [ "$(cat "$test_data/.companion_ver")" = "$new_stamp" ] || fail "worker installed the wrong APK"
  [ -f "$pending" ] || fail "pending APK discarded before activation"
  [ ! -e "$notif_install_retry_file" ] || fail "successful retry retained deadline"
  run_wgksu notification sync
  if grep '^pm install ' "$test_state/pm.log" | grep -vF "$pending"; then
    fail "worker selected the old active APK before activation"
  fi
  cp "$pending" "$active"
  run_wgksu notification sync
  [ ! -e "$pending" ] || fail "pending APK retained after activation"
  [ "$(grep -c '^pm install ' "$test_state/pm.log")" = 3 ] || fail "unexpected extra installs"
)

echo "1d. An APK without the receiver package is throttled and never recorded as installed"
cp "$test_module/companion/wgksu-status.apk" "$test_tmp/module-apk.bak"
printf 'legacy companion APK fixture\n' > "$test_module/companion/wgksu-status.apk"
rm -f "$test_state/companion.installed" "$test_state/companion.apk-present" "$test_state/installed.apk" "$test_data/.companion_ver"
: > "$test_state/pm.log"
run_wgksu notification sync >/dev/null
[ ! -f "$test_data/.companion_ver" ] || fail "wrong-package APK was recorded as installed"
[ -f "$test_data/.companion_install_retry" ] || fail "wrong-package APK install was not throttled"
run_wgksu notification sync >/dev/null
[ "$(grep -c '^pm install ' "$test_state/pm.log")" = 1 ] || fail "wrong-package APK was reinstalled before the retry delay"
# A module update changes the APK hash and must bypass the throttle at once.
cp "$test_tmp/module-apk.bak" "$test_module/companion/wgksu-status.apk"
run_wgksu notification sync >/dev/null
[ -f "$test_state/companion.installed" ] || fail "companion did not recover after the APK changed"
[ ! -f "$test_data/.companion_install_retry" ] || fail "successful install left the retry throttle behind"

echo "2. Notification one-tap STOP stops wg0 and updates notification to stopped"
: > "$test_state/am.log"
printf 'stop\n' > "$test_notif_dir/action.req"
run_wgksu notif-handle
[ ! -f "$test_state/ifaces/wg0.up" ] || fail "one-tap stop did not stop wg0"
grep -q 'io.github.pengdingkang.wgstatus.UPDATE.*--es state stopped' "$test_state/am.log" || fail "missing stopped broadcast after one-tap stop"

echo "3. Notification one-tap START on blacklisted Wi-Fi refuses start and sends Toast explanation"
cat > "$test_data/autotunnel.wg0" <<'EOF'
AUTOTUNNEL_ENABLED=1
WIFI_MODE=exclude
MOBILE_SIM1=on
MOBILE_SIM2=off
EOF
printf 'Home_5G\n' > "$test_data/autotunnel.wg0.ssids"
: > "$test_state/am.log"
printf 'start\n' > "$test_notif_dir/action.req"
WGKSU_TEST_WIFI_SSID="Home_5G" run_wgksu notif-handle
[ ! -f "$test_state/ifaces/wg0.up" ] || fail "one-tap start bypassed Wi-Fi blacklist!"
grep -q -- '--es toast .*已拒绝启动' "$test_state/am.log" || fail "missing refusal toast in broadcast: $(cat "$test_state/am.log")"

echo "3b. Notification one-tap STOP with Auto-Tunnel sets paused state, and RESUME-AUTO clears pause & resumes"
# This tunnel is not running: Stop must not pause its Auto-Tunnel rules.
sed 's/10\.10\.10\.4/10.20.20.4/; s/fd42::2/fd43::2/' "$test_data/wg0.conf" > "$test_data/wg9.conf"
cp "$test_data/autotunnel.wg0" "$test_data/autotunnel.wg9"
printf 'Coffee_Guest\n' > "$test_data/autotunnel.wg9.ssids"
WGKSU_TEST_WIFI_SSID="Coffee_Guest" run_wgksu start wg0 >/dev/null
: > "$test_state/am.log"
printf 'stop\n' > "$test_notif_dir/action.req"
WGKSU_TEST_WIFI_SSID="Coffee_Guest" run_wgksu notif-handle
[ ! -f "$test_state/ifaces/wg0.up" ] || fail "notification stop did not stop wg0"
[ -f "$test_data/run/manual_pause.wg0" ] || fail "notification stop did not set manual_pause.wg0"
[ ! -e "$test_data/run/manual_pause.wg9" ] || fail "notification stop paused a tunnel that was not running"
rm "$test_data/wg9.conf" "$test_data/autotunnel.wg9" "$test_data/autotunnel.wg9.ssids"
grep -q 'io.github.pengdingkang.wgstatus.UPDATE.*--es state paused' "$test_state/am.log" || fail "notification did not broadcast paused state: $(cat "$test_state/am.log")"
: > "$test_state/am.log"
printf 'resume-auto\n' > "$test_notif_dir/action.req"
WGKSU_TEST_WIFI_SSID="Home_5G" run_wgksu notif-handle
[ ! -f "$test_data/run/manual_pause.wg0" ] || fail "notification resume-auto did not clear manual_pause.wg0"
grep -q -- '--es toast 已恢复网络自动启停' "$test_state/am.log" || fail "missing resume toast: $(cat "$test_state/am.log")"

echo "4. Notification one-tap OPEN-PANEL launches KernelSU WebUIActivity directly with module ID"
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
run_wgksu notif-handle
grep -q 'am start --user 0 -n me.weishu.kernelsu/.ui.webui.WebUIActivity -d ksu://webui?id=WireGuard-KSU --es id WireGuard-KSU' "$test_state/am.log" || fail "open-panel did not launch KernelSU WebUIActivity: $(cat "$test_state/am.log")"

echo "4a. Failure to enumerate the installed manager must not block a working direct WebUI launch"
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_PM_HIDE_MANAGER=1 run_wgksu notif-handle
grep -q 'am start --user 0 -n me.weishu.kernelsu/.ui.webui.WebUIActivity' "$test_state/am.log" ||
  fail "explicit WebUI launch was skipped because package discovery failed"

echo "4b. OPEN-PANEL detects am start Error: (exit 0) and falls back to exact WebUIActivity from dumpsys package"
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_FAIL_FIRST_AM=1 run_wgksu notif-handle
grep -q 'am start --user 0 -n me.weishu.kernelsu/.ui.custom.WebUIActivity' "$test_state/am.log" || fail "open-panel did not fall back to exact dumpsys WebUIActivity: $(cat "$test_state/am.log")"

echo "4c. OPEN-PANEL falls back to KernelSU intent_token ksu://webui deeplink when direct WebUIActivity fails"
mkdir -p "$test_tmp/prefs/me.weishu.kernelsu/shared_prefs"
cat > "$test_tmp/prefs/me.weishu.kernelsu/shared_prefs/settings.xml" <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name="intent_token">deadbeef0123456789</string>
</map>
EOF
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_FAIL_ALL_COMP=1 WGKSU_KSU_PREFS_ROOT="$test_tmp/prefs" run_wgksu notif-handle
grep -q 'am start --user 0 -a android.intent.action.VIEW -d ksu://webui?id=WireGuard-KSU&token=deadbeef0123456789 -p me.weishu.kernelsu' "$test_state/am.log" || fail "open-panel did not fall back to intent_token deeplink: $(cat "$test_state/am.log")"

echo "4d. If all WebUI launches fail, report the failure instead of opening the manager home"
cat > "$test_bin/monkey" <<'EOF'
#!/bin/sh
touch "$WGKSU_TEST_STATE/monkey.called"
EOF
chmod +x "$test_bin/monkey"
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_FAIL_ALL_COMP=1 WGKSU_KSU_PREFS_ROOT="$test_tmp/no-manager-link" run_wgksu notif-handle
[ ! -e "$test_state/monkey.called" ] || fail "manager home launched instead of module WebUI"
grep -q -- '--es toast .*无法打开控制面板' "$test_state/am.log" || fail "missing actionable WebUI failure"
echo "4e. Indented query results discover a custom manager with no known package keyword"
: > "$test_state/am.log"
: > "$test_state/am-stdin.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_CUSTOM_MANAGER=1 WGKSU_KSU_PREFS_ROOT="$test_tmp/no-manager-link" run_wgksu notif-handle
grep -q 'am start --user 0 -n org.hidden.control/.ui.custom.WebUIActivity ' "$test_state/am.log" ||
  fail "indented query-activities output did not discover the custom manager"
grep -q '^/dev/null[[:space:]]start --user 0 -n org.hidden.control/.ui.custom.WebUIActivity ' "$test_state/am-stdin.log" ||
  fail "dynamic manager launch inherited discovery input instead of /dev/null: $(cat "$test_state/am-stdin.log")"
if grep -q -- '--es toast .*无法打开控制面板' "$test_state/am.log"; then
  fail "successful custom manager launch was reported as failed"
fi

echo "5. The supervisor follows handoffs and backs off when no tunnel is running"
rm -f "$test_data/autotunnel.wg0" "$test_data/run/manual_pause.wg0"
printf 'wifi\n' > "$test_state/transport"
run_wgksu start wg0 >/dev/null
tail -n 1 "$test_state/am.log" | grep -q -- '--es state running.*--es net Wi-Fi' ||
  fail "expected Wi-Fi notification before handoff"

# Advance only the supervisor's sleeps. Keep the real CLI, route repair,
# network detection and broadcasts.
supervisor_runner="$test_tmp/test-supervisor"
cat > "$supervisor_runner" <<'EOF'
sup_tick=0
sup_fake_now=1000
date() { echo "$sup_fake_now"; }
# Inspect exactly what was broadcast on this tick before clearing its log.
expect_update() {
  if [ "$1" = unchanged ]; then
    ! grep -q '\.UPDATE ' "$WGKSU_TEST_STATE/am.log" && return 0
  elif [ "$(grep -c '\.UPDATE ' "$WGKSU_TEST_STATE/am.log")" -eq 1 ] &&
      grep -q -- "\.UPDATE .*--es state $1 .*--es net $2" "$WGKSU_TEST_STATE/am.log"; then
    : > "$WGKSU_TEST_STATE/am.log"
    return 0
  fi
  echo "FAIL: supervisor tick $sup_tick expected $*; got: $(cat "$WGKSU_TEST_STATE/am.log")" >&2
  exit 1
}
# Each supervisor wait is one tick, whatever its length: a pending DNS retry
# sets it to the time left. Other sleeps stay real.
supervisor_tick() {
  sup_tick=$((sup_tick + 1))
  printf '%s\n' "$1" >> "$WGKSU_TEST_STATE/sleeps.log"
  sup_fake_now=$((sup_fake_now + $1))
  case "$sup_tick" in
    1)
      # The initial tick only replays the already-delivered running state.
      expect_update unchanged
      printf 'mobile\n' > "$WGKSU_TEST_STATE/transport"
      ;;
    2)
      expect_update running 移动数据
      : > "$WGKSU_TEST_STATE/dumpsys.log"
      ;;
    3|4)
      expect_update unchanged
      if [ "$sup_tick" = 3 ]; then
        [ ! -s "$WGKSU_TEST_STATE/dumpsys.log" ] || { echo 'FAIL: unchanged tick re-queried ConnectivityService' >&2; exit 1; }
        grep -v '198.51.100.10' "$WGKSU_TEST_STATE/routes4.main" > "$WGKSU_TEST_STATE/routes4.tmp" || true
        mv "$WGKSU_TEST_STATE/routes4.tmp" "$WGKSU_TEST_STATE/routes4.main"
      else
        grep -q '198.51.100.10' "$WGKSU_TEST_STATE/routes4.main" || { echo 'FAIL: endpoint route was not repaired immediately' >&2; exit 1; }
        rm -f "$WGKSU_TEST_STATE/ifaces/wg0.up" "$WGKSU_TEST_STATE/ifaces/wg0.exists"
      fi
      ;;
    5)
      expect_update stopped 移动数据
      printf 'wifi\n' > "$WGKSU_TEST_STATE/transport"
      ;;
    6)
      expect_update stopped Wi-Fi
      printf 'none\n' > "$WGKSU_TEST_STATE/transport"
      : > "$WGKSU_TEST_STATE/dumpsys.log"
      ;;
    *)
      # The link disappeared without a stop, so a final short DNS recovery
      # sleep may precede the five-minute notification-only sleeps.
      [ "$sup_tick" -le 10 ] || { echo 'FAIL: idle supervisor never backed off' >&2; exit 1; }
      if [ "${previous_sleep:-}" != 300 ]; then
        expect_update unchanged
      elif [ -z "${sampled_none:-}" ]; then
        expect_update stopped ''
        sampled_none=1
        : > "$WGKSU_TEST_STATE/dumpsys.log"
      else
        expect_update unchanged
        [ -s "$WGKSU_TEST_STATE/dumpsys.log" ] || { echo 'FAIL: slow label refresh did not sample network state' >&2; exit 1; }
        : > "$WGKSU_TEST_STATE/supervisor-complete"
        exit 0
      fi
      ;;
  esac
  previous_sleep=$1
}
EOF
awk '$0 == "case \"$1\" in" { print "supervisor_wait() { supervisor_tick \"$1\"; }" } { print }' "$test_wgksu" >> "$supervisor_runner"
# Keep this virtual-time test's stateful fake wait in the supervisor shell.
# Signal-interrupted sleep behavior is covered by test_reviewer_regressions.sh.
: > "$test_state/sleeps.log"
: > "$test_state/am.log"
PATH="$test_bin:$PATH" \
  WGKSU_SELF="$test_wgksu" \
  WGKSU_NO_DAEMON=1 \
  WGKSU_NOTIF_DIR="$test_notif_dir" \
  WGKSU_TEST_STATE="$test_state" \
  timeout 60 "$test_shell" "$supervisor_runner" auto-tunnel-watch ||
  fail "supervisor did not follow notification state"
[ -f "$test_state/supervisor-complete" ] || fail "supervisor did not complete its checks"
[ "$(sed -n 1p "$test_state/sleeps.log")" = 10 ] || fail "running tunnel was not supervised every 10s"
[ "$(tail -n 1 "$test_state/sleeps.log")" = 300 ] ||
  fail "notification-only supervisor did not back off to 300s: $(cat "$test_state/sleeps.log")"
[ ! -e "$test_data/run/autotunnel.pid" ] || fail "supervisor left its PID file behind"

echo "5.1. Failed status delivery backs off complete sync work and reuses locale"
awk '$0=="case \"$1\" in" {exit} {print}' "$test_wgksu" > "$test_tmp/notif-lib"
cat > "$test_tmp/test-notification-backoff" <<'EOF'
export PATH="$WGKSU_TEST_BIN:$PATH"
export WGKSU_SELF="$WGKSU_TEST_WGKSU" WGKSU_TEST_STATE="$WGKSU_TEST_STATE"
export WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$WGKSU_TEST_NOTIF_DIR"
export busybox="$WGKSU_TEST_BIN/busybox"
. "$WGKSU_TEST_LIB"
supervisor_wait() { sleep "$1"; }
backoff_calls=0
locale_loads=0
backoff_tick=0
backoff_fake_now=1000
date() { echo "$backoff_fake_now"; }
supervisor_has_work() { sup_running=0; sup_autotunnel=1; sup_notif=1; return 0; }
notif_ensure_daemon() { :; }
auto_tunnel_apply_detected() { at_apply_changed=0; return 0; }
get_underlay_signature() { echo stable; }
endpoint_routes_missing() { return 1; }
detect_network_state() { net_transport=wifi; net_wifi_ssid=Coffee; net_sim_slot=unknown; }
load_status_strings() { [ "${status_locale_loaded:-0}" = 1 ] && return; locale_loads=$((locale_loads + 1)); status_locale=zh; status_locale_loaded=1; }
sync_status_notification() {
  backoff_calls=$((backoff_calls + 1))
  notif_delivered=0
  notif_retry_seconds=0
  load_status_strings
}
sleep() {
  backoff_tick=$((backoff_tick + 1))
  backoff_fake_now=$((backoff_fake_now + ${1:-0}))
  case "$backoff_tick:$backoff_calls" in
    1:1|2:2|3:2|4:3|5:3|6:3|7:3|8:4) ;;
    *) echo "FAIL: unexpected retry schedule tick=$backoff_tick syncs=$backoff_calls" >&2; exit 1 ;;
  esac
  if [ "$backoff_tick" = 8 ]; then
    [ "$locale_loads" = 1 ] || { echo "FAIL: locale reloaded without a label refresh" >&2; exit 1; }
    exit 0
  fi
}
auto_tunnel_watch
EOF
WGKSU_TEST_BIN="$test_bin" WGKSU_TEST_WGKSU="$test_wgksu"   WGKSU_TEST_LIB="$test_tmp/notif-lib" WGKSU_TEST_STATE="$test_state"   WGKSU_TEST_NOTIF_DIR="$test_notif_dir" timeout 10 "$test_shell" "$test_tmp/test-notification-backoff" ||
  fail "notification retry backoff or locale cache was incorrect"

echo "5a. The supervisor exits when nothing is running or enabled"
run_wgksu notification disable >/dev/null
PATH="$test_bin:$PATH" \
  WGKSU_SELF="$test_wgksu" \
  WGKSU_NO_DAEMON=1 \
  WGKSU_NOTIF_DIR="$test_notif_dir" \
  WGKSU_TEST_STATE="$test_state" \
  timeout 10 "$test_shell" "$test_wgksu" auto-tunnel-watch || fail "idle supervisor kept running"
[ ! -e "$test_data/run/autotunnel.pid" ] || fail "idle supervisor left its PID file behind"
printf 'NOTIFICATION_ENABLED=1\n' > "$test_data/notification"

echo "5b. A revoked notification permission is re-granted and the status re-sent"
# Disabling removed the companion. Install it before revoking the permission.
run_wgksu notification sync >/dev/null
[ -f "$test_state/companion.installed" ] || fail "enabled companion was not reinstalled"
rm -f "$test_data/.notification_state" "$test_data/.notification_blocked" "$test_data/.notification_blocked_retry"
rm -f "$test_state/permission-user-set"
: > "$test_state/am.log"
: > "$test_state/pm.log"
: > "$test_state/appops.log"
: > "$test_state/blocked"
run_wgksu notification sync >/dev/null
[ "$(grep -c '\.UPDATE ' "$test_state/am.log")" = 2 ] || fail "blocked status was not retried once after granting"
grep -q 'pm grant io.github.pengdingkang.wgstatus android.permission.POST_NOTIFICATIONS' "$test_state/pm.log" ||
  fail "revoked POST_NOTIFICATIONS was not granted again"
grep -q 'appops set io.github.pengdingkang.wgstatus POST_NOTIFICATION allow' "$test_state/appops.log" ||
  fail "notification app-op was not restored"
[ ! -f "$test_data/.notification_blocked" ] || fail "repaired permission was still recorded as blocked"

awk '$0=="case \"$1\" in" {exit} {print}' "$test_wgksu" > "$test_tmp/notif-lib"

echo "5c. A user-blocked channel is logged once and not re-sent every tick"
: > "$test_state/permission-user-set"
: > "$test_state/blocked-by-user"
: > "$test_state/pm.log"
rm -f "$test_data/.notification_state"
: > "$test_state/am.log"
: > "$test_data/error.log"
run_wgksu notification sync >/dev/null
run_wgksu notification sync >/dev/null
[ -f "$test_data/.notification_blocked" ] || fail "user-blocked notifications were not recorded"
[ ! -f "$test_data/.notification_state" ] || fail "user-blocked snapshot was cached as delivered"
[ "$(grep -c '^pm grant io.github.pengdingkang.wgstatus android.permission.POST_NOTIFICATIONS' "$test_state/pm.log")" = 0 ] || fail "manual notification block was overridden with pm grant"
[ "$(grep -c 'blocking the status notification' "$test_data/error.log")" = 1 ] || fail "blocked notification was not logged exactly once"
before=$(grep -c '\.UPDATE ' "$test_state/am.log")
(
  export WGKSU_TEST_STATE="$test_state" WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$test_notif_dir"
  PATH="$test_bin:$PATH"; export PATH
  export busybox="$test_bin/busybox"
  export WGKSU_SELF="$test_wgksu"
  # shellcheck disable=SC1091
  . "$test_tmp/notif-lib"
  # shellcheck disable=SC2317,SC2329
  getprop() { [ "$1" != sys.user.0.ce_available ] || echo true; }
  sync_status_notification "" changed
)
[ "$(grep -c '\.UPDATE ' "$test_state/am.log")" = "$before" ] || fail "unchanged blocked status was re-sent"
rm -f "$test_state/blocked" "$test_state/blocked-by-user" "$test_state/permission-user-set"

grep -q ' user$' "$test_data/.notification_blocked_retry" || fail "explicit app block has a timer"
echo "5c.0. Channel block suppresses permission repair until a changed payload or resync"
rm -f "$test_data/.notification_blocked" "$test_data/.notification_blocked_retry"
: > "$test_state/channel-blocked"
: > "$test_state/permission-checks"
: > "$test_state/appops.log"
: > "$test_state/am.log"
run_wgksu notification sync
grep -q ' user$' "$test_data/.notification_blocked_retry" || fail "channel block has a timer"
(
  export WGKSU_TEST_STATE="$test_state" WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$test_notif_dir"
  PATH="$test_bin:$PATH"; export PATH
  export busybox="$test_bin/busybox" WGKSU_SELF="$test_wgksu"
  # shellcheck disable=SC1091
  . "$test_tmp/notif-lib"
  # shellcheck disable=SC2317,SC2329
  date() { echo 2100000000; }
  # shellcheck disable=SC2317,SC2329
  getprop() { [ "$1" != sys.user.0.ce_available ] || echo true; }
  sync_status_notification "" refresh
  # shellcheck disable=SC2154
  [ "$notif_suppressed" = 1 ] || fail "forced refresh did not restore blocked suppression"
)
[ "$(grep -c '\.UPDATE ' "$test_state/am.log")" = 2 ] || fail "30-minute refresh did not retry the blocked channel once"
printf 'mobile\n' > "$test_state/transport"
run_wgksu notification sync
[ "$(grep -c '\.UPDATE ' "$test_state/am.log")" = 3 ] || fail "payload change did not retry blocked channel"
[ ! -s "$test_state/permission-checks" ] || fail "channel block queried permission flags"
[ ! -s "$test_state/appops.log" ] || fail "channel block invoked appops"
if grep -q '^pm grant' "$test_state/pm.log"; then fail "channel block invoked pm grant"; fi
rm -f "$test_state/channel-blocked"
printf "none\n" > "$test_state/transport"

echo "5c.2. Refresh recovers a missed unblock without permission changes"
: > "$test_state/channel-blocked"
run_wgksu notification sync
: > "$test_state/am.log"
: > "$test_state/pm.log"
: > "$test_state/appops.log"
(
  export WGKSU_TEST_STATE="$test_state" WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$test_notif_dir"
  PATH="$test_bin:$PATH"; export PATH
  export busybox="$test_bin/busybox" WGKSU_SELF="$test_wgksu"
  # shellcheck disable=SC1091
  . "$test_tmp/notif-lib"
  # shellcheck disable=SC2317,SC2329
  getprop() { [ "$1" != sys.user.0.ce_available ] || echo true; }
  for result in channel-blocked blocked no-ack; do
    : > "$test_state/$result"
    : > "$test_state/am.log"
    sync_status_notification "" refresh
    sync_status_notification "" changed
    [ "$notif_suppressed" = 1 ] || fail "refresh did not preserve user block for $result"
    [ "$(grep -c '\.UPDATE ' "$test_state/am.log")" = 1 ] || fail "expected a single probe for $result"
    rm -f "$test_state/$result"
  done
  : > "$test_state/am.log"
  sync_status_notification "" changed
  [ ! -s "$test_state/am.log" ] || fail "ordinary sync bypassed suppression"
  sync_status_notification "" refresh
  [ "$notif_delivered" = 1 ] || fail "missed unblock was not recovered"
  [ ! -e "$test_data/.notification_blocked" ] || fail "blocked marker survived successful refresh"
  sync_status_notification "" changed
  [ "$(grep -c '\.UPDATE ' "$test_state/am.log")" = 1 ] || fail "recovered status was not cached"
)
[ ! -s "$test_state/pm.log" ] || fail "refresh invoked PackageManager"
[ ! -s "$test_state/appops.log" ] || fail "refresh invoked appops"

echo "5c.1. resync action clears blocked/cache state and immediately republishes"
: > "$test_state/am.log"
: > "$test_data/.notification_state"
: > "$test_data/.notification_blocked"
: > "$test_data/.notification_blocked_retry"
printf 'resync\n' > "$test_notif_dir/action.req"
run_wgksu notif-handle >/dev/null
[ ! -e "$test_notif_dir/action.req" ] || fail "resync action request was not consumed"
[ ! -e "$test_data/.notification_blocked" ] || fail "resync retained blocked state"
grep -q '\.UPDATE ' "$test_state/am.log" || fail "resync did not publish a status update"

echo "5d. A missing receiver invalidates the cached companion check"
# shellcheck disable=SC2034,SC2154 # Variables belong to the sourced wgksu library.
(
  export WGKSU_TEST_STATE="$test_state" WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$test_notif_dir"
  PATH="$test_bin:$PATH"; export PATH
  export busybox="$test_bin/busybox"
  export WGKSU_SELF="$test_wgksu"
  # shellcheck disable=SC1091
  . "$test_tmp/notif-lib"
  # shellcheck disable=SC2317,SC2329
  getprop() { [ "$1" != sys.user.0.ce_available ] || echo true; }
  rm -f "$notif_state_file"
  sync_status_notification "" initial
  [ "$notif_companion_ready" = 1 ] || fail "acknowledged delivery did not cache companion readiness"
  : > "$test_state/pm.log"
  : > "$test_state/no-ack"
  rm -f "$notif_state_file"
  sync_status_notification "" changed
  [ "$notif_companion_ready" = 0 ] || fail "unacknowledged delivery kept the stale companion check"
  rm -f "$test_state/no-ack"
  notif_skip=0
  sync_status_notification "" changed
  grep -q "^pm path --user 0 $notif_pkg" "$test_state/pm.log" || fail "companion installation was not verified again"
  [ "$notif_companion_ready" = 1 ] || fail "recovered delivery did not cache readiness"
)

echo "5e. Without inotifyd, upgrades have a status-only notification"
rm -f "$test_bin/inotifyd"
run_wgksu notification sync
tail -1 "$test_state/am.log" | grep -q -- '--es actions 0' || fail "kept dead actions without inotifyd"
rm -f "$test_data/run/notifwatch.pid"
timeout 5 "$test_shell" "$test_wgksu" notif-watch || fail "watcher should exit when inotifyd is unavailable"
[ ! -e "$test_data/run/notifwatch.pid" ] || fail "poll-only action watcher was launched without inotifyd"

echo "6. The action watcher blocks in inotify and never polls status"
mv "$test_bin/busybox" "$test_bin/busybox-base"
cat > "$test_bin/busybox" <<'EOF'
#!/bin/sh
case "${1:-}" in
  --list) printf '%s\n' flock sh inotifyd ;;
  inotifyd)
    printf '%s\n' "$*" > "$WGKSU_TEST_STATE/inotify.args"
    printf '%s\n' "$$" > "$WGKSU_TEST_STATE/inotify.pid"
    exec sleep 30
    ;;
  *) exec "$(dirname "$0")/busybox-base" "$@" ;;
esac
EOF
chmod 755 "$test_bin/busybox"
start_notification_daemon() {
  rm -f "$test_state/inotify.pid"
  : > "$test_state/am.log"
  PATH="$test_bin:$PATH" \
    WGKSU_SELF="$test_wgksu" \
    WGKSU_NO_DAEMON=1 \
    WGKSU_NOTIF_DIR="$test_notif_dir" \
    WGKSU_TEST_STATE="$test_state" \
    WGKSU_TEST_LOCALE=zh-CN \
    "$test_shell" "$test_wgksu" notif-watch &
  notif_daemon_pid=$!
  wait_tries=0
  while [ ! -f "$test_state/inotify.pid" ]; do
    wait_tries=$((wait_tries + 1))
    [ "$wait_tries" -lt 50 ] || fail "notification daemon did not start the inotify listener"
    sleep 0.1
  done
  notif_inotify_pid=$(cat "$test_state/inotify.pid")
  grep -q -- "${test_notif_dir}:cnym" "$test_state/inotify.args" ||
    fail "inotifyd did not watch atomic moved-to action requests"
  [ -p "$test_data/.notif-events.$notif_daemon_pid" ] || fail "missing notification event FIFO"
  [ -z "$(ps -eo ppid=,args= | awk -v parent="$notif_daemon_pid" '$1 == parent && /notif-status-watch/')" ] ||
    fail "action watcher launched the removed status poller"
}

wait_for_daemon_shutdown() {
  wait_tries=0
  while kill -0 "$notif_daemon_pid" 2>/dev/null || kill -0 "$notif_inotify_pid" 2>/dev/null; do
    wait_tries=$((wait_tries + 1))
    [ "$wait_tries" -lt 50 ] || fail "notification daemon or inotify remained after shutdown"
    sleep 0.1
  done
  [ ! -e "$test_data/.notif-events.$notif_daemon_pid" ] || fail "shutdown left notification event FIFO behind"
  [ ! -e "$test_data/run/notifwatch.pid" ] || fail "shutdown left notification daemon PID file behind"
  wait "$notif_daemon_pid" 2>/dev/null || true
  notif_daemon_pid=""
}

wait_for_notification() {
  wait_tries=0
  while ! grep -q -- "$1" "$test_state/am.log"; do
    wait_tries=$((wait_tries + 1))
    [ "$wait_tries" -lt 50 ] || fail "timed out waiting for notification: $1"
    sleep 0.1
  done
}
printf 'wifi\n' > "$test_state/transport"
start_notification_daemon
printf 'mobile\n' > "$test_state/transport"
sleep 1
[ ! -s "$test_state/am.log" ] || fail "idle action watcher queried or broadcast status: $(cat "$test_state/am.log")"

echo "6a. A real daemon open-panel event isolates Android commands from its event FIFO"
: > "$test_state/am-stdin.log"
kill -0 "$notif_inotify_pid" 2>/dev/null || fail "inotify listener is not blocked"
printf 'open-panel\n' > "$test_notif_dir/action.req"
printf 'm %s action.req\n' "$test_notif_dir" > "$test_data/.notif-events.$notif_daemon_pid"
wait_for_notification 'am start --user 0 -n me.weishu.kernelsu/.ui.webui.WebUIActivity '
grep -q '^/dev/null[[:space:]]start --user 0 -n me.weishu.kernelsu/.ui.webui.WebUIActivity ' "$test_state/am-stdin.log" ||
  fail "daemon panel launch inherited its event FIFO instead of /dev/null: $(cat "$test_state/am-stdin.log")"
[ ! -f "$test_notif_dir/action.req" ] || fail "daemon did not consume the panel action"
kill -0 "$notif_inotify_pid" 2>/dev/null || fail "daemon panel action interrupted inotify"

echo "6b. A second watcher refuses to run while the first is alive"
PATH="$test_bin:$PATH" WGKSU_SELF="$test_wgksu" WGKSU_NO_DAEMON=1 \
  WGKSU_NOTIF_DIR="$test_notif_dir" WGKSU_TEST_STATE="$test_state" \
  timeout 5 "$test_shell" "$test_wgksu" notif-watch || fail "duplicate action watcher did not exit"
[ "$(cat "$test_data/run/notifwatch.pid")" = "$notif_daemon_pid" ] || fail "duplicate watcher replaced the owner PID file"

run_wgksu notification disable
grep -q 'wgstatus/.StatusReceiver -a io.github.pengdingkang.wgstatus.CANCEL' "$test_state/am.log" ||
  fail "disable did not explicitly cancel the notification"
[ "$(run_wgksu notification status)" = "0" ] || fail "notification status should be 0"
[ ! -f "$test_state/companion.installed" ] || fail "disabling notification did not uninstall companion"
grep -q '^pm uninstall io.github.pengdingkang.wgstatus$' "$test_state/pm.log" || fail "companion was not uninstalled for every user"
wait_for_daemon_shutdown

echo "7. SIGTERM also reaps inotifyd and removes the FIFO"
printf 'NOTIFICATION_ENABLED=1\n' > "$test_data/notification"
start_notification_daemon
kill -TERM "$notif_daemon_pid"
wait_for_daemon_shutdown

echo "7a. A stale PID file from a killed watcher does not block a new one"
printf '999999\n' > "$test_data/run/notifwatch.pid"
start_notification_daemon
[ "$(cat "$test_data/run/notifwatch.pid")" = "$notif_daemon_pid" ] || fail "stale PID file was not replaced"
kill -TERM "$notif_daemon_pid"
wait_for_daemon_shutdown

echo "7a.1. A frozen watcher cannot orphan its inotifyd on forced stop"
start_notification_daemon
kill -STOP "$notif_daemon_pid"
run_wgksu stop-workers
wait "$notif_daemon_pid" 2>/dev/null || true
[ ! -e "$test_data/.notif-events.$notif_daemon_pid.pid" ] || fail "listener PID file was not cleared"
[ ! -e "$test_data/.notif-events.$notif_daemon_pid" ] || fail "watcher FIFO was not cleared"
case "$(ps -o stat= -p "$notif_inotify_pid" 2>/dev/null || :)" in
  ''|Z*) ;; # The container init may not have reaped an orphan zombie yet.
  *) fail "watcher left its listener running" ;;
esac
notif_daemon_pid=""

echo "7b. A daemon that loses pidfile ownership does not reclaim a live owner's file"
(
  export WGKSU_TEST_STATE="$test_state" WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$test_notif_dir"
  PATH="$test_bin:$PATH"; export PATH
  export busybox="$test_bin/busybox" WGKSU_SELF="$test_wgksu"
  # shellcheck disable=SC1091
  . "$test_tmp/notif-lib"
  owner_file="$test_data/owner-check.pid"
  printf '424242\n' > "$owner_file"
  # shellcheck disable=SC2317,SC2329
  daemon_pid_alive() { return 0; }
  if daemon_keep_pidfile "$owner_file" auto-tunnel-watch; then
    fail "daemon continued after another live process claimed its pidfile"
  fi
  [ "$(cat "$owner_file")" = 424242 ] || fail "lost daemon overwrote the live owner's pidfile"
)

echo "all native status notification tests passed"
