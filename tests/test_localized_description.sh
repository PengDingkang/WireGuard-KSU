#!/bin/sh

set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
# Run product scripts under the shell being tested (defaults to sh).
test_shell=${WGKSU_TEST_SHELL:-sh}
test_tmp=$(mktemp -d)
test_data="$test_tmp/data"
test_module="$test_tmp/modules/WireGuard-KSU"
test_update="$test_tmp/modules_update/WireGuard-KSU"
test_bin="$test_tmp/bin"
test_wgksu="$test_tmp/wgksu"
description_file="$test_tmp/description"

cleanup() {
  rm -rf "$test_tmp"
}
trap cleanup 0 1 2 15

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$test_data" "$test_module" "$test_bin"
cp -R "$repo_dir/translations" "$test_module/"
sed -e "s|^wg_data=.*|wg_data=\"$test_data\"|" \
    -e "s|^wg_module=.*|wg_module=\"$test_module\"|" \
    -e "s|^wg_module_update=.*|wg_module_update=\"$test_update\"|" \
    "$repo_dir/wgksu" > "$test_wgksu"

cat > "$test_bin/settings" <<'EOF'
#!/bin/sh
printf '%s\n' "${WGKSU_TEST_SETTINGS_LOCALE:-}"
EOF
cat > "$test_bin/getprop" <<'EOF'
#!/bin/sh
case "$1" in
  persist.sys.locale) printf '%s\n' "${WGKSU_TEST_PERSIST_LOCALE:-}" ;;
  ro.product.locale) printf '%s\n' "${WGKSU_TEST_PRODUCT_LOCALE:-}" ;;
esac
EOF
cat > "$test_bin/cmd" <<'EOF'
#!/bin/sh
printf 'config: mcc310-mnc260-%s\n' "${WGKSU_TEST_CONFIG_LANGUAGE:-en-rUS}"
EOF
cat > "$test_bin/ksud" <<'EOF'
#!/bin/sh
printf '%s\n' "$5" > "$WGKSU_TEST_DESCRIPTION_FILE"
EOF
cat > "$test_bin/ip" <<'EOF'
#!/bin/sh
case "$1" in
  link)
    [ "$3" = wg0 ] || exit 1
    printf '10: wg0: <POINTOPOINT,UP> mtu 1420 state UNKNOWN\n'
    ;;
  -4)
    printf '    inet 10.8.0.2/24 scope global wg0\n'
    ;;
  *)
    exit 1
    ;;
esac
EOF
chmod 755 "$test_bin/"*

run_wgksu() {
  PATH="$test_bin:$PATH" \
    WGKSU_TEST_SETTINGS_LOCALE="${WGKSU_TEST_SETTINGS_LOCALE:-}" \
    WGKSU_TEST_PERSIST_LOCALE="${WGKSU_TEST_PERSIST_LOCALE:-}" \
    WGKSU_TEST_PRODUCT_LOCALE="${WGKSU_TEST_PRODUCT_LOCALE:-}" \
    WGKSU_TEST_CONFIG_LANGUAGE="${WGKSU_TEST_CONFIG_LANGUAGE:-en-rUS}" \
    WGKSU_TEST_DESCRIPTION_FILE="$description_file" \
    "$test_shell" "$test_wgksu" "$@"
}

run_status() {
  run_wgksu status >/dev/null
}

WGKSU_TEST_SETTINGS_LOCALE=ru-RU,en-US run_status
[ "$(cat "$description_file")" = "⏹ Остановлен" ] ||
  fail "Russian stopped description was not selected"

if start_output=$(WGKSU_TEST_SETTINGS_LOCALE=ru-RU run_wgksu start missing 2>&1); then
  fail "missing config unexpectedly started"
fi
case "$start_output" in
  *"ОШИБКА: конфиг не найден: $test_data/missing.conf"*) ;;
  *) fail "Russian config-not-found message was not selected" ;;
esac

WGKSU_TEST_SETTINGS_LOCALE=en-US run_status
[ "$(cat "$description_file")" = "⏹ Stopped" ] ||
  fail "English stopped description was not selected"

WGKSU_TEST_SETTINGS_LOCALE=es-ES \
  WGKSU_TEST_PERSIST_LOCALE=ru-RU run_status
[ "$(cat "$description_file")" = "⏹ Остановлен" ] ||
  fail "persistent locale fallback was not selected"

WGKSU_TEST_SETTINGS_LOCALE=es-ES \
  WGKSU_TEST_PERSIST_LOCALE='' \
  WGKSU_TEST_PRODUCT_LOCALE='' \
  WGKSU_TEST_CONFIG_LANGUAGE=ru-rRU run_status
[ "$(cat "$description_file")" = "⏹ Остановлен" ] ||
  fail "activity config locale fallback was not selected"

