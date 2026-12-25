#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# note: the runtime dir must be short: unix socket paths are limited to 107 bytes (a long path made Hyprland hang before)
# hl.sh start|stop|env : a long-lived headless Hyprland (Omarchy tiling config, isolated runtime dir) plus corona-win.
# `eval "$(hl.sh env)"` gives a shell WAYLAND_DISPLAY/HYPRLAND_INSTANCE_SIGNATURE/XDG_RUNTIME_DIR for grim/hyprctl/inject.
here=$(cd "$(dirname "$0")" && pwd); S=$HOME/.cache/corona-hl; host="$here/../host"
case $1 in
start) mkdir -p $S; rt=$(mktemp -d /tmp/corona-hl.XXXXXX); chmod 700 $rt
  ( export XDG_RUNTIME_DIR=$rt AQ_BACKENDS=headless LIBSEAT_BACKEND=noop; unset WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
    Hyprland --config "$here/hyprland-test.lua" >$rt/hyprland.out 2>&1 </dev/null & echo $! > $S/hypr.pid
    for i in $(seq 50); do ls $rt | grep -q '^wayland-[0-9]*$' && break; sleep 0.2; done
    export WAYLAND_DISPLAY=$(ls $rt | grep '^wayland-[0-9]*$' | head -1) HYPRLAND_INSTANCE_SIGNATURE=$(ls $rt/hypr | head -1)
    for i in $(seq 100); do [ -S $rt/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock ] && break; sleep 0.2; done
    hyprctl output create headless >/dev/null 2>&1; sleep 1
    # HL_MODE=3024x1964@120 HL_SCALE=2 gives the user's real laptop screen (default: 1920x1080 at scale 1)
    [ -n "$HL_SCALE" ] && { hyprctl eval "hl.monitor({output=\"HEADLESS-1\", mode=\"${HL_MODE:-1920x1080@60}\", position=\"0x0\", scale=$HL_SCALE})" >/dev/null 2>&1; sleep 1; }
    echo "export XDG_RUNTIME_DIR=$rt WAYLAND_DISPLAY=$WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE=$HYPRLAND_INSTANCE_SIGNATURE" > $S/env
    setsid nohup "$host/inject" key hold >/dev/null 2>&1 & echo $! > $S/kbd.pid; sleep 0.5; setsid nohup "$host/inject" pointer hold 0 0 >/dev/null 2>&1 & echo $! > $S/ptr.pid; sleep 0.3   # a keyboard on the seat, or Hyprland gives no keyboard focus
    setsid nohup "$host/corona-win" ${PORT:-7077} >$S/corona-win.log 2>&1 & echo $! > $S/win.pid ); echo started;;
# KILL, not TERM: Hyprland's own shutdown crashes in aquamarine (CDRMBackend teardown) in a nested headless session, one crash notice each time.
stop) for f in win kbd ptr; do [ -f $S/$f.pid ] && kill $(cat $S/$f.pid) 2>/dev/null; done; sleep 0.5
  h=$(cat $S/hypr.pid 2>/dev/null); [ -n "$h" ] && grep -qz hyprland-test.lua /proc/$h/cmdline 2>/dev/null && kill -KILL $h; sleep 0.5; rm -rf $S /tmp/corona-hl.*; echo stopped;;
env) cat $S/env;;
esac
