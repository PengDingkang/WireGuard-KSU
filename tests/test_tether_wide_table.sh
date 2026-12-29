#!/bin/sh
# Reproduce ncm0's real Android table 1052 with an ip applet that cannot use
# that ID for policy rules. No privileges, live devices or route changes.
# shellcheck disable=SC2034 # Fixture variables are read by sourced functions.
set -e
repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '$0=="case \"$1\" in" {exit} /^load_status_strings$/ {next} {print}' "$repo/wgksu" > "$tmp/lib"
# shellcheck disable=SC1091
. "$tmp/lib"
wg_data=$tmp; log_file=$tmp/log
net=192.168.42.0/24; state=$tmp/rules; export state
: > "$state"
ip() {
  case "$*" in
    '-4 rule show') echo '0: from all lookup local';;
    *'lookup 1052'*) echo "ip: invalid argument '1052' to 'table ID'" >&2; return 1;;
    *) echo "Unexpected applet command: $*" >&2; return 1;;
  esac
}
fail() { echo "FAIL: $*" >&2; exit 1; }
down_prefixes="4 ncm0 192.168.42.0/24 1052"
# A vendor applet that cannot handle this table must never produce a false
# successful apply. The upgrade must repair the resulting journal.
if tether_return_rules 4; then fail 'invalid wide table did not fail closed'; fi
grep -q 'invalid argument' "$log_file"
cat > "$tmp/wgksu-policy" <<'HELPER'
#!/bin/sh
set -e
[ "$1" = policy ] && [ "$2" = -4 ] && [ "$3" = rule ] || exit 2
case "$4" in
  show) cat "$state";;
  add|del)
    [ "$5 $6 $7" = 'pref 0 to' ] && [ "$9" = lookup ] && [ "${10}" = 1052 ] || exit 2
    row="0: from all to $8 lookup ${10}"
    if [ "$4" = add ]; then
      [ ! -f "$state.ignore" ] || exit 0
      printf '%s\n' "$row" >> "$state"
    else grep -vxF "$row" "$state" > "$state.tmp" || :; mv "$state.tmp" "$state"
    fi ;;
  *) exit 2;;
esac
HELPER
chmod 755 "$tmp/wgksu-policy"
touch "$state.ignore"
if tether_return_rules 4; then fail 'trusted successful command even though rule not installed'; fi
rm "$state.ignore"
foreign="0: from all fwmark 17 to 192.168.99.0/24 lookup 1052"
echo "$foreign" > "$state"
tether_return_rules 4
tether_return_rules 4
[ "$(wc -l < "$state")" = 2 ] || fail 'did not repair exactly one wide rule'
grep -Fxq "0: from all to $net lookup 1052" "$state"
grep -Fxq "4 $net 1052" "$tmp/tether.rules"
down_prefixes=""
tether_return_rules 4
[ "$(cat "$state")" = "$foreign" ] || fail 'deleted unrelated rule during cleanup'
[ ! -f "$tmp/tether.rules" ] || fail 'left stale journal'
echo 'wide IPv4 tether table repair, verification, and cleanup passed'
