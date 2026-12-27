#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# repro-13-topedge.sh [OUTDIR]: Reproduces and measures Issue #13 (artifacts, route changes,
# and picture gaps > 50 ms when moving the pointer to the top edge of a tile and back,
# 10x tiled + menu click + 10x fullscreen, plus end-only grim captures).
#
# Run ONLY when the VM is free (Desk: RUN PLEASE):
#   FPS_VM_FREE=1 window/test/fps/repro-13-topedge.sh [OUTDIR]
# Self-test the Hyprland/move/geom/fullscreen/bar harness with fake-guest (no VM):
#   FAKE_GUEST=1 window/test/fps/repro-13-topedge.sh [OUTDIR]
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
B="$HOME/.local/share/corona-reims-fps-out"
OUT=${1:-"$B/repro-13-$(date +%Y%m%d-%H%M)"}
QEMU="${CORONA_NOCOPY_QEMU:-$B/qemu/20261225-100534-fps-6b0de5415/bin/qemu-system-aarch64}"
SP="$OUT/pids"
INJ="$ROOT/window/host/inject"
CYCLES="${CYCLES:-10}"
FAKE="${FAKE_GUEST:-0}"

if [ "$FAKE" = 1 ]; then
  WL="$OUT/fake-win.log"
  [ -x "$ROOT/window/host/fake-guest" ] || { echo "missing fake-guest binary"; exit 1; }
  [ -x "$ROOT/window/host/corona-win" ] || { echo "missing corona-win binary"; exit 1; }
else
  WL="$HOME/.cache/corona/win.log"
  [ "${FPS_VM_FREE:-}" = 1 ] || { echo "refusing: need FPS_VM_FREE=1 (VM via Desk)"; exit 1; }
  avail=$(free -m | awk '/^Mem:/{print $7}')
  [ "${avail:-0}" -ge 9000 ] || { echo "refusing: ${avail} MB available, need 9000"; exit 1; }
  pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && { echo "refusing: a corona session is already running"; exit 1; }
  [ -x "$QEMU" ] || { echo "missing QEMU: $QEMU"; exit 1; }
  [ -x "$ROOT/window/agent/out/winstream" ] || { echo "missing winstream binary"; exit 1; }
  [ -x "$ROOT/window/host/corona-win" ] || { echo "missing corona-win binary"; exit 1; }
fi

mkdir -p "$SP" "$OUT/shots"
exec > >(tee -a "$OUT/run.log") 2>&1
cd "$ROOT"

say() { echo "[$(date +%T)] $*"; }
gssh() {
  if [ "$FAKE" = 1 ]; then return 0; fi
  CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"
}

hl_mon_info() {
  hyprctl monitors -j 2>/dev/null | python3 -c '
import json, sys
ms = json.load(sys.stdin)
hl = next((m for m in ms if m.get("name") == "HEADLESS-1"), None)
if not hl:
    print("-1 -1")
else:
    print(hl.get("id", -1), hl.get("activeWorkspace", {}).get("id", -1))
' 2>/dev/null || echo "-1 -1"
}

# Print "x y w h fs on_hl addr" for the first mapped non-special client on HEADLESS-1 with real size (>200x200).
# Prints "0 0 0 0 0 0 -" if no valid tile sits on HEADLESS-1.
tile_geom() {
  local hl_id hl_ws
  read -r hl_id hl_ws < <(hl_mon_info)
  hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
hl_id = int(sys.argv[1])
cs = [
    c for c in json.load(sys.stdin)
    if c.get("mapped")
    and not c.get("workspace", {}).get("name", "").startswith("special:")
    and c.get("monitor") == hl_id
    and c.get("size", [0, 0])[0] > 200
    and c.get("size", [0, 0])[1] > 200
]
cs.sort(key=lambda c: c["at"][0])
if not cs:
    print("0 0 0 0 0 0 -")
else:
    c = cs[0]
    print(c["at"][0], c["at"][1], c["size"][0], c["size"][1], c.get("fullscreen", 0), 1, c.get("address", "-"))
' "$hl_id" 2>/dev/null || echo "0 0 0 0 0 0 -"
}

