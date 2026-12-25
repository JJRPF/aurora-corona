#!/bin/bash
# Experiment A (GH-11 60 fps): where does a full.html frame's GPU time go, as a function of the guest display's size, with the tile fixed?
# Needs the macos-nocopy VM: run it ONLY when the VM is free (FPS_VM_FREE=1 is the sign you were told so). About 20 minutes with a started VM (+1 min cold start).
#   FPS_VM_FREE=1 window/test/fps/fps-expA.sh [OUTDIR]        legs: 4 display sizes, same tile (1176x676 points), full.html; then a host-side clock/power note
# What it does: nested headless Hyprland at 3840x2160@144 scale 1.5 (so the VM's hidden window, and with it the guest's mode list, is as large as it gets),
# VM started with REIMS_VGPU_TRACE, the nested monitor then set to 1200x700 scale 1 (the tile is 1176x676 points whatever the guest display),
# per leg: CORONA_DISPLAY=<points>@2, corona open Safari nocopy=on, full.html, 6 s settle, 16 s measured (Reims pacing line twice 10 s apart by QMP,
# the host's GPU runtime-active counter and CPU clocks before/after). Then fps-summary.py slices the one trace per leg and prints the table.
# Clean stop at the end (and on Ctrl-C): corona open, the VM (scripts/corona stop), the nested session, our helper processes (by pid).
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd); OUT=${1:-$ROOT/window/test/evidence/fps/expA-$(date +%Y%m%d-%H%M)}
[ "${FPS_VM_FREE:-}" = 1 ] || { echo "refusing: the VM belongs to the user until the Desk says it is free (FPS_VM_FREE=1)"; exit 1; }
avail() { free -m | awk '/^Mem:/{print $7}'; }
[ "$(avail)" -ge 9500 ] || { echo "refusing: $(avail) MB available, need 9500 (nocopy VM needs 9000)"; exit 1; }
pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && [ "${FPS_FORCE:-}" != 1 ] && { echo "refusing: a corona session is running (the user's?)"; exit 1; }
mkdir -p "$OUT"; SP=$OUT/pids; mkdir -p $SP; exec > >(tee -a "$OUT/log.txt") 2>&1
LEGS=${LEGS:-"1512x982 1264x708 1896x1062 2528x1416 1512x982:timed"}      # points at scale 2 (these are modes the 4K scale 1.5 session offers); px = 2 x
PAGE=${PAGE:-full.html}
say() { echo "[$(date +%T)] $*"; }
cleanup() { say "clean stop"; [ -f $SP/sampler.pid ] && kill $(cat $SP/sampler.pid) 2>/dev/null; for f in corona hold kbd http scroll; do [ -f $SP/$f.pid ] && kill $(cat $SP/$f.pid) 2>/dev/null; done; sleep 3
  (cd $ROOT && ./scripts/corona stop >/dev/null 2>&1; window/test/nocopy-hl.sh stop >/dev/null 2>&1); sleep 2; say "stopped"; }
