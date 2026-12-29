#!/usr/bin/env python3
"""Static checks for the offline WebUI, its locales, and Android resources.

These checks are intentionally dependency-light so they can run in CI without
an Android SDK or a browser. They cover:
- inline JavaScript syntax via ``node --check``;
- en / zh-CN / ru locale key, value, and placeholder parity;
- locale references used by the WebUI;
- single-file/offline WebUI constraints;
- companion Android XML well-formedness and resource references;
- pure-white monochrome notification icons.
"""

from __future__ import annotations

import json
import math
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WEBROOT = ROOT / "webroot"
HTML_PATH = WEBROOT / "index.html"
LOCALES = ("en", "zh-CN", "ru")
COMPANION_RES = ROOT / "companion" / "res"
ANDROID_NS = "{http://schemas.android.com/apk/res/android}"
WHITE_COLORS = {"#ffffffff", "#ffffff", "#fff", "@android:color/white"}


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def check_inline_javascript(html: str) -> None:
    node = shutil.which("node")
    require(node is not None, "node is required to check inline WebUI JavaScript")

    scripts = re.findall(r"<script\b([^>]*)>(.*?)</script>", html, re.S | re.I)
    require(scripts, "no <script> block found in webroot/index.html")

    inline_count = 0
    for attrs, body in scripts:
        if re.search(r"\bsrc\s*=", attrs, re.I):
            continue
        type_match = re.search(r"\btype\s*=\s*['\"]([^'\"]+)['\"]", attrs, re.I)
        if type_match:
            script_type = type_match.group(1).lower()
            if "javascript" not in script_type and script_type != "module":
                continue

        inline_count += 1
        with tempfile.NamedTemporaryFile(
            "w", suffix=".js", encoding="utf-8", delete=False
        ) as handle:
            handle.write(body)
            script_path = Path(handle.name)
        try:
            proc = subprocess.run(
                [node, "--check", str(script_path)],
                capture_output=True,
                text=True,
                check=False,
            )
        finally:
            script_path.unlink(missing_ok=True)
        require(
            proc.returncode == 0,
            "inline JavaScript syntax check failed:\n"
            + (proc.stderr or proc.stdout).strip(),
        )

    require(inline_count > 0, "no inline JavaScript block found in webroot/index.html")


def load_locales() -> dict[str, dict[str, str]]:
    locales: dict[str, dict[str, str]] = {}
    for name in LOCALES:
        path = WEBROOT / "locales" / f"{name}.json"
        require(path.is_file(), f"missing locale file: {path.relative_to(ROOT)}")
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            raise AssertionError(f"invalid JSON in {path.relative_to(ROOT)}: {exc}") from exc
        require(isinstance(data, dict), f"{path.relative_to(ROOT)} must contain a JSON object")
        locales[name] = data
    return locales


def placeholders(value: str) -> list[str]:
    return sorted(re.findall(r"\{[A-Za-z0-9_]+\}", value))


def check_locales(locales: dict[str, dict[str, str]], html: str) -> None:
    base_keys = set(locales["en"])
    for name in LOCALES[1:]:
        keys = set(locales[name])
        missing = sorted(base_keys - keys)
        extra = sorted(keys - base_keys)
        require(
            not missing and not extra,
            f"locale {name} keys differ from en (missing={missing}, extra={extra})",
        )

    for key in sorted(base_keys):
        en_value = locales["en"][key]
        require(
            isinstance(en_value, str) and en_value.strip(),
            f"locale en has an empty or non-string value for {key}",
        )
        expected_vars = placeholders(en_value)
        for name in LOCALES[1:]:
            value = locales[name].get(key)
            require(
                isinstance(value, str) and value.strip(),
                f"locale {name} has an empty or non-string value for {key}",
            )
            require(
                placeholders(value) == expected_vars,
                f"locale {name} placeholder mismatch for {key}: "
                f"{placeholders(value)} != {expected_vars}",
            )

    # Static HTML attributes and direct t('key') calls must resolve in every locale.
    data_keys = set(re.findall(r'\bdata-i18n(?:-[a-z-]+)?="([^"]+)"', html))
    call_keys = set(re.findall(r"\bt\(\s*['\"]([A-Za-z0-9_]+)['\"]", html))
    referenced = data_keys | call_keys
    missing = sorted(referenced - base_keys)
    require(
        not missing,
        f"WebUI references missing locale keys: {missing}",
    )

    fallback_match = re.search(r"const FALLBACK_I18N = \{(.*?)\n  \};", html, re.S)
    require(fallback_match is not None, "FALLBACK_I18N object not found")
    fallback = dict(
        re.findall(r"([A-Za-z0-9_]+)\s*:\s*'((?:[^'\\]|\\.)*)'", fallback_match.group(1))
    )
    require(fallback, "FALLBACK_I18N object is empty")
    missing_fallback = sorted(set(fallback) - base_keys)
    require(not missing_fallback, f"FALLBACK_I18N has unknown keys: {missing_fallback}")
    for key, value in fallback.items():
        require(
            value.strip(),
            f"FALLBACK_I18N has an empty value for {key}",
        )
        require(
            value == locales["en"][key],
            f"FALLBACK_I18N[{key!r}] differs from en.json",
        )


