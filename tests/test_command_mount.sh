#!/bin/sh
# shellcheck disable=SC2016 # single-quoted bodies are run by "$test_shell" -c

set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
# Run product scripts under the shell being tested (defaults to sh).
test_shell=${WGKSU_TEST_SHELL:-sh}
test_tmp=$(mktemp -d)
test_data="$test_tmp/data"
test_module="$test_tmp/modules/WireGuard-KSU"

cleanup() {
  rm -rf "$test_tmp"
}
trap cleanup 0 1 2 15

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$test_data" "$test_module" "$test_tmp/bin"
cp -R "$repo_dir/translations" "$test_module/"
cat > "$test_tmp/bin/settings" <<'EOF'
#!/bin/sh
[ "$3" = system_locales ] && printf '%s\n' "${WGKSU_TEST_SETTINGS_LOCALE:-en-US}"
EOF
cat > "$test_tmp/bin/getprop" <<'EOF'
#!/bin/sh
case "$1" in
  persist.sys.locale) printf '%s\n' "${WGKSU_TEST_PERSIST_LOCALE:-}" ;;
  ro.product.locale) printf '%s\n' "${WGKSU_TEST_PRODUCT_LOCALE:-}" ;;
esac
EOF
cat > "$test_tmp/bin/cmd" <<'EOF'
#!/bin/sh
printf 'config: mcc310-mnc260-%s\n' "${WGKSU_TEST_CONFIG_LANGUAGE:-en-rUS}"
EOF
cat > "$test_tmp/bin/pm" <<'EOF'
#!/bin/sh
printf 'pm %s\n' "$*" >> "$WGKSU_TEST_PM_LOG"
case "$1" in
  path)
    for pkg do :; done
    case "$pkg" in
      io.github.pengdingkang.wgstatus)
        [ -f "$WGKSU_TEST_NEW_PACKAGE" ] || exit 1
        echo 'package:/data/app/io.github.pengdingkang.wgstatus/base.apk' ;;
      *) exit 1 ;;
    esac
    ;;
  install) : > "$WGKSU_TEST_NEW_PACKAGE" ;;
  grant) : ;;
  uninstall) rm -f "$WGKSU_TEST_NEW_PACKAGE" ;;
esac
EOF
cat > "$test_tmp/bin/am" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$WGKSU_TEST_AM_LOG"
EOF
chmod 755 "$test_tmp/bin/settings" "$test_tmp/bin/getprop" "$test_tmp/bin/cmd" \
  "$test_tmp/bin/pm" "$test_tmp/bin/am"
export WGKSU_TEST_NEW_PACKAGE="$test_tmp/new-package"
export WGKSU_TEST_AM_LOG="$test_tmp/am.log"
export WGKSU_TEST_PM_LOG="$test_tmp/pm.log"
printf 'existing user config\n' > "$test_data/wg0.conf"
cat > "$test_tmp/wg" <<'EOF'
#!/bin/sh
case "$1" in
  genkey) echo test-private-key ;;
  pubkey) cat >/dev/null; echo test-public-key ;;
  *) exit 1 ;;
esac
EOF
chmod 755 "$test_tmp/wg"
sed -e "s|^wg_data=.*|wg_data=\"$test_data\"|" \
    -e "s|^wg_module=.*|wg_module=\"$test_module\"|" \
    "$repo_dir/wgksu" > "$test_tmp/wgksu"
sed -e "s|^wg_data=.*|wg_data=\"$test_data\"|" \
    -e "s|^wg_module=.*|wg_module=\"$test_module\"|" \
    "$repo_dir/customize.sh" > "$test_tmp/customize.sh"

