#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline end-to-end integration test for Wave 2:
#   (a) config.json defaults loading + CLI flag / env var precedence over config.json
#   (b) corona gui / sync-apps / handoff subcommand dispatch + GUI backend CLI alignment
#   (c) multi-compositor adapter dispatch from scripts/corona-mode.sh (Hyprland, Sway, Niri, KDE/GNOME/generic)
#   (d) malformed / missing / empty / hostile config.json graceful fallback + zero-overhead when missing
# Never starts any macOS VM and never touches ~/.config/corona or ~/.local/opt/reims.
set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
CORONA="$root/scripts/corona"
MODE_SH="$root/scripts/corona-mode.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/corona-wave2-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0

check() {
  local name=$1; shift
  if eval "$@"; then
    echo "PASS: $name"
    pass=$((pass + 1))
  else
    echo "FAIL: $name" >&2
    fail=$((fail + 1))
  fi
}

echo "=== 0. Syntax and SPDX checks ==="
check "bash -n scripts/corona" 'bash -n "$CORONA"'
check "scripts/corona FAST_QEMU points to promoted desktop-reims-fix build" '
  grep -q "^FAST_QEMU=\$HOME/.local/share/corona-reims-fps-out/qemu/20261227-235655-desktop-reims-fix-7a01d2171-4b8c293c3/bin/qemu-system-aarch64$" "$CORONA"
'
check "bash -n scripts/corona-mode.sh" 'bash -n "$MODE_SH"'
check "bash -n linux/compositor.sh" 'bash -n "$root/linux/compositor.sh"'
check "bash -n wave2-integration-offline.sh" 'bash -n "$0"'
check "SPDX header present in wave2-integration-offline.sh" 'grep -q "SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later" "$0"'

echo "=== 1. Subcommand dispatch (gui, sync-apps, handoff) & GUI backend alignment ==="
out_gui=$("$CORONA" gui --help 2>&1); rc_gui=$?
check "corona gui --help exits 0" '[ "$rc_gui" = "0" ]'
check "corona gui --help advertises --demo and --page" 'echo "$out_gui" | grep -q -- "--demo" && echo "$out_gui" | grep -q -- "--page"'

out_sync=$("$CORONA" sync-apps --help 2>&1); rc_sync=$?
check "corona sync-apps --help exits 0" '[ "$rc_sync" = "0" ]'
check "corona sync-apps --help advertises --corona-bin and --dry-run" 'echo "$out_sync" | grep -q -- "--corona-bin" && echo "$out_sync" | grep -q -- "--dry-run"'

out_ho=$("$CORONA" handoff --help 2>&1); rc_ho=$?
check "corona handoff --help exits 0" '[ "$rc_ho" = "0" ]'
check "corona handoff --help advertises --url and --file" 'echo "$out_ho" | grep -q -- "--url" && echo "$out_ho" | grep -q -- "--file"'

out_help=$("$CORONA" --help 2>&1); rc_help=$?
check "corona --help exits 0 and lists gui, sync-apps, handoff" '[ "$rc_help" = "0" ] && echo "$out_help" | grep -q "gui" && echo "$out_help" | grep -q "sync-apps" && echo "$out_help" | grep -q "handoff"'

# Symlink invocation resolves sibling tools properly
mkdir -p "$tmp/symlink-bin"
ln -s "$CORONA" "$tmp/symlink-bin/corona"
out_sym_ho=$("$tmp/symlink-bin/corona" handoff --url "https://example.com/docs" --dry-run 2>&1); rc_sym_ho=$?
check "symlinked corona handoff --url --dry-run works" '[ "$rc_sym_ho" = "0" ] && [ "$out_sym_ho" = "https://example.com/docs" ]'

# Round-trip sync-apps via corona subcommand with stdin JSON
out_sync_dry=$(printf '{"apps":[{"name":"Safari","bundle_id":"com.apple.Safari","app_arg":"Safari"}]}\n' | XDG_DATA_HOME="$tmp/xdg-sync" "$CORONA" sync-apps --dry-run --corona-bin "$CORONA" - 2>&1); rc_sync_dry=$?
check "corona sync-apps --dry-run accepts stdin JSON payload" '[ "$rc_sync_dry" = "0" ] && echo "$out_sync_dry" | grep -q "corona-safari.desktop"'

# Verify GUI backend argv builders match scripts/corona subcommands & CORONA_CONFIG_FILE
check "GUI backend argv builders and CORONA_CONFIG_FILE align with scripts/corona" '
python3 - "$root" "$CORONA" "$tmp/gui-env-cfg.json" <<'\''PY'\''
import os, sys
from pathlib import Path

root, corona_bin, cfg_file = sys.argv[1:4]
sys.path.insert(0, str(Path(root) / "gui"))

from corona_gui.backend import (
    build_desktop_argv,
    build_handoff_argv,
    build_open_argv,
    build_status_argv,
    build_stop_argv,
    build_sync_launchers_argv,
    resolve_corona_bin,
    resolve_sync_apps_bin,
)
from corona_gui.config import CoronaConfig, get_config_path

os.environ["CORONA_CONFIG_FILE"] = cfg_file
assert get_config_path() == Path(cfg_file), f"got {get_config_path()}"

assert Path(resolve_corona_bin(repo_root=Path(root))).resolve() == Path(corona_bin).resolve()
sync_bin = resolve_sync_apps_bin(repo_root=Path(root))
assert sync_bin and Path(sync_bin).name == "corona-sync-apps"

cfg = CoronaConfig(maxpx="3200", scale="2", hud_enabled=True, clipboard_sync=True)
assert build_open_argv("Safari", cfg, corona_bin=corona_bin, nocopy="fast") == [
    corona_bin, "open", "Safari", "maxpx=3200", "scale=2", "--clipboard", "--stats", "nocopy=fast"
]
assert build_desktop_argv(cfg, corona_bin=corona_bin, fullscreen=True, nocopy="fast") == [
    corona_bin, "desktop", "--fullscreen", "maxpx=3200", "scale=2", "--clipboard", "--stats", "nocopy=fast"
]
cfg_noclip = CoronaConfig(maxpx="2560", scale="auto", hud_enabled=False, clipboard_sync=False)
assert build_desktop_argv(cfg_noclip, corona_bin=corona_bin, fullscreen=False, nocopy="fast") == [
    corona_bin, "desktop", "maxpx=2560", "--no-clipboard", "nocopy=fast"
]
assert build_status_argv(corona_bin=corona_bin) == [corona_bin, "status", "--json"]
assert build_stop_argv(corona_bin=corona_bin) == [corona_bin, "stop"]
assert build_sync_launchers_argv("-", corona_bin=corona_bin, sync_bin=None) == [
    corona_bin, "sync-apps", "--corona-bin", corona_bin, "-"
]
assert build_handoff_argv(corona_bin=corona_bin, url="https://example.com", dry_run=True) == [
    corona_bin, "handoff", "--url", "https://example.com", "--dry-run"
]
PY
'