def check_offline_webui(html: str) -> None:
    require(
        not re.search(r"https?://", html, re.I),
        "WebUI must stay offline: external http(s) URL found",
    )
    require(
        not re.search(r"<script\b[^>]*\bsrc\s*=", html, re.I),
        "WebUI must stay single-file: external <script src> found",
    )
    require(
        not re.search(r"<link\b[^>]*\bhref\s*=\s*['\"]//", html, re.I),
        "WebUI must stay offline: protocol-relative <link> found",
    )
    require(
        not re.search(r"\bconsole\.(?:log|error|warn|info|debug)\s*\(", html),
        "WebUI must not write to console (keys or sensitive data could leak)",
    )


def check_redaction_invariants(html: str) -> None:
    require(
        "__WGKSU_MOCK_EXEC__" not in html,
        "production WebUI must not retain the __WGKSU_MOCK_EXEC__ test hook",
    )
    require(
        "showSecrets" not in html,
        "unused state.showSecrets field must not be reintroduced",
    )
    require(
        "const REDACT_STORAGE_KEY = 'wgksu_redact';" in html,
        "redaction localStorage key is missing",
    )
    require("const REVEAL_TTL_MS = 30000;" in html, "temporary reveal TTL is missing")
    require(
        "function readInitialRedaction" in html
        and "window.localStorage.getItem(REDACT_STORAGE_KEY) !== '0'" in html,
        "initial redaction must default to on unless storage explicitly says '0'",
    )
    bootstrap = re.search(r"function readInitialRedaction\(\).*?\n  \}", html, re.S)
    require(
        bootstrap is not None
        and "setItem" not in bootstrap.group(0)
        and "safeStorageSet" not in bootstrap.group(0),
        "redaction bootstrap must be read-only and must not overwrite the saved preference",
    )
    require(
        "redact: readInitialRedaction()," in html,
        "state.redact must be initialized from readInitialRedaction()",
    )
    require(
        "restoredOnLoadToast" not in html,
        "stale reload-restores-masking toast/copy must not remain",
    )

    topbar = re.search(r'<header class="topbar">.*?</header>', html, re.S)
    settings = re.search(
        r'<div id="settingsModal".*?<!-- New Interface Modal -->', html, re.S
    )
    require(topbar is not None, "topbar not found")
    require(settings is not None, "settings modal not found")
    require(
        'id="tempRevealBtn"' in topbar.group(0),
        "temporary reveal control must remain in the topbar",
    )
    require(
        'id="redactionToggle"' not in topbar.group(0),
        "persistent redaction switch must not be placed in the topbar",
    )
    require(
        'id="redactionToggle"' in settings.group(0),
        "persistent redaction switch must be inside the settings modal",
    )

    for marker in (
        "id=\"redactionToggle\"",
        "id=\"tempRevealBtn\"",
        "function hasMaskMarker",
        "function redactConfigText",
        "function redactText",
        "function redactedLogCopy",
        "function maskEndpointValue",
        "function maskIpValue",
    ):
        require(marker in html, f"redaction implementation marker missing: {marker}")

    save_match = re.search(
        r"async function saveConfig\([^)]*\)\s*\{(.*?)\n  \}", html, re.S
    )
    require(save_match is not None, "saveConfig function not found")
    save_body = save_match.group(1)
    require(
        "document.getElementById('configEditor').value" in save_body,
        "saveConfig must read the real editor value",
    )
    require(
        "configView" not in save_body,
        "saveConfig must never read the masked preview DOM",
    )


