#!/usr/bin/env bash
# Item B probe runner (desk-8.md): captures M2V_PASS_TIMES (with B1 scissor bbox/tbox/pct),
# REIMS_PASS_DEPS_LOG (B2 Big->small->Big RAW/WAR/hoistable dependency scan), and M2V_STALL_TRACE
# in two short legs (scroll.html + full.html) against a single probe build.
#
# Run ONLY when the VM is free:
#   FPS_VM_FREE=1 window/test/fps/probe-b.sh [OUT_PREFIX]
# Optionally set CORONA_NOCOPY_QEMU=/path/to/probe/qemu-system-aarch64 (defaults to qemu-path.txt).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$ROOT"
B="$HOME/.local/share/corona-reims-fps-out"
case "${1:-probe-b-$(date +%Y%m%d-%H%M)}" in /*) OUT="$1" ;; *) OUT="$B/${1:-probe-b-$(date +%Y%m%d-%H%M)}" ;; esac
QEMU_BIN="${CORONA_NOCOPY_QEMU:-$(cat "$B/qemu-path.txt")}"
[ -x "$QEMU_BIN" ] || { echo "missing qemu binary: $QEMU_BIN"; exit 1; }
pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && { echo "refusing: a corona session is running"; exit 1; }
mkdir -p "$OUT"

run_one() {
    local label="$1" page="$2" scroll="$3"
    local O="$OUT/$label"
    rm -rf "$O"
    mkdir -p "$O"
    echo "=== [$(date +%T)] $label ($page) qemu=$QEMU_BIN ==="
    env CORONA_SSH_OPTS="-F /dev/null" \
        CORONA_NOCOPY_QEMU="$QEMU_BIN" \
        M2V_NO_FEEDBACK_LOOP=1 \
        M2V_STALL_TRACE="$O/stall.log" \
        REIMS_PASS_DEPS_LOG="$O/deps.log" \
        REIMS_PASS_DEPS_ALWAYS=1 \
        CORONA_AGENT_ARGS="sckidle=stop" \
        PAGE="$page" \
        FPS_SCROLL="$scroll" \
        FPS_KEEP_MONITOR=1 \
        FPS_HL_MODE=3024x1964@120 \
        FPS_HL_SCALE=2 \
        FPS_PTS_W=1512 \
        FPS_PTS_H=982 \
        FPS_VM_FREE="${FPS_VM_FREE:-1}" \
        LEGS="auto:timed" \
        window/test/fps/fps-expA.sh "$O" > "${O}.log" 2>&1 || true
    echo "--- B1/B2 decision report: $label ---"
    python3 window/test/fps/parse-probe-b.py "$O/passes.txt" "$O/deps.log" | tee "$O/probe-b-report.txt"
    echo "--- Stall trace report: $label ---"
    python3 window/test/fps/parse-stall-trace.py "$O/stall.log" | tee "$O/stall-report.txt"
}

run_one scroll scroll.html cont
run_one full full.html ""