trap 'cleanup; exit 130' INT TERM
cd $ROOT
# --- the nested session at 4K scale 1.5, VM with the trace
HL_MODE=${FPS_HL_MODE:-3840x2160@144} HL_SCALE=${FPS_HL_SCALE:-1.5} window/test/nocopy-hl.sh start || exit 1
. ~/.cache/corona-nocopy/env; export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null
(setsid window/test/fps/host-sampler.sh $OUT/host.csv >/dev/null 2>&1 & echo $! > $SP/sampler.pid)
(setsid python3 window/test/fps/repserver.py 8099 $OUT/rep.log >/dev/null 2>&1 & echo $! > $SP/http.pid)
export REIMS_VGPU_TRACE=$OUT/trace M2V_PASS_TIMES=$OUT/passes.txt CORONA_NOCOPY_QEMU=${CORONA_NOCOPY_QEMU:-$(cat $HOME/.local/share/corona-reims-fps-out/qemu-path.txt)}
note() { echo "## $*" >> $OUT/host-notes.txt; }
note "platform profile: $(cat /sys/class/platform-profile/*/profile 2>/dev/null | tr '\n' ' ') (choices: $(cat /sys/class/platform-profile/*/choices 2>/dev/null | tr '\n' ' '))"
note "gpu: $(grep OF_COMPATIBLE_0 /sys/class/drm/card0/device/uevent) (no frequency file in sysfs; runtime_active_time is read before and after each leg)"
gpu_active() { cat /sys/devices/platform/soc/406400000.gpu/power/runtime_active_time 2>/dev/null || echo 0; }
cpu_mhz() { awk '{s+=$1;n++} END{printf "%d", s/n/1000}' /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; }
first=1; : > $OUT/legs.tsv
for leg in $LEGS; do
  d=${leg%:*}; mode=${leg#*:}; [ "$leg" = "$d" ] && mode=plain; timed=0; [ $mode = timed ] && timed=1; rm -f $OUT/passes.txt.skip $OUT/passes.txt.preempt; [ $mode = skip ] && touch $OUT/passes.txt.skip; [ $mode = preempt ] && touch $OUT/passes.txt.preempt
  CD="CORONA_DISPLAY=$d@2"; W=${d%x*}; H=${d#*x}; [ "$d" = auto ] && { CD=; W=0; H=0; }; say "leg $d points @2 = $((W*2))x$((H*2)) px"
  if [ ${opened:-0} = 0 ]; then
  (env $CD CORONA_PROBE=1 setsid ./scripts/corona open Safari nocopy=on > $OUT/open-$d.log 2>&1 < /dev/null & echo $! > $SP/corona.pid)
  until grep -q "is on the screen\|not starting\|ERROR" $OUT/open-$d.log; do sleep 1; done
  grep -q "is on the screen" $OUT/open-$d.log || { say "corona open failed: $(tail -2 $OUT/open-$d.log)"; cleanup; exit 1; }
  if [ $first = 1 ]; then   # the VM is up with the big Reims window: now the tile gets its fixed small size
    # FPS_KEEP_MONITOR=1: the monitor stays as the user's screen (FPS_HL_MODE + FPS_HL_SCALE): shrinking it after the start shrank the guest's mode list and the guest fell to scale 1 (NOCOPY.md 17.11)
    [ -z "${FPS_KEEP_MONITOR:-}" ] && hyprctl eval 'hl.monitor({output="HEADLESS-1", mode="1200x700@144", position="0x0", scale=1})' >/dev/null; sleep 4; first=0
    # Ensure mapped tile(s) sit on HEADLESS-1 rather than a 0x0 placeholder monitor.
    hl_ws=$(hyprctl monitors -j | python3 -c "import json,sys; ms=json.load(sys.stdin); m=next((x for x in ms if x.get('name')=='HEADLESS-1'),None); print(m['activeWorkspace']['id'] if m else '')" 2>/dev/null)
    if [ -n "$hl_ws" ]; then
      for addr in $(hyprctl clients -j | python3 -c "import json,sys; print('\n'.join(c['address'] for c in json.load(sys.stdin) if c.get('mapped') and not c.get('workspace',{}).get('name','').startswith('special:') and not c.get('class','').startswith('reims')))" 2>/dev/null); do
        hyprctl dispatch "hl.dsp.window.move({ workspace = '$hl_ws', window = 'address:$addr' })" >/dev/null 2>&1 || true
      done
      hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true
      sleep 0.5
    fi
    window/host/inject pointer hold 0 0 >/dev/null 2>&1 & echo $! > $SP/hold.pid; sleep 1
  fi
  export INJECT_W=${FPS_PTS_W:-1200} INJECT_H=${FPS_PTS_H:-700}; INJ=window/host/inject
  eval "$(sed -n '16,26p' window/test/nocopy-measure.sh)"; out=$OUT/keys.log
  # one tile only: close every window but the leftmost (click into it, Cmd+W), the page then goes to the one left
  for try in 1 2 3 4; do
    victim=$(hyprctl clients -j | python3 -c "
import json,sys
w=[c for c in json.load(sys.stdin) if c['mapped'] and c['workspace'].get('id',-1)>0 and c['size'][0]>200]
w.sort(key=lambda c:c['at'][0])
print('%d %d'%(w[-1]['at'][0]+w[-1]['size'][0]//2, w[-1]['at'][1]+60) if len(w)>1 else '')")
    [ -n "$victim" ] || break
    say "closing the extra window at $victim"; $INJ click $victim >/dev/null 2>&1; sleep 0.7; $INJ key +125 17 -125 >/dev/null 2>&1; sleep 2
  done
  hyprctl clients -j | python3 -c "
import json,sys
for c in json.load(sys.stdin):
    if c['mapped']: print('window', c['class'], c['at'], c['size'], c['workspace'].get('id'))" >> $OUT/windows.txt
  # one Safari window on the page, by AppleScript (the keys of goto were unreliable with restored windows); keys only as the fallback
  as='tell application "Safari"
repeat while (count of windows) > 1
close window 2
end repeat
set URL of document 1 to "http://10.0.2.2:8099/'$PAGE'"
end tell'
  # `open -a Safari URL` over ssh (no Apple Events permission, no typed keys: the fallback that typed the address over a page that already ran made 7 of 14 sessions void, see NOCOPY.md 17.5)
  if [ -z "${FPS_OSASCRIPT:-}" ]; then CORONA_SSH_PORT=2223 scripts/guest.sh ssh "open -a Safari http://10.0.2.2:8099/$PAGE" > $OUT/open-url-$d.log 2>&1; sleep 14
  else
  if CORONA_SSH_PORT=2223 scripts/guest.sh ssh "osascript -e '$(printf %s "$as" | sed "s/'/'\\\\''/g")'" > $OUT/osascript-$d.log 2>&1; then sleep 8; else say "osascript failed ($(head -c 150 $OUT/osascript-$d.log)), typing the address"; $INJ move 5 5; $INJ move 600 400; goto $PAGE; fi; sleep 6
  fi
  opened=1; [ -n "${FPS_HOLD:-}" ] && { say "holding: touch $OUT/continue to go on"; while [ ! -e $OUT/continue ]; do sleep 2; done; }; else sleep 3; fi
  python3 - <<PY >/dev/null 2>&1
import socket,json,time
s=socket.socket(socket.AF_UNIX); s.connect("$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"); f=s.makefile('rw'); f.readline()
def cmd(c):
    f.write(json.dumps(c)+"\n"); f.flush()
    while True:
        l=json.loads(f.readline())
        if 'return' in l or 'error' in l: return l
cmd({"execute":"qmp_capabilities"})
cmd({"execute":"qom-set","arguments":{"path":"/machine/peripheral/gfx","property":"x-write-counts","value":True}})
PY
  rm -f $OUT/passes.txt.on; [ $timed = 1 ] && touch $OUT/passes.txt.on
  if [ "${FPS_SCROLL:-}" = "cont" ]; then $INJ click 600 350 >/dev/null 2>&1; sleep 0.5; (setsid bash -c 'dir=-12; while true; do '"$INJ"' scroll $((INJECT_W/2)) $((INJECT_H/2)) $dir 160 16 >/dev/null 2>&1; [ $dir = -12 ] && dir=12 || dir=-12; done' & echo $! > $SP/scroll.pid)
  elif [ -n "${FPS_SCROLL:-}" ]; then $INJ click 600 350 >/dev/null 2>&1; sleep 0.5; (setsid bash -c 'i=0; k=108; while sleep 0.05; do i=$((i+1)); [ $((i % 120)) = 0 ] && { [ $k = 108 ] && k=103 || k=108; }; '"$INJ"' key $k $k $k >/dev/null 2>&1; done' & echo $! > $SP/scroll.pid); fi
  s=$(date +%s%N); g0=$(gpu_active); sleep 10.5
  python3 - <<PY >/dev/null 2>&1
import socket,json
s=socket.socket(socket.AF_UNIX); s.connect("$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"); f=s.makefile('rw'); f.readline()
def cmd(c):
    f.write(json.dumps(c)+"\n"); f.flush()
    while True:
        l=json.loads(f.readline())
        if 'return' in l or 'error' in l: return l
cmd({"execute":"qmp_capabilities"})
cmd({"execute":"qom-set","arguments":{"path":"/machine/peripheral/gfx","property":"x-write-counts","value":True}})
PY
  sleep 5; e=$(date +%s%N); g1=$(gpu_active)
  pace=$(grep -a "pacing over" ~/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log | tail -1 | cut -c1-400)
  echo "ring: $(grep -a 'ring shows' ~/.cache/corona/win.log | tail -1 | cut -c26-130)" >> $OUT/host-notes.txt
  note "leg $d: gpu runtime_active_time delta $((g1-g0)) us over $(( (e-s)/1000 )) us wall; cpu mhz $(cpu_mhz); guest: $(grep -a 'display:' $OUT/open-$d.log | tail -1)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$d-$PAGE$([ $mode != plain ] && echo -$mode)" $((W*2)) $((H*2)) "$s" "$e" "$pace" >> $OUT/legs.tsv
  [ -n "${FPS_SHOT:-}" ] && grim -s 0.25 -o HEADLESS-1 $OUT/leg-$d.png 2>/dev/null  # a screenshot (wlr-screencopy) of the nested output locks the guest page at 30 fps until Safari restarts (NOCOPY.md 17.3): off unless FPS_SHOT=1
done
cp ~/.cache/corona/win.log "$OUT/win.log" 2>/dev/null || true
cleanup
python3 window/test/fps/fps-summary.py $OUT | tee $OUT/summary.txt
xz -9 -T2 $OUT/trace 2>/dev/null; say "done: $OUT"
