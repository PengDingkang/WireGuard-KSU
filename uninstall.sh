#!/system/bin/sh
# Cleanup on module uninstall
# Note: configs and per-tunnel settings in /data/adb/wireguard are kept.
#
# Root managers run this script when they remove the module at the next boot,
# during post-fs-data. Tunnels and firewall rules are gone by then, and
# settings/pm/am do not work yet, so Android state is restored later by a
# detached job. A PID left by the previous boot can belong to any process now:
# never signal it.
wg_data=/data/adb/wireguard

# Shared with the detached job below, which must not depend on any module file.
# shellcheck disable=SC2016 # Expanded where it is evaluated.
shared='
# Whether one of our tunnels is still up. Without a working wg, none is.
tunnel_left() {
  tl_links=$("$wg_data/wg" show interfaces 2>/dev/null) || return 1
  tl_links=" $(printf "%s" "$tl_links" | tr "\n" " ") "
  for tl_conf in "$wg_data"/*.conf; do
    [ -f "$tl_conf" ] || continue
    tl_name=${tl_conf##*/}
    case "$tl_links" in *" ${tl_name%.conf} "*) return 0 ;; esac
  done
  return 1
}

stop_tunnels() {
  WGKSU_NO_DAEMON=1 WGKSU_NO_NOTIF=1 sh "$wg_data/wgksu" stop >/dev/null 2>&1
  sh "$wg_data/wgksu" recover-dns >/dev/null 2>&1
  sh "$wg_data/wgksu" recover-tether >/dev/null 2>&1
}

# Exact names only: a pattern such as dns.* also matches a config "dns.conf".
remove_runtime_files() {
  rm -rf "$wg_data/run"
  rm -f "$wg_data/.boot_autostart.lock" "$wg_data/.boot_autostart.done" \
    "$wg_data/tether.active" "$wg_data/tether.rules" "$wg_data/tether.rules.tmp" \
    "$wg_data/tether.4.filter" "$wg_data/tether.4.nat" "$wg_data/tether.6.filter" \
    "$wg_data/tunnel-state.lock.fd" "$wg_data/.dns-pending" "$wg_data/.companion_ver" \
    "$wg_data/.companion_pending.apk" "$wg_data/.notification_state"
  rm -f "$wg_data"/.autotunnel_wake.pid* "$wg_data"/.reresolve_last.* "$wg_data"/.notif_start_err.* \
    "$wg_data"/.notification_state.tmp.* "$wg_data"/.notification_blocked* "$wg_data"/.notif-events.* \
    "$wg_data"/.companion_install* "$wg_data"/.companion_pending.apk.tmp.* "$wg_data"/.starting.* \
    "$wg_data"/.allowed-route-errors.* "$wg_data"/.endpoint-dns-* \
    "$wg_data"/.wg_*.?????? "$wg_data"/.wg_*.??????.raw "$wg_data"/.wg_*.??????.added
  rm -f "$wg_data/wg" "$wg_data/wgksu" "$wg_data/wgksu-policy" "$wg_data/tether-check.sh" \
    "$wg_data/.uninstall-pending"
}
'
eval "$shared"

# Some managers may also run this on a live system.
if [ "$(getprop sys.boot_completed 2>/dev/null)" = 1 ] && [ -f "$wg_data/wgksu" ]; then
  # Quiesce Auto-Tunnel and button handlers before stopping tunnels.
  sh "$wg_data/wgksu" stop-workers >/dev/null 2>&1
  stop_tunnels
  # A stop gives up after about 30 s while another operation holds the lock.
  if tunnel_left; then stop_tunnels; fi
  # Without the CLI a tunnel that is still up could not be stopped until a
  # reboot. Keep it, and let the job remove these files once it is down.
  if tunnel_left; then : > "$wg_data/.uninstall-pending"; fi
fi
[ -e "$wg_data/.uninstall-pending" ] || remove_runtime_files

# Backups are only deleted once the setting reads back as restored, so a
# later reinstall can still use them.
# shellcheck disable=SC2016 # Expanded by the detached shell.
restore_job='
wg_data=$1
eval "$2"
waited=0
until [ "$(getprop sys.boot_completed 2>/dev/null)" = 1 ]; do
  [ "$waited" -lt 900 ] || exit 1
  sleep 5
  waited=$((waited + 5))
done

# A tunnel was still up when the module was removed. A reinstall in the
# meantime removes the marker and owns these files again.
tries=0
while [ -e "$wg_data/.uninstall-pending" ]; do
  if ! tunnel_left; then remove_runtime_files; break; fi
  # Keep the CLI, so that the tunnel can still be stopped by hand.
  [ "$tries" -lt 12 ] || exit 1
  sleep 10
  tries=$((tries + 1))
  [ ! -e "$wg_data/.uninstall-pending" ] || stop_tunnels
done

# Undo our own value only; a value the user chose since then wins.
restore_global() {
  key=$1 ours=$2 backup=$3
  [ -f "$backup" ] || return 0
  current=$(settings get global "$key" 2>/dev/null) || return 1
  [ -n "$current" ] || return 1
  if [ "$current" = "$ours" ]; then
    saved=$(cat "$backup")
    case "$saved" in
      null) settings delete global "$key" >/dev/null 2>&1 || return 1 ;;
      0|hostname|opportunistic) settings put global "$key" "$saved" >/dev/null 2>&1 || return 1 ;;
      *) return 0 ;;
    esac
    [ "$(settings get global "$key" 2>/dev/null)" = "$saved" ] || return 1
  fi
  rm -f "$backup"
}

remove_companion() {
  pkg=io.github.pengdingkang.wgstatus
  packages=$(pm list packages --user 0 2>/dev/null) || return 1
  [ -n "$packages" ] || return 1
  printf "%s\n" "$packages" | grep -Fxq "package:$pkg" || return 0
  pm uninstall "$pkg" >/dev/null 2>&1
}

attempt=0
while [ "$attempt" -lt 12 ]; do
  # Reinstalled in the meantime: the module looks after its own state again.
  [ ! -e "$wg_data/wgksu" ] || exit 0
  failed=0
  restore_global tether_offload_disabled 1 "$wg_data/tether_offload.backup" || failed=1
  restore_global private_dns_mode off "$wg_data/private_dns.backup" || failed=1
  remove_companion || failed=1
  [ "$failed" = 1 ] || exit 0
  attempt=$((attempt + 1))
  sleep 10
done
exit 1
'
if command -v setsid >/dev/null 2>&1; then
  setsid sh -c "$restore_job" sh "$wg_data" "$shared" </dev/null >/dev/null 2>&1 &
else
  nohup sh -c "$restore_job" sh "$wg_data" "$shared" </dev/null >/dev/null 2>&1 &
fi
