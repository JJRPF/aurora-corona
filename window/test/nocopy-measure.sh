#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# nocopy-measure.sh OUTFILE [old|new|both]   GH-11: typing, scrolling, small changes, every pixel changing, CPU, on the frames route (old)
# and the no-copy route (new), in ONE session: `corona open Safari nocopy=on` must be running (with CORONA_PROBE=1 in corona-win's environment) in
# the nested Hyprland of window/test/nocopy-hl.sh. The routes are switched by the file ~/.cache/corona/nocopy.off (see plane-client.inc).
# Probe = time from an input event to the first picture that differs from the one before (corona-win, CORONA_PROBE=1), the same definition on both routes.
SP=${TMPDIR:-/tmp}; here=$(cd "$(dirname "$0")" && pwd); root=$here/../..; out=${1:-/dev/stdout}; which=${2:-both}
. ~/.cache/corona-nocopy/env; export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
INJ=$root/window/host/inject; WL=$HOME/.cache/corona/win.log; OFF=$HOME/.cache/corona/nocopy.off
export INJECT_W=1512 INJECT_H=982     # the guest screen in points; the tile is the same size in this nested session (scale 2 on 3024x1964)
# the seat keeps a pointer while this runs, and the pointer leaves and re-enters the tile, so that corona-win (whose wl_pointer may be younger than the last enter) gets an enter before the first wheel event
setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 < /dev/null & HOLD=$!
trap 'kill $HOLD 2>/dev/null' EXIT
sleep 1; "$INJ" move 3 3 >/dev/null 2>&1; sleep 0.5; "$INJ" move $((INJECT_W / 2)) 500 >/dev/null 2>&1; sleep 0.5
say() { echo "[$(date +%T)] $*" | tee -a "$out" >&2; }
keys() { python3 - "$1" <<'PY'
import sys
m={**{c:n for c,n in zip("qwertyuiop",range(16,26))},**{c:n for c,n in zip("asdfghjkl",range(30,39))},**{c:n for c,n in zip("zxcvbnm",range(44,51))},**{c:n for c,n in zip("1234567890",range(2,12))},'.':52,'/':53,'-':12}
t=[]
for c in sys.argv[1]:
    if c==':': t+=['+42','39','-42']
    else: t.append(str(m[c]))
print(' '.join(t))
PY
}
goto() { "$INJ" click $((INJECT_W / 2)) 38 >/dev/null 2>&1; sleep 0.8; "$INJ" key +125 38 -125 >/dev/null 2>&1; sleep 0.5; "$INJ" key $(keys "http://10.0.2.2:8099/$1") 28 >/dev/null 2>&1; sleep 4; }
cpu() { for p in "$@"; do awk '{print $14+$15}' /proc/$p/stat 2>/dev/null || echo 0; done | tr '\n' ' '; }
pids() { QP=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -1); CW=$(pgrep -x corona-win | head -1); HP=$(cat ~/.cache/corona-nocopy/hypr.pid); }
steady_phase() { for i in 1 2 3 4 5; do "$INJ" scroll $((INJECT_W / 2)) 500 -12 120 16 >/dev/null 2>&1; sleep 0.3; "$INJ" scroll $((INJECT_W / 2)) 500 12 120 16 >/dev/null 2>&1; sleep 0.3; done; }
phase() {      # phase NAME SECONDS COMMAND...: runs the command, reports CPU (percent of one core) of qemu, corona-win, Hyprland, and the probe lines it produced
  local name=$1 secs=$2; shift 2; pids; local a b; a=$(cpu $QP $CW $HP); local off0; off0=$(stat -c %s $WL); local t0=$(date +%s.%N)
  "$@"; local el; el=$(echo "$(date +%s.%N) - $t0" | bc); b=$(cpu $QP $CW $HP)
  echo "  $name: CPU of one core over ${el%.*} s (qemu with Reims window, corona-win, nested Hyprland): $(paste -d' ' <(echo $a | tr ' ' '\n') <(echo $b | tr ' ' '\n') | awk -v e=$el '{printf "%.0f%% ", ($2-$1)/100/e*100}')" | tee -a "$out" >&2
  tail -c +$((off0 + 1)) $WL > $SP/phase.log
  python3 - $SP/phase.log <<'PY' | tee -a "$out" >&2
import sys,re
t=open(sys.argv[1]).read().splitlines()
s=sorted(float(m.group(1)) for l in t for m in [re.search(r"probe-sample .* ([0-9.]+) ms",l)] if m)
if s: print("    input -> first changed picture: n=%d  p50 %.0f ms  p95 %.0f ms  min %.0f  max %.0f" % (len(s), s[len(s)//2], s[min(len(s)-1,int(len(s)*.95))], s[0], s[-1]))
else: print("    input -> first changed picture: NO SAMPLES")
sh=[float(m.group(1)) for l in t for m in [re.search(r"ring shows ([0-9.]+)/s, of them with a different picture ([0-9.]+)/s",l)] if m]
ch=[float(m.group(2)) for l in t for m in [re.search(r"ring shows ([0-9.]+)/s, of them with a different picture ([0-9.]+)/s",l)] if m]
if ch: ch.sort(); print("    ring: pictures that differ per second, median %.1f, max %.1f (2 s samples: %d)" % (ch[len(ch)//2], ch[-1], len(ch)))
gp=[tuple(float(x) for x in m.groups()) for l in t for m in [re.search(r"gaps between different pictures: p50 ([0-9.]+) ms p95 ([0-9.]+) ms longest ([0-9.]+) ms",l)] if m]
if gp: print("    gaps between different pictures (per 2 s): median of p50 %.1f ms, worst p95 %.1f ms, longest of all %.1f ms (2 s samples: %d)" % (sorted(g[0] for g in gp)[len(gp)//2], max(g[1] for g in gp), max(g[2] for g in gp), len(gp)))
fr=[float(m.group(1)) for l in t for m in [re.search(r"stats id=\d+ received ([0-9.]+) fps",l)] if m]
if fr: fr.sort(); print("    frames route: frames received per second, median %.1f, max %.1f (2 s samples: %d)" % (fr[len(fr)//2], fr[-1], len(fr)))
PY
}
type_phase() { for i in $(seq 1 24); do "$INJ" key $(keys $(echo abcdefghijklmnopqrstuvwxyz | cut -c$i)) >/dev/null 2>&1; sleep 0.45; done; }
scroll_phase() { for i in $(seq 1 6); do "$INJ" scroll $((INJECT_W / 2)) 500 -25 15 16 >/dev/null 2>&1; sleep 1.6; "$INJ" scroll $((INJECT_W / 2)) 500 25 15 16 >/dev/null 2>&1; sleep 1.6; done; }
watch_phase() { sleep $1; }
run_route() {
  say "=== route: $1 ==="
  goto full.html; sleep 3; phase "every pixel changing (full.html), 20 s" 20 watch_phase 20
  goto small.html; sleep 3; phase "a 300x300 square changing (small.html), 20 s" 20 watch_phase 20
  "$INJ" click $((INJECT_W / 2)) 38 >/dev/null 2>&1; sleep 0.8; "$INJ" key +125 38 -125 >/dev/null 2>&1; sleep 0.4
  phase "typing in the address bar (24 keys, 450 ms apart)" 0 type_phase
  "$INJ" key 1 >/dev/null 2>&1
  goto scroll.html; sleep 2; phase "scrolling a text page (15 events, 16 ms apart, 12 bursts)" 0 scroll_phase
  phase "steady scrolling (120 wheel events 16 ms apart, 5 times each way)" 0 steady_phase
}
say "measure GH-11 $(date +%F), nested Hyprland, probe on; scale 2 3024x1964@120"
if [ $which != old ]; then rm -f $OFF; sleep 6; run_route "no-copy (new)"; fi
if [ $which != new ]; then touch $OFF; sleep 8; run_route "frames (old)"; rm -f $OFF; fi
