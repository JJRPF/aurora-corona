#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# test-typing.sh [OUTDIR]: Compare typing input->first-changed-picture latency
# on a static page text field (type.html) AND in Safari's address bar,
# sckidle=stop vs sckidle=old, 2 interleaved runs each (stop-1, old-1, stop-2, old-2),
# reusing one VM boot on the fixed fast QEMU build (~4 minutes total).
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
B=$HOME/.local/share/corona-reims-fps-out
OUT=${1:-$B/typing-ab-$(date +%Y%m%d-%H%M)}
QEMU=$B/qemu/20261225-100534-fps-6b0de5415/bin/qemu-system-aarch64
SP="$OUT/pids"
WL="$HOME/.cache/corona/win.log"
INJ="$ROOT/window/host/inject"
mkdir -p "$SP"
exec > >(tee -a "$OUT/run.log") 2>&1

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }

cleanup() {
  say "cleanup"
  gssh 'launchctl kill TERM gui/$(id -u)/corona.agent' >/dev/null 2>&1 || true
  for f in corona hold khld http; do
    [ -f "$SP/$f.pid" ] && kill "$(cat "$SP/$f.pid")" 2>/dev/null || true
  done
  sleep 2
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

summarise_phase() {
  local tag=$1 off0=$2 off1=$3 al0=$4 arm=$5 run=$6 phase=$7
  local seg="$OUT/seg-${arm}-${run}-${phase}.log"
  local aseg="$OUT/aseg-${arm}-${run}-${phase}.log"
  if [ "$off1" -gt "$off0" ]; then
    dd if="$WL" bs=1 skip="$off0" count="$((off1 - off0))" 2>/dev/null > "$seg"
  else
    : > "$seg"
  fi
  gssh "tail -n +$((al0 + 1)) ~/.corona/agent.log" > "$aseg" 2>/dev/null || true
  python3 - "$tag" "$arm" "$run" "$phase" "$seg" "$aseg" "$OUT/results.tsv" <<'PY'
import re, sys
tag, arm, run, phase, seg, aseg, tsv = sys.argv[1:]
lines = open(seg, errors='replace').read().splitlines()
ring = [float(m.group(1)) for l in lines for m in [re.search(r'probe-sample id=\d+ ring ([0-9.]+) ms', l)] if m]
frm  = [float(m.group(1)) for l in lines for m in [re.search(r'probe-sample id=\d+ frames ([0-9.]+) ms', l)] if m]
allp = ring + frm
rshows = [float(m.group(1)) for l in lines for m in [re.search(r'ring shows ([0-9.]+)/s', l)] if m]
rdiff  = [float(m.group(2)) for l in lines for m in [re.search(r'ring shows ([0-9.]+)/s, of them with a different picture ([0-9.]+)/s', l)] if m]
frecv  = [float(m.group(1)) for l in lines for m in [re.search(r'stats id=\d+ received ([0-9.]+) fps', l)] if m]
alines = open(aseg, errors='replace').read().splitlines()
sck_start = sum(1 for l in alines if 'sck: display stream started' in l)
back_frm  = sum(1 for l in alines if 'back to frames' in l or 'cannot use the no-copy' in l)
popups    = sum(1 for l in alines if 'popup ' in l and 'appeared' in l)
inside    = sum(1 for l in alines if 'inside its tile' in l)
def st(xs):
    if not xs: return (0, 0.0, 0.0, 0.0, 0.0)
    s = sorted(xs)
    return (len(s), xs[0], s[len(s)//2], s[min(len(s)-1, int(len(s)*0.95))], s[-1])
n, first, p50, p95, mx = st(allp)
route = 'ring' if len(ring) >= len(frm) and ring else ('frames' if frm else 'none')
r_med = sorted(rdiff)[len(rdiff)//2] if rdiff else 0.0
f_med = sorted(frecv)[len(frecv)//2] if frecv else 0.0
print(f"  {tag}: route={route} ring_n={len(ring)} frm_n={len(frm)} first={first:.1f}ms p50={p50:.1f}ms p95={p95:.1f}ms max={mx:.1f}ms | ring_diff={r_med:.1f}/s frm_fps={f_med:.1f} | sck_start={sck_start} back_frm={back_frm} popups={popups} inside={inside}")
with open(tsv, 'a') as out:
    out.write(f"{arm}\t{run}\t{phase}\t{route}\t{len(ring)}\t{len(frm)}\t{first:.1f}\t{p50:.1f}\t{p95:.1f}\t{mx:.1f}\t{r_med:.1f}\t{f_med:.1f}\t{sck_start}\t{back_frm}\t{popups}\t{inside}\n")
PY
}

# 18 letters a..r (evdev keycodes)
KEYS="30 48 46 32 18 33 34 35 23 36 37 38 50 49 24 25 16 19"

printf 'arm\trun\tphase\troute\tring_n\tfrm_n\tfirst_ms\tp50_ms\tp95_ms\tmax_ms\tring_diff_fps\tfrm_fps\tsck_start\tback_frm\tpopups\tinside\n' > "$OUT/results.tsv"

first_run=1
for run in 1 2; do
  for arm in stop old; do
    tag="${arm}-${run}"
    say "=== RUN $tag (sckidle=$arm) ==="
    settle_env=""
    [ "$first_run" = 0 ] && settle_env="CORONA_NO_SETTLE=1"

    (env $settle_env CORONA_PROBE=1 CORONA_NOCOPY_QEMU="$QEMU" M2V_NO_FEEDBACK_LOOP=1 \
      CORONA_AGENT_ARGS="sckidle=$arm" \
      setsid ./scripts/corona open Safari nocopy=on > "$OUT/open-${tag}.log" 2>&1 < /dev/null & echo $! > "$SP/corona.pid")
    for _ in $(seq 120); do
      grep -qE "is on the screen|not starting|ERROR" "$OUT/open-${tag}.log" 2>/dev/null && break
      sleep 1
    done
    grep -q "is on the screen" "$OUT/open-${tag}.log" || { say "FAILED to open Safari on $tag"; tail -n 10 "$OUT/open-${tag}.log"; cleanup; exit 1; }
    first_run=0

    # Ensure single Safari window tile
    for _ in 1 2 3; do
      victim=$(hyprctl clients -j | python3 -c "
import json,sys
w=[c for c in json.load(sys.stdin) if c['mapped'] and c['workspace'].get('id',-1)>0 and c['size'][0]>200]
w.sort(key=lambda c:c['at'][0])
print('%d %d'%(w[-1]['at'][0]+w[-1]['size'][0]//2, w[-1]['at'][1]+60) if len(w)>1 else '')")
      [ -n "$victim" ] || break
      "$INJ" click $victim >/dev/null 2>&1; sleep 0.5; "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 1.5
    done

    # Wait for window to settle on no-copy (and SCK stopped if arm=stop)
    sleep 3
    say "  pre-typing agent state: $(gssh 'grep -E "no-copy,|sck: display stream|back to frames" ~/.corona/agent.log | tail -n 3' | tr '\n' ' | ')"

    # --- PHASE 1: Page text field (type.html) ---
    gssh "open -a Safari http://10.0.2.2:8099/type.html"
    sleep 3.5
    "$INJ" click 400 300 >/dev/null 2>&1; sleep 0.5
    # Warmup key + Backspace so focus/pr_t is cleanly disarmed before key #1
    "$INJ" key 57 >/dev/null 2>&1; sleep 0.3
    "$INJ" key 14 >/dev/null 2>&1; sleep 1.0

    al0=$(gssh 'wc -l < ~/.corona/agent.log')
    off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
    for k in $KEYS; do
      "$INJ" key "$k" >/dev/null 2>&1
      sleep 0.15
    done
    sleep 0.8
    off1=$(stat -c %s "$WL" 2>/dev/null || echo 0)
    summarise_phase "${tag}/field" "$off0" "$off1" "$al0" "$arm" "$run" "field"

    # --- PHASE 2: Safari address bar ---
    "$INJ" click 756 38 >/dev/null 2>&1; sleep 0.4
    "$INJ" key +125 38 -125 >/dev/null 2>&1; sleep 0.4
    # Warmup 1 key + Backspace so URL highlight/pr_t disarms before key #1
    "$INJ" key 57 >/dev/null 2>&1; sleep 0.3
    "$INJ" key 14 >/dev/null 2>&1; sleep 1.0

    al0=$(gssh 'wc -l < ~/.corona/agent.log')
    off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
    for k in $KEYS; do
      "$INJ" key "$k" >/dev/null 2>&1
      sleep 0.15
    done
    sleep 0.8
    off1=$(stat -c %s "$WL" 2>/dev/null || echo 0)
    summarise_phase "${tag}/addrbar" "$off0" "$off1" "$al0" "$arm" "$run" "addrbar"
    "$INJ" key 1 >/dev/null 2>&1; sleep 0.5

    cp "$WL" "$OUT/win-${tag}.log" 2>/dev/null || true
    gssh 'cat ~/.corona/agent.log' > "$OUT/agent-${tag}.log" 2>/dev/null || true

    # Stop helper + corona open cleanly (VM stays running for next arm)
    gssh 'launchctl kill TERM gui/$(id -u)/corona.agent' >/dev/null 2>&1 || true
    for _ in $(seq 20); do
      kill -0 "$(cat "$SP/corona.pid" 2>/dev/null)" 2>/dev/null || break
      sleep 0.5
    done
    [ -f "$SP/corona.pid" ] && kill -INT "$(cat "$SP/corona.pid")" 2>/dev/null || true
    for _ in $(seq 15); do pgrep -x corona-win >/dev/null || break; sleep 0.2; done
    sleep 1
  done
done

say "=== SUMMARY TABLE ($OUT/results.tsv) ==="
column -t -s $'\t' "$OUT/results.tsv"
cleanup
say "done: $OUT"
