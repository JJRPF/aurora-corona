#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# check-nocopy-recovery.sh [OUTDIR]: Short (<3 min) verification of desk-10 + desk-11 fixes:
#   1. Two restored Safari windows at startup -> both on no-copy, SCK stopped
#   2. Third window (Cmd+N), then close one (Cmd+W) -> remaining windows on no-copy
#   3. Full screen on/off Hyprland way -> no-copy in fullscreen AND back to tiled no-copy <= ~1 s
#   4. Full screen on/off macOS way (Ctrl+Cmd+F host-intercepted AND guest-initiated native FS)
#      -> no-copy in fullscreen AND back to tiled no-copy <= ~1 s, zero "learned min size"
#   5. Typing p50 on ring after all fullscreen & multi-window transitions
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
B=$HOME/.local/share/corona-reims-fps-out
OUT=${1:-$B/check-nc-recovery-$(date +%Y%m%d-%H%M)}
QEMU=$B/qemu/20261225-100534-fps-6b0de5415/bin/qemu-system-aarch64
SP="$OUT/pids"
WL="$HOME/.cache/corona/win.log"
INJ="$ROOT/window/host/inject"
mkdir -p "$SP"
exec > >(tee -a "$OUT/run.log") 2>&1

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }

tile_count() {
  hyprctl clients -j 2>/dev/null | python3 -c 'import json,sys; cs=[c for c in json.load(sys.stdin) if not c.get("workspace",{}).get("name","").startswith("special:")]; print(len(cs))' 2>/dev/null || echo 0
}
tile_info() {
  hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
cs = [c for c in json.load(sys.stdin) if not c.get("workspace", {}).get("name", "").startswith("special:")]
out = []
for c in cs:
    w, h = c["size"]
    fs = c.get("fullscreen", 0)
    out.append(f"{w}x{h} fs={fs}")
print(" | ".join(out))
' 2>/dev/null || echo "?"
}

# Report active no-copy window IDs and whether SCK is stopped from ~/.corona/agent.log
agent_nc_status() {
  gssh 'cat ~/.corona/agent.log' 2>/dev/null | python3 -c '
import re, sys
on = {}
sck = "unknown"
for l in sys.stdin:
    m = re.search(r"window (\d+): no-copy, ([0-9,]+ [0-9x]+)", l)
    if m: on[int(m.group(1))] = m.group(2)
    m = re.search(r"window (\d+): (?:back to frames|the host cannot use the no-copy)", l)
    if m: on.pop(int(m.group(1)), None)
    m = re.search(r"window (\d+) \(.*\): removed", l)
    if m: on.pop(int(m.group(1)), None)
    if "sck: display stream stopped" in l: sck = "stopped"
    elif "sck: display stream started" in l: sck = "started"
print(f"nc_count={len(on)} sck={sck} rects={on}")
'
}

wait_for_nc_count() {
  local want=$1 timeout_ds=${2:-60}
  local t0=$(date +%s.%N)
  for ((i=0; i<timeout_ds; i++)); do
    local st=$(agent_nc_status)
    local got=$(echo "$st" | sed -n 's/nc_count=\([0-9]*\).*/\1/p')
    if [ "${got:-0}" -ge "$want" ]; then
      local dt=$(python3 -c "print(f'{$(date +%s.%N)-$t0:.2f}')")
      echo "OK (${dt}s): $st"
      return 0
    fi
    sleep 0.2
  done
  local dt=$(python3 -c "print(f'{$(date +%s.%N)-$t0:.2f}')")
  echo "TIMEOUT (${dt}s): $(agent_nc_status)"
  return 1
}

stop_corona_only() {
  gssh 'launchctl kill TERM gui/$(id -u)/corona.agent' >/dev/null 2>&1 || true
  if [ -f "$SP/corona.pid" ]; then
    kill -- -"$(cat "$SP/corona.pid")" 2>/dev/null || kill "$(cat "$SP/corona.pid")" 2>/dev/null || true
    rm -f "$SP/corona.pid"
  fi
  [ -f "$HOME/.cache/corona/win.pid" ] && kill "$(cat "$HOME/.cache/corona/win.pid")" 2>/dev/null || true
  [ -f "$HOME/.cache/corona/tunnel.pid" ] && kill "$(cat "$HOME/.cache/corona/tunnel.pid")" 2>/dev/null || true
  sleep 2
}

