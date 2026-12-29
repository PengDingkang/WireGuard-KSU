#!/system/bin/sh
# WireGuard boot-completed script

# Root managers run both stages in standalone BusyBox ash. Probing set in
# a subshell also works on mksh, which exits on an unknown option.
# shellcheck disable=SC3040
if [ "${ASH_STANDALONE:-}" = 1 ] && (set +o standalone) 2>/dev/null; then
  set +o standalone
fi
unset ASH_STANDALONE
export PATH="/system/bin${PATH:+:$PATH}"
ip_bin=/system/bin/ip
[ -x "$ip_bin" ] || ip_bin=$(command -v ip 2>/dev/null || :)

wg_data="/data/adb/wireguard"
# Combined runtime log, including successful startup output and errors.
log_file="$wg_data/error.log"

WGKSU="$wg_data/wgksu"
BOOT_SAMPLE_TIMEOUT=5

# find busybox across Magisk/KSU/APatch
for bb in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
  [ -f "$bb" ] && busybox="$bb" && break
done
[ -z "$busybox" ] && busybox="busybox"

boot_log() {
  mkdir -p "$wg_data"
  printf '%s [boot] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$log_file"
}

# Settings are data. Never source them: a list of SSIDs or a damaged file
# must not run as root. Sets setting_value.
read_setting() {
  setting_value="$3"
  [ -r "$1" ] || return 0
  while IFS='=' read -r setting_key setting_line || [ -n "$setting_key" ]; do
    [ "$setting_key" = "$2" ] || continue
    setting_line=${setting_line#\"}
    setting_value=${setting_line%%[!A-Za-z0-9_-]*}
  done < "$1"
}

worker_proc_starttime() {
  wp_line=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  case "$wp_line" in *") "*) wp_fields=${wp_line##*) } ;; *) return 1 ;; esac
  # shellcheck disable=SC2086 # /proc/stat fields are whitespace-delimited numeric tokens.
  set -- $wp_fields
  [ "$#" -ge 20 ] || return 1
  shift 19
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$1"
}

boot_process_id() {
  boot_pid=$(pidof "$1" 2>/dev/null || "$busybox" pidof "$1" 2>/dev/null) || return 1
  # Multiple PIDs can be visible during a restart. Wait for one owner.
  case "$boot_pid" in ''|0|*[!0-9]*) return 1 ;; esac
  boot_start=$(worker_proc_starttime "$boot_pid") || return 1
  printf '%s:%s\n' "$boot_pid" "$boot_start"
}

# Either process can be replaced without a kernel reboot. Sample twice to
# avoid caching a partial generation during framework or netd startup.
boot_cycle_id() {
  kernel_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
  [ -n "$kernel_id" ] || kernel_id=$(getprop ro.runtime.firstboot 2>/dev/null)
  [ -n "$kernel_id" ] || kernel_id=$(awk '$1 == "btime" {print $2}' /proc/stat 2>/dev/null)
  [ -n "$kernel_id" ] || return 1
  server_id=$(boot_process_id system_server) || return 1
  netd_id=$(boot_process_id netd) || return 1
  [ "$server_id" = "$(boot_process_id system_server)" ] || return 1
  [ "$netd_id" = "$(boot_process_id netd)" ] || return 1
  printf '%s %s %s\n' "$kernel_id" "$server_id" "$netd_id"
}

worker_pid_matches() {
  [ -r "/proc/$1/cmdline" ] || return 2
  [ -n "${3:-}" ] || return 2
  worker_start_now=$(worker_proc_starttime "$1" 2>/dev/null) || return 2
  [ "$worker_start_now" = "$3" ] || return 2
  # shellcheck disable=SC2002 # Cat keeps a disappearing proc file from causing a redirection diagnostic.
  cat "/proc/$1/cmdline" 2>/dev/null | tr '\000' '\n' |
    awk -v script="$WGKSU" -v data="$wg_data/wgksu" -v sys="/system/bin/wgksu" \
      -v legacy="/data/adb/wireguard/wgksu" -v module="/data/adb/modules/WireGuard-KSU/wgksu" \
      -v module_bin="/data/adb/modules/WireGuard-KSU/system/bin/wgksu" -v staged="/data/adb/modules_update/WireGuard-KSU/wgksu" \
      -v staged_bin="/data/adb/modules_update/WireGuard-KSU/system/bin/wgksu" -v subcmd="$2" '
      (previous == script || previous == data || previous == sys || previous == legacy ||
       previous == module || previous == module_bin || previous == staged || previous == staged_bin) &&
       $0 == subcmd { found = 1 }
      { previous = $0 }
      END { exit found ? 0 : 1 }
    '
}

