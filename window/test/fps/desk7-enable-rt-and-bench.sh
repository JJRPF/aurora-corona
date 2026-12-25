#!/bin/bash
# desk7-enable-rt-and-bench.sh:
# 1. Start macos-nocopy with System Settings, open Accessibility > Display,
#    click Reduce transparency at (700, 208) (verified from ss-crop.png),
#    confirm NSWorkspace.accessibilityDisplayShouldReduceTransparency == true + screenshot.
# 2. Cleanly reboot via ./scripts/corona stop.
# 3. Run 4 interleaved fps-expA.sh legs (2x scroll.html, 2x full.html) with noloop+stop
#    on fixed QEMU 20261225-100534-fps-6b0de5415 (scale 2, 3024x1964@120),
#    recording guest reduceTransparency after reboot (restart persistence check)
#    and taking high-res (-s 0.5) opaque toolbar screenshots on R1.
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
B=$HOME/.local/share/corona-reims-fps-out
OUT=$B/desk7
QEMU=$B/qemu/20261225-100534-fps-6b0de5415/bin/qemu-system-aarch64
mkdir -p "$OUT/pids"
SP="$OUT/pids"
exec > >(tee -a "$OUT/run-rt.log") 2>&1

export CORONA_SSH_OPTS="-F /dev/null"
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }
say() { echo "[$(date +%T)] $*"; }
rt_val() {
  gssh 'osascript -l JavaScript -e "ObjC.import(\"AppKit\"); $.NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency"' 2>/dev/null | tail -n 1
}

cd "$ROOT"

# --- STEP 1: Enable Reduce transparency via System Settings UI ---
say "=== STEP 1: Enable Reduce transparency in System Settings ==="
HL_MODE=3024x1964@120 HL_SCALE=2 window/test/nocopy-hl.sh start || exit 1
. ~/.cache/corona-nocopy/env
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null

(env -u M2V_NO_FEEDBACK_LOOP -u M2V_LOCAL_READ -u CORONA_AGENT_ARGS -u CORONA_NOCOPY_QEMU \
  setsid ./scripts/corona open "System Settings" nocopy=fast > "$OUT/open-ss2.log" 2>&1 < /dev/null & echo $! > "$SP/corona.pid")
for _ in $(seq 120); do
  grep -qE "is on the screen|not starting|ERROR" "$OUT/open-ss2.log" 2>/dev/null && break
  sleep 1
done
grep -q "is on the screen" "$OUT/open-ss2.log" || {
  say "FAILED to open System Settings:"
  cat "$OUT/open-ss2.log"
  ./scripts/corona stop >/dev/null 2>&1
  window/test/nocopy-hl.sh stop >/dev/null 2>&1
  exit 1
}
sleep 2
say "before: reduceTransparency = $(rt_val)"
gssh 'open "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Display"'
sleep 4

export INJECT_W=1512 INJECT_H=982
INJ="$ROOT/window/host/inject"
# Keep pointer active on the tile first, then click the toggle at (700, 208)
"$INJ" pointer hold 0 0 >/dev/null 2>&1 & echo $! > "$SP/hold.pid"
sleep 1
"$INJ" move 700 208 >/dev/null 2>&1
sleep 0.5
"$INJ" click 700 208 >/dev/null 2>&1
sleep 2.5
val=$(rt_val)
say "after click 1 (700, 208): reduceTransparency = $val"
if [ "$val" != "true" ]; then
  # Retry once in case first click only focused the window or toggle slightly shifted
  "$INJ" click 700 208 >/dev/null 2>&1
  sleep 2.5
  val=$(rt_val)
  say "after click 2 (700, 208): reduceTransparency = $val"
fi
grim -s 0.5 -o HEADLESS-1 "$OUT/ss-display-after.png"
say "captured $OUT/ss-display-after.png"

gssh 'osascript -e "tell application \"System Settings\" to quit"' >/dev/null 2>&1 || true
sleep 2
[ -f "$SP/hold.pid" ] && kill "$(cat "$SP/hold.pid")" 2>/dev/null || true
[ -f "$SP/corona.pid" ] && kill -INT "$(cat "$SP/corona.pid")" 2>/dev/null || true
sleep 3
./scripts/corona stop
window/test/nocopy-hl.sh stop
sleep 2

if [ "$val" != "true" ]; then
  say "ERROR: reduceTransparency is still '$val', aborting before benchmarks!"
  exit 1
fi
say "SUCCESS: Reduce transparency is ON; VM cleanly stopped."

