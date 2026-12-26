#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline integration test suite for linux/corona-sync-apps, linux/corona-handoff,
# and linux/compositor.sh. Runs completely offline without starting any VM.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
SYNC_APPS="$REPO_ROOT/linux/corona-sync-apps"
HANDOFF="$REPO_ROOT/linux/corona-handoff"
COMPOSITOR_SH="$REPO_ROOT/linux/compositor.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/corona-linux-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    pass "$label"
  else
    fail "$label (got '$got', want '$want')"
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$label"
  else
    fail "$label (missing '$needle' in output)"
  fi
}

assert_file_exists() {
  local label="$1" path="$2"
  if [[ -f "$path" ]]; then
    pass "$label"
  else
    fail "$label (expected file missing: $path)"
  fi
}

assert_file_missing() {
  local label="$1" path="$2"
  if [[ ! -e "$path" ]]; then
    pass "$label"
  else
    fail "$label (expected file absent: $path)"
  fi
}

# ---------------------------------------------------------------------------
# 1. Syntax, permissions, SPDX headers, and zero hardcoded paths
# ---------------------------------------------------------------------------

bash -n "$COMPOSITOR_SH" && pass "bash -n linux/compositor.sh" || fail "bash -n linux/compositor.sh"
bash -n "$0" && pass "bash -n linux-integration-offline.sh" || fail "bash -n linux-integration-offline.sh"

PYTHONDONTWRITEBYTECODE=1 python3 - "$SYNC_APPS" "$HANDOFF" <<'PY'
import ast, pathlib, sys
for p in sys.argv[1:]:
    ast.parse(pathlib.Path(p).read_text(encoding="utf-8"), filename=p)
PY
pass "python3 syntax check on corona-sync-apps and corona-handoff"

for exe in "$SYNC_APPS" "$HANDOFF"; do
  if [[ -x "$exe" ]]; then
    pass "executable bit set on $(basename "$exe")"
  else
    fail "executable bit missing on $exe"
  fi
done

for f in "$SYNC_APPS" "$HANDOFF" "$COMPOSITOR_SH"; do
  if grep -q "SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later" "$f"; then
    pass "SPDX license header in $(basename "$f")"
  else
    fail "SPDX license header missing in $f"
  fi
  if grep -Eq '(/home/[a-zA-Z0-9_-]+|/Users/[a-zA-Z0-9_-]+)' "$f"; then
    fail "hardcoded user path found in $f"
  else
    pass "no hardcoded user paths in $(basename "$f")"
  fi
done

# ---------------------------------------------------------------------------
# 2. linux/corona-sync-apps: .icns extraction, .desktop generation, pruning
# ---------------------------------------------------------------------------

mkdir -p "$TMP/assets" "$TMP/xdg/applications" "$TMP/xdg/icons"

# Synthesize a valid multi-chunk .icns containing a non-PNG chunk + ic07 (128x128)
# + ic09 (512x512) + ic10 (1024x1024), plus a standalone 256x256 PNG.
python3 - "$TMP/assets/safari.icns" "$TMP/assets/textedit.png" <<'PY'
import struct, sys, zlib

