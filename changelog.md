# WireGuard KSU v1.3.1

## New per-tunnel options, off by default

- **Strict DNS** (`wgksu strict-dns enable <interface>`): the whole device uses the tunnel's `DNS =` servers while it runs. When off, `DNS =` is ignored, as in v1.3.0. See the README for the device-wide effects.
- **Sharing with hotspot and USB clients** (`wgksu share-tether enable <interface>`): clients can use the tunnel over IPv4. Their IPv6 is blocked only for a full tunnel.
- **Auto-Tunnel**: start and stop tunnels by Wi-Fi name or active SIM, normally within about 10 seconds of a network change. Stopping a tunnel by hand pauses its rules.
- **Status notification** (`wgksu notification enable`): installs a small companion app and removes it again when disabled. The lock screen shows no addresses or network names, and the buttons require unlocking on Android 12 and later.

## Dual-stack tunnels

- Support IPv6 addresses, endpoints and `AllowedIPs`. Adapt the MTU and TCP MSS to the current network.
- Install an overlapping `AllowedIPs` prefix behind the connected LAN route (metric 2000) so it takes over when the LAN disconnects. Recheck priorities when joining Wi-Fi.
- Undo a failed start completely, and reject conflicting routes with the same prefix. Log when more specific routes take priority over another full tunnel.
- When an endpoint's domain name moves to a new address, look it up on the physical network if the tunnel itself no longer works.

## Uninstalling

- After an uninstall, restore changed Android settings and remove the companion app once the next boot has completed. Stop all tunnels before you *disable* the module: a disabled module cannot restore anything.

## Boot autostart and route recovery

- Add `service.sh` so Magisk also runs boot auto-start, coordinating boot stages across normal and soft reboots and honoring global and per-interface settings.
- Automatically restore missing `AllowedIPs` routes for tunnels left running after a soft reboot during startup and subsequent network repairs, without a manual restart. Restore physical endpoint routes first so outer tunnel traffic does not loop back.
- Avoid duplicate default routes and never overwrite routes owned by other interfaces; continue repairing unaffected prefixes and interfaces when conflicts occur, and keep already-running tunnels up with a warning if some routes cannot yet be restored.

## Icons

- Redesign the companion launcher icon, including adaptive and monochrome variants, and refresh the connected and disconnected status-bar icons.

## WebUI privacy and layout

- Enable sensitive-data masking by default with a persistent switch in Settings saved on this device. A compact top-bar icon replaces the full-width banner, showing masked, temporary or off states and a countdown for 30-second temporary views of the current section or key box that end when leaving the page.
- Keep private/local IP ranges, ports, `ListenPort` and SIM network names visible, while showing only the leading parts of public IPv4 and IPv6 addresses (such as `203.0.•.•` and `2408:8207:••••`) and preserving `0.0.0.0/0` and `::/0`.
- Keep keys, domain names and Wi-Fi names hidden in previews, logs, diagnostics, on-screen messages and copied text—including standalone domains and known Wi-Fi names—while leaving common file names such as `wg0.conf` and `service.sh`, recognized package names, version numbers and paths readable.
- Known limitation: untagged historical Wi-Fi names are hidden only when they match the current Wi-Fi or rule/saved Wi-Fi settings; unrecognized older names may remain visible.
- Show masked configuration previews by default when entering editing or switching interfaces, and keep the temporary-reveal button working after switching tabs or interfaces.
- Keep unsaved edits only in memory for each interface when leaving editing or switching interfaces, resumable with **Continue Editing**. Warn if the configuration changed elsewhere, never write drafts to disk automatically, and block saving masked text.
- Tidy spacing around headings (including Wi-Fi rules), cards and controls, make Wi-Fi mode options equal-sized, keep log timestamps on one line, and improve narrow, landscape and desktop layouts.

# WireGuard KSU v1.3.0

## Localization and WebUI

- Add English and Russian translations for the installer, `wgksu` messages, and the KernelSU module description. The module follows the Android system language and falls back to English.
- Add English, Russian, and Simplified Chinese WebUI translations. The WebUI selects the language automatically and localizes interface status, handshake times, DNS re-resolution intervals, and action messages.
- Fix duplicate WebUI status rendering and provide English, Simplified Chinese, and Russian READMEs with language links.

## Releases and updates

