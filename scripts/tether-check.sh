#!/system/bin/sh
# Run in a phone root shell while sharing is on. Reads state only: no probes,
# no temporary files, no rule/route changes. Never print addresses, SSIDs,
# credentials, peers or endpoints in the shareable report.
set -u
export LC_ALL=C
say() { printf '%s=%s\n' "$1" "$2"; }
word_list() { awk 'NF {s=s (s?",":"") $1} END {print s?s:"none"}'; }

# Compare the two route dumps without disclosing any network/address. Report
# only usable, directly connected global/ULA routes (not default or local
# host records); iproute2 can omit 'dev X' when already filtered by device.
route_summary() {
  awk -v dev="$1" -v implied_table="$2" '
    {p=tolower($1)}
    p ~ /^([23][[:xdigit:]][[:xdigit:]][[:xdigit:]]|f[cd][[:xdigit:]][[:xdigit:]]):/ {
      n=split(p,a,"/"); bits=(n==1 ? 128 : a[2]); if(bits < 1 || bits > 128) next
      tbl=implied_table; ok=1
      for(i=2;i<=NF;i++) {
        if($i=="table") tbl=$(i+1)
        if(($i=="dev" && $(i+1)!=dev) || $i=="via" || $i=="from" || $i=="linkdown") ok=0
      }
      if(ok && tbl ~ /^[[:alnum:]_.-]+$/) {tag=tbl ":/" bits; if(!seen[tag]++) print tag}
    }' | word_list
}

# Parse only the inet6 address lines (an interface header alone is meaningless).
addr_summary() {
  awk '$1=="inet6" {
    split(tolower($2),a,"/"); cls="other";
    if(a[1] ~ /^[23][[:xdigit:]][[:xdigit:]][[:xdigit:]]:/) cls="global-unicast";
    if(a[1] ~ /^f[cd][[:xdigit:]][[:xdigit:]]:/) cls="ULA";
    if(a[1] ~ /^fe[89ab][[:xdigit:]]:/) cls="link-local";
    status=(/dadfailed/ ? "-dadfailed" : /tentative/ ? "-tentative" : "");
    tag=cls ":/" a[2] status; if(!seen[tag]++) print tag
  }' | word_list
}

say DIAGNOSTIC_VERSION 5
if [ "$(id -u)" != 0 ]; then say ERROR 'run as root on the phone'; exit 1; fi
if ! command -v ip >/dev/null 2>&1; then say ERROR 'ip tool not found'; exit 1; fi

# Reproduce the installed module's primary/legacy state lookup, but distinguish
# service failure, unknown output, and a parsed dump with no tethered rows.
desc_dump() {
  case "$dump" in
    *'Permission Denial'*|*"Can't find service"*|*"DUMP TIMEOUT"*|"") echo unavailable ;;
    *TetheredState*|*AvailableState*|*LocalHotspotState*|*'Tether state:'*) echo recognized ;;
    *) echo unrecognized ;;
  esac
}
dump=$(dumpsys -t 8 tethering 2>/dev/null || true)
kind=$(desc_dump)
say TETHERING_DUMP "$kind"
if [ "$kind" != recognized ]; then
  dump=$(dumpsys -t 8 connectivity 2>/dev/null || true)
  say CONNECTIVITY_FALLBACK_DUMP "$(desc_dump)"
