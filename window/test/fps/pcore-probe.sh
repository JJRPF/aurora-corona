#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# desk-8.md Item A1 (no build): pin QEMU threads to M2 Pro P-cores (4-9) during
# 1 scroll.html (FPS_SCROLL=cont) + 1 full.html leg on the fixed fast QEMU build,
# logging thread CPU placement (PSR) before and after pinning.
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
B="$HOME/.local/share/corona-reims-fps-out"
QEMU="${CORONA_NOCOPY_QEMU:-$B/qemu/20261225-100534-fps-6b0de5415/bin/qemu-system-aarch64}"
case "${1:-pcore-1}" in /*) OUT="$1" ;; *) OUT="$B/${1:-pcore-1}" ;; esac
mkdir -p "$OUT"
cd "$ROOT"

[ -x "$QEMU" ] || { echo "missing QEMU: $QEMU"; exit 1; }
pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && { echo "refusing: a corona session is running"; exit 1; }

WPID=""
cleanup_watcher() {
  [ -n "$WPID" ] && kill "$WPID" 2>/dev/null || true
  WPID=""
}
trap 'cleanup_watcher; exit 130' INT TERM
trap cleanup_watcher EXIT

pin_watcher() {
  local log="$1"
  local pinned=""
  while true; do
    local pid
    pid=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -n 1)
    if [ -n "$pid" ] && [ "$pid" != "$pinned" ]; then
      echo "=== BEFORE [$(date +%T)] found QEMU pid=$pid ===" >> "$log"
      ps -L -o tid,psr,comm -p "$pid" >> "$log" 2>&1 || true
      echo "=== PIN [$(date +%T)] taskset -apc 4-9 $pid ===" >> "$log"
      taskset -apc 4-9 "$pid" >> "$log" 2>&1 || true
      pinned="$pid"
    elif [ -n "$pinned" ] && kill -0 "$pinned" 2>/dev/null; then
      # Re-apply for newly spawned threads and sample PSR distribution.
      taskset -apc 4-9 "$pinned" >/dev/null 2>&1 || true
      echo "=== AFTER [$(date +%T)] ===" >> "$log"
      ps -L -o tid,psr,comm -p "$pinned" >> "$log" 2>&1 || true
    fi
    sleep 2
  done
}

run_one() {
  local page="$1" name="$2" scroll="${3:-}" dir="$OUT/$2"
  rm -rf "$dir" && mkdir -p "$dir"
  local pinlog="$dir/pcore-pin.log"
  pin_watcher "$pinlog" &
  WPID=$!

  env CORONA_NOCOPY_QEMU="$QEMU" \
      M2V_NO_FEEDBACK_LOOP=1 \
      CORONA_AGENT_ARGS="sckidle=stop" \
      PAGE="$page" \
      FPS_SCROLL="$scroll" \
      FPS_KEEP_MONITOR=1 \
      FPS_HL_MODE=3024x1964@120 \
      FPS_HL_SCALE=2 \
      FPS_PTS_W=1512 \
      FPS_PTS_H=982 \
      FPS_VM_FREE=1 \
      LEGS="auto" \
      "$ROOT/window/test/fps/fps-expA.sh" "$dir" > "$dir.log" 2>&1
  local rc=$?
  cleanup_watcher

  local sum psr_before psr_after yinfo
  sum=$(tail -n 1 "$dir/summary.txt" 2>/dev/null || echo "NO_SUMMARY")
  psr_before=$(awk '/^=== BEFORE/{s=1;next}/^=== /{s=0} s && /^[[:space:]]*[0-9]+/{c[$2]++} END{for (k in c) printf "cpu%s=%d ", k, c[k]}' "$pinlog" 2>/dev/null)
  psr_after=$(awk '/^=== AFTER/{s=1;next}/^=== /{s=0} s && /^[[:space:]]*[0-9]+/{c[$2]++} END{for (k in c) printf "cpu%s=%d ", k, c[k]}' "$pinlog" 2>/dev/null)
  yinfo=$(python3 -c '
import re, sys
p = sys.argv[1]
try:
    t = open(p).read()
except OSError:
    print("no_rep"); raise SystemExit(0)
ys = [int(m) for m in re.findall(r"y=(\d+)", t)]
fs = [float(m) for m in re.findall(r"fps=([\d.]+)", t)]
dprs = sorted(set(re.findall(r"dpr=([\d.]+)", t)))
print(f"dpr={dprs} page_fps_med={(sorted(fs)[len(fs)//2] if fs else 0):.1f} y_range={(min(ys),max(ys)) if ys else None}")
' "$dir/rep.log" 2>/dev/null || echo "rep_err")
  echo "[$name] rc=$rc | before: ${psr_before:-none}| after: ${psr_after:-none}| $yinfo | $sum"
}

run_one scroll.html scroll cont
run_one full.html full ""
