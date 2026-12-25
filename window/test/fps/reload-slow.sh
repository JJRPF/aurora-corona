#!/bin/bash
# reload-slow.sh: sessions (input attachments, full.html) until one is slow (page rAF median < 60 over 20 s); then Cmd+R and again 20 s; then a window resize; prints rAF per phase. Out: ~/.local/share/corona-reims-fps-out/rl-N
cd "$(dirname "$0")/../../.."; B=~/.local/share/corona-reims-fps-out
med() { tail -n 20 $1 | sed 's/.*fps=\([0-9.]*\).*/\1/' | sort -n | awk '{a[NR]=$1} END{print a[int(NR/2)+1]}'; }
for n in 1 2 3 4 5 6; do O=$B/rl-$n; rm -rf $O
  (M2V_NO_FEEDBACK_LOOP=1 FPS_HOLD=1 FPS_VM_FREE=1 LEGS="1512x982" window/test/fps/fps-expA.sh $O > $O.log 2>&1 < /dev/null &)
  for i in $(seq 70); do grep -q holding $O.log 2>/dev/null && break; sleep 5; done
  . ~/.cache/corona-nocopy/env; export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE INJECT_W=1200 INJECT_H=700
  sleep 30; a=$(med $O/rep.log); echo "session $n: rAF before $a"
  if awk -v a=$a 'BEGIN{exit !(a<60)}'; then
    window/host/inject move 500 300; window/host/inject key +125 19 -125; sleep 30; echo "  after Cmd+R: $(med $O/rep.log)"
    window/host/inject key +125 19 -125; sleep 30; echo "  after 2nd Cmd+R: $(med $O/rep.log)"
    touch $O/continue; for i in $(seq 60); do grep -q "done:" $O.log && break; sleep 5; done; pkill -f repserver; break
  fi
  touch $O/continue; for i in $(seq 60); do grep -q "done:" $O.log && break; sleep 5; done; pkill -f repserver
done