fi
downs=$(printf '%s\n' "$dump" | awk '
  $1 ~ /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/ && $2=="-" && $3=="TetheredState" && !seen[$1]++ {print $1}')
say ANDROID_TETHER_UPSTREAM "$(printf '%s\n' "$dump" | awk '
  /^[[:space:]]*Current upstream interface\(s\):/ {
    sub(/^[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]+$/, "");
    if($0=="[]" || $0=="null" || $0=="none") result="absent"
    else if($0 ~ /^\[[a-zA-Z0-9_.-]+([,[:space:]]+[a-zA-Z0-9_.-]+)*\]$/) result="present"
  }
  END {print result ? result : "unknown"}')"
unset dump
say TETHERED_INTERFACES "$(printf '%s\n' "$downs" | word_list)"
# Some ROMs still implement netd's legacy read-only listing. It may include
# local-only/AP interfaces, so never infer internet sharing from it alone.
ndevs=""
if command -v ndc >/dev/null 2>&1 && nd=$(ndc tether interface list 2>/dev/null); then
  ndevs=$(printf '%s\n' "$nd" | awk '$1==111 && $NF ~ /^[A-Za-z_][A-Za-z0-9_.-]*$/ && !seen[$NF]++ {print $NF}')
  if [ -n "$ndevs" ] || printf '%s\n' "$nd" | grep -Eq '^200[[:space:]]'; then
    say NETD_LEGACY_INTERFACES "$(printf '%s\n' "$ndevs" | word_list)"
  else say NETD_LEGACY_INTERFACES unsupported-or-unrecognized; fi
else say NETD_LEGACY_INTERFACES unavailable; fi
# Query live interface state for candidates from either independently tagged
# source. No probing, changing rules, or guessing from all interface names.
downs=$(printf '%s\n%s\n' "$downs" "$ndevs" | awk 'NF && !seen[$1]++ {print $1}')
for down in $downs; do
  if ! link=$(ip link show dev "$down" 2>/dev/null); then say "${down}_LINK" unreadable; continue; fi
  case "$link" in *'<UP,'*|*',UP,'*|*',UP>'*|*'<UP>'*) say "${down}_LINK" up ;; *) say "${down}_LINK" down ;; esac
  if out=$(ip -4 addr show dev "$down" scope global 2>/dev/null); then
    say "${down}_IPV4_ADDR_COUNT" "$(printf '%s\n' "$out" | awk '$1=="inet" {n++} END {print n+0}')"
  else say "${down}_IPV4_ADDR_COUNT" unreadable; fi
  # Read an existing, resolved LAN neighbour; route get only queries the FIB
  # for an unmarked forwarded packet. Never send probes or print addresses.
  peer=$(ip -4 neigh show dev "$down" 2>/dev/null | awk '
    $1~/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && / lladdr / &&
    $0!~/ proxy | router / && $0~/ (REACHABLE|STALE|DELAY|PROBE|PERMANENT)( |$)/ {print $1; exit}')
  egress=unknown-no-resolved-neighbour
  if [ -n "$peer" ]; then
    if out=$(ip -4 route get 192.0.2.1 from "$peer" iif "$down" 2>/dev/null); then
      egress=$(printf '%s\n' "$out" | awk '
        {for(i=1;i<NF;i++) if($i=="dev" && $(i+1)~/^[A-Za-z0-9_][A-Za-z0-9_.-]*$/) {print $(i+1);exit}}')
      egress=${egress:-unknown}
    else egress=lookup-failed; fi
  fi
  say "${down}_IPV4_FIB_EGRESS" "$egress"
  if out=$(ip -6 addr show dev "$down" 2>/dev/null); then
    say "${down}_IPV6_ADDR_TYPES" "$(printf '%s\n' "$out" | addr_summary)"
  else say "${down}_IPV6_ADDR_TYPES" unreadable; fi
  for table in 97 all; do
    if out=$(ip -6 route show table "$table" dev "$down" 2>/dev/null); then
      implied=$table; [ "$table" != all ] || implied=main
      say "${down}_ONLINK_${table}" "$(printf '%s\n' "$out" | route_summary "$down" "$implied")"
    else say "${down}_ONLINK_${table}" unreadable-or-absent; fi
  done
done
for dev in all $downs; do
  for flag in forwarding disable_ipv6; do
    file=/proc/sys/net/ipv6/conf/$dev/$flag
    if [ -r "$file" ]; then say "${dev}_${flag}" "$(cat "$file")"; fi
  done
done

# Count module rules only. Do not print the actual rule lines (they can name
# DNS servers or contain addresses). Hook numbers are positions, 0 = absent.
for family in 4 6; do
  case "$family" in 4) xt=iptables ;; 6) xt=ip6tables ;; esac
  for table in filter nat; do
    if live=$("$xt" -w 3 -t "$table" -S 2>/dev/null); then
      report=$(printf '%s\n' "$live" | awk -v t="$table" '
        $1=="-A" {
          pos[$2]++
          for(i=3;i<NF;i++) if($i=="-j") {
            j=$(i+1)
            if ($2=="FORWARD" && j=="WGKSU_TETHER_FWD" && !fwd) fwd=pos[$2]
            if ($2=="PREROUTING" && j=="WGKSU_TETHER_PRE" && !pre) pre=pos[$2]
            if ($2=="POSTROUTING" && j=="WGKSU_TETHER_POST" && !post) post=pos[$2]
            if ($2=="OUTPUT" && j ~ /^WGKSU_DNS/ && !dns) dns=pos[$2]
            if ($2=="WGKSU_TETHER_POST" && j=="MASQUERADE") masq++
            if ($2=="WGKSU_TETHER_FWD" && j=="ACCEPT") allow++
            if ($2=="WGKSU_TETHER_FWD" && j=="REJECT") reject++
          }
        }
        END {
          if(t=="nat") printf "pre=%d post=%d masq=%d", pre, post, masq
          else printf "forward=%d allow=%d reject=%d", fwd, allow, reject
          printf " dns-output=%d", dns
        }')
      say "IP${family}_${table}" "$report"
      if [ "$family:$table" = 6:filter ]; then
        for down in $downs; do
          summary=$(printf '%s\n' "$live" | awk -v d="$down" '
            $1=="-A" && $2=="FORWARD" && !seen++ {first=($3=="-j" && $4=="WGKSU_TETHER_FWD")}
            $1=="-A" && $2=="WGKSU_TETHER_FWD" && $4==d && $5=="-j" && ($6=="REJECT" || $6=="DROP") {
              if($3=="-i") ingress=1; if($3=="-o") egress=1
            }
            END {printf "first-hook=%d ingress-block=%d egress-block=%d",first,ingress,egress}')
          say "${down}_IP6_BLOCK_RULES" "$summary"
        done
      fi
    else say "IP${family}_${table}" unreadable-or-unavailable; fi
  done
done
if [ -r /proc/sys/net/ipv4/ip_forward ]; then say IPV4_FORWARDING "$(cat /proc/sys/net/ipv4/ip_forward)"; fi

wg_data=/data/adb/wireguard
if [ -r "$wg_data/wgksu" ] && command -v cksum >/dev/null 2>&1; then
  say INSTALLED_WGKSU_CKSUM "$(cksum < "$wg_data/wgksu" | awk '{print $1 ":" $2}')"
else say INSTALLED_WGKSU_CKSUM unavailable; fi
wg=$wg_data/wg
if [ ! -x "$wg" ]; then wg=$(command -v wg 2>/dev/null || true); fi
if [ -n "$wg" ] && ifaces=$("$wg" show interfaces 2>/dev/null); then
  found=0
  for dev in $ifaces; do
    case "$dev" in *[!A-Za-z0-9_.-]*) continue ;; esac
    [ -f "$wg_data/$dev.conf" ] || continue
    found=1
    if grep -q '^SHARE_TETHER=1$' "$wg_data/sharetether.$dev" 2>/dev/null; then say "${dev}_SHARE_TETHER" yes
    else say "${dev}_SHARE_TETHER" no; fi
    if link=$(ip link show dev "$dev" 2>/dev/null); then
      case "$link" in *'<UP,'*|*',UP,'*|*',UP>'*|*'<UP>'*) say "${dev}_WG_LINK" up ;; *) say "${dev}_WG_LINK" down ;; esac
    else say "${dev}_WG_LINK" unreadable; fi
    if out=$(ip -6 addr show dev "$dev" scope global 2>/dev/null); then
      say "${dev}_IPV6_ADDR_TYPES" "$(printf '%s\n' "$out" | addr_summary)"
    else say "${dev}_IPV6_ADDR_TYPES" unreadable; fi
    if allowed=$("$wg" show "$dev" allowed-ips 2>/dev/null); then
      say "${dev}_IPV6_DEFAULT_ALLOWED" "$(printf '%s\n' "$allowed" | tr ' ,\t' '\n' | awk '
        $1=="::/0" {full=1} $1=="::/1" {first=1} $1=="8000::/1" {last=1}
        END {print (full || (first && last)) ? "yes" : "no"}')"
    else say "${dev}_IPV6_DEFAULT_ALLOWED" unreadable; fi
  done
  [ "$found" = 1 ] || say WG_ACTIVE none
else say WG_ACTIVE unknown; fi

if [ -r "$wg_data/tether.active" ]; then
  mode=$(cat "$wg_data/tether.active")
  case "$mode" in
    *'IPv6 blocking failed'*) mode=block-failed ;;
    *'IPv6 blocked'*) mode=blocked ;;
    *'IPv6 unchanged'*) mode=unchanged ;;
    *) mode=not-specified ;;
  esac
  say MODULE_IPV6_MODE "$mode"
  if [ -s "$wg_data/tether.active" ]; then say TETHER_MARKER present; else say TETHER_MARKER empty; fi
else say TETHER_MARKER absent-or-unreadable; fi
say NEXT 'Sharing is off unless SHARE_TETHER is yes for a running tunnel. Test from the tethered client. Full tunnel: IPv4 leaves through WG and IPv6 Internet fails. Split tunnel: only its networks use WG. After the last shared tunnel stops, new connections use the native Android uplink again.'
