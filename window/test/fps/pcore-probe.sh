#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# desk-8.md Item A1 (no build): pin QEMU threads to M2 Pro P-cores (4-9) during
# 1 scroll.html + 1 full.html leg on the fixed fast QEMU build, logging thread
# CPU placement (PSR) before and after pinning.
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
B="$HOME/.local/share/corona-reims-fps-out"
QEMU="${CORONA_NOCOPY_QEMU:-$B/qemu/20261225-100534-fps-6b0de5415/bin/qemu-system-aarch64}"
TAG="${1:-pcore-1}"
OUT="$B/$TAG"
mkdir -p "$OUT"
cd "$ROOT"

[ -x "$QEMU" ] || { echo "missing QEMU: $QEMU"; exit 1; }
pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && { echo "refusing: a corona session is running"; exit 1; }

pin_watcher() {
  local log="$1"
  local pinned=""
  while true; do
    local pid
    pid=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -n 1)
    if [ -n "$pid" ] && [ "$pid" != "$pinned" ]; then
      echo "=== [$(date +%T)] found QEMU pid=$pid ===" >> "$log"
      ps -L -o tid,psr,comm -p "$pid" >> "$log" 2>&1 || true
      taskset -apc 4-9 "$pid" >> "$log" 2>&1 || true
      pinned="$pid"
    elif [ -n "$pinned" ] && kill -0 "$pinned" 2>/dev/null; then
      # Re-apply for newly spawned threads and sample PSR distribution.
      taskset -apc 4-9 "$pinned" >/dev/null 2>&1 || true
      echo "--- sample $(date +%T) ---" >> "$log"
      ps -L -o tid,psr,comm -p "$pinned" >> "$log" 2>&1 || true
    fi
    sleep 2
  done
}

run_one() {
  local page="$1" dir="$OUT/$2"
  rm -rf "$dir" && mkdir -p "$dir"
  local pinlog="$dir/pcore-pin.log"
  pin_watcher "$pinlog" &
  local wpid=$!
  trap 'kill $wpid 2>/dev/null || true' RETURN

  env CORONA_NOCOPY_QEMU="$QEMU" \
      M2V_NO_FEEDBACK_LOOP=1 \
      CORONA_AGENT_ARGS="sckidle=stop" \
      PAGE="$page" \
      FPS_KEEP_MONITOR=1 \
      FPS_HL_MODE=3024x1964@120 \
      FPS_HL_SCALE=2 \
      FPS_PTS_W=1512 \
      FPS_PTS_H=982 \
      FPS_VM_FREE=1 \
      LEGS="auto" \
      "$ROOT/window/test/fps/fps-expA.sh" "$dir" > "$dir.log" 2>&1
  local rc=$?
  kill "$wpid" 2>/dev/null || true
  wait "$wpid" 2>/dev/null || true

  local sum psr_dist
  sum=$(tail -n 1 "$dir/summary.txt" 2>/dev/null || echo "NO_SUMMARY")
  psr_dist=$(awk '/^[[:space:]]*[0-9]+/{c[$2]++} END{for (k in c) printf "cpu%s=%d ", k, c[k]}' "$pinlog" 2>/dev/null)
  echo "[$2] rc=$rc | psr: ${psr_dist:-none} | $sum"
}

run_one scroll.html scroll
run_one full.html full
