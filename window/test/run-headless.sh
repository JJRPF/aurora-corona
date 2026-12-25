#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Scenario test of corona-win against the fake guest, in its own headless Hyprland (virtual 1920x1080 monitor, own runtime
# dir, the user's tiling settings from hyprland-test.lua: it cannot see or touch a real session). Prints PASS/FAIL lines.
# usage: run-headless.sh OUTDIR        needs: Hyprland hyprctl grim, make -C window/host
set -u
here=$(cd "$(dirname "$0")" && pwd); host="$here/../host"; out=${1:?outdir}; mkdir -p "$out"; fails=0
rt=$(mktemp -d /tmp/corona-hl.XXXXXX); chmod 700 "$rt"
export XDG_RUNTIME_DIR="$rt" AQ_BACKENDS=headless LIBSEAT_BACKEND=noop; unset HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY
# Hyprland gets KILL: its own shutdown crashes in aquamarine in a nested headless session (one crash notice each time).
pids=""; hypr=""; cleanup() { for p in $pids; do kill "$p" 2>/dev/null; done; sleep 0.5; [ -n "$hypr" ] && kill -KILL "$hypr" 2>/dev/null; sleep 0.5; rm -rf "$rt"; }; trap cleanup EXIT
Hyprland --config "$here/hyprland-test.lua" >"$out/hyprland.log" 2>&1 & hypr=$!
for i in $(seq 100); do ls "$rt" | grep -q '^wayland-[0-9]*$' && break; sleep 0.2; done
export WAYLAND_DISPLAY=$(ls "$rt" | grep '^wayland-[0-9]*$' | head -1); export HYPRLAND_INSTANCE_SIGNATURE=$(ls "$rt/hypr" | head -1)
for i in $(seq 100); do [ -S "$rt/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock" ] && break; sleep 0.2; done
hyprctl output create headless >/dev/null 2>&1; sleep 1
"$host/inject" key hold >/dev/null 2>&1 & pids="$pids $!"; sleep 0.5
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }
sizes() { hyprctl clients -j | python3 -c "import json,sys;print(' '.join('%dx%d'%tuple(w['size']) for w in sorted(json.load(sys.stdin),key=lambda w:w['at'][0])))"; }
ncl() { hyprctl clients -j | python3 -c "import json,sys;print(len(json.load(sys.stdin)))"; }
shot() { grim -o HEADLESS-1 "$out/$1.png"; }
: > "$out/corona-win.log"
runwin() { "$host/corona-win" 7099 2>>"$out/corona-win.log" & cpid=$!; pids="$pids $cpid"; sleep 0.5; }
mkdir -p "$out"

echo "== 1 two windows tile, resize reaches the guest, minimum size learned"
runwin; "$host/fake-guest" port=7099 secs=22 n=2 fps=15 2>"$out/fake-guest-1.log" & g=$!; sleep 3; shot s1-two-tiled
check "two guest windows become two tiles of 941x1056" '[ "$(sizes)" = "941x1056 941x1056" ]'
hyprctl dispatch "hl.dsp.window.resize({ x = 200, y = 0, relative = true })" >/dev/null 2>&1; sleep 2; shot s1-resized
check "the guest was configured to the new size" 'grep -q "configure id=1 1141x1056" "$out/fake-guest-1.log"'
check "the host learned what the guest really has" 'grep -q "geom id=1 guest has 1141x1056" "$out/corona-win.log"'
hyprctl dispatch "hl.dsp.window.resize({ x = 800, y = 0, relative = true })" >/dev/null 2>&1; sleep 2; shot s1-min
check "window 2 refused below 400x300 and the host learned it" 'grep -q "id=2 learned min size 400x300" "$out/corona-win.log"'

echo "== 2 input: pointer, click, scroll, keys with the true evdev codes, focus"
"$host/inject" move 300 300 && "$host/inject" scroll 400 400 2; "$host/inject" click 400 400; sleep 0.5
"$host/inject" key 35 23 m4 46 m0; sleep 1; shot s2-input
check "pointer click arrived with window coordinates" 'grep -q "fake-guest: click id=1" "$out/fake-guest-1.log"'
check "scroll arrived" 'grep -q "fake-guest: scroll id=" "$out/fake-guest-1.log"'
check "key h (35) arrived" 'grep -q "key id=1 code=35 down" "$out/fake-guest-1.log"'
check "ctrl+c arrived with the ctrl modifier (mods=4)" 'grep -q "code=46 down mods=4" "$out/fake-guest-1.log"'
check "keyboard focus reached the guest" 'grep -q "host focus id=1 1" "$out/fake-guest-1.log"'