# Move all non-special mapped clients onto HEADLESS-1's active workspace and focus HEADLESS-1.
ensure_on_headless() {
  local hl_id hl_ws
  read -r hl_id hl_ws < <(hl_mon_info)
  [ "$hl_id" -ge 0 ] && [ "$hl_ws" -ge 0 ] || { say "FATAL: HEADLESS-1 not found in hyprctl monitors"; return 1; }
  local addrs
  addrs=$(hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
for c in json.load(sys.stdin):
    if c.get("mapped") and not c.get("workspace", {}).get("name", "").startswith("special:"):
        print(c["address"])
' 2>/dev/null)
  for addr in $addrs; do
    hyprctl dispatch "hl.dsp.window.move({ workspace = '$hl_ws', window = 'address:$addr' })" >/dev/null 2>&1 || true
    hyprctl dispatch movetoworkspace "${hl_ws},address:${addr}" >/dev/null 2>&1 || true
  done
  hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true
  hyprctl dispatch focusmonitor HEADLESS-1 >/dev/null 2>&1 || true
  sleep 1.5
}

agent_log_lines() {
  if [ "$FAKE" = 1 ]; then echo 0; return; fi
  gssh 'wc -l < ~/.corona/agent.log 2>/dev/null || echo 0' 2>/dev/null | tr -d ' \r\n'
}

win_log_lines() {
  wc -l < "$WL" 2>/dev/null | tr -d ' \r\n' || echo 0
}

dump_state() {
  cp "$WL" "$OUT/win.log" 2>/dev/null || true
  [ "$FAKE" != 1 ] && gssh 'cat ~/.corona/agent.log' > "$OUT/agent.log" 2>/dev/null || true
  hyprctl monitors -j > "$OUT/monitors.json" 2>/dev/null || true
  hyprctl clients -j > "$OUT/clients.json" 2>/dev/null || true
}

summarize_phase() {
  local name=$1 w0=$2 a0=$3
  local w1 a1
  w1=$(win_log_lines)
  a1=$(agent_log_lines)
  sed -n "$((w0 + 1)),${w1}p" "$WL" > "$OUT/win-${name}.log" 2>/dev/null || true
  if [ "$FAKE" = 1 ]; then
    : > "$OUT/agent-${name}.log"
  else
    gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$OUT/agent-${name}.log" 2>/dev/null || true
  fi
  python3 - "$name" "$OUT/win-${name}.log" "$OUT/agent-${name}.log" <<'PY' | tee -a "$OUT/report.txt"
import re, sys
name, wp, ap = sys.argv[1], sys.argv[2], sys.argv[3]
wtxt = open(wp, errors="replace").read()
atxt = open(ap, errors="replace").read()
bars = len(re.findall(r"bar of id=\d+ shown", wtxt))
hmenus = len(re.findall(r"host menu \d+ of id=\d+ opened", wtxt))
back_w = len(re.findall(r"back to frames|no-copy not possible", wtxt))
back_a = len(re.findall(r"back to frames|host cannot use the no-copy", atxt))
popups = re.findall(r"popup \d+ appeared:.*", atxt)
forced = len(re.findall(r"not released in 2 s", wtxt))
gaps = [tuple(map(float, m)) for m in re.findall(r"gaps between different pictures: p50 ([\d.]+) ms p95 ([\d.]+) ms longest ([\d.]+) ms \(n=(\d+)\)", wtxt)]
rates = [tuple(map(float, m)) for m in re.findall(r"ring shows ([\d.]+)/s, of them with a different picture ([\d.]+)/s", wtxt)]
p50s = [g[0] for g in gaps]
p95s = [g[1] for g in gaps]
longs = [g[2] for g in gaps]
over50 = sum(1 for x in longs if x > 50.0)
max_long = max(longs) if longs else 0.0
med_p50 = sorted(p50s)[len(p50s)//2] if p50s else 0.0
max_p95 = max(p95s) if p95s else 0.0
avg_diff = sum(r[1] for r in rates) / len(rates) if rates else 0.0
print(
    f"PHASE {name:16s} | bar_shown={bars:2d} host_menus={hmenus:2d} route_drops(win/ag)={back_w}/{back_a} popups={len(popups):2d} forced_rel={forced} "
    f"| diff_fps={avg_diff:4.1f}/s p50_med={med_p50:5.1f}ms p95_max={max_p95:5.1f}ms longest_max={max_long:6.1f}ms over50ms={over50}/{len(longs)}"
)
if longs:
    print("  longest_ms per 2s:", " ".join(f"{x:.1f}" for x in longs))
for p in popups[:5]:
    print("  popup:", p)
PY
}

stop_corona_only() {
  if [ "$FAKE" = 1 ]; then
    for f in fakewin fakeguest; do
      [ -f "$SP/$f.pid" ] && kill "$(cat "$SP/$f.pid")" 2>/dev/null || true
    done
    return
  fi
  gssh 'launchctl kill TERM gui/$(id -u)/corona.agent' >/dev/null 2>&1 || true
  if [ -f "$SP/corona.pid" ]; then
    kill -- -"$(cat "$SP/corona.pid")" 2>/dev/null || kill "$(cat "$SP/corona.pid")" 2>/dev/null || true
    rm -f "$SP/corona.pid"
  fi
  [ -f "$HOME/.cache/corona/win.pid" ] && kill "$(cat "$HOME/.cache/corona/win.pid")" 2>/dev/null || true
  [ -f "$HOME/.cache/corona/tunnel.pid" ] && kill "$(cat "$HOME/.cache/corona/tunnel.pid")" 2>/dev/null || true
  sleep 2
}

cleanup() {
  say "cleanup"
  stop_corona_only
  for f in hold khld http; do
    [ -f "$SP/$f.pid" ] && kill "$(cat "$SP/$f.pid")" 2>/dev/null || true
  done
  sleep 1
  if [ "$FAKE" = 1 ]; then
    (cd "$ROOT" && window/test/nocopy-hl.sh stop >/dev/null 2>&1)
  else
    (cd "$ROOT" && ./scripts/corona stop >/dev/null 2>&1; window/test/nocopy-hl.sh stop >/dev/null 2>&1)
  fi
  sleep 1
  say "done: $OUT"
}
trap 'cleanup; exit 130' INT TERM

fail_fatal() {
  say "FATAL: $*"
  dump_state
  cleanup
  exit 1
}

say "starting headless Hyprland 3024x1964@120 scale 2 (FAKE_GUEST=$FAKE)"
HL_MODE=3024x1964@120 HL_SCALE=2 window/test/nocopy-hl.sh start || exit 1
. "$HOME/.cache/corona-nocopy/env"
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export INJECT_W=1512 INJECT_H=982
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true
sleep 0.5

(setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 < /dev/null & echo $! > "$SP/hold.pid")
(setsid "$INJ" key hold >/dev/null 2>&1 < /dev/null & echo $! > "$SP/khld.pid")
sleep 0.8

if [ "$FAKE" = 1 ]; then
  say "starting fake-guest + corona-win (port 7098)"
  : > "$WL"
  CORONA_BAR=auto "$ROOT/window/host/corona-win" 7098 >"$WL" 2>&1 & echo $! > "$SP/fakewin.pid"
  sleep 0.5
  "$ROOT/window/host/fake-guest" port=7098 secs=90 n=1 fps=30 menus=host >"$OUT/fake-guest.log" 2>&1 & echo $! > "$SP/fakeguest.pid"
  sleep 2
else
  (setsid python3 window/test/fps/repserver.py 8099 "$OUT/rep.log" >/dev/null 2>&1 & echo $! > "$SP/http.pid")
  say "opening Safari (nocopy=fast, CORONA_PROBE=1)"
  (setsid env CORONA_PROBE=1 CORONA_NOCOPY_QEMU="$QEMU" \
    ./scripts/corona open Safari nocopy=fast >"$OUT/open.log" 2>&1 < /dev/null & echo $! > "$SP/corona.pid")
  for _ in $(seq 120); do
    grep -q "Safari is on the screen" "$OUT/open.log" 2>/dev/null && break
    kill -0 "$(cat "$SP/corona.pid")" 2>/dev/null || fail_fatal "corona exited early: $(tail -n 5 "$OUT/open.log")"
    sleep 1
  done
  grep -q "Safari is on the screen" "$OUT/open.log" || fail_fatal "timeout waiting for Safari"
  sleep 1.5
fi

# Move tile(s) onto HEADLESS-1's workspace and require valid geometry on HEADLESS-1
ensure_on_headless || fail_fatal "HEADLESS-1 not found"
read -r tx ty tw th tfs ton taddr < <(tile_geom)
say "tiled geom after move: at=($tx,$ty) size=${tw}x${th} fs=$tfs on_hl=$ton addr=$taddr"
[ "${ton:-0}" = 1 ] && [ "${tw:-0}" -gt 200 ] && [ "${th:-0}" -gt 200 ] || fail_fatal "tile not on HEADLESS-1 with real size (${tw}x${th} on_hl=$ton)"

if [ "$FAKE" != 1 ]; then
  # Close any extra restored Safari windows so we have 1 tile
  for _ in 1 2 3 4; do
    victim=$(hyprctl clients -j | python3 -c "
import json,sys
w=[c for c in json.load(sys.stdin) if c.get('mapped') and not c.get('workspace',{}).get('name','').startswith('special:') and c['size'][0]>200]
w.sort(key=lambda c:c['at'][0])
print('%d %d'%(w[-1]['at'][0]+w[-1]['size'][0]//2, w[-1]['at'][1]+60) if len(w)>1 else '')")
    [ -n "$victim" ] || break
    say "closing extra tile at $victim"
    "$INJ" click $victim >/dev/null 2>&1; sleep 0.4; "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 1.2
  done

  say "navigating Safari to full.html (8s settle)"
  gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
  sleep 8
  say "rep.log: $(tail -n 2 "$OUT/rep.log" 2>/dev/null | tr '\n' ' ')"
  say "win.log tail: $(grep -E 'takes its pixels|back to frames|no-copy' "$WL" 2>/dev/null | tail -n 3 | tr '\n' ' ')"
  read -r tx ty tw th tfs ton taddr < <(tile_geom)
  [ "${ton:-0}" = 1 ] && [ "${tw:-0}" -gt 200 ] && [ "${th:-0}" -gt 200 ] || fail_fatal "tile lost HEADLESS-1 after navigate (${tw}x${th})"
fi

# Pre-flight single top-edge sweep: require bar_shown > 0 BEFORE measuring
say "Pre-flight: single top-edge sweep to verify bar shows"
w_pre=$(win_log_lines)
"$INJ" move "$((tx + tw / 2))" "$((ty + th / 2))" >/dev/null 2>&1
sleep 0.2
"$INJ" move "$((tx + 100))" "$((ty + 1))" >/dev/null 2>&1
sleep 0.45
bar_pre=$(sed -n "$((w_pre + 1)),\$p" "$WL" 2>/dev/null | grep -cE 'bar of id=[0-9]+ shown' || true)
say "Pre-flight bar_shown=$bar_pre"
[ "${bar_pre:-0}" -gt 0 ] || fail_fatal "pre-flight sweep did NOT show the bar (bar_shown=$bar_pre at ($((tx+100)),$((ty+1))) in tile ($tx,$ty) ${tw}x${th})"
"$INJ" move "$((tx + tw / 2))" "$((ty + th / 2))" >/dev/null 2>&1
sleep 0.7

: > "$OUT/report.txt"

sweep_top() {
  local cycles=$1 gx=$2 gy=$3 gw=$4 gh=$5
  local midx=$((gx + gw / 2)) midy=$((gy + gh / 2))
  for i in $(seq 1 "$cycles"); do
    local xoff=$(( 60 + ((i * 137) % (gw > 300 ? gw - 220 : 120)) ))
    local top_x=$((gx + xoff))
    local top_y=$((gy + 1))
    "$INJ" move "$top_x" "$top_y" >/dev/null 2>&1
    sleep 0.35
    "$INJ" move "$((top_x + 45))" "$((gy + 12))" >/dev/null 2>&1
    sleep 0.10
    "$INJ" move "$midx" "$midy" >/dev/null 2>&1
    sleep 0.60
  done
}

# Phase 1: Tiled baseline (4 s)
say "Phase 1: tiled baseline (4 s)"
w0=$(win_log_lines); a0=$(agent_log_lines)
sleep 4
summarize_phase "tiled-base" "$w0" "$a0"

# Phase 2: Tiled top-edge sweep (10x)
say "Phase 2: tiled top-edge sweep (${CYCLES}x)"
w0=$(win_log_lines); a0=$(agent_log_lines)
sweep_top "$CYCLES" "$tx" "$ty" "$tw" "$th"
sleep 0.6
summarize_phase "tiled-top${CYCLES}" "$w0" "$a0"

# Phase 3: Tiled bar menu click (2x)
say "Phase 3: tiled bar menu click (2x)"
w0=$(win_log_lines); a0=$(agent_log_lines)
for _ in 1 2; do
  "$INJ" move "$((tx + 50))" "$((ty + 1))" >/dev/null 2>&1
  sleep 0.40
  "$INJ" click "$((tx + 50))" "$((ty + 14))" >/dev/null 2>&1
  sleep 0.9
  "$INJ" key 1 >/dev/null 2>&1
  "$INJ" move "$((tx + tw / 2))" "$((ty + th / 2))" >/dev/null 2>&1
  sleep 0.9
done
summarize_phase "tiled-menu" "$w0" "$a0"

# Phase 4: Fullscreen + verify on HEADLESS-1 with real size and fs != 0
say "Phase 4: switching to fullscreen"
"$INJ" click "$((tx + tw / 2))" "$((ty + th / 2))" >/dev/null 2>&1
sleep 0.25
hyprctl dispatch "hl.dsp.window.fullscreen({ mode = 'fullscreen' })" >/dev/null 2>&1 || hyprctl dispatch fullscreen 0 >/dev/null 2>&1 || "$INJ" key m68 33 m0 >/dev/null 2>&1
sleep 2.0
read -r fx fy fw fh ffs fon faddr < <(tile_geom)
say "fullscreen geom: at=($fx,$fy) size=${fw}x${fh} fs=$ffs on_hl=$fon addr=$faddr"
[ "${fon:-0}" = 1 ] && [ "${fw:-0}" -gt 200 ] && [ "${fh:-0}" -gt 200 ] && [ "${ffs:-0}" != 0 ] || fail_fatal "fullscreen check failed (at=($fx,$fy) ${fw}x${fh} fs=$ffs on_hl=$fon)"
hyprctl monitors -j > "$OUT/monitors-fs.json" 2>/dev/null || true

"$INJ" move "$((fx + fw / 2))" "$((fy + fh / 2))" >/dev/null 2>&1
sleep 0.6
w0=$(win_log_lines); a0=$(agent_log_lines)
sleep 4
summarize_phase "fs-base" "$w0" "$a0"

say "Phase 4b: fullscreen top-edge sweep (${CYCLES}x)"
w0=$(win_log_lines); a0=$(agent_log_lines)
sweep_top "$CYCLES" "$fx" "$fy" "$fw" "$fh"
sleep 0.6
summarize_phase "fs-top${CYCLES}" "$w0" "$a0"

# Phase 5: End-only visual screenshots (AFTER all timing phases so grim never affects gaps)
say "Phase 5: end-only visual captures"
"$INJ" move "$((fx + 100))" "$((fy + 1))" >/dev/null 2>&1
sleep 0.45
grim -s 0.5 -o HEADLESS-1 "$OUT/shots/fs-bar.png" 2>/dev/null || true
"$INJ" move "$((fx + fw / 2))" "$((fy + fh / 2))" >/dev/null 2>&1
sleep 0.7
grim -s 0.5 -o HEADLESS-1 "$OUT/shots/fs-after.png" 2>/dev/null || true

"$INJ" click "$((fx + fw / 2))" "$((fy + fh / 2))" >/dev/null 2>&1
sleep 0.2
hyprctl dispatch "hl.dsp.window.fullscreen({ mode = 'fullscreen' })" >/dev/null 2>&1 || hyprctl dispatch fullscreen 0 >/dev/null 2>&1 || true
sleep 1.8
read -r tx ty tw th tfs ton taddr < <(tile_geom)
say "Phase 5 tiled geom: at=($tx,$ty) size=${tw}x${th} fs=$tfs on_hl=$ton"
"$INJ" move "$((tx + 100))" "$((ty + 1))" >/dev/null 2>&1
sleep 0.45
grim -s 0.5 -o HEADLESS-1 "$OUT/shots/tiled-bar.png" 2>/dev/null || true
"$INJ" click "$((tx + 50))" "$((ty + 14))" >/dev/null 2>&1
sleep 0.15
grim -s 0.5 -o HEADLESS-1 "$OUT/shots/tiled-menu-early.png" 2>/dev/null || true
sleep 0.6
grim -s 0.5 -o HEADLESS-1 "$OUT/shots/tiled-menu.png" 2>/dev/null || true
"$INJ" key 1 >/dev/null 2>&1
"$INJ" move "$((tx + tw / 2))" "$((ty + th / 2))" >/dev/null 2>&1
sleep 0.7
grim -s 0.5 -o HEADLESS-1 "$OUT/shots/tiled-after.png" 2>/dev/null || true

dump_state
say "=== SUMMARY REPORT ==="
cat "$OUT/report.txt"
cleanup
