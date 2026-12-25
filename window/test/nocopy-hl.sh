#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# nocopy-hl.sh start|stop|env: GH-11's own nested headless Hyprland, its own state dir (~/.cache/corona-nocopy) so it never
# touches hl.sh's session. No corona-win is started: the test starts what it needs. Stops only the pids it started.
here=$(cd "$(dirname "$0")" && pwd); S=$HOME/.cache/corona-nocopy
case $1 in
start) mkdir -p $S; rt=$(mktemp -d /tmp/cnc-hl.XXXXXX); chmod 700 $rt
  ( export XDG_RUNTIME_DIR=$rt AQ_BACKENDS=headless LIBSEAT_BACKEND=noop; unset WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
    Hyprland --config "$here/hyprland-test.lua" >$rt/hyprland.out 2>&1 </dev/null & echo $! > $S/hypr.pid
    for i in $(seq 50); do ls $rt | grep -q '^wayland-[0-9]*$' && break; sleep 0.2; done
    export WAYLAND_DISPLAY=$(ls $rt | grep '^wayland-[0-9]*$' | head -1) HYPRLAND_INSTANCE_SIGNATURE=$(ls $rt/hypr | head -1)
    for i in $(seq 100); do [ -S $rt/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock ] && break; sleep 0.2; done
    hyprctl output create headless >/dev/null 2>&1; sleep 1
    [ -n "$HL_SCALE" ] && { hyprctl eval "hl.monitor({output=\"HEADLESS-1\", mode=\"${HL_MODE:-1920x1080@60}\", position=\"0x0\", scale=$HL_SCALE})" >/dev/null 2>&1; sleep 1; }
    echo "export XDG_RUNTIME_DIR=$rt WAYLAND_DISPLAY=$WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE=$HYPRLAND_INSTANCE_SIGNATURE" > $S/env )
  echo started;;
# KILL, not TERM: Hyprland's own shutdown crashes in aquamarine (CDRMBackend teardown) in a nested headless session, one crash notice each time.
stop) h=$(cat $S/hypr.pid 2>/dev/null); [ -n "$h" ] && grep -qz hyprland-test.lua /proc/$h/cmdline 2>/dev/null && kill -KILL $h; sleep 1; rt=$(sed -n 's/.*XDG_RUNTIME_DIR=\([^ ]*\).*/\1/p' $S/env); [ -n "$rt" ] && rm -rf "$rt"; rm -rf $S; echo stopped;;
env) cat $S/env;;
esac
