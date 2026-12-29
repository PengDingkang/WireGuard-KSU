#!/bin/sh

set -e

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' 0 1 2 15
awk '$0 == "case \"$1\" in" {exit} /^case "\${1:-}" in$/ {exit} {print}' "$repo_dir/wgksu" > "$work/lib"
# shellcheck disable=SC1091
. "$work/lib"

wg_data="$work/data"
mkdir -p "$wg_data"

# Force the IPv6 probe down the all-table fallback. With no physical IPv6
# default candidate, it must return without querying ConnectivityService.
get_android_default_table() { return 1; }
route_table_dump() { :; }
get_non_internet_ifaces() {
  : > "$work/connectivity-dump-called"
  echo wlan0
}

[ -z "$(get_underlay_default_route 6)" ] || {
  echo "FAIL: invented IPv6 underlay route without a candidate" >&2
  exit 1
}
[ ! -e "$work/connectivity-dump-called" ] || {
  echo "FAIL: queried ConnectivityService without an IPv6 route candidate" >&2
  exit 1
}
echo "IPv4-only underlay skips ConnectivityService fallback"