stop_boot_worker() {
  worker_file="$1"
  worker_marker="$2"
  [ -f "$worker_file" ] || return 0
  worker_pid=$(cat "$worker_file" 2>/dev/null)
  case "$worker_pid" in
    ''|*[!0-9]*) rm -f "$worker_file"; return 0 ;;
  esac
  if ! kill -0 "$worker_pid" 2>/dev/null; then
    rm -f "$worker_file"
    return 0
  fi

  worker_start=$(worker_proc_starttime "$worker_pid" 2>/dev/null || true)
  [ -n "$worker_start" ] || return 0
  if worker_pid_matches "$worker_pid" "$worker_marker" "$worker_start"; then
    worker_match=0
  else
    worker_match=$?
  fi
  case "$worker_match" in
    0) ;;
    1) rm -f "$worker_file"; return 0 ;; # PID was reused by an unrelated process.
    *) return 0 ;; # Missing/reused generation; preserve the claim to avoid duplicates.
  esac

  kill -TERM "$worker_pid" 2>/dev/null || true
  worker_wait=0
  while [ "$worker_wait" -lt 10 ]; do
    if ! kill -0 "$worker_pid" 2>/dev/null; then break; fi
    if worker_pid_matches "$worker_pid" "$worker_marker" "$worker_start"; then :
    else
      worker_match=$?
      [ "$worker_match" = 1 ] || return 0
      break
    fi
    sleep 0.1
    worker_wait=$((worker_wait + 1))
  done
  if kill -0 "$worker_pid" 2>/dev/null; then
    if worker_pid_matches "$worker_pid" "$worker_marker" "$worker_start" &&
        [ "$(cat "$worker_file" 2>/dev/null)" = "$worker_pid" ] &&
        [ "$(worker_proc_starttime "$worker_pid" 2>/dev/null || true)" = "$worker_start" ]; then
      if [ "$worker_marker" = notif-watch ]; then
        sh "$WGKSU" notif-stop-listener "$worker_pid" >/dev/null 2>&1 || true
        worker_pid_matches "$worker_pid" "$worker_marker" "$worker_start" || return 0
      fi
      if kill -KILL "$worker_pid" 2>/dev/null; then
        worker_after_kill=$(worker_proc_starttime "$worker_pid" 2>/dev/null || true)
        if [ -z "$worker_after_kill" ] || [ "$worker_after_kill" = "$worker_start" ]; then
          [ "$(cat "$worker_file" 2>/dev/null)" != "$worker_pid" ] || rm -f "$worker_file"
        fi
      fi
      return 0
    fi
    worker_match=$?
    [ "$worker_match" = 1 ] || return 0
  fi
  if [ "$(cat "$worker_file" 2>/dev/null)" = "$worker_pid" ]; then
    worker_after_start=$(worker_proc_starttime "$worker_pid" 2>/dev/null || true)
    if [ -z "$worker_after_start" ] || [ "$worker_after_start" = "$worker_start" ]; then
      [ "$(cat "$worker_file" 2>/dev/null)" != "$worker_pid" ] || rm -f "$worker_file"
    fi
  fi
}

clear_stale_worker_pidfiles() {
  stop_boot_worker "$wg_data/run/autotunnel.pid" auto-tunnel-watch
  stop_boot_worker "$wg_data/run/notifwatch.pid" notif-watch
}

is_ipv4() {
  echo "$1" | awk -F. '
    NF != 4 { exit 1 }
    {
      for (i = 1; i <= 4; i++) {
        if ($i !~ /^[0-9]+$/ || $i < 0 || $i > 255) exit 1
      }
      exit 0
    }
  '
}

is_ipv6() {
  case "$1" in
    *:*) echo "$1" | grep -Eq '^[0-9A-Fa-f:]+$' ;;
    *) return 1 ;;
  esac
}

endpoint_host() {
  endpoint="$1"
  case "$endpoint" in
    \[*\]*:*) host="${endpoint%%]*}"; echo "${host#[}" ;;
    *) echo "${endpoint%:*}" ;;
  esac
}

route_table_dump() {
  family="$1"
  routes=$("$ip_bin" "-$family" route show table all 2>/dev/null)
  if [ -n "$routes" ]; then
    echo "$routes"
    return
  fi

  "$ip_bin" "-$family" route show 2>/dev/null
  for table in wlan0 eth0 rmnet0 rmnet1 rmnet2 rmnet3 rmnet4 v4-rmnet0 v4-rmnet1 v4-rmnet2 rmnet_data0 rmnet_data1 rmnet_data2 rmnet_data3 rmnet_data4 v4-rmnet_data0 v4-rmnet_data1 ccmni0 ccmni1 v4-ccmni0 wwan0; do
    "$ip_bin" "-$family" route show table "$table" 2>/dev/null
  done
}