start_corona() {
  local log=$1
  (setsid env CORONA_PROBE=1 CORONA_NOCOPY_QEMU="$QEMU" \
    ./scripts/corona open Safari nocopy=fast >"$log" 2>&1 < /dev/null & echo $! > "$SP/corona.pid")
  for _ in $(seq 120); do
    grep -q "Safari is on the screen" "$log" 2>/dev/null && return 0
    kill -0 "$(cat "$SP/corona.pid")" 2>/dev/null || { say "corona exited early:"; cat "$log"; return 1; }
    sleep 1
  done
  say "timeout waiting for Safari"
  return 1
}

cleanup() {
  say "cleanup"
  stop_corona_only
  for f in hold khld http; do
    [ -f "$SP/$f.pid" ] && kill "$(cat "$SP/$f.pid")" 2>/dev/null || true
  done
  sleep 1
  (cd "$ROOT" && ./scripts/corona stop >/dev/null 2>&1; window/test/nocopy-hl.sh stop >/dev/null 2>&1)
  sleep 2
  say "cleanup done"
}
trap 'cleanup; exit 130' INT TERM

cd "$ROOT"
avail=$(free -m | awk '/^Mem:/{print $7}')
[ "${avail:-0}" -ge 9000 ] || { say "refusing: ${avail} MB available, need 9000"; exit 1; }
pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && { say "refusing: a corona session is already running"; exit 1; }
[ -x "$QEMU" ] || { say "missing fixed QEMU: $QEMU"; exit 1; }
[ -x "$ROOT/window/agent/out/winstream" ] || { say "missing winstream binary"; exit 1; }
[ -x "$ROOT/window/host/corona-win" ] || { say "missing corona-win binary"; exit 1; }

say "starting nested Hyprland 3024x1964@120 scale 2"
HL_MODE=3024x1964@120 HL_SCALE=2 window/test/nocopy-hl.sh start || exit 1
. ~/.cache/corona-nocopy/env
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export INJECT_W=1512 INJECT_H=982
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null

(setsid python3 window/test/fps/repserver.py 8099 "$OUT/rep.log" >/dev/null 2>&1 & echo $! > "$SP/http.pid")
(setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 < /dev/null & echo $! > "$SP/hold.pid")
(setsid "$INJ" key hold >/dev/null 2>&1 < /dev/null & echo $! > "$SP/khld.pid")
sleep 1

say "=== BOOT + CHECK 1: Two restored Safari windows at startup ==="
start_corona "$OUT/open-1.log" || { cleanup; exit 1; }
sleep 2
tc=$(tile_count)
say "initial tiles=$tc ($(tile_info))"
if [ "$tc" -lt 2 ]; then
  say "only $tc window open; creating a 2nd Safari window and restarting helper (no VM reboot) to test 2 restored windows at start"
  "$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
  "$INJ" key +125 49 -125 >/dev/null 2>&1
  sleep 2
  stop_corona_only
  start_corona "$OUT/open-2.log" || { cleanup; exit 1; }
  sleep 2
  tc=$(tile_count)
  say "restarted with two windows: tiles=$tc ($(tile_info))"
fi
say "CHECK 1 (2 restored windows -> both on no-copy): $(wait_for_nc_count 2 50)"
sleep 1.5
say "CHECK 1 after 1.5s settle (sck should stop): $(agent_nc_status)"
gssh 'grep -E "menu bar top|no-copy|no free space|sck:" ~/.corona/agent.log' | tail -n 15

say "=== CHECK 2: Open 3rd window (Cmd+N), then close 3rd (Cmd+W) ==="
"$INJ" click 370 500 >/dev/null 2>&1; sleep 0.3
"$INJ" key +125 49 -125 >/dev/null 2>&1
sleep 4.0
say "CHECK 2a (3 windows): tiles=$(tile_count) ($(tile_info)) | $(agent_nc_status)"
"$INJ" key +125 17 -125 >/dev/null 2>&1
sleep 1.0
say "CHECK 2b (after closing 3rd -> 2 windows back on no-copy): tiles=$(tile_count) | $(wait_for_nc_count 2 35)"
sleep 1.5
say "CHECK 2b settle: $(agent_nc_status)"

# Close 2nd window so fullscreen & typing run on a clean single window
gssh 'osascript -e "tell application \"Safari\" to repeat while (count of windows) > 1
  close window 2
end repeat"' >/dev/null 2>&1 || true
sleep 2.5
say "after closing 2nd window: tiles=$(tile_count) ($(tile_info)) | $(agent_nc_status)"

