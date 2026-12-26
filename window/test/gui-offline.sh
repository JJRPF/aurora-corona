#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# gui-offline.sh: offline verification for Corona GUI (unit tests, desktop-file check,
# and real headless Hyprland rendering + grim screenshots in BOTH dark and light modes).
# Never boots a VM and never modifies ~/.config/corona.

set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
shots_dir=${CORONA_GUI_SHOTS_DIR:-/tmp/corona-gui-shots}
lock_file=${CORONA_TEST_LOCK:-$HOME/.cache/corona-test.lock}

if [ "${CORONA_GUI_TEST_LOCKED:-0}" != "1" ]; then
  mkdir -p "$(dirname "$lock_file")"
  exec env CORONA_GUI_TEST_LOCKED=1 flock -w 600 "$lock_file" timeout 300 "$0" "$@"
fi

echo "==> 1. Bytecode compile check (py_compile)"
python3 -m py_compile \
  "$root/gui/corona-gui" \
  "$root/gui/corona_gui/__init__.py" \
  "$root/gui/corona_gui/config.py" \
  "$root/gui/corona_gui/theme.py" \
  "$root/gui/corona_gui/icons.py" \
  "$root/gui/corona_gui/diagnostics.py" \
  "$root/gui/corona_gui/backend.py" \
  "$root/gui/corona_gui/app.py" \
  "$root/gui/corona_gui/views/__init__.py" \
  "$root/gui/corona_gui/views/apps.py" \
  "$root/gui/corona_gui/views/settings.py" \
  "$root/gui/corona_gui/views/shortcuts.py" \
  "$root/gui/corona_gui/views/wizard.py" \
  "$root/gui/corona_gui/views/diagnostics.py" \
  "$root/gui/tests/test_corona_gui.py"

echo "==> 2. Python unit tests"
python3 -m unittest discover -s "$root/gui/tests" -v

echo "==> 3. Desktop entry validation"
if command -v desktop-file-validate >/dev/null 2>&1; then
  desktop-file-validate "$root/gui/com.aurorasilicon.Corona.desktop"
  echo "desktop-file-validate: OK"
else
  echo "desktop-file-validate: not installed (skipped)"
fi

echo "==> 4. Headless Wayland UI render verification (HL_MODE=2560x1440@60 HL_SCALE=2)"
command -v Hyprland >/dev/null 2>&1 || { echo "ERROR: Hyprland not installed" >&2; exit 1; }
command -v grim >/dev/null 2>&1 || { echo "ERROR: grim not installed" >&2; exit 1; }

tmp_work=$(mktemp -d /tmp/corona-gui-offline.XXXXXX)
hl_started=0
cleanup() {
  if [ "$hl_started" = "1" ]; then
    "$here/nocopy-hl.sh" stop >/dev/null 2>&1 || true
  fi
  rm -rf "$tmp_work"
}
trap cleanup EXIT

HL_MODE=2560x1440@60 HL_SCALE=2 "$here/nocopy-hl.sh" start >/dev/null
hl_started=1
eval "$("$here/nocopy-hl.sh" env)"
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export GDK_BACKEND=wayland

mkdir -p "$shots_dir"
rm -f \
  "$shots_dir/apps-dark.png" \
  "$shots_dir/settings-dark.png" \
  "$shots_dir/shortcuts-dark.png" \
  "$shots_dir/wizard-dark.png" \
  "$shots_dir/diagnostics-dark.png" \
  "$shots_dir/apps-light.png"

# Format: "<page>:<theme>:<filename>"
captures=(
  "apps:dark:apps-dark.png"
  "settings:dark:settings-dark.png"
  "shortcuts:dark:shortcuts-dark.png"
  "wizard:dark:wizard-dark.png"
  "diagnostics:dark:diagnostics-dark.png"
  "apps:light:apps-light.png"
)

for spec in "${captures[@]}"; do
  IFS=':' read -r page theme fname <<< "$spec"
  ready_file="$tmp_work/${page}-${theme}.ready"
  err_file="$tmp_work/${page}-${theme}.stderr"
  out_png="$shots_dir/$fname"
  rm -f "$ready_file" "$err_file"

  echo "  -> Rendering page=$page theme=$theme"
  "$root/gui/corona-gui" \
    --demo \
    --theme "$theme" \
    --capture-page "$page" \
    --ready-file "$ready_file" \
    --quit-after-ms 1300 \
    >"$tmp_work/${page}-${theme}.stdout" 2>"$err_file" &
  gui_pid=$!

  for _ in $(seq 80); do
    [ -f "$ready_file" ] && break
    kill -0 "$gui_pid" 2>/dev/null || break
    sleep 0.05
  done
  sleep 0.25

  if ! kill -0 "$gui_pid" 2>/dev/null; then
    echo "ERROR: corona-gui exited prematurely on $page ($theme)" >&2
    cat "$err_file" >&2 || true
    exit 1
  fi

  grim -o HEADLESS-1 "$out_png"

  if ! wait "$gui_pid"; then
    echo "ERROR: corona-gui returned non-zero exit status on $page ($theme)" >&2
    cat "$err_file" >&2 || true
    exit 1
  fi

  if grep -E -q '(Traceback \(most recent call last\)|Gtk-CRITICAL|Adwaita-CRITICAL|GLib-GObject-CRITICAL|Gdk-CRITICAL|Failed to set text)' "$err_file"; then
    echo "ERROR: critical/markup warning or traceback detected on $page ($theme):" >&2
    cat "$err_file" >&2
    exit 1
  fi

  python3 - "$out_png" <<'PY'
import struct, sys
from pathlib import Path

p = Path(sys.argv[1])
data = p.read_bytes()
if len(data) < 24 or not data.startswith(b"\x89PNG\r\n\x1a\n"):
    raise SystemExit(f"Invalid PNG output: {p}")
w, h = struct.unpack(">II", data[16:24])
if w <= 0 or h <= 0:
    raise SystemExit(f"Empty PNG dimensions: {w}x{h}")
print(f"     captured {p} ({w}x{h}, {len(data)} bytes)")
PY
done

echo "==> All offline Corona GUI checks passed!"
echo "Screenshots saved in: $shots_dir"
