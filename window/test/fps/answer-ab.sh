#!/bin/bash
# answer-ab.sh: per arm (off, late, show) 3 sessions: leg full.html (presents/s, GPU ms) + a tear.html run with 40 screenshots. REIMS_ANSWER_EARLY=<arm>. Input attachments path.
cd "$(dirname "$0")/../../.."; B=~/.local/share/corona-reims-fps-out; HZ=${HZ:-144}
for n in 1 2 3; do for arm in off late show; do
  O=$B/aa-$HZ-$arm-$n; rm -rf $O
  REIMS_ANSWER_EARLY=$arm FPS_HL_MODE=3840x2160@$HZ M2V_NO_FEEDBACK_LOOP=1 FPS_VM_FREE=1 LEGS="1512x982 1512x982" window/test/fps/fps-expA.sh $O > $O.log 2>&1
  T=$B/at-$HZ-$arm-$n; rm -rf $T; mkdir -p $T
  (REIMS_ANSWER_EARLY=$arm FPS_HL_MODE=3840x2160@$HZ M2V_NO_FEEDBACK_LOOP=1 FPS_VM_FREE=1 PAGE=tear.html FPS_HOLD=1 LEGS="1512x982" window/test/fps/fps-expA.sh $T > $T.log 2>&1 < /dev/null &)
  for i in $(seq 70); do grep -q holding $T.log 2>/dev/null && break; sleep 5; done
  . ~/.cache/corona-nocopy/env; export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
  sleep 10; for i in $(seq 40); do grim -s 0.2 -t ppm -o HEADLESS-1 $T/s$i.ppm; sleep 0.3; done
  python3 window/test/fps/tear-check.py $T/s*.ppm > $T/tear.txt; touch $T/continue
  for i in $(seq 60); do grep -q "done:" $T.log && break; sleep 5; done; pkill -f repserver
done; done