install_module_fixture() {
  stage="$test_tmp/$1"
  test_ksu=false
  test_apatch=false
  case "${2:-magisk}" in
    kernelsu) test_ksu=true ;;
    apatch) test_apatch=true ;;
  esac
  mkdir -p "$stage"
  mkdir -p "$stage/companion"
  printf 'new companion APK fixture\n' > "$stage/companion/wgksu-status.apk"
  cp "$test_tmp/wg" "$stage/wg"
  cp "$test_tmp/wg" "$stage/wgksu-policy"
  mkdir -p "$stage/scripts"
  cp "$repo_dir/scripts/tether-check.sh" "$stage/scripts/"
  if [ "$1" = missing-helper ]; then rm "$stage/scripts/tether-check.sh"; fi
  cp "$test_tmp/wgksu" "$stage/wgksu"
  cp "$repo_dir/service.sh" "$repo_dir/boot-completed.sh" "$stage/"
  chmod 644 "$stage/service.sh" "$stage/boot-completed.sh"
  cp -R "$repo_dir/translations" "$stage/"
  cp "$repo_dir/wg0.conf.example" "$stage/wg0.conf.example"
  : > "$test_tmp/install-ui.log"
  BOOTMODE=true KSU="$test_ksu" KSU_VER=test KSU_VER_CODE=30000 APATCH="$test_apatch" \
    API=36 MAGISK_VER=test MAGISK_VER_CODE=30000 \
    MODPATH="$stage" WGKSU_TEST_UI_LOG="$test_tmp/install-ui.log" \
    PATH="$test_tmp/bin:$PATH" "$test_shell" -c '
      ui_print() { printf "%s\n" "$*" >> "$WGKSU_TEST_UI_LOG"; }
      abort() { echo "$*" >&2; exit 1; }
      set_perm() { chmod "$4" "$1"; }
      set_perm_recursive() { :; }
      . "$1"
    ' sh "$test_tmp/customize.sh" || return 1
  [ -x "$stage/service.sh" ] || fail "service.sh is missing or not executable"
  [ -x "$stage/boot-completed.sh" ] || fail "boot-completed.sh is missing or not executable"
}

for file in wg wgksu wgksu-policy tether-check.sh; do echo old > "$test_data/$file"; done
if install_module_fixture missing-helper 2>/dev/null; then fail "accepted a missing tether helper"; fi
for file in wg wgksu wgksu-policy tether-check.sh; do
  [ "$(cat "$test_data/$file")" = old ] || fail "$file replaced after a failed upgrade"
done
install_module_fixture fresh
[ ! -f "$test_data/notification" ] || fail "fresh install unexpectedly enabled notifications"
[ -f "$stage/skip_mount" ] || fail "fresh install unexpectedly enables mounting"
[ "$(cat "$test_data/mount_enabled")" = 0 ] || fail "default setting is not disabled"
[ "$(cat "$test_data/root_framework")" = magisk ] || fail "framework was not recorded"
[ -x "$stage/system/bin/wg" ] || fail "optional mounted command is missing"
[ -x "$test_data/wgksu-policy" ] || fail "policy helper not installed"
[ ! -e "$stage/system/bin/wgksu-policy" ] || fail "policy helper should be private"
grep -q 'Installation complete' "$test_tmp/install-ui.log" ||
  fail "English installer messages were not loaded"

# An upgrade updates the companion of users who enabled notifications, and
# leaves it alone for everybody else.
printf 'NOTIFICATION_ENABLED=1\n' > "$test_data/notification"
install_module_fixture enabled-notification-upgrade
[ "$(cat "$test_data/notification")" = 'NOTIFICATION_ENABLED=1' ] || fail "upgrade changed the notification setting"
[ -f "$WGKSU_TEST_NEW_PACKAGE" ] || fail "new companion APK was not installed during upgrade"
grep -q '^pm install -r -g .*companion/wgksu-status.apk$' "$WGKSU_TEST_PM_LOG" ||
  fail "upgrade did not install the module's companion APK"
grep -q 'pm grant io.github.pengdingkang.wgstatus android.permission.POST_NOTIFICATIONS' "$WGKSU_TEST_PM_LOG" ||
  fail "upgrade did not grant notification permission"
grep -q 'io.github.pengdingkang.wgstatus.UPDATE.*--es state stopped' "$WGKSU_TEST_AM_LOG" ||
  fail "upgrade did not publish an initial notification"

printf 'NOTIFICATION_ENABLED=0\n' > "$test_data/notification"
rm -f "$WGKSU_TEST_NEW_PACKAGE"
install_module_fixture disabled-notification-upgrade
[ "$(cat "$test_data/notification")" = 'NOTIFICATION_ENABLED=0' ] ||
  fail "upgrade overwrote an explicit notification disable"
[ ! -f "$WGKSU_TEST_NEW_PACKAGE" ] || fail "upgrade ignored an explicit notification disable"
rm -f "$test_data/notification"

WGKSU_TEST_SETTINGS_LOCALE=ru-RU,en-US install_module_fixture russian-language
grep -q 'Установка завершена' "$test_tmp/install-ui.log" ||
  fail "Russian installer messages were not loaded"

WGKSU_TEST_SETTINGS_LOCALE=es-ES \
  WGKSU_TEST_PERSIST_LOCALE='' \
  WGKSU_TEST_PRODUCT_LOCALE='' \
  WGKSU_TEST_CONFIG_LANGUAGE=fr-rFR \
  install_module_fixture unsupported-language
