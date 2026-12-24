#!/bin/sh
# Starts a headless Hyprland (virtual 1920x1080 monitor, own runtime dir: it cannot see or touch the real session),
# runs corona-win and the fake guest in it, resizes through Hyprland's own tiling, screenshots, checks the log.
# usage: run-headless.sh OUTDIR [SECONDS]     needs: Hyprland hyprctl grim, window/host built (make -C window/host)
set -u
here=$(cd "$(dirname "$0")" && pwd); host="$here/../host"; out=${1:?outdir}; secs=${2:-12}
mkdir -p "$out"; rt=$(mktemp -d /tmp/corona-hl.XXXXXX); chmod 700 "$rt"
export XDG_RUNTIME_DIR="$rt" AQ_BACKENDS=headless LIBSEAT_BACKEND=noop
unset HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY
cleanup() { for p in $gpid $cpid $hpid; do kill "$p" 2>/dev/null; done; sleep 1; rm -rf "$rt"; }
Hyprland --config "$here/hyprland-test.lua" >"$out/hyprland.log" 2>&1 & hpid=$!
gpid=; cpid=; trap cleanup EXIT
i=0; while [ -z "$(ls "$rt" | grep ^wayland-[0-9]*$)" ] && [ $i -lt 100 ]; do sleep 0.2; i=$((i+1)); done
[ -n "$(ls "$rt" | grep ^wayland-[0-9]*$)" ] || { echo "Hyprland did not come up"; tail -5 "$out/hyprland.log"; exit 1; }
export WAYLAND_DISPLAY=$(ls "$rt" | grep "^wayland-[0-9]*$" | head -1)
sig=$(ls "$rt/hypr" | head -1); export HYPRLAND_INSTANCE_SIGNATURE=$sig
hyprctl output create headless >/dev/null 2>&1; sleep 1
echo "monitors: $(hyprctl monitors -j | python3 -c "import json,sys;print([(m[\"name\"],m[\"width\"],m[\"height\"],m[\"scale\"]) for m in json.load(sys.stdin)])")"
echo "config errors: $(hyprctl configerrors | head -3)"
"$host/corona-win" 7077 2>"$out/corona-win.log" & cpid=$!
sleep 0.5; "$host/fake-guest" 7077 "$secs" 2 2>"$out/fake-guest.log" & gpid=$!
sleep 3
hyprctl clients -j >"$out/clients-1.json"; grim -o HEADLESS-1 "$out/shot-1-two-tiled.png"
# ask Hyprland to resize the first window (dwindle split ratio), as a user dragging the border would
hyprctl dispatch "hl.dsp.window.resize({ x = 200, y = 0, relative = true })" >"$out/dispatch.log" 2>&1
sleep 2; hyprctl clients -j >"$out/clients-2.json"; grim -o HEADLESS-1 "$out/shot-2-resized.png"
# push the split far: window two has a minimum of 400x300, the compositor must stop there and the guest keep it
hyprctl dispatch "hl.dsp.window.resize({ x = 800, y = 0, relative = true })" >>"$out/dispatch.log" 2>&1
sleep 2; hyprctl clients -j >"$out/clients-2b.json"; grim -o HEADLESS-1 "$out/shot-2b-min-size.png"
sleep $((secs - 9 > 1 ? secs - 7 : 1))
hyprctl clients -j >"$out/clients-3.json"; grim -o HEADLESS-1 "$out/shot-3-one-removed.png"
wait $gpid 2>/dev/null
echo "--- corona-win.log"; cat "$out/corona-win.log"; echo "--- fake-guest.log"; cat "$out/fake-guest.log" | tail -20
