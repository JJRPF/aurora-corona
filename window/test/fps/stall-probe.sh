#!/usr/bin/env bash
# Short single-run probe with M2V_STALL_TRACE enabled to pinpoint the
# 11-14 ms pre-ring_copy GPU gap with timestamps on both sides of the wait.
# Requires a QEMU binary built with M2V_STALL_TRACE (0010-diag-M2V_STALL_TRACE.patch).
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$ROOT"
B="$HOME/.local/share/corona-reims-fps-out"
case "${1:-at-full-stall-probe-1}" in /*) O="$1" ;; *) O="$B/${1:-at-full-stall-probe-1}" ;; esac
QEMU="${CORONA_NOCOPY_QEMU:-$(cat "$B/qemu-path.txt" 2>/dev/null)}"
PAGE="${PAGE:-full.html}"
SCROLL="${FPS_SCROLL:-}"

[ -x "$QEMU" ] || { echo "missing QEMU: $QEMU"; exit 1; }
strings "$QEMU" | grep -q "M2V_STALL_TRACE" || { echo "refusing: $QEMU was not built with M2V_STALL_TRACE"; exit 1; }
pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && { echo "refusing: a corona session is running"; exit 1; }

rm -rf "$O"
mkdir -p "$O"

echo "=== [$(date +%T)] QEMU: $QEMU (page=$PAGE scroll=${SCROLL:-none}) ==="
env CORONA_NOCOPY_QEMU="$QEMU" \
    CORONA_SSH_OPTS="-F /dev/null" \
    M2V_NO_FEEDBACK_LOOP=1 \
    M2V_STALL_TRACE="$O/stall.log" \
    CORONA_AGENT_ARGS="sckidle=stop" \
    PAGE="$PAGE" \
    FPS_SCROLL="$SCROLL" \
    FPS_KEEP_MONITOR=1 \
    FPS_HL_MODE=3024x1964@120 \
    FPS_HL_SCALE=2 \
    FPS_PTS_W=1512 \
    FPS_PTS_H=982 \
    FPS_VM_FREE=1 \
    LEGS="auto" \
    "$ROOT/window/test/fps/fps-expA.sh" "$O" > "${O}.log" 2>&1
rc=$?
grep -a "degradation counts:" "$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log" | tail -n 1 > "$O/m2v-counts.txt" 2>/dev/null || true
sum=$(tail -n 1 "$O/summary.txt" 2>/dev/null || echo "NO_SUMMARY")
dpr=$(grep -o 'dpr=[0-9.]*' "$O/rep.log" 2>/dev/null | sort | uniq -c | tr '\n' ' ' || echo "no_rep")
lines=$(wc -l < "$O/stall.log" 2>/dev/null || echo 0)
probes=$(grep -c 'probe-sample' "$O/win.log" 2>/dev/null || echo 0)
echo "=== [$(date +%T)] END rc=$rc | dpr: $dpr | stall_lines=$lines | probes=$probes | $sum ==="
if [ "$lines" -gt 1 ]; then
  python3 "$ROOT/window/test/fps/parse-stall-trace.py" "$O/stall.log" | tee "$O/stall-summary.txt"
fi
