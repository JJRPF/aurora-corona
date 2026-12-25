#!/bin/bash
# Regression test (GH-11): a screenshot of the nested output (grim) must not change the guest's frame rate.
# Starts the nested session and the VM as fps-expA.sh does (needs FPS_VM_FREE=1, the changed Reims build), waits for the page's rate to settle,
# takes one grim, and asks that the page's requestAnimationFrame rate 2 s later (5 reports) is within 10% of the one before.
# Before the fix of the window's screen (a screen with no pixels), the rate went from 72 to exactly 30 and stayed there.
cd "$(dirname "$0")/../../.." || exit 1
OUT=${1:-$HOME/.local/share/corona-reims-fps-out/grim-lock-$(date +%H%M%S)}; mkdir -p "$OUT"
FPS_HOLD=1 FPS_VM_FREE=1 M2V_NO_FEEDBACK_LOOP=${M2V_NO_FEEDBACK_LOOP:-1} LEGS="1512x982" window/test/fps/fps-expA.sh "$OUT" > "$OUT.log" 2>&1 < /dev/null &
for i in $(seq 90); do grep -q holding "$OUT.log" 2>/dev/null && break; sleep 5; done
grep -q holding "$OUT.log" || { echo "FAIL: the session did not start"; exit 1; }
. ~/.cache/corona-nocopy/env; export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
window/host/inject move 500 300 >/dev/null 2>&1; sleep 30
rate() { tail -n "$1" "$OUT/rep.log" | sed 's/.*fps=\([0-9.]*\).*/\1/' | awk '{s+=$1;n++} END{printf "%.1f", n?s/n:0}'; }
before=$(rate 10); grim -s 0.25 -o HEADLESS-1 "$OUT/g.png"; t0=$(date +%s); sleep 2; : > /dev/null
sleep 5; after=$(rate 5)
touch "$OUT/continue"; for i in $(seq 60); do grep -q "done:" "$OUT.log" && break; sleep 5; done; pkill -f repserver
echo "rate before $before, 2-7 s after the screenshot $after"
awk -v b="$before" -v a="$after" 'BEGIN{ if (b<20) {print "FAIL: the page was not running"; exit 1} if (a>=0.9*b) {print "PASS"; exit 0} print "FAIL: the rate fell"; exit 1}'
