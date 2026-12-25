#!/usr/bin/env bash
# Short single-run full.html probe with M2V_STALL_TRACE enabled to pinpoint the
# 11-14 ms pre-ring_copy GPU gap with timestamps on both sides of the wait.
set -u
cd "$(dirname "$0")/../../.."
B="$HOME/.local/share/corona-reims-fps-out"
O="$B/at-full-stall-probe-1"
rm -rf "$O"
mkdir -p "$O"

echo "=== [$(date +%T)] qemu-path.txt: $(cat "$B/qemu-path.txt") ==="
env CORONA_SSH_OPTS="-F /dev/null" \
    M2V_NO_FEEDBACK_LOOP=1 \
    M2V_STALL_TRACE="$O/stall.log" \
    CORONA_AGENT_ARGS="sckidle=stop" \
    PAGE=full.html \
    FPS_KEEP_MONITOR=1 \
    FPS_HL_MODE=3024x1964@120 \
    FPS_HL_SCALE=2 \
    FPS_PTS_W=1512 \
    FPS_PTS_H=982 \
    FPS_VM_FREE=1 \
    LEGS="auto" \
    window/test/fps/fps-expA.sh "$O" > "${O}.log" 2>&1
rc=$?
grep -a "degradation counts:" "$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log" | tail -n 1 > "$O/m2v-counts.txt" 2>/dev/null || true
sum=$(tail -n 1 "$O/summary.txt" 2>/dev/null || echo "NO_SUMMARY")
dpr=$(grep -o 'dpr=[0-9.]*' "$O/rep.log" 2>/dev/null | sort | uniq -c | tr '\n' ' ' || echo "no_rep")
lines=$(wc -l < "$O/stall.log" 2>/dev/null || echo 0)
probes=$(grep -c 'probe-sample' "$O/win.log" 2>/dev/null || echo 0)
echo "=== [$(date +%T)] END rc=$rc | dpr: $dpr | stall_lines=$lines | probes=$probes | $sum ==="