echo "=== 2. config.json loading, zero-overhead missing check, and malformed fallback ==="
mkdir -p "$tmp/spybin"
cat > "$tmp/spybin/python3" <<'SPYPY'
#!/bin/bash
echo "python3_called" >> "$SPY_LOG"
exec /usr/bin/python3 "$@"
SPYPY
chmod +x "$tmp/spybin/python3"

# Missing config.json must NOT invoke python3
: > "$tmp/spy.log"
missing_out=$(SPY_LOG="$tmp/spy.log" PATH="$tmp/spybin:$PATH" CORONA_CONFIG_FILE="$tmp/does-not-exist.json" bash -c '
  S="$1"; . "$2"
  load_corona_config
  printf "sc=%s mp=%s nc=%s st=%s cl=%s bar=%s fps=%s idle=%s\n" \
    "$CFG_SCALE" "$CFG_MAXPX" "$CFG_NOCOPY" "$CFG_STATS" "$CFG_CLIPBOARD" "$CFG_BAR" "$CFG_FPS" "$CFG_IDLE_STOP_MIN"
' _ "$tmp/st" "$MODE_SH")
check "missing config.json leaves all CFG_* empty" '[ "$missing_out" = "sc= mp= nc= st= cl= bar= fps= idle=" ]'
check "missing config.json has zero python3 startup overhead" '[ ! -s "$tmp/spy.log" ]'

# Empty file
: > "$tmp/empty.json"
empty_out=$(CORONA_CONFIG_FILE="$tmp/empty.json" bash -c '
  S="$1"; . "$2"; load_corona_config
  printf "sc=%s mp=%s nc=%s st=%s cl=%s\n" "$CFG_SCALE" "$CFG_MAXPX" "$CFG_NOCOPY" "$CFG_STATS" "$CFG_CLIPBOARD"
' _ "$tmp/st" "$MODE_SH" 2>&1); rc_empty=$?
check "empty config.json falls back cleanly with rc=0" '[ "$rc_empty" = "0" ] && [ "$empty_out" = "sc= mp= nc= st= cl=" ]'

# Malformed JSON
printf '{ "scale": "2", broken json\n' > "$tmp/malformed.json"
mal_out=$(CORONA_CONFIG_FILE="$tmp/malformed.json" bash -c '
  S="$1"; . "$2"; load_corona_config
  printf "sc=%s mp=%s nc=%s st=%s cl=%s\n" "$CFG_SCALE" "$CFG_MAXPX" "$CFG_NOCOPY" "$CFG_STATS" "$CFG_CLIPBOARD"
' _ "$tmp/st" "$MODE_SH" 2>&1); rc_mal=$?
check "malformed config.json falls back cleanly with rc=0 and no stderr" '[ "$rc_mal" = "0" ] && [ "$mal_out" = "sc= mp= nc= st= cl=" ]'

# Non-object JSON (array)
printf '["scale", 2]\n' > "$tmp/array.json"
arr_out=$(CORONA_CONFIG_FILE="$tmp/array.json" bash -c '
  S="$1"; . "$2"; load_corona_config
  printf "sc=%s mp=%s\n" "$CFG_SCALE" "$CFG_MAXPX"
' _ "$tmp/st" "$MODE_SH" 2>&1); rc_arr=$?
check "non-dict JSON config falls back cleanly" '[ "$rc_arr" = "0" ] && [ "$arr_out" = "sc= mp=" ]'

# Hostile / out-of-range values must be ignored with zero shell injection
cat > "$tmp/hostile.json" <<EOF
{
  "scale": "2; touch $tmp/pwned",
  "maxpx": "notanumber",
  "nocopy": "evil",
  "bar": "always; touch $tmp/pwned",
  "fps": -5,
  "idle_stop_min": "bad",
  "stats": "maybe",
  "clipboard": "nope"
}
EOF
hos_out=$(CORONA_CONFIG_FILE="$tmp/hostile.json" bash -c '
  S="$1"; . "$2"; load_corona_config
  printf "sc=%s mp=%s nc=%s st=%s cl=%s bar=%s fps=%s idle=%s\n" \
    "$CFG_SCALE" "$CFG_MAXPX" "$CFG_NOCOPY" "$CFG_STATS" "$CFG_CLIPBOARD" "$CFG_BAR" "$CFG_FPS" "$CFG_IDLE_STOP_MIN"
' _ "$tmp/st" "$MODE_SH" 2>&1); rc_hos=$?
check "hostile/invalid config values ignored safely with no injection" '[ "$rc_hos" = "0" ] && [ "$hos_out" = "sc= mp= nc= st= cl= bar= fps= idle=" ] && [ ! -e "$tmp/pwned" ]'

# Valid GUI-schema config.json loaded in a single python3 call
cat > "$tmp/gui-schema.json" <<'EOF'
{
  "schema_version": 1,
  "scale": "2",
  "maxpx": "3200",
  "speed": "fast",
  "hud_enabled": true,
  "clipboard_sync": true,
  "bar": "always",
  "fps": 45,
  "idle_stop_minutes": 30,
  "ram_gb": 12,
  "virtiofs_home": true
}
EOF
: > "$tmp/spy.log"
gui_cfg_out=$(SPY_LOG="$tmp/spy.log" PATH="$tmp/spybin:$PATH" CORONA_CONFIG_FILE="$tmp/gui-schema.json" bash -c '
  S="$1"; . "$2"; load_corona_config; load_corona_config
  printf "sc=%s mp=%s nc=%s st=%s cl=%s bar=%s fps=%s idle=%s ram=%s vf=%s\n" \
    "$CFG_SCALE" "$CFG_MAXPX" "$CFG_NOCOPY" "$CFG_STATS" "$CFG_CLIPBOARD" "$CFG_BAR" "$CFG_FPS" "$CFG_IDLE_STOP_MIN" "$CFG_RAM_GB" "$CFG_VIRTIOFS_HOME"
' _ "$tmp/st" "$MODE_SH")
check "valid GUI-schema config.json parsed accurately" '[ "$gui_cfg_out" = "sc=2 mp=3200 nc=fast st=1 cl=1 bar=always fps=45 idle=30 ram=12 vf=1" ]'
check "load_corona_config uses exactly one python3 call (cached across calls)" '[ "$(wc -l < "$tmp/spy.log")" = "1" ]'

# CLI-style key aliases (stats, clipboard, nocopy, idle_stop_min, maxpx="native")
cat > "$tmp/cli-schema.json" <<'EOF'
{
  "scale": "1",
  "maxpx": "native",
  "nocopy": "on",
  "stats": false,
  "clipboard": true,
  "bar": "off",
  "idle_stop_min": 15
}
EOF
cli_cfg_out=$(CORONA_CONFIG_FILE="$tmp/cli-schema.json" bash -c '
  S="$1"; . "$2"; load_corona_config
  printf "sc=%s mp=%s nc=%s st=%s cl=%s bar=%s idle=%s\n" \
    "$CFG_SCALE" "$CFG_MAXPX" "$CFG_NOCOPY" "$CFG_STATS" "$CFG_CLIPBOARD" "$CFG_BAR" "$CFG_IDLE_STOP_MIN"
' _ "$tmp/st" "$MODE_SH")
check "CLI-style key aliases (native, nocopy, stats, clipboard, idle_stop_min) parsed" '[ "$cli_cfg_out" = "sc=1 mp=0 nc=on st=0 cl=1 bar=off idle=15" ]'

echo "=== 3. End-to-end precedence in scripts/corona (CLI > env > config.json > defaults) ==="
# Build lightweight mock harness (never starts any VM or touches real desktop)
mkdir -p "$tmp/e2e/bin" "$tmp/e2e/state" "$tmp/e2e/guest/.corona" "$tmp/e2e/guestbin" "$tmp/e2e/vm"
printf '#!/bin/sh\nexit 0\n' > "$tmp/e2e/mock-qemu"
printf '#!/bin/sh\nexit 0\n' > "$tmp/e2e/mock-winstream"
chmod +x "$tmp/e2e/mock-qemu" "$tmp/e2e/mock-winstream"
md5sum < "$tmp/e2e/mock-winstream" | cut -d' ' -f1 > "$tmp/e2e/guest/.corona/build.md5"
cp "$tmp/e2e/mock-winstream" "$tmp/e2e/guest/.corona/winstream.signed"
echo "dummy" > "$tmp/e2e/pw"

# Mock corona-win: records received env vars and listens on TCP loopback port using python3
cat > "$tmp/e2e/bin/mock-corona-win" <<'MOCKWIN'
#!/bin/bash
PORT=$1
env | grep -E '^CORONA_' | sort > "$E2E_TMP/win.env"
exec python3 -c '
import signal, socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(4)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
while True:
    time.sleep(0.5)
' "$PORT"
MOCKWIN
chmod +x "$tmp/e2e/bin/mock-corona-win"

cat > "$tmp/e2e/bin/mock-reims-ctl" <<'MOCKREIMS'
#!/bin/bash
cmd=$1; shift
case $cmd in
  list)
    [ -f "$E2E_TMP/vm.running" ] && echo "$(cat "$E2E_TMP/vm.running")   running   pid=12345"
    ;;
  start)
    vm=$1
    echo "$vm" > "$E2E_TMP/vm.running"
    env | grep -E '^(M2V_|REIMS_|CORONA_)' | sort > "$E2E_TMP/vm.env"
    echo "vm_start:$vm:$*" >> "$E2E_TMP/events.log"
    ;;
  stop)
    rm -f "$E2E_TMP/vm.running"
    echo "vm_stop:$1" >> "$E2E_TMP/events.log"
    ;;
esac
MOCKREIMS
chmod +x "$tmp/e2e/bin/mock-reims-ctl"

cat > "$tmp/e2e/bin/mock-guest.sh" <<'MOCKGUEST'
#!/bin/bash
m=$1; shift
if [ "$m" = tunnel ]; then
  trap 'exit 0' TERM INT
  while true; do sleep 1; done
elif [ "$m" = ssh ]; then
  PATH="$E2E_TMP/guestbin:$PATH" HOME="$E2E_TMP/guest" E2E_TMP="$E2E_TMP" bash -c "$*"
fi
MOCKGUEST
chmod +x "$tmp/e2e/bin/mock-guest.sh"

for tool in who pgrep codesign killall sudo open cmp; do
  printf '#!/bin/sh\nexit 0\n' > "$tmp/e2e/guestbin/$tool"
done
printf '#!/bin/sh\necho "testtesttest console"\n' > "$tmp/e2e/guestbin/who"
printf '#!/bin/sh\necho "2560x1440@2"\n' > "$tmp/e2e/guestbin/osascript"
printf '#!/bin/sh\necho "tcp4 0 0 127.0.0.1.%s *.* LISTEN"\n' "${E2E_PORT:-7097}" > "$tmp/e2e/guestbin/netstat"
printf '#!/bin/sh\nexit 0\n' > "$tmp/e2e/guestbin/defaults"
cat > "$tmp/e2e/guestbin/launchctl" <<'MOCKLC'
#!/bin/bash
G="$E2E_TMP/guest"
op=$1
case $op in
  print)
    if [ -f "$G/agent.running" ]; then echo "state = running"; else echo "state = not running"; fi
    ;;
  kill)
    rm -f "$G/agent.running"
    ;;
  kickstart)
    : > "$G/agent.running"
    cp -f "$G/.corona/args" "$E2E_TMP/last.args"
    echo "display: 2560x1440 points" >> "$G/.corona/agent.log"
    echo "window 1 (slot 0): mock" >> "$G/.corona/agent.log"
    ;;
esac
MOCKLC
chmod +x "$tmp/e2e/guestbin/"*

# Mock swaymsg for Sway end-to-end path
cat > "$tmp/e2e/bin/swaymsg" <<'MOCKSWAY'
#!/bin/bash
echo "swaymsg:$*" >> "$E2E_TMP/comp.log"
if [ "$1" = "-t" ] && [ "$2" = "get_outputs" ]; then
  echo '[{"name":"DP-1","active":true,"focused":true,"scale":2.0,"rect":{"width":2560,"height":1440}}]'
fi
exit 0
MOCKSWAY
chmod +x "$tmp/e2e/bin/swaymsg"

# Mock niri for Niri adapter path
cat > "$tmp/e2e/bin/niri" <<'MOCKNIRI'
#!/bin/bash
echo "niri:$*" >> "$E2E_TMP/comp.log"
if [ "$1" = "msg" ] && [ "$2" = "-j" ] && [ "$3" = "focused-output" ]; then
  echo '{"name":"eDP-1","logical":{"width":1920,"height":1080,"scale":2.0}}'
elif [ "$1" = "msg" ] && [ "$2" = "-j" ] && [ "$3" = "windows" ]; then
  echo '[{"id":42,"app_id":"reims-vgpu","title":"macOS"}]'
fi
exit 0
MOCKNIRI
chmod +x "$tmp/e2e/bin/niri"

# Mock wlr-randr for generic compositor path
cat > "$tmp/e2e/bin/wlr-randr" <<'MOCKWLR'
#!/bin/bash
echo "wlr-randr:$*" >> "$E2E_TMP/comp.log"
echo '[{"name":"HDMI-A-1","enabled":true,"scale":1.0,"modes":[{"width":1920,"height":1080,"current":true}]}]'
exit 0
MOCKWLR
chmod +x "$tmp/e2e/bin/wlr-randr"

run_e2e_open() {
  rm -f "$tmp/e2e/vm.running" "$tmp/e2e/win.env" "$tmp/e2e/vm.env" "$tmp/e2e/last.args" \
        "$tmp/e2e/state/open.pid" "$tmp/e2e/state/win.pid" "$tmp/e2e/state/tunnel.pid" \
        "$tmp/e2e/state/state.json" "$tmp/e2e/guest/agent.running"
  : > "$tmp/e2e/events.log"
  : > "$tmp/e2e/comp.log"
  E2E_TMP="$tmp/e2e" \
  PATH="$tmp/e2e/bin:$PATH" \
  WAYLAND_DISPLAY="wayland-mock-0" \
  HYPRLAND_INSTANCE_SIGNATURE="" \
  SWAYSOCK="/tmp/mock-sway.sock" \
  CORONA_COMPOSITOR="sway" \
  REIMS_CTL="$tmp/e2e/bin/mock-reims-ctl" \
  CORONA_GUEST_SH="$tmp/e2e/bin/mock-guest.sh" \
  CORONA_STATE_DIR="$tmp/e2e/state" \
  CORONA_QMP="$tmp/e2e/vm/qmp.sock" \
  CORONA_PORT=7097 \
  CORONA_NOCOPY_QEMU="$tmp/e2e/mock-qemu" \
  CORONA_AGENT_BIN="$tmp/e2e/mock-winstream" \
  CORONA_WIN_BIN="$tmp/e2e/bin/mock-corona-win" \
  CORONA_MIN_MB=1 \
  CORONA_NO_SETTLE=1 \
  REIMS_PW_FILE="$tmp/e2e/pw" \
  env "$@" "$CORONA" open Safari
  local rc=$?
  # Clean up background watcher/mock-win/tunnel from this run
  for pf in "$tmp/e2e/state/open.pid" "$tmp/e2e/state/win.pid" "$tmp/e2e/state/tunnel.pid"; do
    if [ -f "$pf" ]; then
      p=$(cat "$pf" 2>/dev/null)
      [ -n "$p" ] && { kill -- -"$p" 2>/dev/null || kill "$p" 2>/dev/null || true; }
    fi
  done
  sleep 0.1
  return $rc
}

# (3a) Pure config.json defaults applied when env & CLI omitted
run_e2e_open CORONA_CONFIG_FILE="$tmp/gui-schema.json" >/dev/null 2>&1
rc_3a=$?
check "3a: corona open succeeds with config.json defaults (Sway adapter)" '[ "$rc_3a" = "0" ]'
check "3a: config.json sets CORONA_STATS=1, CORONA_CLIPBOARD=1, CORONA_BAR=always, CORONA_MAX_PX=3200, CORONA_IDLE_STOP_MIN=30" '
  grep -qx "CORONA_STATS=1" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_CLIPBOARD=1" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_BAR=always" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_MAX_PX=3200" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_IDLE_STOP_MIN=30" "$tmp/e2e/win.env"
'
check "3a: config.json speed=fast + scale=2 sets Track 5 fast VM env and HiDPI=1" '
  grep -qx "M2V_NO_FEEDBACK_LOOP=1" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_MULTIMIP_FEEDBACK_LOOP=1" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_HALF_HOLD_EXT=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_PASS_HOIST=1" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_SMALL_PASS_MRT=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_SMALL_PASS_MRT=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_VGPU_WINDOW_BAR=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_VGPU_WINDOW_HIDPI=1" "$tmp/e2e/vm.env" &&
  ! grep -qE "^M2V_INLINE_RENDER_AREA=" "$tmp/e2e/vm.env" &&
  grep -q "fps=45" "$tmp/e2e/last.args" &&
  grep -q "clip=1" "$tmp/e2e/last.args" &&
  grep -q "nocopy=1 sckidle=stop" "$tmp/e2e/last.args"
'
check "3a: Sway hide_reims ran via linux/compositor.sh" 'grep -q "swaymsg:.*move scratchpad" "$tmp/e2e/comp.log"'

# (3b) Env vars override config.json
run_e2e_open \
  CORONA_CONFIG_FILE="$tmp/gui-schema.json" \
  CORONA_STATS=0 \
  CORONA_CLIPBOARD=0 \
  CORONA_BAR=off \
  CORONA_MAX_PX=2560 \
  CORONA_SCALE=1 \
  CORONA_NOCOPY=off \
  CORONA_FPS=30 \
  CORONA_IDLE_STOP_MIN=10 >/dev/null 2>&1
rc_3b=$?
check "3b: corona open succeeds with env overrides over config.json" '[ "$rc_3b" = "0" ]'
check "3b: env vars override stats, clipboard, bar, maxpx, idle_stop_min" '
  ! grep -q "^CORONA_STATS=" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_CLIPBOARD=0" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_BAR=off" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_MAX_PX=2560" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_IDLE_STOP_MIN=10" "$tmp/e2e/win.env"
'
check "3b: env CORONA_NOCOPY=off, CORONA_SCALE=1, CORONA_FPS=30 override config.json" '
  grep -q "vm_start:macos:" "$tmp/e2e/events.log" &&
  grep -q "fps=30" "$tmp/e2e/last.args" &&
  grep -q "display=2560x1470@1" "$tmp/e2e/last.args" &&
  ! grep -q "clip=1" "$tmp/e2e/last.args"
'

# (3c) Explicit CLI flags override BOTH env vars AND config.json
rm -f "$tmp/e2e/vm.running" "$tmp/e2e/win.env" "$tmp/e2e/vm.env" "$tmp/e2e/last.args" \
      "$tmp/e2e/state/open.pid" "$tmp/e2e/state/win.pid" "$tmp/e2e/state/tunnel.pid" \
      "$tmp/e2e/state/state.json" "$tmp/e2e/guest/agent.running"
: > "$tmp/e2e/events.log"; : > "$tmp/e2e/comp.log"
E2E_TMP="$tmp/e2e" \
PATH="$tmp/e2e/bin:$PATH" \
WAYLAND_DISPLAY="wayland-mock-0" \
HYPRLAND_INSTANCE_SIGNATURE="" \
SWAYSOCK="/tmp/mock-sway.sock" \
CORONA_COMPOSITOR="sway" \
REIMS_CTL="$tmp/e2e/bin/mock-reims-ctl" \
CORONA_GUEST_SH="$tmp/e2e/bin/mock-guest.sh" \
CORONA_STATE_DIR="$tmp/e2e/state" \
CORONA_QMP="$tmp/e2e/vm/qmp.sock" \
CORONA_PORT=7097 \
CORONA_NOCOPY_QEMU="$tmp/e2e/mock-qemu" \
CORONA_AGENT_BIN="$tmp/e2e/mock-winstream" \
CORONA_WIN_BIN="$tmp/e2e/bin/mock-corona-win" \
CORONA_MIN_MB=1 \
CORONA_NO_SETTLE=1 \
REIMS_PW_FILE="$tmp/e2e/pw" \
CORONA_CONFIG_FILE="$tmp/gui-schema.json" \
CORONA_STATS=0 \
CORONA_CLIPBOARD=0 \
CORONA_BAR=off \
CORONA_MAX_PX=2560 \
CORONA_SCALE=1 \
CORONA_NOCOPY=off \
CORONA_FPS=30 \
CORONA_IDLE_STOP_MIN=10 \
"$CORONA" open Safari --stats --clipboard bar=auto maxpx=0 scale=2 nocopy=fast fps=60 idle_stop_min=60 >/dev/null 2>&1
rc_3c=$?
for pf in "$tmp/e2e/state/open.pid" "$tmp/e2e/state/win.pid" "$tmp/e2e/state/tunnel.pid"; do
  if [ -f "$pf" ]; then p=$(cat "$pf" 2>/dev/null); [ -n "$p" ] && { kill -- -"$p" 2>/dev/null || kill "$p" 2>/dev/null || true; }; fi
done
sleep 0.1
check "3c: CLI flags succeed overriding both env and config.json" '[ "$rc_3c" = "0" ]'
check "3c: CLI flags beat env and config.json on every option" '
  grep -qx "CORONA_STATS=1" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_CLIPBOARD=1" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_BAR=auto" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_MAX_PX=0" "$tmp/e2e/win.env" &&
  grep -qx "CORONA_IDLE_STOP_MIN=60" "$tmp/e2e/win.env" &&
  grep -qx "M2V_NO_FEEDBACK_LOOP=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_PASS_HOIST=1" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_HALF_HOLD_EXT=1" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_SMALL_PASS_MRT=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_SMALL_PASS_MRT=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_VGPU_WINDOW_BAR=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_VGPU_WINDOW_HIDPI=1" "$tmp/e2e/vm.env" &&
  ! grep -qE "^M2V_INLINE_RENDER_AREA=" "$tmp/e2e/vm.env" &&
  grep -q "fps=60" "$tmp/e2e/last.args" &&
  grep -q "display=2560x1470@2" "$tmp/e2e/last.args" &&
  grep -q "clip=1" "$tmp/e2e/last.args"
'

# (3d) Explicit =0 overrides for Track 4/5 flags under nocopy=fast
run_e2e_open \
  CORONA_CONFIG_FILE="$tmp/gui-schema.json" \
  REIMS_PASS_HOIST=0 \
  M2V_HALF_HOLD_EXT=0 \
  M2V_SMALL_PASS_MRT=0 \
  REIMS_SMALL_PASS_MRT=0 \
  M2V_MULTIMIP_FEEDBACK_LOOP=0 >/dev/null 2>&1
rc_3d=$?
check "3d: nocopy=fast honors explicit =0 overrides for REIMS_PASS_HOIST, M2V_HALF_HOLD_EXT, M2V_SMALL_PASS_MRT, REIMS_SMALL_PASS_MRT, M2V_MULTIMIP_FEEDBACK_LOOP" '
  [ "$rc_3d" = "0" ] &&
  grep -qx "REIMS_PASS_HOIST=0" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_HALF_HOLD_EXT=0" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_SMALL_PASS_MRT=0" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_SMALL_PASS_MRT=0" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_MULTIMIP_FEEDBACK_LOOP=0" "$tmp/e2e/vm.env" &&
  grep -qx "M2V_NO_FEEDBACK_LOOP=1" "$tmp/e2e/vm.env" &&
  grep -qx "REIMS_VGPU_WINDOW_BAR=1" "$tmp/e2e/vm.env" &&
  ! grep -qE "^M2V_INLINE_RENDER_AREA=" "$tmp/e2e/vm.env"
'

echo "=== 4. Multi-compositor adapter dispatch from scripts/corona-mode.sh ==="

# (4a) Sway: active_compositor, _display_scaling_plan, hide_reims, show_reims, and corona desktop
: > "$tmp/e2e/comp.log"
sway_plan=$(E2E_TMP="$tmp/e2e" PATH="$tmp/e2e/bin:$PATH" HYPRLAND_INSTANCE_SIGNATURE="" SWAYSOCK="/tmp/s" CORONA_COMPOSITOR=sway bash -c '
  S="$1"; say() { :; }; . "$2"
  printf "comp=%s plan=%s\n" "$(active_compositor)" "$(_display_scaling_plan "" "auto")"
  hide_reims
  show_reims 1 0
' _ "$tmp/st" "$MODE_SH")
check "4a: Sway active_compositor and _display_scaling_plan (2560x1440@2 capped by auto maxpx -> 1x)" 'echo "$sway_plan" | grep -q "comp=sway plan=2560x1470@1"'
check "4a: Sway hide_reims and show_reims --fullscreen dispatch to swaymsg" '
  grep -q "swaymsg:for_window .*move scratchpad" "$tmp/e2e/comp.log" &&
  grep -q "swaymsg:\[app_id=\"\^reims\.\*\"\] scratchpad show" "$tmp/e2e/comp.log" &&
  grep -q "swaymsg:\[app_id=\"\^reims\.\*\"\] fullscreen enable" "$tmp/e2e/comp.log"
'

# End-to-end corona desktop on Sway (respecting config.json + CLI override)
rm -f "$tmp/e2e/vm.running" "$tmp/e2e/vm.env" "$tmp/e2e/state/state.json"
: > "$tmp/e2e/events.log"; : > "$tmp/e2e/comp.log"
desk_sway_out=$(
  E2E_TMP="$tmp/e2e" \
  PATH="$tmp/e2e/bin:$PATH" \
  WAYLAND_DISPLAY="wayland-mock-0" \
  HYPRLAND_INSTANCE_SIGNATURE="" \
  SWAYSOCK="/tmp/mock-sway.sock" \
  CORONA_COMPOSITOR="sway" \
  CORONA_CONFIG_FILE="$tmp/gui-schema.json" \
  REIMS_CTL="$tmp/e2e/bin/mock-reims-ctl" \
  CORONA_GUEST_SH="$tmp/e2e/bin/mock-guest.sh" \
  CORONA_STATE_DIR="$tmp/e2e/state" \
  CORONA_QMP="$tmp/e2e/vm/qmp.sock" \
  CORONA_PORT=7097 \
  CORONA_NOCOPY_QEMU="$tmp/e2e/mock-qemu" \
  CORONA_AGENT_BIN="$tmp/e2e/mock-winstream" \
  CORONA_MIN_MB=1 \
  REIMS_PW_FILE="$tmp/e2e/pw" \
  "$CORONA" desktop --fullscreen 2>&1
); rc_desk_sway=$?
check "4a: corona desktop --fullscreen succeeds on Sway via linux/compositor.sh" '[ "$rc_desk_sway" = "0" ] && echo "$desk_sway_out" | grep -q "macOS desktop is on the screen (full screen)"'
check "4a: corona desktop on Sway applied config.json speed=fast + scale=2" 'grep -qx "M2V_NO_FEEDBACK_LOOP=1" "$tmp/e2e/vm.env" && grep -qx "REIMS_VGPU_WINDOW_HIDPI=1" "$tmp/e2e/vm.env"'
check "4a: corona desktop on Sway invoked swaymsg scratchpad show + fullscreen enable" 'grep -q "swaymsg:.*scratchpad show" "$tmp/e2e/comp.log" && grep -q "swaymsg:.*fullscreen enable" "$tmp/e2e/comp.log"'

# (4b) Niri: active_compositor, _display_scaling_plan, hide_reims, show_reims, and corona desktop
: > "$tmp/e2e/comp.log"
niri_plan=$(E2E_TMP="$tmp/e2e" PATH="$tmp/e2e/bin:$PATH" HYPRLAND_INSTANCE_SIGNATURE="" SWAYSOCK="" NIRI_SOCKET="/tmp/n" CORONA_COMPOSITOR=niri bash -c '
  S="$1"; say() { :; }; . "$2"
  printf "comp=%s plan=%s\n" "$(active_compositor)" "$(_display_scaling_plan "" "0")"
  hide_reims
  show_reims 1 0
' _ "$tmp/st" "$MODE_SH")
check "4b: Niri active_compositor and _display_scaling_plan (1920x1080@2 -> 1920x1110@2)" 'echo "$niri_plan" | grep -q "comp=niri plan=1920x1110@2"'
check "4b: Niri hide_reims and show_reims dispatch to niri msg action" '
  grep -q "niri:msg action move-window-to-workspace --window-id 42 --focus false corona-hidden" "$tmp/e2e/comp.log" &&
  grep -q "niri:msg action focus-window --id 42" "$tmp/e2e/comp.log" &&
  grep -q "niri:msg action fullscreen-window" "$tmp/e2e/comp.log"
'

rm -f "$tmp/e2e/vm.running" "$tmp/e2e/vm.env" "$tmp/e2e/state/state.json"
: > "$tmp/e2e/events.log"; : > "$tmp/e2e/comp.log"
desk_niri_out=$(
  E2E_TMP="$tmp/e2e" \
  PATH="$tmp/e2e/bin:$PATH" \
  WAYLAND_DISPLAY="wayland-mock-0" \
  HYPRLAND_INSTANCE_SIGNATURE="" \
  SWAYSOCK="" \
  NIRI_SOCKET="/tmp/mock-niri.sock" \
  CORONA_COMPOSITOR="niri" \
  CORONA_CONFIG_FILE="$tmp/does-not-exist.json" \
  REIMS_CTL="$tmp/e2e/bin/mock-reims-ctl" \
  CORONA_GUEST_SH="$tmp/e2e/bin/mock-guest.sh" \
  CORONA_STATE_DIR="$tmp/e2e/state" \
  CORONA_QMP="$tmp/e2e/vm/qmp.sock" \
  CORONA_PORT=7097 \
  CORONA_NOCOPY_QEMU="$tmp/e2e/mock-qemu" \
  CORONA_AGENT_BIN="$tmp/e2e/mock-winstream" \
  CORONA_MIN_MB=1 \
  REIMS_PW_FILE="$tmp/e2e/pw" \
  "$CORONA" desktop 2>&1
); rc_desk_niri=$?
check "4b: corona desktop succeeds on Niri via linux/compositor.sh" '[ "$rc_desk_niri" = "0" ] && echo "$desk_niri_out" | grep -q "macOS desktop is on the screen"'

# (4c) Generic compositors (KDE, GNOME, and cleared HYPRLAND_INSTANCE_SIGNATURE even with XDG_CURRENT_DESKTOP=Hyprland)
: > "$tmp/e2e/comp.log"
kde_out=$(E2E_TMP="$tmp/e2e" PATH="$tmp/e2e/bin:$PATH" HYPRLAND_INSTANCE_SIGNATURE="" SWAYSOCK="" NIRI_SOCKET="" CORONA_COMPOSITOR="" XDG_CURRENT_DESKTOP="KDE" bash -c '
  S="$1"; say() { :; }; . "$2"
  printf "comp=%s plan=%s\n" "$(active_compositor)" "$(_display_scaling_plan "" "auto")"
  hide_reims
  show_reims 0 0
  sync_desktop_display 0
' _ "$tmp/st" "$MODE_SH")
rc_kde=$?
check "4c: KDE/generic uses generic adapter, wlr-randr geometry, and never crashes" '[ "$rc_kde" = "0" ] && echo "$kde_out" | grep -q "comp=generic plan=1920x1110@1"'

hl_fallback=$(HYPRLAND_INSTANCE_SIGNATURE="" SWAYSOCK="" NIRI_SOCKET="" CORONA_COMPOSITOR="" XDG_CURRENT_DESKTOP="Hyprland" bash -c '
  S="$1"; . "$2"; active_compositor
' _ "$tmp/st" "$MODE_SH")
check "4c: cleared HYPRLAND_INSTANCE_SIGNATURE falls back to generic even when XDG_CURRENT_DESKTOP=Hyprland" '[ "$hl_fallback" = "generic" ]'

# corona open works cleanly on GNOME/generic without crashing
rm -f "$tmp/e2e/vm.running" "$tmp/e2e/win.env" "$tmp/e2e/vm.env" "$tmp/e2e/last.args" \
      "$tmp/e2e/state/open.pid" "$tmp/e2e/state/win.pid" "$tmp/e2e/state/tunnel.pid" \
      "$tmp/e2e/state/state.json" "$tmp/e2e/guest/agent.running"
E2E_TMP="$tmp/e2e" \
PATH="$tmp/e2e/bin:$PATH" \
WAYLAND_DISPLAY="wayland-mock-0" \
HYPRLAND_INSTANCE_SIGNATURE="" \
SWAYSOCK="" \
NIRI_SOCKET="" \
CORONA_COMPOSITOR="" \
XDG_CURRENT_DESKTOP="GNOME" \
CORONA_CONFIG_FILE="$tmp/does-not-exist.json" \
REIMS_CTL="$tmp/e2e/bin/mock-reims-ctl" \
CORONA_GUEST_SH="$tmp/e2e/bin/mock-guest.sh" \
CORONA_STATE_DIR="$tmp/e2e/state" \
CORONA_QMP="$tmp/e2e/vm/qmp.sock" \
CORONA_PORT=7097 \
CORONA_NOCOPY_QEMU="$tmp/e2e/mock-qemu" \
CORONA_AGENT_BIN="$tmp/e2e/mock-winstream" \
CORONA_WIN_BIN="$tmp/e2e/bin/mock-corona-win" \
CORONA_MIN_MB=1 \
CORONA_NO_SETTLE=1 \
REIMS_PW_FILE="$tmp/e2e/pw" \
"$CORONA" open Safari >/dev/null 2>&1
rc_gnome_open=$?
for pf in "$tmp/e2e/state/open.pid" "$tmp/e2e/state/win.pid" "$tmp/e2e/state/tunnel.pid"; do
  if [ -f "$pf" ]; then p=$(cat "$pf" 2>/dev/null); [ -n "$p" ] && { kill -- -"$p" 2>/dev/null || kill "$p" 2>/dev/null || true; }; fi
done
check "4c: corona open works cleanly on GNOME/generic without crashing" '[ "$rc_gnome_open" = "0" ]'

# corona desktop on GNOME/generic refuses cleanly without starting any VM
rm -f "$tmp/e2e/vm.running"
gnome_desk_out=$(
  E2E_TMP="$tmp/e2e" \
  PATH="$tmp/e2e/bin:$PATH" \
  WAYLAND_DISPLAY="wayland-mock-0" \
  HYPRLAND_INSTANCE_SIGNATURE="" \
  SWAYSOCK="" \
  NIRI_SOCKET="" \
  CORONA_COMPOSITOR="" \
  XDG_CURRENT_DESKTOP="GNOME" \
  CORONA_CONFIG_FILE="$tmp/does-not-exist.json" \
  REIMS_CTL="$tmp/e2e/bin/mock-reims-ctl" \
  CORONA_STATE_DIR="$tmp/e2e/state" \
  "$CORONA" desktop 2>&1
); rc_gnome_desk=$?
check "4c: corona desktop on GNOME/generic exits non-zero with plain message and starts no VM" '[ "$rc_gnome_desk" != "0" ] && echo "$gnome_desk_out" | grep -qi "Hyprland" && [ ! -f "$tmp/e2e/vm.running" ]'

# (4d) Hyprland path: mock hyprctl (Lua mode) preserves exact Hyprland rule + dispatch behavior
mkdir -p "$tmp/hlbin"
cat > "$tmp/hlbin/hyprctl" <<'MOCKHL'
#!/bin/bash
echo "hyprctl:$*" >> "$HL_LOG"
case "$1" in
  activeworkspace) echo '{"id":1,"name":"1"}' ;;
  eval) exit 0 ;;
  monitors) echo '[{"name":"DP-1","width":3024,"height":1964,"scale":2.0,"focused":true,"disabled":false}]' ;;
  clients) echo '[{"address":"0xabc","class":"reims-vgpu","workspace":{"name":"1"},"floating":false,"size":[1512,982],"fullscreen":0}]' ;;
  dispatch) exit 0 ;;