echo "== 3 popup as xdg_popup, dismissed from both sides"
"$host/inject" move 480 450; "$host/inject" click 480 450; sleep 0.7
check "a click in the window opens the guest's popup as an xdg_popup" 'grep -q "popup placed" "$out/corona-win.log"'
foot -T otherclient sleep 15 >/dev/null 2>&1 & fpid=$!; pids="$pids $fpid"; sleep 1.2
fc=$(hyprctl clients -j | python3 -c "import json,sys;w=[w for w in json.load(sys.stdin) if w['class']=='foot'][0];print(w['at'][0]+w['size'][0]//2, w['at'][1]+w['size'][1]//2)")
"$host/inject" move $fc; "$host/inject" click $fc; sleep 0.5
check "a click in another client dismisses the popup (compositor side), the guest is told" 'grep -q "popup dismissed by compositor" "$out/corona-win.log"'
kill $fpid 2>/dev/null; wait $g 2>/dev/null

echo "== 4 close from the host side"
"$host/fake-guest" port=7099 secs=20 n=1 fps=15 2>"$out/fake-guest-2.log" & g=$!; sleep 3
hyprctl dispatch "hl.dsp.window.close()" >/dev/null 2>&1; sleep 2
check "compositor close request reached the guest, window removed" 'grep -q "close requested by compositor" "$out/corona-win.log" && [ "$(ncl)" = 0 ]'
wait $g 2>/dev/null

echo "== 5 the guest vanishes mid-frame, then a new guest connects"
"$host/fake-guest" port=7099 secs=8 n=1 fps=15 mode=die 2>"$out/fake-guest-3.log" & g=$!; sleep 6.5
hyprctl clients -j | python3 -c "import json,sys;[print(\"   left:\",w[\"class\"],w[\"title\"],w[\"size\"]) for w in json.load(sys.stdin)]"
echo "   after the guest died: host alive=$(kill -0 $cpid 2>/dev/null && echo yes || echo no), windows=$(ncl)"
check "host survives the guest dying (still running, no windows left)" 'kill -0 $cpid && [ "$(ncl)" = 0 ]'
"$host/fake-guest" port=7099 secs=8 n=1 fps=15 2>"$out/fake-guest-4.log" & g=$!; sleep 3
check "a new guest gets its window again" '[ "$(ncl)" = 1 ]'; shot s5-reconnected; wait $g 2>/dev/null

echo "== 6 clip versus scale (CORONA_FIT)"
kill $cpid 2>/dev/null; sleep 1; CORONA_FIT=scale runwin; "$host/fake-guest" port=7099 secs=8 n=1 fps=15 size=500x400 2>"$out/fake-guest-5.log" & g=$!; sleep 3; shot s6-scale
kill $cpid 2>/dev/null; sleep 1; runwin; "$host/fake-guest" port=7099 secs=8 n=1 fps=15 size=500x400 2>"$out/fake-guest-6.log" & g=$!; sleep 3; shot s6-clip; wait $g 2>/dev/null
grep -h "stats id=1 " "$out/corona-win.log" | tail -n 3
echo "== 7 guest clock 7.5 s ahead: the ping must bring delivery latency back to real milliseconds"
kill $cpid 2>/dev/null; sleep 1; runwin; "$host/fake-guest" port=7099 secs=9 n=1 fps=15 clockoff=7.5 2>"$out/fake-guest-7.log" & g=$!; sleep 7; wait $g 2>/dev/null
echo "   $(grep 'clock connection' "$out/corona-win.log" | tail -n 1)"
check "clock offset found (7.5 s) from the ping" 'grep "clock connection" "$out/corona-win.log" | tail -n 1 | grep -q "= 7\.[45][0-9]* s"'
check "delivery latency under 50 ms once the offset is known" 'grep "stats id=1 " "$out/corona-win.log" | tail -n 1 | sed "s/.*delivery avg \([0-9.-]*\) ms.*/\1/" | python3 -c "import sys;sys.exit(0 if abs(float(sys.stdin.read()))<50 else 1)"'
echo "failures: $fails"; exit $fails