def make_png(width: int, height: int, rgb: tuple[int, int, int]) -> bytes:
    def chunk(ctype: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    row = b"\x00" + bytes(rgb) * width
    raw = row * height
    idat = zlib.compress(raw, level=9)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")

def icns_chunk(ctype: bytes, payload: bytes) -> bytes:
    return ctype + struct.pack(">I", 8 + len(payload)) + payload

icns_path, png_path = sys.argv[1], sys.argv[2]
png_128 = make_png(128, 128, (20, 40, 200))
png_512 = make_png(512, 512, (20, 120, 220))
png_1024 = make_png(1024, 1024, (30, 160, 240))
png_256 = make_png(256, 256, (220, 180, 40))

toc_payload = b"ic07" + struct.pack(">I", 8 + len(png_128))
body = (
    icns_chunk(b"TOC ", toc_payload)
    + icns_chunk(b"ic07", png_128)
    + icns_chunk(b"ic09", png_512)
    + icns_chunk(b"ic10", png_1024)
)
icns = b"icns" + struct.pack(">I", 8 + len(body)) + body

with open(icns_path, "wb") as f:
    f.write(icns)
with open(png_path, "wb") as f:
    f.write(png_256)
PY
pass "synthesized valid multi-resolution .icns and .png assets"

# Pre-seed non-Corona .desktop files (including one prefixed with corona- but NOT managed).
cat > "$TMP/xdg/applications/user-app.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Native User App
Exec=/usr/bin/true
EOF

cat > "$TMP/xdg/applications/corona-user-custom.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=User Custom Corona Launcher
Exec=/usr/bin/true
EOF

cat > "$TMP/catalog-full.json" <<EOF
[
  {
    "name": "Safari",
    "bundle_id": "com.apple.Safari",
    "app_arg": "Safari",
    "icon_icns": "$TMP/assets/safari.icns",
    "categories": ["Network", "WebBrowser"],
    "mimetypes": ["text/html", "x-scheme-handler/https"]
  },
  {
    "name": "TextEdit",
    "bundle_id": "com.apple.TextEdit",
    "app_arg": "TextEdit",
    "icon_png": "$TMP/assets/textedit.png",
    "categories": "Utility;TextEditor;",
    "mimetypes": "text/plain;"
  }
]
EOF

# --dry-run must write nothing.
XDG_DATA_HOME="$TMP/xdg" "$SYNC_APPS" --dry-run --corona-bin /opt/corona/bin/corona "$TMP/catalog-full.json" >/dev/null
assert_file_missing "sync --dry-run writes no corona-safari.desktop" "$TMP/xdg/applications/corona-safari.desktop"
assert_file_missing "sync --dry-run writes no corona-desktop.desktop" "$TMP/xdg/applications/corona-desktop.desktop"
assert_file_missing "sync --dry-run writes no icon" "$TMP/xdg/icons/hicolor/1024x1024/apps/corona-safari.png"

# Real sync.
XDG_DATA_HOME="$TMP/xdg" "$SYNC_APPS" --corona-bin /opt/corona/bin/corona "$TMP/catalog-full.json" >/dev/null

SAFARI_DESKTOP="$TMP/xdg/applications/corona-safari.desktop"
TEXTEDIT_DESKTOP="$TMP/xdg/applications/corona-textedit.desktop"
DESKTOP_SESSION="$TMP/xdg/applications/corona-desktop.desktop"
SAFARI_ICON="$TMP/xdg/icons/hicolor/1024x1024/apps/corona-safari.png"
TEXTEDIT_ICON="$TMP/xdg/icons/hicolor/256x256/apps/corona-textedit.png"

assert_file_exists "corona-safari.desktop created" "$SAFARI_DESKTOP"
assert_file_exists "corona-textedit.desktop created" "$TEXTEDIT_DESKTOP"
assert_file_exists "corona-desktop.desktop created" "$DESKTOP_SESSION"
assert_file_exists "ic10 highest-res 1024x1024 icon extracted from .icns" "$SAFARI_ICON"
assert_file_exists "256x256 icon installed from icon_png" "$TEXTEDIT_ICON"

# Verify extracted icon dimensions are genuinely 1024x1024 PNG.
ICON_DIMS=$(python3 - "$SAFARI_ICON" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
assert data.startswith(b"\x89PNG\r\n\x1a\n")
w, h = struct.unpack(">II", data[16:24])
print(f"{w}x{h}")
PY
)
assert_eq "extracted .icns PNG has 1024x1024 IHDR" "$ICON_DIMS" "1024x1024"

SAFARI_CONTENT=$(cat "$SAFARI_DESKTOP")
assert_contains "safari desktop tagged X-Corona-Managed=true" "$SAFARI_CONTENT" "X-Corona-Managed=true"
assert_contains "safari desktop Exec uses --corona-bin" "$SAFARI_CONTENT" "Exec=/opt/corona/bin/corona open Safari"
assert_contains "safari desktop sets Icon=corona-safari" "$SAFARI_CONTENT" "Icon=corona-safari"
assert_contains "safari desktop sets Categories" "$SAFARI_CONTENT" "Categories=Network;WebBrowser;"
assert_contains "safari desktop sets MimeType" "$SAFARI_CONTENT" "MimeType=text/html;x-scheme-handler/https;"

DESKTOP_CONTENT=$(cat "$DESKTOP_SESSION")
assert_contains "corona-desktop.desktop tagged X-Corona-Managed=true" "$DESKTOP_CONTENT" "X-Corona-Managed=true"
assert_contains "corona-desktop.desktop runs corona desktop" "$DESKTOP_CONTENT" "Exec=/opt/corona/bin/corona desktop"

# Verify --list output.
LIST_OUT=$(XDG_DATA_HOME="$TMP/xdg" "$SYNC_APPS" --list)
assert_contains "--list includes corona-safari.desktop" "$LIST_OUT" "corona-safari.desktop"
assert_contains "--list includes corona-textedit.desktop" "$LIST_OUT" "corona-textedit.desktop"
assert_contains "--list includes corona-desktop.desktop" "$LIST_OUT" "corona-desktop.desktop"
if [[ "$LIST_OUT" == *"user-app.desktop"* || "$LIST_OUT" == *"corona-user-custom.desktop"* ]]; then
  fail "--list must not include unmanaged desktop files"
else
  pass "--list excludes non-Corona desktop files"
fi

# Verify stale pruning via stdin catalog (TextEdit removed, Safari kept).
cat <<EOF | XDG_DATA_HOME="$TMP/xdg" "$SYNC_APPS" --corona-bin /opt/corona/bin/corona >/dev/null
[
  {
    "name": "Safari",
    "bundle_id": "com.apple.Safari",
    "app_arg": "Safari",
    "icon_icns": "$TMP/assets/safari.icns"
  }
]
EOF

assert_file_exists "kept app corona-safari.desktop still present" "$SAFARI_DESKTOP"
assert_file_exists "corona-desktop.desktop preserved across sync" "$DESKTOP_SESSION"
assert_file_missing "stale app corona-textedit.desktop pruned" "$TEXTEDIT_DESKTOP"
assert_file_missing "stale app icon corona-textedit.png pruned" "$TEXTEDIT_ICON"
assert_file_exists "non-Corona user-app.desktop preserved after prune" "$TMP/xdg/applications/user-app.desktop"
assert_file_exists "unmanaged corona-user-custom.desktop preserved after prune" "$TMP/xdg/applications/corona-user-custom.desktop"

# Verify --clean --dry-run and --clean.
XDG_DATA_HOME="$TMP/xdg" "$SYNC_APPS" --clean --dry-run >/dev/null
assert_file_exists "--clean --dry-run leaves corona-safari.desktop intact" "$SAFARI_DESKTOP"

XDG_DATA_HOME="$TMP/xdg" "$SYNC_APPS" --clean >/dev/null
assert_file_missing "--clean removed corona-safari.desktop" "$SAFARI_DESKTOP"
assert_file_missing "--clean removed corona-desktop.desktop" "$DESKTOP_SESSION"
assert_file_missing "--clean removed corona-safari.png" "$SAFARI_ICON"
assert_file_exists "--clean preserved user-app.desktop" "$TMP/xdg/applications/user-app.desktop"
assert_file_exists "--clean preserved unmanaged corona-user-custom.desktop" "$TMP/xdg/applications/corona-user-custom.desktop"

# ---------------------------------------------------------------------------
# 3. linux/corona-handoff: URL allowlist, injection blocks, path translation
# ---------------------------------------------------------------------------

MOCK_OPEN_LOG="$TMP/xdg-open.log"
MOCK_OPEN="$TMP/mock-xdg-open"
cat > "$MOCK_OPEN" <<EOF
#!/bin/bash
printf '%s\n' "\$1" >> "$MOCK_OPEN_LOG"
EOF
chmod +x "$MOCK_OPEN"

run_handoff_expect_ok() {
  local label="$1" expected="$2"
  shift 2
  : > "$MOCK_OPEN_LOG"
  if CORONA_XDG_OPEN="$MOCK_OPEN" "$HANDOFF" "$@" >/dev/null 2>&1; then
    local got
    got=$(cat "$MOCK_OPEN_LOG")
    assert_eq "$label" "$got" "$expected"
  else
    fail "$label (unexpected non-zero exit)"
  fi
}

run_handoff_expect_block() {
  local label="$1"
  shift
  : > "$MOCK_OPEN_LOG"
  if CORONA_XDG_OPEN="$MOCK_OPEN" "$HANDOFF" "$@" >/dev/null 2>&1; then
    fail "$label (expected rejection, but succeeded)"
  else
    if [[ -s "$MOCK_OPEN_LOG" ]]; then
      fail "$label (rejected, but xdg-open was still invoked!)"
    else
      pass "$label"
    fi
  fi
}

# Allowed URLs
run_handoff_expect_ok "handoff accepts https URL with query & fragment" \
  "https://example.com/docs?page=1&lang=en#top" \
  --url "https://example.com/docs?page=1&lang=en#top"

run_handoff_expect_ok "handoff accepts http IPv6 URL" \
  "http://[::1]:8080/status" \
  --url "http://[::1]:8080/status"

run_handoff_expect_ok "handoff accepts mailto URL" \
  "mailto:alice+corona@example.org?subject=Hello" \
  --url "mailto:alice+corona@example.org?subject=Hello"

# Blocked URLs
run_handoff_expect_block "handoff blocks file:// URL" --url "file:///etc/passwd"
run_handoff_expect_block "handoff blocks javascript: URL" --url "javascript:alert(1)"
run_handoff_expect_block "handoff blocks data: URL" --url "data:text/html,<h1>x</h1>"
run_handoff_expect_block "handoff blocks ftp:// URL" --url "ftp://example.com/file"
run_handoff_expect_block "handoff blocks semicolon shell metachar" --url "https://example.com/a;id"
run_handoff_expect_block "handoff blocks command substitution" --url 'https://example.com/$(id)'
run_handoff_expect_block "handoff blocks backticks" --url 'https://example.com/`id`'
run_handoff_expect_block "handoff blocks pipe shell metachar" --url "https://example.com/a|sh"
run_handoff_expect_block "handoff blocks && sequence" --url "https://example.com/?a=1&&id"
run_handoff_expect_block "handoff blocks newline control-char injection" --url $'https://example.com/ok\nfile:///etc/passwd'
run_handoff_expect_block "handoff blocks CR control-char injection" --url $'https://example.com/ok\r'
run_handoff_expect_block "handoff blocks userinfo URL" --url "https://user:pass@example.com/"

# Guest -> host file translation & containment tests
mkdir -p "$TMP/host-shared/docs" "$TMP/host-outside"
printf 'hello\n' > "$TMP/host-shared/docs/report.pdf"
printf 'secret\n' > "$TMP/host-outside/secret.txt"
ln -s "$TMP/host-shared/docs/report.pdf" "$TMP/host-shared/internal-link.pdf"
ln -s "$TMP/host-outside/secret.txt" "$TMP/host-shared/escape-link.txt"
ln -s "/etc/nonexistent-corona-target" "$TMP/host-shared/dangling-escape.txt"

REAL_REPORT=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$TMP/host-shared/docs/report.pdf")

run_handoff_expect_ok "handoff maps valid guest file to host realpath" \
  "$REAL_REPORT" \
  --file "/Volumes/Shared/docs/report.pdf" \
  --guest-root "/Volumes/Shared" \
  --host-root "$TMP/host-shared"

run_handoff_expect_ok "handoff allows contained internal symlink" \
  "$REAL_REPORT" \
  --file "/Volumes/Shared/internal-link.pdf" \
  --guest-root "/Volumes/Shared" \
  --host-root "$TMP/host-shared"

run_handoff_expect_block "handoff blocks .. traversal out of guest root" \
  --file "/Volumes/Shared/../../etc/passwd" \
  --guest-root "/Volumes/Shared" \
  --host-root "$TMP/host-shared"

run_handoff_expect_block "handoff blocks nested .. traversal" \
  --file "/Volumes/Shared/docs/../../host-outside/secret.txt" \
  --guest-root "/Volumes/Shared" \
  --host-root "$TMP/host-shared"

run_handoff_expect_block "handoff blocks prefix-collision guest path" \
  --file "/Volumes/Shared2/file.txt" \
  --guest-root "/Volumes/Shared" \
  --host-root "$TMP/host-shared"

run_handoff_expect_block "handoff blocks symlink escape outside host root" \
  --file "/Volumes/Shared/escape-link.txt" \
  --guest-root "/Volumes/Shared" \
  --host-root "$TMP/host-shared"

run_handoff_expect_block "handoff blocks dangling symlink escape" \
  --file "/Volumes/Shared/dangling-escape.txt" \
  --guest-root "/Volumes/Shared" \
  --host-root "$TMP/host-shared"

run_handoff_expect_block "handoff blocks relative guest path" \
  --file "docs/report.pdf" \
  --guest-root "/Volumes/Shared" \
  --host-root "$TMP/host-shared"

# ---------------------------------------------------------------------------
# 4. linux/compositor.sh: mocked Hyprland / Sway / Niri / generic tests
# ---------------------------------------------------------------------------

# 4a. Hyprland mock
mkdir -p "$TMP/mock-hypr"
HYPR_LOG="$TMP/hypr.log"
cat > "$TMP/mock-hypr/hyprctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$HYPR_LOG"
if [[ "\${1:-}" == "monitors" && "\${2:-}" == "-j" ]]; then
  cat <<'JSON'
[
  {"name": "HDMI-A-1", "width": 1920, "height": 1080, "scale": 1.0, "focused": false, "disabled": false, "transform": 0},
  {"name": "eDP-1", "width": 3024, "height": 1964, "scale": 2.0, "focused": true, "disabled": false, "transform": 0}
]
JSON
fi
EOF
chmod +x "$TMP/mock-hypr/hyprctl"

HYPR_OUT=$(env -i PATH="$TMP/mock-hypr:/usr/bin:/bin" HYPRLAND_INSTANCE_SIGNATURE="mock-sig" \
  bash -euo pipefail -c '
    source "$1"
    source "$1" # idempotent double-source check
    printf "name=%s\n" "$(compositor_name)"
    printf "mon=%s\n" "$(compositor_focused_monitor)"
    printf "mon30=%s\n" "$(compositor_focused_monitor 30)"
    compositor_hide_reims
    compositor_show_reims
    compositor_toggle_float
  ' _ "$COMPOSITOR_SH")

assert_contains "hyprland detected" "$HYPR_OUT" "name=hyprland"
assert_contains "hyprland focused monitor logical size" "$HYPR_OUT" "mon=1512x982@2"
assert_contains "hyprland focused monitor +30 menu bar height" "$HYPR_OUT" "mon30=1512x1012@2"
HYPR_LOG_CONTENT=$(cat "$HYPR_LOG")
assert_contains "hyprland hide_reims installs corona-hide-reims rule" "$HYPR_LOG_CONTENT" "corona-hide-reims"
assert_contains "hyprland hide_reims sets floated size 1512 1012" "$HYPR_LOG_CONTENT" 'size="1512 1012"'
assert_contains "hyprland show_reims brings reims to active workspace" "$HYPR_LOG_CONTENT" "dispatch movetoworkspace +0,class:^reims.*"
assert_contains "hyprland toggle_float dispatches togglefloating" "$HYPR_LOG_CONTENT" "dispatch togglefloating"

# 4b. Sway mock
mkdir -p "$TMP/mock-sway"
SWAY_LOG="$TMP/sway.log"
cat > "$TMP/mock-sway/swaymsg" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$SWAY_LOG"
if [[ "\${1:-}" == "-t" && "\${2:-}" == "get_outputs" ]]; then
  cat <<'JSON'
[
  {"name": "DP-1", "active": true, "focused": true, "scale": 1.0, "rect": {"x": 0, "y": 0, "width": 2560, "height": 1440}}
]
JSON
fi
EOF
chmod +x "$TMP/mock-sway/swaymsg"

SWAY_OUT=$(env -i PATH="$TMP/mock-sway:/usr/bin:/bin" SWAYSOCK="/tmp/mock-sway.sock" \
  bash -euo pipefail -c '
    source "$1"
    printf "name=%s\n" "$(compositor_name)"
    printf "mon=%s\n" "$(compositor_focused_monitor)"
    compositor_hide_reims
    compositor_show_reims
    compositor_toggle_float
  ' _ "$COMPOSITOR_SH")

assert_contains "sway detected" "$SWAY_OUT" "name=sway"
assert_contains "sway focused monitor logical size" "$SWAY_OUT" "mon=2560x1440@1"
SWAY_LOG_CONTENT=$(cat "$SWAY_LOG")
assert_contains "sway hide_reims sets for_window scratchpad rule" "$SWAY_LOG_CONTENT" 'for_window [app_id="^reims.*"] floating enable, resize set 2560 1470, move scratchpad'
assert_contains "sway show_reims calls scratchpad show" "$SWAY_LOG_CONTENT" '[app_id="^reims.*"] scratchpad show'
assert_contains "sway toggle_float calls floating toggle" "$SWAY_LOG_CONTENT" "floating toggle"

# 4c. Niri mock
mkdir -p "$TMP/mock-niri"
NIRI_LOG="$TMP/niri.log"
cat > "$TMP/mock-niri/niri" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$NIRI_LOG"
if [[ "\${1:-}" == "msg" && "\${2:-}" == "-j" && "\${3:-}" == "focused-output" ]]; then
  cat <<'JSON'
{"name": "eDP-1", "logical": {"x": 0, "y": 0, "width": 1920, "height": 1200, "scale": 1.5}}
JSON
elif [[ "\${1:-}" == "msg" && "\${2:-}" == "-j" && "\${3:-}" == "windows" ]]; then
  cat <<'JSON'
[
  {"id": 10, "app_id": "firefox"},
  {"id": 42, "app_id": "reims-vgpu"}
]
JSON
fi
EOF
chmod +x "$TMP/mock-niri/niri"

NIRI_OUT=$(env -i PATH="$TMP/mock-niri:/usr/bin:/bin" NIRI_SOCKET="/tmp/mock-niri.sock" \
  bash -euo pipefail -c '
    source "$1"
    printf "name=%s\n" "$(compositor_name)"
    printf "mon=%s\n" "$(compositor_focused_monitor)"
    compositor_hide_reims
    compositor_show_reims
    compositor_toggle_float
  ' _ "$COMPOSITOR_SH")

assert_contains "niri detected" "$NIRI_OUT" "name=niri"
assert_contains "niri focused monitor logical size" "$NIRI_OUT" "mon=1920x1200@2"
NIRI_LOG_CONTENT=$(cat "$NIRI_LOG")
assert_contains "niri hide_reims moves window 42 to corona-hidden" "$NIRI_LOG_CONTENT" "msg action move-window-to-workspace --window-id 42 --focus false corona-hidden"
assert_contains "niri show_reims focuses window 42" "$NIRI_LOG_CONTENT" "msg action focus-window --id 42"
assert_contains "niri toggle_float toggles floating" "$NIRI_LOG_CONTENT" "msg action toggle-window-floating"

# 4d. Generic desktop (KDE & GNOME)
KDE_OUT=$(env -i PATH="/usr/bin:/bin" XDG_CURRENT_DESKTOP="KDE" CORONA_DISPLAY="1920x1080@1" \
  bash -euo pipefail -c '
    source "$1"
    printf "name=%s\n" "$(compositor_name)"
    printf "mon=%s\n" "$(compositor_focused_monitor)"
    compositor_hide_reims
    compositor_show_reims
    compositor_toggle_float
  ' _ "$COMPOSITOR_SH")

assert_contains "KDE maps to generic compositor" "$KDE_OUT" "name=generic"
assert_contains "generic respects CORONA_DISPLAY override" "$KDE_OUT" "mon=1920x1080@1"

GNOME_NAME=$(env -i PATH="/usr/bin:/bin" XDG_CURRENT_DESKTOP="GNOME" \
  bash -euo pipefail -c 'source "$1"; compositor_name; compositor_hide_reims; compositor_show_reims; compositor_toggle_float' _ "$COMPOSITOR_SH")
assert_eq "GNOME maps to generic compositor" "$GNOME_NAME" "generic"

# ---------------------------------------------------------------------------
# 5. linux/corona-sync-apps --scan-vm / --from-vm (offline mocked guest SSH)
# ---------------------------------------------------------------------------

FAKE_MAC="$TMP/fake-macos"
mkdir -p \
  "$FAKE_MAC/Applications" \
  "$FAKE_MAC/HomeApplications" \
  "$FAKE_MAC/SystemApplications" \
  "$FAKE_MAC/Cryptexes"

python3 - "$FAKE_MAC" "$TMP/assets/safari.icns" <<'PY'
import os, plistlib, shutil, sys
from pathlib import Path

root = Path(sys.argv[1])
sample_icns = Path(sys.argv[2])

def make_bundle(parent: Path, folder: str, info: dict, *, fmt=plistlib.FMT_XML, icon_rel: str | None = None) -> Path:
    b = parent / folder
    (b / "Contents" / "Resources").mkdir(parents=True, exist_ok=True)
    with open(b / "Contents" / "Info.plist", "wb") as fh:
        plistlib.dump(info, fh, fmt=fmt)
    if icon_rel:
        shutil.copyfile(sample_icns, b / "Contents" / "Resources" / icon_rel)
    return b

# /Applications/Gemini.app (XML plist + CFBundleIconFile without extension)
make_bundle(
    root / "Applications",
    "Gemini.app",
    {
        "CFBundleDisplayName": "Gemini",
        "CFBundleIdentifier": "com.google.Gemini",
        "LSApplicationCategoryType": "public.app-category.productivity",
        "CFBundleIconFile": "AppIcon",
    },
    fmt=plistlib.FMT_XML,
    icon_rel="AppIcon.icns",
)

# ~/Applications/Autodesk Fusion.app (binary plist + spaces + CFBundleIconName)
make_bundle(
    root / "HomeApplications",
    "Autodesk Fusion.app",
    {
        "CFBundleDisplayName": "Autodesk Fusion",
        "CFBundleIdentifier": "com.autodesk.fusion360",
        "LSApplicationCategoryType": "public.app-category.graphics-design",
        "CFBundleIconName": "FusionIcon",
    },
    fmt=plistlib.FMT_BINARY,
    icon_rel="FusionIcon.icns",
)

# Symlinked /Applications/Safari.app -> ../Cryptexes/Safari.app (and duplicate in /System/Applications)
make_bundle(
    root / "Cryptexes",
    "Safari.app",
    {
        "CFBundleName": "Safari",
        "CFBundleIdentifier": "com.apple.Safari",
        "CFBundleIconFile": "compass.icns",
    },
    fmt=plistlib.FMT_BINARY,
    icon_rel="compass.icns",
)
os.symlink("../Cryptexes/Safari.app", root / "Applications" / "Safari.app")
os.symlink("../Cryptexes/Safari.app", root / "SystemApplications" / "Safari.app")

# /System/Applications/NoIconApp.app (missing icon -> skip icon cleanly)
make_bundle(
    root / "SystemApplications",
    "NoIconApp.app",
    {
        "CFBundleName": "NoIconApp",
        "CFBundleIdentifier": "com.example.noicon",
        "CFBundleIconFile": "DoesNotExist.icns",
    },
)

# Skipped bundles: hidden, broken symlink, missing Info.plist, LSBackgroundOnly
make_bundle(
    root / "Applications",
    ".Hidden.app",
    {"CFBundleName": "Hidden", "CFBundleIdentifier": "com.example.hidden"},
)
os.symlink("/nonexistent/Missing.app", root / "Applications" / "Broken.app")
(root / "Applications" / "EmptyBundle.app" / "Contents").mkdir(parents=True, exist_ok=True)
make_bundle(
    root / "Applications",
    "BgHelper.app",
    {
        "CFBundleName": "BgHelper",
        "CFBundleIdentifier": "com.example.bg",
        "LSBackgroundOnly": True,
    },
)
PY
pass "prepared offline fake macOS app bundles (XML, binary, symlink, ~/Applications, broken/hidden)"

MOCK_VM_DIR="$TMP/mock-vm"
mkdir -p "$MOCK_VM_DIR" "$TMP/vm-xdg" "$TMP/vm-state"
VM_STATUS_FILE="$MOCK_VM_DIR/status.json"
SSH_LOG="$MOCK_VM_DIR/ssh-calls.log"
CORONA_LOG="$MOCK_VM_DIR/corona-calls.log"

cat > "$MOCK_VM_DIR/mock-corona" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$CORONA_LOG"
if [[ "\${1:-}" == "status" && "\${2:-}" == "--json" ]]; then
  cat "$VM_STATUS_FILE"
  exit 0
fi
exit 1
EOF
chmod +x "$MOCK_VM_DIR/mock-corona"

cat > "$MOCK_VM_DIR/mock-guest.sh" <<EOF
#!/bin/bash
printf 'port=%s cmd=%s\n' "\${CORONA_SSH_PORT:-unset}" "\$*" >> "$SSH_LOG"
if [[ "\${1:-}" == "ssh" ]]; then
  shift
  CORONA_SCAN_ROOTS="$FAKE_MAC/Applications:$FAKE_MAC/HomeApplications:$FAKE_MAC/SystemApplications" exec sh -s
fi
exit 1
EOF
chmod +x "$MOCK_VM_DIR/mock-guest.sh"

# 5a. Stopped VM must fail cleanly without calling guest.sh or booting any VM.
printf '{"vm_state":"stopped","vm":null,"mode":"none","app":null,"speed":null,"fullscreen":false,"tunnel":"down"}\n' > "$VM_STATUS_FILE"
: > "$SSH_LOG"
: > "$CORONA_LOG"
if XDG_DATA_HOME="$TMP/vm-xdg" "$SYNC_APPS" --scan-vm --catalog-only \
    --corona-bin "$MOCK_VM_DIR/mock-corona" \
    --guest-sh "$MOCK_VM_DIR/mock-guest.sh" >/dev/null 2>&1; then
  fail "--scan-vm must fail when no VM is running"
else
  pass "--scan-vm fails cleanly when VM is stopped"
fi
if [[ -s "$SSH_LOG" ]]; then
  fail "--scan-vm must not call guest.sh when VM is stopped"
else
  pass "--scan-vm skips SSH when VM is stopped"
fi
if grep -Eq '^(open|desktop|start)' "$CORONA_LOG"; then
  fail "--scan-vm must never boot a VM"
else
  pass "--scan-vm never boots a VM"
fi

# 5b. Running macos-nocopy -> port 2223, --catalog-only writes apps.json + caches icons, no .desktop files.
printf '{"vm_state":"running","vm":"macos-nocopy","mode":"desktop","app":null,"speed":"fast","fullscreen":false,"tunnel":"up"}\n' > "$VM_STATUS_FILE"
: > "$SSH_LOG"
XDG_DATA_HOME="$TMP/vm-xdg" "$SYNC_APPS" --scan-vm --catalog-only \
  --corona-bin "$MOCK_VM_DIR/mock-corona" \
  --guest-sh "$MOCK_VM_DIR/mock-guest.sh" >/dev/null

assert_contains "macos-nocopy scan uses SSH port 2223" "$(cat "$SSH_LOG")" "port=2223"
assert_file_exists "apps.json created by --scan-vm --catalog-only" "$TMP/vm-xdg/corona/apps.json"
assert_file_missing "--catalog-only writes no .desktop files" "$TMP/vm-xdg/applications/corona-gemini.desktop"
assert_file_exists "Gemini icon cached locally" "$TMP/vm-xdg/corona/icons/gemini.icns"
assert_file_exists "Autodesk Fusion icon cached locally" "$TMP/vm-xdg/corona/icons/autodesk-fusion.icns"
assert_file_exists "Safari icon cached locally" "$TMP/vm-xdg/corona/icons/safari.icns"

python3 - "$TMP/vm-xdg/corona/apps.json" "$FAKE_MAC" <<'PY'
import json, sys
from pathlib import Path

raw = Path(sys.argv[1]).read_text(encoding="utf-8")
fake_mac = sys.argv[2]
assert fake_mac not in raw, "guest paths must never appear in apps.json"
data = json.loads(raw)
apps = {a["name"]: a for a in data["apps"]}
assert set(apps.keys()) == {"Autodesk Fusion", "Gemini", "NoIconApp", "Safari"}, f"unexpected apps: {sorted(apps)}"
assert apps["Gemini"]["bundle_id"] == "com.google.Gemini"
assert apps["Gemini"]["app_arg"] == "Gemini"
assert apps["Gemini"]["categories"] == ["Office"]
assert apps["Gemini"]["icon_icns"].endswith("gemini.icns")
assert apps["Autodesk Fusion"]["bundle_id"] == "com.autodesk.fusion360"
assert apps["Autodesk Fusion"]["app_arg"] == "Autodesk Fusion"
assert apps["Autodesk Fusion"]["categories"] == ["Graphics"]
assert apps["Autodesk Fusion"]["icon_icns"].endswith("autodesk-fusion.icns")
assert apps["Safari"]["bundle_id"] == "com.apple.Safari"
assert apps["Safari"]["categories"] == ["Network", "WebBrowser"]
assert "icon_icns" not in apps["NoIconApp"] and "icon_png" not in apps["NoIconApp"]
PY
pass "apps.json schema, symlink dedup, ~/Applications, categories, and icon fallback verified"

# 5c. Repeat --from-vm --catalog-only reuses cached icons (1 SSH call instead of 2).
: > "$SSH_LOG"
XDG_DATA_HOME="$TMP/vm-xdg" "$SYNC_APPS" --from-vm --catalog-only \
  --corona-bin "$MOCK_VM_DIR/mock-corona" \
  --guest-sh "$MOCK_VM_DIR/mock-guest.sh" >/dev/null
SSH_COUNT=$(wc -l < "$SSH_LOG" | tr -d ' ')
assert_eq "repeated --from-vm skips re-fetching unchanged cached icons" "$SSH_COUNT" "1"

# 5d. Running macos -> port 2222, full --scan-vm syncs .desktop launchers & hicolor icons.
printf '{"vm_state":"running","vm":"macos","mode":"desktop","app":null,"speed":"copy","fullscreen":false,"tunnel":"up"}\n' > "$VM_STATUS_FILE"
: > "$SSH_LOG"
XDG_DATA_HOME="$TMP/vm-xdg" "$SYNC_APPS" --scan-vm \
  --corona-bin "$MOCK_VM_DIR/mock-corona" \
  --guest-sh "$MOCK_VM_DIR/mock-guest.sh" >/dev/null
assert_contains "macos scan uses SSH port 2222" "$(cat "$SSH_LOG")" "port=2222"
assert_file_exists "full --scan-vm creates corona-gemini.desktop" "$TMP/vm-xdg/applications/corona-gemini.desktop"
assert_file_exists "full --scan-vm creates corona-autodesk-fusion.desktop" "$TMP/vm-xdg/applications/corona-autodesk-fusion.desktop"
assert_contains "Autodesk Fusion Exec quotes spaced app_arg" "$(cat "$TMP/vm-xdg/applications/corona-autodesk-fusion.desktop")" 'open "Autodesk Fusion"'
assert_file_exists "full --scan-vm extracts Autodesk Fusion hicolor icon" "$TMP/vm-xdg/icons/hicolor/1024x1024/apps/corona-autodesk-fusion.png"

# 5e. state.json fallback when status binary is unavailable.
printf '{"vm":"macos-nocopy","mode":"desktop"}\n' > "$TMP/vm-state/state.json"
: > "$SSH_LOG"
XDG_DATA_HOME="$TMP/vm-xdg" "$SYNC_APPS" --scan-vm --catalog-only \
  --corona-bin "$MOCK_VM_DIR/nonexistent-corona" \
  --state-dir "$TMP/vm-state" \
  --guest-sh "$MOCK_VM_DIR/mock-guest.sh" >/dev/null
assert_contains "state.json fallback resolves macos-nocopy port 2223" "$(cat "$SSH_LOG")" "port=2223"

printf '\nSummary: %d passed, %d failed\n' "$PASS" "$FAIL"
if [[ "$FAIL" -ne 0 ]]; then
  exit 1
fi