underlay_default_ready() {
  family="$1"
  route_table_dump "$family" | awk '
    ($1 == "default" || $1 == "0.0.0.0/0" || $1 == "::/0") {
      dev = ""
      for (i = 1; i <= NF; i++) {
        if ($i == "dev") dev = $(i + 1)
      }
      if (dev ~ /^(wlan|eth|rmnet|ccmni|v4-rmnet|v4-ccmni|wwan|usb|rndis)/) found = 1
    }
    END { exit found ? 0 : 1 }
  '
}

# Use the same bounded Android resolver path as manual start/re-resolve.
resolve_host() {
  "$WGKSU" resolve-endpoint "$1"
}

boot_network_ready() {
  conf="$1"
  endpoints=$(grep -i '^[[:space:]]*Endpoint[[:space:]]*=' "$conf" 2>/dev/null | tr -d '\r' | sed 's/#.*$//; s/^[^=]*=[[:space:]]*//' | tr -d ' \t')

  [ -z "$endpoints" ] && return 0

  for endpoint in $endpoints; do
    host=$(endpoint_host "$endpoint")
    if is_ipv4 "$host"; then
      underlay_default_ready 4 || return 1
    elif is_ipv6 "$host"; then
      underlay_default_ready 6 || return 1
    else
      resolved=$(resolve_host "$host")
      [ -n "$resolved" ] || return 1
      if is_ipv4 "$resolved"; then
        underlay_default_ready 4 || return 1
      elif is_ipv6 "$resolved"; then
        underlay_default_ready 6 || return 1
      else
        return 1
      fi
    fi
  done

  return 0
}

start_iface_when_ready() {
  conf="$1"
  iface="$2"
  waited=0
  max_wait=300
  retry_delay=5
  network_ready=0

  # DNS and route readiness are checked independently for each configured
  # endpoint. Back off instead of starting one 5-second polling loop per
  # interface throughout the entire five-minute boot window.
  while [ "$waited" -le "$max_wait" ]; do
    if boot_network_ready "$conf"; then
      [ "$waited" -gt 0 ] &&
        boot_log "$iface: network ready after ${waited}s"
      network_ready=1
      break
    fi

    [ "$waited" != "0" ] ||
      boot_log "$iface: waiting for physical network and DNS before autostart"
    [ "$waited" -lt "$max_wait" ] || break
    delay=$retry_delay
    remaining=$((max_wait - waited))
    [ "$delay" -le "$remaining" ] || delay=$remaining
    sleep "$delay"
    waited=$((waited + delay))
    if [ "$retry_delay" -lt 30 ]; then
      retry_delay=$((retry_delay * 2))
      [ "$retry_delay" -le 30 ] || retry_delay=30
    fi
  done

  if [ "$network_ready" != "1" ]; then
    boot_log "$iface: network not ready after ${waited}s; skipped autostart"
    return 1
  fi

  start_attempts=0
  max_start_attempts=3
  while [ "$start_attempts" -lt "$max_start_attempts" ]; do
    if "$WGKSU" start "$iface" >> "$log_file" 2>&1; then
      "$WGKSU" status >/dev/null 2>&1
      return 0
    elif [ "$?" = 3 ]; then
      # wgksu already logged a localized warning on stderr. The tunnel is
      # running and the supervisor will retry routes when the network settles.
      return 0
    fi

    start_attempts=$((start_attempts + 1))
    if [ "$start_attempts" -ge "$max_start_attempts" ]; then
      boot_log "$iface: failed to start after $start_attempts attempts"
      return 1
    fi
    boot_log "$iface: start failed; retrying in 5s ($start_attempts/$max_start_attempts)"
    sleep 5
  done
}

ensure_boot_workers() {
  "$WGKSU" auto-tunnel-ensure >/dev/null 2>&1
  "$WGKSU" notif-ensure >/dev/null 2>&1
}

# Process identity is sampled only after the coordinator owns its lock. A
# queued coordinator may have waited across a framework or netd restart.
sample_boot_cycle() {
  sample_wait=0
  boot_cycle=""
  while ! boot_cycle=$(boot_cycle_id); do
    if [ "$sample_wait" -ge "$BOOT_SAMPLE_TIMEOUT" ]; then
      boot_log "timed out after ${BOOT_SAMPLE_TIMEOUT}s identifying system_server/netd; starting without a marker"
      boot_cycle=""
      return 1
    fi
    sleep 1
    sample_wait=$((sample_wait + 1))
  done
  return 0
}

