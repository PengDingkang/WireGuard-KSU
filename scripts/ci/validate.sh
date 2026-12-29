#!/bin/sh

set -eu

scripts="
customize.sh
service.sh
boot-completed.sh
uninstall.sh
wgksu
translations/en/strings.sh
translations/ru/strings.sh
translations/zh/strings.sh
tests/test_endpoint_route_locks.sh
tests/test_worker_safety.sh
tests/test_start_endpoints.sh
tests/test_boot_start.sh
tests/test_boot_stages.sh
tests/test_daemon_backoff.sh
tests/test_customize_notification_cleanup.sh
tests/test_command_mount.sh
tests/test_localized_description.sh
tests/test_ipv6_routing.sh
tests/test_autotunnel.sh
tests/test_dns_redirect.sh
tests/test_tether_wide_table.sh
tests/test_tether_scope.sh
tests/test_tether_handoff.sh
scripts/tether-check.sh
tests/test_dns_resolution.sh
tests/test_underlay_poll.sh
tests/test_uninstall_cleanup.sh
tests/test_notification.sh
tests/test_reviewer_regressions.sh
tests/test_settings_and_parsing.sh
tests/helpers/busybox
tests/helpers/mock-settings
tests/helpers/busybox-no-flock
tests/helpers/delayed-wgksu-holder
tests/helpers/wgksu-fail-once
scripts/ci/validate.sh
scripts/ci/build-wg.sh
scripts/ci/package-module.sh
scripts/ci/verify-package.sh
scripts/ci/publish-update.sh
"

for script in $scripts; do
  sh -n "$script"
  if [ "$script" = "customize.sh" ] || [ "$script" = "wgksu" ] || [ "$script" = "service.sh" ]; then
    shellcheck -x "$script"
  else
    shellcheck "$script"
  fi
done

sh tests/test_endpoint_route_locks.sh
sh tests/test_worker_safety.sh
sh tests/test_start_endpoints.sh
sh tests/test_boot_start.sh
sh tests/test_boot_stages.sh
sh tests/test_notification.sh --startup
sh tests/test_daemon_backoff.sh
sh tests/test_customize_notification_cleanup.sh
sh tests/test_command_mount.sh
sh tests/test_localized_description.sh
sh tests/test_ipv6_routing.sh
sh tests/test_autotunnel.sh
sh tests/test_dns_redirect.sh
sh tests/test_tether_wide_table.sh
sh tests/test_tether_scope.sh
sh tests/test_tether_handoff.sh
sh tests/test_dns_resolution.sh
sh tests/test_underlay_poll.sh
sh tests/test_uninstall_cleanup.sh
sh tests/test_reviewer_regressions.sh
sh tests/test_settings_and_parsing.sh
if command -v mksh >/dev/null 2>&1; then
  WGKSU_TEST_SHELL=mksh mksh tests/test_boot_stages.sh
  WGKSU_TEST_SHELL=mksh mksh tests/test_notification.sh --startup
  WGKSU_TEST_SHELL=mksh mksh tests/test_reviewer_regressions.sh
  mksh tests/test_settings_and_parsing.sh
  mksh tests/test_worker_safety.sh
fi
if command -v busybox >/dev/null 2>&1; then
  (
    # Child fixtures take a single executable name, including with a private PATH.
    shell_dir=$(mktemp -d)
    trap 'rm -rf "$shell_dir"' 0
    ln -s "$(command -v busybox)" "$shell_dir/sh"
    WGKSU_TEST_SHELL="$shell_dir/sh" busybox sh tests/test_boot_stages.sh
    WGKSU_TEST_SHELL="$shell_dir/sh" busybox sh tests/test_notification.sh --startup
    WGKSU_TEST_SHELL="$shell_dir/sh" busybox sh tests/test_reviewer_regressions.sh
    busybox sh tests/test_settings_and_parsing.sh
    busybox sh tests/test_worker_safety.sh
  )
fi
mkdir -p dist
cc -std=c11 -Wall -Wextra -Werror tools/tetherctl/policy.c -o dist/tetherctl-host
cc -std=c11 -Wall -Wextra -Werror tests/helpers/test-tether-policy.c -o dist/test-tether-policy
dist/test-tether-policy
sh tests/test_notification.sh
if command -v mksh >/dev/null 2>&1; then
  WGKSU_TEST_SHELL=mksh mksh tests/test_notification.sh
fi
python3 tests/test_notification_builder.py
python3 tests/test_webui_static.py
node tests/test_webui_runtime.mjs
python3 tests/test_release_update.py
