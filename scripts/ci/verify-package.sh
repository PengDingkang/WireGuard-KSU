#!/bin/sh

set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 PACKAGE.zip" >&2
  exit 2
fi

package_path=$1
package_list=$(mktemp)

cleanup() {
  rm -f "$package_list"
  rm -f "${package_list}.apk"
}
trap cleanup 0 1 2 15

unzip -tq "$package_path"
unzip -Z -1 "$package_path" | tee "$package_list"

required_paths="
META-INF/com/google/android/update-binary
META-INF/com/google/android/updater-script
webroot/index.html
webroot/locales/en.json
webroot/locales/ru.json
webroot/locales/zh-CN.json
translations/en/strings.sh
translations/ru/strings.sh
translations/zh/strings.sh
service.sh
boot-completed.sh
customize.sh
uninstall.sh
wgksu
wg
wgksu-policy
scripts/tether-check.sh
third-party-notices.txt
wg0.conf.example
module.prop
"

if [ "${WGKSU_SKIP_COMPANION:-0}" != 1 ]; then
  required_paths="$required_paths companion/wgksu-status.apk"
fi

for required_path in $required_paths; do
  if ! grep -Fxq "$required_path" "$package_list"; then
    echo "Missing package entry: $required_path" >&2
    exit 1
  fi
  if [ "$required_path" != companion/wgksu-status.apk ] &&
      ! unzip -p "$package_path" "$required_path" | cmp -s - "$required_path"; then
    echo "Package entry differs from source: $required_path" >&2
    exit 1
  fi
done

# The companion is generated during packaging, so compare its APK container
# structure rather than against a checked-in binary. This ensures the module
# contains a complete Android package without retaining generated artifacts.
if [ "${WGKSU_SKIP_COMPANION:-0}" != 1 ]; then
  unzip -p "$package_path" companion/wgksu-status.apk > "${package_list}.apk"
  unzip -tq "${package_list}.apk"
  apk_entries=$(unzip -Z -1 "${package_list}.apk")
  for apk_entry in AndroidManifest.xml classes.dex resources.arsc; do
    if ! printf '%s\n' "$apk_entries" | grep -Fxq "$apk_entry"; then
      echo "Companion APK is missing $apk_entry" >&2
      exit 1
    fi
  done
  rm -f "${package_list}.apk"
fi

if [ "$(unzip -p "$package_path" wgksu-policy | wc -c)" -gt 131072 ]; then
  echo "Oversized private routing helper" >&2; exit 1
fi

for notice in 'GNU GENERAL PUBLIC LICENSE' 'Zig contributors' 'musl as a whole' 'GNU C Library (glibc ' 'GNU LESSER GENERAL PUBLIC LICENSE'; do
  if ! unzip -p "$package_path" third-party-notices.txt | grep -Fq "$notice"; then
    echo "third-party-notices.txt is missing: $notice" >&2
    exit 1
  fi
done

unzip -p "$package_path" third-party-notices.txt |
  grep -Eq 'glibc [0-9]+\.[0-9]+\)' || { echo 'Missing target glibc version' >&2; exit 1; }

for forbidden_pattern in \
  '^\.git/' \
  '^\.github/' \
  '^tests/' \
  '^scripts/ci/' \
  '^README\.md$' \
  '^LICENSE$' \
  '^changelog\.md$' \
  '^CORE_VERSION$'; do
  if grep -Eq "$forbidden_pattern" "$package_list"; then
    echo "Forbidden package entry matching: $forbidden_pattern" >&2
    exit 1
  fi
done

duplicate_paths=$(sort "$package_list" | uniq -d)
if [ -n "$duplicate_paths" ]; then
  echo "Duplicate package entries:" >&2
  echo "$duplicate_paths" >&2
  exit 1
fi