def check_shell_and_settings(html: str, locales: dict[str, dict[str, str]]) -> None:
    require(
        not re.search(r'(?:^|[;&|{\s])\.\s+\\?["\']?\$\{?WG_DATA', html),
        "WebUI shell commands must not source settings files",
    )
    require(
        "crypto.getRandomValues" in html and "echo '===WGKSU_SEC:" not in html,
        "snapshot sections must use a random per-request marker",
    )
    for name in ("manual_pause", "dns", "mtu"):
        require(
            not re.search(rf"\$(?:WG_DATA|\{{WG_DATA\}})/{name}\.", html),
            f"{name}.<iface> lives in the run directory",
        )
    texts = [html, *("\n".join(values.values()) for values in locales.values())]
    require(
        not any("wgstatus" in text or "ksu.status" in text for text in texts),
        "the companion package ID must not appear in the WebUI",
    )
    # Keys chosen at run time are not covered by the t('key') check above.
    for key in (
        "dnsIgnored", "dnsAfterRestart", "strictDns", "strictDnsHint", "strictDnsEnabled",
        "strictDnsDisabled", "shareTether", "shareTetherHint", "shareTetherEnabled", "shareTetherDisabled",
    ):
        require(key in locales["en"], f"missing locale key: {key}")


def resource_index(res_root: Path) -> set[tuple[str, str]]:
    resources: set[tuple[str, str]] = set()
    for path in res_root.rglob("*.xml"):
        rel = path.relative_to(res_root)
        res_type = rel.parts[0].split("-", 1)[0]
        resources.add((res_type, path.stem))
    return resources


def check_xml_resources() -> None:
    manifest = ROOT / "companion" / "AndroidManifest.xml"
    require(manifest.is_file(), "missing companion/AndroidManifest.xml")
    xml_files = [manifest, *sorted(COMPANION_RES.rglob("*.xml"))]
    require(COMPANION_RES.is_dir(), "missing companion/res directory")
    require(len(xml_files) > 1, "no companion resource XML files found")

    resources = resource_index(COMPANION_RES)
    for path in xml_files:
        try:
            ET.parse(path)
        except ET.ParseError as exc:
            raise AssertionError(
                f"invalid Android XML: {path.relative_to(ROOT)}: {exc}"
            ) from exc

    # Every @drawable/@mipmap reference must resolve to a companion resource.
    for path in xml_files:
        text = path.read_text(encoding="utf-8")
        for res_type, name in re.findall(r"@(drawable|mipmap)/([A-Za-z0-9_]+)", text):
            require(
                (res_type, name) in resources,
                f"{path.relative_to(ROOT)} references missing @{res_type}/{name}",
            )

    # Java references used by the companion app must resolve too.
    java_root = ROOT / "companion" / "src"
    java_refs: set[tuple[str, str]] = set()
    for path in java_root.rglob("*.java"):
        text = path.read_text(encoding="utf-8")
        for res_type, name in re.findall(r"R\.(drawable|mipmap)\.([A-Za-z0-9_]+)", text):
            java_refs.add((res_type, name))
            require(
                (res_type, name) in resources,
                f"{path.relative_to(ROOT)} references missing R.{res_type}.{name}",
            )

    notifiers = sorted(java_root.rglob("StatusNotifier.java"))
    require(len(notifiers) == 1, f"expected exactly one StatusNotifier.java, found {len(notifiers)}")
    notifier = notifiers[0]
    notifier_text = notifier.read_text(encoding="utf-8")
    notification_icons = set(re.findall(r"R\.drawable\.(ic_stat_[A-Za-z0-9_]+)", notifier_text))
    require(
        {"ic_stat_wg", "ic_stat_wg_off"}.issubset(notification_icons),
        f"notification icons missing from StatusNotifier: {sorted(notification_icons)}",
    )

    for icon in sorted(notification_icons):
        icon_path = COMPANION_RES / "drawable" / f"{icon}.xml"
        require(icon_path.is_file(), f"missing notification icon resource: {icon_path.relative_to(ROOT)}")
        check_monochrome_vector(icon_path)

    # The adaptive icon's monochrome layer must also be single-color white.
    monochrome = COMPANION_RES / "drawable" / "ic_launcher_monochrome.xml"
    require(monochrome.is_file(), "missing adaptive icon monochrome layer")
    check_monochrome_vector(monochrome)
    check_adaptive_safe_zone()

    # AndroidManifest icon/roundIcon references.
    manifest_text = manifest.read_text(encoding="utf-8")
    for attr in ("android:icon", "android:roundIcon"):
        match = re.search(rf'{attr}="@(mipmap|drawable)/([A-Za-z0-9_]+)"', manifest_text)
        if match:
            require(
                (match.group(1), match.group(2)) in resources,
                f"AndroidManifest {attr} references missing @{match.group(1)}/{match.group(2)}",
            )
    require(
        re.search(r'android:icon="@mipmap/ic_launcher_wg"', manifest_text) is not None,
        "AndroidManifest must reference @mipmap/ic_launcher_wg",
    )