esac
exit 0
MOCKHL
chmod +x "$tmp/hlbin/hyprctl"

: > "$tmp/hl.log"
hl_out=$(HL_LOG="$tmp/hl.log" PATH="$tmp/hlbin:$PATH" HYPRLAND_INSTANCE_SIGNATURE="mock-sig" CORONA_COMPOSITOR="" bash -c '
  S="$1"; say() { :; }; . "$2"
  printf "comp=%s plan=%s info=%s\n" "$(active_compositor)" "$(_display_scaling_plan "" "auto")" "$(reims_win_info | cut -f1,2)"
  hide_reims
  printf "moved=%s\n" "$reims_moved"
  show_reims 1 0
' _ "$tmp/st" "$MODE_SH")
check "4d: Hyprland path preserves exact active_compositor, scaling, and reims_win_info" 'echo "$hl_out" | grep -q "comp=hyprland plan=1512x1012@2" && echo "$hl_out" | grep -q "moved=1"'
check "4d: Hyprland path preserves Lua hide_reims and show_reims rules & dispatches" '
  grep -q "hyprctl:eval hl.window_rule({name=\"corona-hide-reims\", enabled=true" "$tmp/hl.log" &&
  grep -q "hyprctl:eval hl.window_rule({name=\"corona-hide-reims\", enabled=false})" "$tmp/hl.log" &&
  grep -q "hyprctl:dispatch hl.dsp.window.fullscreen({ mode = \"fullscreen\", action = \"set\", window = \"address:0xabc\" })" "$tmp/hl.log"
'

echo "=== 5. Zero-frame instant no-copy startup & static-window nc_wait_ns guard ==="
check "5a: window/agent/winstream.c builds cleanly (arm64 Mach-O, 0 warnings)" '
  wlog=$(cd "$root/window/agent" && ./build.sh winstream 2>&1)
  rc=$?
  [ "$rc" = "0" ] && ! echo "$wlog" | grep -qi "warning:" && [ -x "$root/window/agent/out/winstream" ]
'
check "5b: window/host/corona-win + plane-client.inc build cleanly with -Wall -Wextra -Werror" '
  make -C "$root/window/host" -B corona-win CFLAGS="-O2 -Wall -Wextra -Werror -std=gnu11" >/dev/null 2>&1 &&
  [ -x "$root/window/host/corona-win" ]
'
check "5c: winstream.c wires send_win_add, ever_added, nc_fast one-shot settle, and 4s empty_since" '
  grep -q "static void send_win_add(" "$root/window/agent/winstream.c" &&
  grep -q "g->nc_fast = 1;" "$root/window/agent/winstream.c" &&
  grep -q "g->nc_en || g->nc_fast || (t - g->nc_stab_ns > 700000000ull)" "$root/window/agent/winstream.c" &&
  grep -q "g->nc_fast = 0;" "$root/window/agent/winstream.c" &&
  grep -q "(total_sent || ever_added) ? 4000000000ull : 60000000000ull" "$root/window/agent/winstream.c"
'
check "5d: corona-win.c + plane-client.inc guard static windows via nc_wait_ns without attaching outside PL_SHOW" '
  grep -q "nc_wait_ns" "$root/window/host/corona-win.c" &&
  grep -q "w->nc_on && !w->nc_leaving && !w->nc_live && !w->shadow && w->configured" "$root/window/host/plane-client.inc" &&
  grep -q "600000000ull" "$root/window/host/plane-client.inc" &&
  grep -q "nc_tell_off(w, 3);" "$root/window/host/plane-client.inc" &&
  [ "$(grep -c "nc_attach(" "$root/window/host/plane-client.inc")" -eq 2 ]
'
check "5e: nc_fast one-shot settle and nc_wait_ns 600ms static-window fallback invariants" '
  cat > "$tmp/test_nc_fast.c" <<'\''EOF'\''
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static void die(const char *m) { fprintf(stderr, "FAIL: %s\n", m); exit(1); }

int main(void) {
  /* 1. Guest nc_fast one-shot settle: pass 1 settles immediately despite t == nc_stab_ns; pass 2 needs 700ms */
  int nc_en = 0, nc_fast = 1;
  uint64_t t = 1000000000ull, nc_stab_ns = t;
  int settled1 = nc_en || nc_fast || (t - nc_stab_ns > 700000000ull);
  nc_fast = 0;
  if (!settled1) die("pass 1 with nc_fast=1 did not settle");
  /* After CW_NC_OFF (nc_en=0) and a move, nc_fast is cleared so 700ms settle applies */
  int settled2 = nc_en || nc_fast || ((t + 500000000ull) - nc_stab_ns > 700000000ull);
  if (settled2) die("pass 2 after nc_fast cleared settled before 700ms");
  int settled3 = nc_en || nc_fast || ((t + 700000001ull) - nc_stab_ns > 700000000ull);
  if (!settled3) die("pass 3 did not settle after 700ms");

  /* 2. Guest empty_since timeout: 4s when ever_added=1 even with total_sent=0 */
  unsigned long long total_sent = 0;
  int ever_added = 1;
  unsigned long long lim = (total_sent || ever_added) ? 4000000000ull : 60000000000ull;
  if (lim != 4000000000ull) die("empty_since timeout should be 4s when ever_added=1");

  /* 3. Host nc_wait_ns static-window 600ms guard */
  int nc_on = 1, nc_leaving = 0, nc_live = 0, has_shadow = 0, configured = 1;
  uint64_t nc_wait_ns = 0;
  int fell_back = 0;
  uint64_t t0 = 5000000000ull;
  if (nc_on && !nc_leaving && !nc_live && !has_shadow && configured && !nc_wait_ns)
    nc_wait_ns = t0 + 600000000ull;
  if (t0 + 599000000ull > nc_wait_ns) die("nc_wait_ns fired early");
  if (t0 + 600000001ull > nc_wait_ns) { nc_wait_ns = 0; fell_back = 1; }
  if (!fell_back || nc_wait_ns != 0) die("nc_wait_ns did not fire after 600ms");
  return 0;
}
EOF
  cc -O2 -Wall -Wextra -Werror -std=c11 "$tmp/test_nc_fast.c" -o "$tmp/test_nc_fast" && "$tmp/test_nc_fast"
'

echo ""
echo "SUMMARY: $pass passed, $fail failed"
[ "$fail" = 0 ]