say "=== CHECK 3: Full screen ON/OFF — Hyprland way (fullscreen 0) ==="
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
al0=$(gssh 'wc -l < ~/.corona/agent.log')
hyprctl dispatch fullscreen 0 >/dev/null
sleep 2.5
say "CHECK 3a (Hyprland FS ON): tiles=$(tile_info) | $(agent_nc_status)"
hyprctl dispatch fullscreen 0 >/dev/null
say "CHECK 3b (Hyprland FS OFF recovery): $(wait_for_nc_count 1 30) | tiles=$(tile_info)"
sleep 1.5
say "CHECK 3b settle: $(agent_nc_status)"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -E 'configure|no-copy|back to frames|sck:|cannot use'" | tail -n 12

say "=== CHECK 4a: Full screen ON/OFF — macOS Ctrl+Cmd+F (host-intercepted m68 33 m0) ==="
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
al0=$(gssh 'wc -l < ~/.corona/agent.log')
"$INJ" key m68 33 m0 >/dev/null 2>&1
sleep 2.5
say "CHECK 4a ON: tiles=$(tile_info) | $(agent_nc_status)"
"$INJ" key m68 33 m0 >/dev/null 2>&1
say "CHECK 4a OFF recovery: $(wait_for_nc_count 1 30) | tiles=$(tile_info)"
sleep 1.5
say "CHECK 4a settle: $(agent_nc_status)"

say "=== CHECK 4b: Full screen ON/OFF — macOS native FS (guest-initiated +29 +125 33 -125 -29) ==="
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
al0=$(gssh 'wc -l < ~/.corona/agent.log')
"$INJ" key +29 +125 33 -125 -29 >/dev/null 2>&1
sleep 4.0
say "CHECK 4b ON (in real FS): tiles=$(tile_info) | $(agent_nc_status)"
"$INJ" key +29 +125 33 -125 -29 >/dev/null 2>&1
sleep 1.5
say "CHECK 4b OFF recovery: $(wait_for_nc_count 1 40) | tiles=$(tile_info)"
sleep 1.5
say "CHECK 4b settle: $(agent_nc_status)"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -E 'full screen|configure|no-copy|back to frames|sck:|cannot use|out of its slot'" | tail -n 20
say "win.log learned min size count: $(grep -a -c 'learned min size' "$WL" 2>/dev/null || echo 0)"

say "=== CHECK 5: Typing p50 on ring AFTER fullscreen & multi-window checks ==="
gssh "open -a Safari http://10.0.2.2:8099/type.html"
sleep 3.5
say "pre-typing state: $(agent_nc_status)"
"$INJ" click 756 400 >/dev/null 2>&1; sleep 0.5
# Warmup 3 keys
for k in 30 48 46; do "$INJ" key "$k" >/dev/null 2>&1; sleep 0.25; done
sleep 0.5
off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
al0=$(gssh 'wc -l < ~/.corona/agent.log')
for k in 30 48 46 32 18 33 34 35 23 36 37 38 50 49 24; do
  "$INJ" key "$k" >/dev/null 2>&1
  sleep 0.35
done
sleep 0.8
off1=$(stat -c %s "$WL" 2>/dev/null || echo 0)
dd if="$WL" bs=1 skip="$off0" count="$((off1 - off0))" 2>/dev/null > "$OUT/seg-typing.log"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log" > "$OUT/aseg-typing.log" 2>/dev/null || true
python3 - "$OUT/seg-typing.log" "$OUT/aseg-typing.log" <<'PY'
import re, sys
lines = open(sys.argv[1], errors='replace').read().splitlines()
ring = [float(m.group(1)) for l in lines for m in [re.search(r'probe-sample id=\d+ ring ([0-9.]+) ms', l)] if m]
frm  = [float(m.group(1)) for l in lines for m in [re.search(r'probe-sample id=\d+ frames ([0-9.]+) ms', l)] if m]
alines = open(sys.argv[2], errors='replace').read().splitlines()
sck_start = sum(1 for l in alines if 'sck: display stream started' in l)
back_frm  = sum(1 for l in alines if 'back to frames' in l or 'cannot use the no-copy' in l)
xs = ring if ring else frm
s = sorted(xs)
if s:
    print(f"TYPING: route={'ring' if ring and not frm else 'mixed' if ring and frm else 'frames'} ring_n={len(ring)} frm_n={len(frm)} first={xs[0]:.1f}ms p50={s[len(s)//2]:.1f}ms p95={s[min(len(s)-1,int(len(s)*0.95))]:.1f}ms max={s[-1]:.1f}ms | sck_start={sck_start} back_frm={back_frm}")
else:
    print(f"TYPING: no probe samples! sck_start={sck_start} back_frm={back_frm}")
PY

cp "$WL" "$OUT/win.log" 2>/dev/null || true
gssh 'cat ~/.corona/agent.log' > "$OUT/agent.log" 2>/dev/null || true
cleanup
say "ALL CHECKS DONE -> $OUT"