- Include and verify the shell and WebUI translation files in the module ZIP. Expand regression coverage for the installer, CLI, and localized module description.
- Publish updater metadata only for stable releases whose public ZIP matches the local package. Link to the changelog at the release tag and retry concurrent metadata updates while preserving newer advertised versions.

Thanks to @LegacyFreeman for the English and Russian localization and WebUI updates. [PR #5](https://github.com/PengDingkang/WireGuard-KSU/pull/5)

# WireGuard KSU v1.2.0

## Upgrade notice

**Upgrade notice: shell command mounting now defaults to OFF.** Fresh installs and upgrades from versions without a saved mount preference will no longer mount `wg` / `wgksu` into `/system/bin` after reboot, even if the old version did so automatically. Previously saved choices are preserved.

- Run `/data/adb/wireguard/wgksu` and `/data/adb/wireguard/wg` from a root shell, and update any scripts that relied on the short command names.
- To restore short commands, enable **Shell Command Mount** in WebUI and reboot. KernelSU requires an enabled mounting metamodule; the option is disabled if none is available.
- WireGuard tunnels, WebUI, boot autostart and existing tunnel configurations remain available without command mounting or a mounting metamodule.

## Changes

- Add a module-wide **Shell Command Mount** switch in WebUI and the `wgksu mount {enable|disable|status|supported}` commands; changes take effect after reboot.
- Default to no command mount, preserve saved choices across upgrades, and use data-directory tools for WebUI, boot autostart and internal calls.
- Detect mounting metamodules by their standard declaration and mount script. On KernelSU, disable the switch and reject CLI enable requests when the provider is absent, disabled or marked for removal. Magisk and APatch use their built-in mounting support.
- Rename **Error Log** to **Runtime Log**, update empty and clear messages, and explain that normal startup and route events are included. Keep the existing `error.log` path and the separate DNS re-resolve log.
- Append interface-creation errors without clearing earlier runtime log entries or replaying the log into itself during boot.
- Update installation messages and root-shell command examples, document wg-quick compatibility limits, and include this release's changelog in the GitHub Release description.

# WireGuard KSU v1.1.2

- Recover stale endpoint-route locks after process termination or reboot
- Fall back to a compatible system `flock` and fail interface startup safely when locking is unavailable
- Tolerate delayed lock-holder startup and retry transient boot-time start failures
- Make the monitored holder process own the lock file descriptor directly
- Preserve the lock file descriptor by running lock holders with the framework BusyBox shell
- Pin wireguard-tools builds and verify release package contents

# WireGuard KSU v1.1.1

- Fix boot autostart with domain endpoints on slow network startup (#1)
- Wait for a physical underlay route and DNS before starting interfaces at boot
- Use `/data/adb/wireguard/wgksu` as a boot-time fallback when `wgksu` is not in `PATH`
- Fix endpoint DNS parsing so `nslookup` server addresses are not mistaken for peer endpoints
- Repair running endpoint routes after Wi-Fi/mobile network route rebuilds
- Suppress harmless `ndc resolver setnetdns` output from the WebUI error log

# WireGuard KSU v1.1.0

- Per-interface autostart control
- Per-interface DNS re-resolve configuration
- Automatic DNS re-resolve for domain endpoints
- Pre-resolve domain endpoints before `wg setconf` (static wg binary DNS fix)
- Config syntax validation before start and save
- Keypair generation in CLI (`wgksu genkey`) and WebUI
- Create and delete interfaces from WebUI
- Start/stop/restart buttons now control current selected interface
- Accurate handshake timestamps and transfer stats via `wg show dump`
- Timestamped error logs with interface prefix
- 15s timeout for WebUI controls to prevent hanging
- Fix config parsing with Windows-style line endings (\r)
- Cleanup interface on `setconf` failure
- Binary fallback for devices without overlay support

# WireGuard KSU v1.0.0

- Initial release
- Kernel-level WireGuard with userspace `wg` tool
- sh-based wg-quick replacement for Android
- Multi-interface support (wg0, wg1, ...)
- KSU/APatch WebUI management
  - Interface status and peer list
  - Config file editor with save & restart
  - Boot auto-start toggle
- CLI management (start/stop/restart/status/enable/disable)
- KSU module description overlay with status and IP

wireguard-tools version: `1.0.20260223`