def check_monochrome_vector(path: Path) -> None:
    try:
        label = str(path.relative_to(ROOT))
    except ValueError:
        label = str(path)
    tree = ET.parse(path)
    root = tree.getroot()
    tag = root.tag.split("}")[-1]
    require(tag == "vector", f"{label} must be a vector drawable")

    colors: list[str] = []
    paths = 0
    for elem in root.iter():
        elem_tag = elem.tag.split("}")[-1]
        require(
            elem_tag not in {"gradient", "aapt:attr"},
            f"{label} must not use gradients",
        )
        if elem_tag == "path":
            paths += 1
            require(
                bool(elem.get(ANDROID_NS + "pathData", "").strip()),
                f"{label} has a path without pathData",
            )
        for attr in ("fillColor", "strokeColor", "tint"):
            value = elem.get(ANDROID_NS + attr)
            if value is not None:
                colors.append(value)
                require(
                    value.lower() in WHITE_COLORS,
                    f"{label} uses non-white color {value!r}",
                )
    require(paths > 0, f"{label} has no vector paths")
    require(colors, f"{label} has no explicit fill color")


def _arc_points(
    x1: float,
    y1: float,
    rx: float,
    ry: float,
    rotation: float,
    large_arc: bool,
    sweep: bool,
    x2: float,
    y2: float,
    steps: int = 32,
) -> list[tuple[float, float]]:
    """Sample an SVG elliptical arc so its bulge is covered by safe-zone checks."""
    if rx == 0 or ry == 0:
        return [(x2, y2)]
    rx = abs(rx)
    ry = abs(ry)
    phi = math.radians(rotation)
    cos_phi = math.cos(phi)
    sin_phi = math.sin(phi)
    dx = (x1 - x2) / 2.0
    dy = (y1 - y2) / 2.0
    x1p = cos_phi * dx + sin_phi * dy
    y1p = -sin_phi * dx + cos_phi * dy
    lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
    if lam > 1:
        scale = math.sqrt(lam)
        rx *= scale
        ry *= scale
    numerator = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
    denominator = rx * rx * y1p * y1p + ry * ry * x1p * x1p
    coef = 0.0 if denominator == 0 else math.sqrt(max(0.0, numerator / denominator))
    if large_arc == sweep:
        coef = -coef
    cxp = coef * (rx * y1p / ry)
    cyp = coef * (-ry * x1p / rx)
    cx = cos_phi * cxp - sin_phi * cyp + (x1 + x2) / 2.0
    cy = sin_phi * cxp + cos_phi * cyp + (y1 + y2) / 2.0
    theta1 = math.atan2((y1p - cyp) / ry, (x1p - cxp) / rx)
    theta2 = math.atan2((-y1p - cyp) / ry, (-x1p - cxp) / rx)
    delta = theta2 - theta1
    if sweep and delta < 0:
        delta += 2 * math.pi
    elif not sweep and delta > 0:
        delta -= 2 * math.pi
    points: list[tuple[float, float]] = []
    for step in range(steps + 1):
        theta = theta1 + delta * step / steps
        x = cx + rx * math.cos(theta) * cos_phi - ry * math.sin(theta) * sin_phi
        y = cy + rx * math.cos(theta) * sin_phi + ry * math.sin(theta) * cos_phi
        points.append((x, y))
    return points