boot_actions() {
  # No lock owner can survive a reboot. Remove locks from older versions or
  # dead owners before starting any interface workers for this boot.
  # Private DNS preferences persist across reboot, but netIds do not.
  {
    "$WGKSU" recover-dns
    "$WGKSU" recover-tether
    "$WGKSU" cleanup-route-locks
  } >> "$log_file" 2>&1

  # Old-generation workers may still exist during an in-place upgrade.
  # Clear their pidfiles before any start worker can launch the new generation.
  clear_stale_worker_pidfiles
  # Same precedence as wgksu get_autostart and the WebUI.
  started=0
  for f in "$wg_data"/*.conf; do
    [ -f "$f" ] || continue
    iface=$(basename "$f" .conf)
    read_setting "$wg_data/autotunnel.$iface" AUTOTUNNEL_ENABLED 0
    autotunnel_enabled=$setting_value
    read_setting "$wg_data/autostart" AUTO_START 1
    read_setting "$wg_data/autostart.$iface" AUTO_START "$setting_value"
    if [ "$autotunnel_enabled" = 1 ]; then
      # Leave startup to the Auto-Tunnel watcher.
      started=1
    elif [ "$setting_value" = 1 ]; then
      start_iface_when_ready "$f" "$iface" &
      started=1
      continue
    fi
    # A soft reboot can leave a running link without its policy or endpoint
    # routes. Repair it without starting disabled or Auto-Tunnel interfaces.
    # Only check ownership here. Never copy wg show output to the boot log.
    if [ ! -f "$wg_data/.starting.$iface" ] &&
        "$ip_bin" link show "$iface" 2>/dev/null | grep -Eq '<([^>]*,)?UP(,[^>]*)?>' &&
        "$wg_data/wg" show "$iface" >/dev/null 2>>"$log_file" 9>&-; then
      "$WGKSU" repair-routes "$iface" >>"$log_file" 2>&1 9>&- ||
        boot_log "$iface: route repair failed"
    fi
  done

  # Android drops posted notifications on reboot. The supervisor replays
  # the state after user 0 unlocks; discard old cache even on ROMs hiding
  # boot_id. Do not race a second asynchronous publication against it.
  rm -f "$wg_data/.notification_state"
  # One supervisor handles Auto-Tunnel, route/DNS self-heal, endpoint
  # re-resolution and notification refreshes for every interface. It exits
  # by itself when nothing is running or enabled, and `wgksu start` revives
  # it, so no per-interface polling loop is kept alive here.
  ensure_boot_workers

  [ "$started" = "0" ] && { "$WGKSU" status >/dev/null 2>&1; return 0; }

  # update KSU description
  if command -v ksud >/dev/null 2>&1; then
    export KSU_MODULE="WireGuard-KSU"
    sleep 2
    "$WGKSU" status >/dev/null 2>&1
  fi
  # Only the parallel start attempts are children here. The long-lived
  # watchers are detached by wgksu.
  wait
}

boot_once() {
  if "$busybox" --list 2>/dev/null | grep -qx flock; then
    # BusyBox flock blocks by default; FD 9 is intentionally preserved for
    # this lock operation on mksh, which can close numbered FDs for children.
    if ! "$busybox" flock 9 9>&9; then
      boot_log "BusyBox flock failed; recovering workers without boot startup"
      ensure_boot_workers 9>&- || true
      return 1
    fi
  elif command -v flock >/dev/null 2>&1; then
    if ! flock 9 9>&9; then
      boot_log "system flock failed; recovering workers without boot startup"
      ensure_boot_workers 9>&- || true
      return 1
    fi
  else
    boot_log "cannot coordinate startup without flock"
    ensure_boot_workers 9>&- || true
    return 1
  fi

  # Lock acquisition may have spanned a restart. Use the newest stable
  # generation before comparing or writing the done marker.
  sample_boot_cycle || true
  boot_done="$wg_data/.boot_autostart.done"
  if [ -n "$boot_cycle" ] && [ "$(cat "$boot_done" 2>/dev/null)" = "$boot_cycle" ]; then
    ensure_boot_workers 9>&-
    return 0
  fi

  # Keep the lock until all start attempts finish, passing no lock FD
  # through boot_actions to wgksu or its persistent workers.
  boot_actions 9>&-
  if [ -n "$boot_cycle" ]; then
    printf '%s\n' "$boot_cycle" > "$boot_done" || boot_log "cannot record boot cycle"
  fi
}

(
  boot_wait=0
  until [ "$(getprop sys.boot_completed)" = 1 ]; do
    if [ "$boot_wait" -ge 300 ]; then
      boot_log "timed out waiting for sys.boot_completed"
      exit 1
    fi
    sleep 1
    boot_wait=$((boot_wait + 1))
  done

  # A scoped redirection passes fd 9 to flock on mksh as well as ash.
  boot_once 9>>"$wg_data/.boot_autostart.lock"
) </dev/null >>"$log_file" 2>&1 &
