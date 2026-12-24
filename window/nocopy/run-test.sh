#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# run-test.sh basic|resize|churn|die|stall|full OUTDIR: one scenario in GH-11's own nested Hyprland (window/test/nocopy-hl.sh start first).
# Stops only the pids it started.
here=$(cd "$(dirname "$0")" && pwd); . ~/.cache/corona-nocopy/env; export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
sc=$1; out=${2:-/tmp}; S=/tmp/cnc-$$.sock; mkdir -p "$out"; PA="--windows 3 --fps 60"; secs=14
clients() { hyprctl clients -j > "$out/$sc-clients-$1.json"; grim -t ppm -o HEADLESS-1 "$out/$sc-$1.ppm"; python3 "$here/check-shot.py" "$out/$sc-$1.ppm" "$out/$sc-clients-$1.json" | tee -a "$out/$sc.txt"; }
: > "$out/$sc.txt"
case $sc in plane*) PA="--windows 3 --fps 60 --plane"; CA="--plane --windows 3";; animate) PA="$PA --animate";; churn) PA="--windows 4 --fps 60 --churn";; full) PA="--windows 3 --fps 60";; esac
"$here/nocopy-producer" --sock $S --seconds $secs $PA > "$out/$sc-producer.log" 2>&1 & PP=$!; sleep 2
"$here/nocopy-win" --sock $S $CA --seconds $((secs-2)) > "$out/$sc-consumer.log" 2>&1 & CP=$!; sleep 2.5
clients 1
case $sc in
 resize|plane-resize) hyprctl dispatch "hl.dsp.window.resize({ x = 200, y = 0, relative = true })" >/dev/null 2>&1; sleep 1.5; clients 2
         hyprctl dispatch "hl.dsp.window.resize({ x = -300, y = 0, relative = true })" >/dev/null 2>&1; sleep 1.5; clients 3;;
 churn)  sleep 2; clients 2; sleep 2; clients 3;;
 animate) sleep 1.5; clients 2;;
 die|plane-die) kill -9 $CP; echo "consumer killed" | tee -a "$out/$sc.txt"; sleep 2
         "$here/nocopy-win" --sock $S $CA --seconds 5 > "$out/$sc-consumer2.log" 2>&1 & CP=$!; sleep 3; clients 2;;
 stall|plane-stall) kill -STOP $CP; echo "consumer stopped (SIGSTOP)" | tee -a "$out/$sc.txt"; sleep 2.5; kill -CONT $CP; sleep 2; clients 2;;
esac
wait $PP; kill $CP 2>/dev/null; wait $CP 2>/dev/null
for f in producer consumer; do tail -n 2 "$out/$sc-$f.log"; done | tee -a "$out/$sc.txt"