def _path_points(path_data: str) -> list[tuple[float, float]]:
    """Extract absolute coordinates (and arc samples) from a simple SVG path."""
    tokens = re.findall(r"[A-Za-z]|-?\d*\.?\d+", path_data)
    arity = {"M": 2, "L": 2, "H": 1, "V": 1, "C": 6, "S": 4, "Q": 4, "T": 2, "A": 7, "Z": 0}
    points: list[tuple[float, float]] = []
    cx = cy = 0.0
    sx = sy = 0.0
    index = 0
    command: str | None = None

    while index < len(tokens):
        token = tokens[index]
        if token.isalpha():
            command = token
            index += 1
            if command.upper() == "Z":
                cx, cy = sx, sy
                command = None
                continue
        if command is None:
            raise AssertionError(f"path data has coordinates without a command: {path_data!r}")
        upper = command.upper()
        require(
            upper in arity,
            f"unsupported SVG path command {command!r} in {path_data!r}",
        )
        count = arity[upper]
        chunk = tokens[index : index + count]
        require(
            len(chunk) == count and all(not item.isalpha() for item in chunk),
            f"malformed SVG path command {command!r} in {path_data!r}",
        )
        values = [float(item) for item in chunk]
        index += count
        relative = command.islower()
        base_x, base_y = cx, cy

        if upper == "M":
            x = values[0] + (base_x if relative else 0)
            y = values[1] + (base_y if relative else 0)
            cx, cy = x, y
            sx, sy = x, y
            points.append((cx, cy))
            command = "l" if relative else "L"
        elif upper == "L":
            x = values[0] + (base_x if relative else 0)
            y = values[1] + (base_y if relative else 0)
            cx, cy = x, y
            points.append((cx, cy))
        elif upper == "H":
            cx = values[0] + (base_x if relative else 0)
            points.append((cx, cy))
        elif upper == "V":
            cy = values[0] + (base_y if relative else 0)
            points.append((cx, cy))
        elif upper in {"C", "S", "Q", "T"}:
            for pair_index in range(0, len(values), 2):
                x = values[pair_index] + (base_x if relative else 0)
                y = values[pair_index + 1] + (base_y if relative else 0)
                points.append((x, y))
                cx, cy = x, y
        elif upper == "A":
            rx, ry, rotation, large_arc, sweep, x, y = values
            end_x = x + (base_x if relative else 0)
            end_y = y + (base_y if relative else 0)
            points.extend(
                _arc_points(
                    base_x,
                    base_y,
                    rx,
                    ry,
                    rotation,
                    bool(int(round(large_arc))),
                    bool(int(round(sweep))),
                    end_x,
                    end_y,
                )
            )
            cx, cy = end_x, end_y

    return points


def check_adaptive_safe_zone() -> None:
    """Adaptive icon foreground/monochrome paths must stay in the 21..87 safe zone."""
    for name in ("ic_launcher_foreground.xml", "ic_launcher_monochrome.xml"):
        path = COMPANION_RES / "drawable" / name
        require(path.is_file(), f"missing adaptive icon layer: {name}")
        root = ET.parse(path).getroot()
        require(
            root.tag.split("}")[-1] == "vector",
            f"{name} must be a vector drawable",
        )
        viewport_w = root.get(ANDROID_NS + "viewportWidth")
        viewport_h = root.get(ANDROID_NS + "viewportHeight")
        require(
            viewport_w == "108" and viewport_h == "108",
            f"{name} must use a 108x108 viewport (got {viewport_w}x{viewport_h})",
        )
        paths = [elem for elem in root.iter() if elem.tag.split("}")[-1] == "path"]
        require(paths, f"{name} has no vector paths")
        for elem in paths:
            data = elem.get(ANDROID_NS + "pathData", "")
            require(bool(data.strip()), f"{name} has a path without pathData")
            points = _path_points(data)
            require(points, f"{name} path produced no coordinates")
            xs = [point[0] for point in points]
            ys = [point[1] for point in points]
            min_x, max_x = min(xs), max(xs)
            min_y, max_y = min(ys), max(ys)
            require(
                21.0 <= min_x and max_x <= 87.0 and 21.0 <= min_y and max_y <= 87.0,
                f"{name} path leaves the 21..87 adaptive safe zone: "
                f"x=[{min_x:.2f}, {max_x:.2f}], y=[{min_y:.2f}, {max_y:.2f}]",
            )


def main() -> None:
    html = HTML_PATH.read_text(encoding="utf-8")
    check_inline_javascript(html)
    locales = load_locales()
    check_locales(locales, html)
    check_offline_webui(html)
    check_redaction_invariants(html)
    check_shell_and_settings(html, locales)
    check_xml_resources()
    print("webui static checks passed")


if __name__ == "__main__":
    main()