# --- STEP 2: Verify guest restart persistence + capture crisp opaque Safari toolbar ---
say "=== STEP 2: Verify restart persistence + crisp opaque Safari screenshot ==="
HL_MODE=3024x1964@120 HL_SCALE=2 window/test/nocopy-hl.sh start || exit 1
. ~/.cache/corona-nocopy/env
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null
(setsid python3 window/test/fps/repserver.py 8099 "$OUT/rep-check.log" >/dev/null 2>&1 & echo $! > "$SP/http.pid")
sleep 1

(env -u M2V_NO_FEEDBACK_LOOP -u M2V_LOCAL_READ -u CORONA_AGENT_ARGS -u CORONA_NOCOPY_QEMU \
  setsid ./scripts/corona open Safari nocopy=fast > "$OUT/open-safari-check.log" 2>&1 < /dev/null & echo $! > "$SP/corona.pid")
for _ in $(seq 120); do
  grep -qE "is on the screen|not starting|ERROR" "$OUT/open-safari-check.log" 2>/dev/null && break
  sleep 1
done
grep -q "is on the screen" "$OUT/open-safari-check.log" || {
  say "FAILED to open Safari after reboot:"
  cat "$OUT/open-safari-check.log"
  [ -f "$SP/http.pid" ] && kill "$(cat "$SP/http.pid")" 2>/dev/null || true
  ./scripts/corona stop >/dev/null 2>&1
  window/test/nocopy-hl.sh stop >/dev/null 2>&1
  exit 1
}
sleep 2
val_re=$(rt_val)
say "AFTER COLD REBOOT: reduceTransparency = $val_re"
gssh "open -a Safari http://10.0.2.2:8099/scroll.html"
sleep 8
grim -s 0.5 -o HEADLESS-1 "$OUT/safari-rt-scroll.png"
gssh "open -a Safari http://10.0.2.2:8099/full.html"
sleep 8
grim -s 0.5 -o HEADLESS-1 "$OUT/safari-rt-full.png"
say "captured opaque Safari screenshots ($OUT/safari-rt-scroll.png, $OUT/safari-rt-full.png)"

[ -f "$SP/http.pid" ] && kill "$(cat "$SP/http.pid")" 2>/dev/null || true
[ -f "$SP/corona.pid" ] && kill -INT "$(cat "$SP/corona.pid")" 2>/dev/null || true
sleep 3
./scripts/corona stop
window/test/nocopy-hl.sh stop
sleep 3

if [ "$val_re" != "true" ]; then
  say "ERROR: reduceTransparency did NOT survive reboot ('$val_re')!"
  exit 1
fi

# --- STEP 3: 2 runs per page (scroll.html, full.html) with noloop+stop ---
say "=== STEP 3: Benchmark 2x scroll.html + 2x full.html (Reduce Transparency ON) ==="
for n in 1 2; do
  shot=; [ "$n" = 1 ] && shot="FPS_SHOT=1"

  O=$B/at-scroll-rt-$n; rm -rf "$O"
  say "running at-scroll-rt-$n"
  env $shot PAGE=scroll.html FPS_SCROLL=1 \
    CORONA_AGENT_ARGS="sckidle=stop" \
    FPS_KEEP_MONITOR=1 FPS_HL_MODE=3024x1964@120 FPS_HL_SCALE=2 FPS_PTS_W=1512 FPS_PTS_H=982 \
    M2V_NO_FEEDBACK_LOOP=1 FPS_VM_FREE=1 LEGS="auto" \
    CORONA_NOCOPY_QEMU="$QEMU" \
    window/test/fps/fps-expA.sh "$O" > "$O.log" 2>&1
  say "at-scroll-rt-$n rc=$?: $(grep -E '^auto-' "$O/summary.txt" 2>/dev/null || tail -1 "$O.log")"

  O=$B/at-full-rt-$n; rm -rf "$O"
  say "running at-full-rt-$n"
  env $shot PAGE=full.html \
    CORONA_AGENT_ARGS="sckidle=stop" \
    FPS_KEEP_MONITOR=1 FPS_HL_MODE=3024x1964@120 FPS_HL_SCALE=2 FPS_PTS_W=1512 FPS_PTS_H=982 \
    M2V_NO_FEEDBACK_LOOP=1 FPS_VM_FREE=1 LEGS="auto" \
    CORONA_NOCOPY_QEMU="$QEMU" \
    window/test/fps/fps-expA.sh "$O" > "$O.log" 2>&1
  say "at-full-rt-$n rc=$?: $(grep -E '^auto-' "$O/summary.txt" 2>/dev/null || tail -1 "$O.log")"
done
say "=== DESK-7 REDUCE TRANSPARENCY BATCH COMPLETE ==="
