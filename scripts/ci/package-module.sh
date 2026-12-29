#!/bin/sh

set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 OUTPUT.zip" >&2
  exit 2
fi

package_path=$1
case "$package_path" in
  *.zip) ;;
  *)
    echo "Package path must end in .zip: $package_path" >&2
    exit 2
    ;;
esac

# A local prebuilt wg may not have the sidecar written by build-wg.sh.
glibc_version=${WG_GLIBC_VERSION:-}
if [ -z "$glibc_version" ] && [ -f dist/wg.glibc ]; then
  read -r wg_digest glibc_version < dist/wg.glibc
  [ "$wg_digest" = "$(sha256sum wg | cut -d' ' -f1)" ] || glibc_version=""
fi
if ! printf '%s\n' "$glibc_version" | grep -Eq '^[0-9]+\.[0-9]+$'; then
  echo "Rebuild wg with scripts/ci/build-wg.sh or set WG_GLIBC_VERSION for the prebuilt binary." >&2
  exit 1
fi

mkdir -p "$(dirname "$package_path")"
package_tmp="${package_path%.zip}.tmp.$$.zip"
companion_apk="companion/wgksu-status.apk"
companion_tmp=""
companion_backup=""
had_companion_apk=0
generated_apk=0

cleanup() {
  rm -f "$package_tmp"
  [ -z "$companion_tmp" ] || rm -f "$companion_tmp"
  if [ "$generated_apk" = 1 ]; then
    if [ "$had_companion_apk" = 1 ] && [ -f "$companion_backup" ]; then
      cp "$companion_backup" "$companion_apk"
    else
      rm -f "$companion_apk"
    fi
  fi
  [ -z "$companion_backup" ] || rm -f "$companion_backup"
}
trap cleanup 0 1 2 15

# The companion is optional and is built only for the distributable package;
# no prebuilt APK or signing key is kept in the source tree.  CI provides an
# Android SDK (or callers may set ANDROID_SDK_DIR/ANDROID_JAR explicitly).
generated_apk=1
if [ -f "$companion_apk" ]; then
  had_companion_apk=1
  companion_backup=$(mktemp "${TMPDIR:-/tmp}/wgksu-status-backup.XXXXXX")
  cp "$companion_apk" "$companion_backup"
fi
companion_entry=""
if [ "${WGKSU_SKIP_COMPANION:-0}" = 1 ]; then
  # Local builds without an Android SDK and JDK. `notification enable` then
  # reports that the companion is not available.
  echo "Packaging without the notification companion" >&2
else
  companion_tmp=$(mktemp "${TMPDIR:-/tmp}/wgksu-status.XXXXXX")
  rm -f "$companion_tmp"
  companion/build-apk.sh "$companion_tmp"
  cp "$companion_tmp" "$companion_apk"
  companion_entry=$companion_apk
fi

# A private routing helper with a static musl runtime. No platform linker or
# Android SDK needed.
"${ZIG:-zig}" cc -target aarch64-linux-musl -std=c11 -Oz -static -s \
  -Wall -Wextra -Werror -Wl,-z,max-page-size=65536 -Wl,--build-id=none \
  tools/tetherctl/policy.c -o wgksu-policy

{
  tools_version=$(cat CORE_VERSION)
  printf 'wg (wireguard-tools v%s) is licensed under GPL-2.0, see below.\n' "$tools_version"
  printf 'Source: https://git.zx2c4.com/wireguard-tools/tag/?h=v%s\n' "$tools_version"
  printf 'Build script: scripts/ci/build-wg.sh in the module repository.\n\n'
  printf 'wg statically links the GNU C Library (glibc %s), licensed under LGPL-2.1-or-later.\n' "$glibc_version"
  printf 'Copyright Free Software Foundation, Inc.\n'
  printf 'Source: https://ftp.gnu.org/gnu/glibc/glibc-%s.tar.xz\n\n' "$glibc_version"
  printf 'wgksu-policy statically links musl and Zig compiler_rt, see below.\n'
  for notice in MUSL-COPYRIGHT ZIG-LICENSE GPL-2.0 LGPL-2.1; do
    printf '\n==================== %s ====================\n\n' "$notice"
    cat "tools/licenses/$notice"
  done
} > third-party-notices.txt

# shellcheck disable=SC2086 # The companion entry is one path or nothing.
zip -qr "$package_tmp" \
  META-INF webroot translations $companion_entry \
  service.sh boot-completed.sh customize.sh uninstall.sh \
  wgksu wg wgksu-policy scripts/tether-check.sh third-party-notices.txt wg0.conf.example \
  module.prop

mv -f "$package_tmp" "$package_path"
if [ "$generated_apk" = 1 ]; then
  if [ "$had_companion_apk" = 1 ]; then
    cp "$companion_backup" "$companion_apk"
  else
    rm -f "$companion_apk"
  fi
  [ -z "$companion_tmp" ] || rm -f "$companion_tmp"
  [ -z "$companion_backup" ] || rm -f "$companion_backup"
  companion_tmp=""
  companion_backup=""
  generated_apk=0
fi
trap - 0 1 2 15