grep -q 'Installation complete' "$test_tmp/install-ui.log" ||
  fail "unsupported installer locale did not fall back to English"

"$test_shell" "$test_data/wgksu" mount disable >/dev/null
[ -f "$test_module/skip_mount" ] || fail "disable did not create skip_mount"
[ "$("$test_shell" "$test_data/wgksu" mount status)" = 0 ] || fail "disabled status is wrong"
install_module_fixture disabled-upgrade
[ -f "$stage/skip_mount" ] || fail "upgrade lost disabled setting"

# A conflicting PATH tool must never replace the module's private tools.
printf '#!/bin/sh\nexit 77\n' > "$test_tmp/bin/wg"
chmod 755 "$test_tmp/bin/wg"
keys=$(PATH="$test_tmp/bin:$PATH" "$test_shell" "$test_data/wgksu" genkey)
echo "$keys" | grep -q 'Public Key:  test-public-key' ||
  fail "unmounted command used the PATH tool instead of its private binary"

"$test_shell" "$test_data/wgksu" mount enable >/dev/null
[ ! -e "$test_module/skip_mount" ] || fail "enable did not remove skip_mount"
install_module_fixture enabled-upgrade
[ ! -e "$stage/skip_mount" ] || fail "upgrade lost enabled setting"
[ "$("$test_shell" "$test_data/wgksu" mount status)" = 1 ] || fail "enabled status is wrong"

# Preserve users who disabled mounting externally before this setting existed.
rm "$test_data/mount_enabled"
touch "$test_module/skip_mount"
install_module_fixture migrated-upgrade
[ -f "$stage/skip_mount" ] || fail "upgrade lost existing skip_mount"
[ "$(cat "$test_data/mount_enabled")" = 0 ] || fail "existing skip_mount was not migrated"

# A legacy install without a saved choice also switches to the new default.
rm "$test_data/mount_enabled" "$test_module/skip_mount"
install_module_fixture legacy-upgrade kernelsu
[ -f "$stage/skip_mount" ] || fail "legacy upgrade did not default to mountless"
[ "$(cat "$test_data/root_framework")" = kernelsu ] || fail "KernelSU was not recorded"
cp "$stage/skip_mount" "$test_module/skip_mount"
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 0 ] || fail "KernelSU without a metamodule supports mounting"
if "$test_shell" "$test_data/wgksu" mount enable >/dev/null 2>&1; then
  fail "enabled mounting without a provider"
fi
[ -f "$test_module/skip_mount" ] || fail "rejected enable changed skip_mount"
[ "$(cat "$test_data/mount_enabled")" = 0 ] || fail "rejected enable changed saved choice"

provider="$test_tmp/modules/custom-provider"
mkdir -p "$provider"
printf 'metamodule=true\n' > "$provider/module.prop"
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 0 ] || fail "install-only metamodule was accepted"
touch "$provider/metamount.sh"
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 1 ] || fail "custom mounting provider was not detected"
"$test_shell" "$test_data/wgksu" mount enable >/dev/null
install_module_fixture ksu-enabled-upgrade kernelsu
[ ! -e "$stage/skip_mount" ] || fail "KernelSU upgrade lost explicitly enabled choice"
touch "$provider/disable"
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 0 ] || fail "disabled provider was accepted"
"$test_shell" "$test_data/wgksu" mount disable >/dev/null
rm "$provider/disable"
touch "$provider/remove"
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 0 ] || fail "removed provider was accepted"
rm "$provider/remove"

# Respect KernelSU's selected provider even when another module looks usable.
ln -s "$provider" "$test_tmp/metamodule"
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 1 ] || fail "selected provider was not detected"
touch "$provider/disable"
mkdir -p "$test_tmp/modules/other-provider"
printf 'metamodule=1\n' > "$test_tmp/modules/other-provider/module.prop"
touch "$test_tmp/modules/other-provider/metamount.sh"
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 0 ] || fail "bypassed disabled selected provider"

install_module_fixture apatch-fresh apatch
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 1 ] || fail "APatch incorrectly requires a metamodule"
install_module_fixture magisk-again magisk
[ "$("$test_shell" "$test_data/wgksu" mount supported)" = 1 ] || fail "Magisk incorrectly requires a metamodule"

if "$test_shell" "$test_data/wgksu" mount invalid >/dev/null 2>&1; then
  fail "invalid command succeeded"
fi
[ "$(cat "$test_data/wg0.conf")" = 'existing user config' ] || fail "user config changed"

echo "command mount defaults, providers, toggle, upgrade and private-tool tests passed"