WGKSU_TEST_SETTINGS_LOCALE=es-ES \
  WGKSU_TEST_PERSIST_LOCALE='' \
  WGKSU_TEST_PRODUCT_LOCALE=fr-FR run_status
[ "$(cat "$description_file")" = "⏹ Stopped" ] ||
  fail "unsupported locale did not fall back to English"

printf '[Interface]\n' > "$test_data/wg0.conf"
cat > "$test_data/wg" <<'EOF'
#!/bin/sh
case "$*" in
  'show interfaces') echo wg0 ;;
  'show wg0') : ;;
  *) exit 1 ;;
esac
EOF
chmod 755 "$test_data/wg"
WGKSU_TEST_SETTINGS_LOCALE=ru-RU run_status
[ "$(cat "$description_file")" = "✅ Работает | wg0: 10.8.0.2" ] ||
  fail "Russian running description did not include the interface address"

# Dual-stack IPv4 + IPv6 description and Simplified Chinese localization
cat > "$test_bin/ip" <<'EOF'
#!/bin/sh
case "$1" in
  link)
    [ "$3" = wg0 ] || exit 1
    printf '10: wg0: <POINTOPOINT,UP> mtu 1420 state UNKNOWN\n'
    ;;
  -4)
    printf '    inet 10.10.10.4/32 scope global wg0\n'
    ;;
  -6)
    printf '    inet6 fe80::1/64 scope link wg0\n'
    printf '    inet6 fd42:42:42::2/128 scope global wg0\n'
    ;;
  *)
    exit 1
    ;;
esac
EOF
chmod 755 "$test_bin/ip"
WGKSU_TEST_SETTINGS_LOCALE=en-US run_status
[ "$(cat "$description_file")" = "✅ Running | wg0: 10.10.10.4, fd42:42:42::2" ] ||
  fail "Dual-stack description did not include both IPv4 and IPv6: $(cat "$description_file")"
WGKSU_TEST_SETTINGS_LOCALE=zh-CN run_status
[ "$(cat "$description_file")" = "✅ 运行中 | wg0: 10.10.10.4, fd42:42:42::2" ] ||
  fail "Chinese dual-stack description mismatch: $(cat "$description_file")"

status_output=$(WGKSU_TEST_SETTINGS_LOCALE=ru-RU run_wgksu status 2>&1)
case "$status_output" in
  *"wg0 запущен"* ) ;;
  *) fail "Russian interface status was not selected" ;;
esac
case "$status_output" in
  *"wg0 автозапуск при загрузке: включено"* ) ;;
  *) fail "Russian boot auto-start status was not selected" ;;
esac
case "$status_output" in
  *"wg0 не гасить связь: отключено"* ) ;;
  *) fail "Russian stay-awake status was not selected" ;;
esac

stay_output=$(WGKSU_TEST_SETTINGS_LOCALE=ru-RU run_wgksu stay-awake status wg0 2>&1)
case "$stay_output" in
  *"не гасить связь wg0: 0"* ) ;;
  *) fail "numeric stay-awake command output changed" ;;
esac

mv "$test_module/translations/zh" "$test_tmp/zh"
if msg=$(WGKSU_TEST_SETTINGS_LOCALE=zh-CN run_wgksu start missing 2>&1); then fail "started a missing config"; fi
case "$msg" in
  *"ERROR: config not found: $test_data/missing.conf"*) ;;
  *) fail "no English fallback while upgrading a module without zh: $msg" ;;
esac
mv "$test_tmp/zh" "$test_module/translations/zh"

# Until the reboot the new CLI runs with the previous module still active.
# Its strings must come from the staged update, not print empty lines.
toggle_usage() {
  sed -n 's/^msg_usage_iface_toggle="\(.*\)"$/\1/p' "$1"
}
mkdir -p "$test_update"
cp -R "$repo_dir/translations" "$test_update/"
for strings in "$test_module"/translations/*/strings.sh; do
  sed '/^msg_usage_iface_toggle=/d' "$strings" > "$strings.old" && mv "$strings.old" "$strings"
done
msg=$(WGKSU_TEST_SETTINGS_LOCALE=zh-CN run_wgksu strict-dns bogus wg0 2>&1 || :)
[ "$msg" = "$(toggle_usage "$repo_dir/translations/zh/strings.sh")" ] ||
  fail "staged translations were not used before the reboot: [$msg]"

# Without a staged update, a key missing from one translation falls back to
# English instead of printing nothing.
rm -rf "$test_tmp/modules_update"
cp "$repo_dir/translations/en/strings.sh" "$test_module/translations/en/strings.sh"
msg=$(WGKSU_TEST_SETTINGS_LOCALE=zh-CN run_wgksu strict-dns bogus wg0 2>&1 || :)
[ "$msg" = "$(toggle_usage "$repo_dir/translations/en/strings.sh")" ] ||
  fail "a missing zh key did not fall back to English: [$msg]"

echo "localized module description tests passed"
