#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Fast offline unit & integration tests for scripts/corona + scripts/corona-mode.sh:
#   - --stats flag and CORONA_STATS env forwarding in `corona open` and `corona desktop`
#   - CORONA_MAX_PX / maxpx=<N> render-cap math, CORONA_GUEST_ZOOM, and reims_hide_size
#     across 5K (5120x2880@2), 4K (3840x2160@1.5), laptop 3K (3024x1964@2), and clamp cases
#   - opt-in CORONA_DIRECT_TCP=1 vs default reverse SSH tunnel
# Uses only isolated temp dirs and mocks — never touches any VM, real screen, or ~/.cache/corona.
set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
CORONA="$root/scripts/corona"

tmp=$(mktemp -d /tmp/corona-open-detach-test.XXXXXX)
fails=0
pass=0

cleanup() {
  for f in "$tmp/state/open.pid" "$tmp/state/win.pid" "$tmp/state/tunnel.pid" "$tmp/vm/qemu.pid"; do
    [ -f "$f" ] && kill -KILL "$(cat "$f")" 2>/dev/null || true
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p "$tmp/bin" "$tmp/guestbin" "$tmp/state" "$tmp/guest/.corona" "$tmp/vm" "$tmp/cpu-sym"
echo "dummy" > "$tmp/pw"
printf '#!/bin/sh\nexit 0\n' > "$tmp/mock-qemu"
chmod +x "$tmp/mock-qemu"
printf '#!/bin/sh\nexit 0\n' > "$tmp/mock-winstream"
chmod +x "$tmp/mock-winstream"
md5sum < "$tmp/mock-winstream" | cut -d' ' -f1 > "$tmp/guest/.corona/build.md5"
cp "$tmp/mock-winstream" "$tmp/guest/.corona/winstream.signed"
for i in 0 1 2 3; do mkdir -p "$tmp/cpu-sym/cpu$i"; echo 1024 > "$tmp/cpu-sym/cpu$i/cpu_capacity"; done
: > "$tmp/events.log"

# Mock hyprctl reading monitor JSON from $MOCK_MONITORS_JSON
cat > "$tmp/bin/hyprctl" <<'MOCKHYPR'
#!/bin/bash
case "$1" in
  monitors)
    cat "$MOCK_MONITORS_JSON"
    ;;
  activeworkspace)
    echo '{"id": 1, "name": "1"}'
    ;;
  clients)
    if [ -f "$MOCK_TMP/vm.running" ]; then
      ws=$(cat "$MOCK_TMP/reims.ws" 2>/dev/null || echo "special:corona")
      echo "[{\"address\":\"0x1234\",\"class\":\"reims-vgpu\",\"workspace\":{\"name\":\"$ws\"},\"floating\":true,\"size\":[1600,930],\"fullscreen\":0}]"
    else
      echo "[]"
    fi
    ;;
  eval)
    echo "hypr_eval:$*" >> "$MOCK_TMP/events.log"
    exit 0
    ;;
  dispatch)
    echo "hypr_dispatch:$*" >> "$MOCK_TMP/events.log"
    case "$*" in
      *workspace\ =\ \"1\"*) echo "1" > "$MOCK_TMP/reims.ws" ;;
      *special:corona*) echo "special:corona" > "$MOCK_TMP/reims.ws" ;;
    esac
    exit 0
    ;;
  keyword)
    echo "hypr_keyword:$*" >> "$MOCK_TMP/events.log"
    exit 0
    ;;
esac
MOCKHYPR
chmod +x "$tmp/bin/hyprctl"

# Mock corona-win: records its environment and binds 127.0.0.1:$1 so ss -ltn sees it listening
cat > "$tmp/bin/mock-corona-win" <<'MOCKWIN'
#!/usr/bin/env python3
import os, signal, socket, sys, time

port = int(sys.argv[1])
out_path = os.environ["MOCK_TMP"] + "/win.env"
with open(out_path, "w") as f:
    for k in sorted(os.environ):
        if k.startswith("CORONA_"):
            f.write(f"{k}={os.environ[k]}\n")

s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(4)

stop = False
def handler(sig, frame):
    global stop
    stop = True
signal.signal(signal.SIGTERM, handler)
signal.signal(signal.SIGINT, handler)

s.settimeout(0.2)
while not stop:
    try:
        conn, _ = s.accept()
        conn.close()
    except socket.timeout:
        pass
    except OSError:
        break
s.close()
MOCKWIN
chmod +x "$tmp/bin/mock-corona-win"

cat > "$tmp/bin/mock-reims-ctl" <<'MOCKREIMS'
#!/bin/bash
TMP="$MOCK_TMP"
cmd=$1; shift
case "$cmd" in
  list)
    if [ -f "$TMP/vm.running" ]; then
      echo "$(cat "$TMP/vm.running")   running   pid=12345"
    fi
    ;;
  start)
    vm=$1; shift
    echo "$vm" > "$TMP/vm.running"
    echo "special:corona" > "$TMP/reims.ws"
    echo "reims_start:$vm:CORONA_STATS=${CORONA_STATS:-<unset>}:HIDPI=${REIMS_VGPU_WINDOW_HIDPI:-<unset>}:BAR=${REIMS_VGPU_WINDOW_BAR:-<unset>}" >> "$TMP/events.log"
    sleep 300 </dev/null >/dev/null 2>&1 9>&- &
    echo $! > "$TMP/vm/qemu.pid"
    ;;
  stop)
    vm=$1
    if [ -f "$TMP/vm/qemu.pid" ]; then
      kill "$(cat "$TMP/vm/qemu.pid")" 2>/dev/null || true
      rm -f "$TMP/vm/qemu.pid"
    fi
    rm -f "$TMP/vm.running" "$TMP/reims.ws"
    echo "reims_stop:$vm" >> "$TMP/events.log"
    ;;
esac
MOCKREIMS
chmod +x "$tmp/bin/mock-reims-ctl"

cat > "$tmp/bin/mock-guest.sh" <<'MOCKGUEST'
#!/bin/bash
TMP="$MOCK_TMP"
GDIR="$TMP/guest"
m=$1; shift
if [ "$m" = tunnel ]; then
  echo "tunnel_start:$1" >> "$TMP/events.log"
  trap 'echo "tunnel_stop" >> "$TMP/events.log"; exit 0' TERM INT
  while true; do sleep 1; done
elif [ "$m" = ssh ]; then
  PATH="$TMP/guestbin:$PATH" HOME="$GDIR" MOCK_TMP="$TMP" bash -c "$*"
else
  exit 0
fi
MOCKGUEST
chmod +x "$tmp/bin/mock-guest.sh"

cat > "$tmp/guestbin/who" <<'EOF'
#!/bin/sh
echo "testtesttest console Dec 25 12:00"
EOF
cat > "$tmp/guestbin/pgrep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/guestbin/codesign" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/guestbin/killall" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/guestbin/sudo" <<'EOF'
#!/bin/sh
case "$*" in *shutdown*) rm -f "$MOCK_TMP/vm.running" ;; esac
exit 0
EOF
cat > "$tmp/guestbin/open" <<'EOF'
#!/bin/sh
echo "guest_open:$*" >> "$MOCK_TMP/events.log"
exit 0
EOF
cat > "$tmp/guestbin/netstat" <<'EOF'
#!/bin/sh
echo "tcp4 0 0 127.0.0.1.${CORONA_PORT:-7097} *.* LISTEN"
EOF
cat > "$tmp/guestbin/cmp" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/guestbin/defaults" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/guestbin/launchctl" <<'EOF'
#!/bin/bash
G="$MOCK_TMP/guest"
op=$1; shift
case "$op" in
  print)
    if [ -f "$G/agent.pid" ] && kill -0 "$(cat "$G/agent.pid")" 2>/dev/null; then
      echo "state = running"
    else
      echo "state = not running"
    fi
    exit 0
    ;;
  kill)
    if [ -f "$G/agent.pid" ]; then
      kill "$(cat "$G/agent.pid")" 2>/dev/null || true
      rm -f "$G/agent.pid"
    fi
    exit 0
    ;;
  kickstart)
    if [ -f "$G/agent.pid" ]; then kill "$(cat "$G/agent.pid")" 2>/dev/null || true; fi
    cp -f "$G/.corona/args" "$MOCK_TMP/last.agent.args" 2>/dev/null || true
    sleep 300 </dev/null >/dev/null 2>&1 &
    echo $! > "$G/agent.pid"
    echo "display: ok" >> "$G/.corona/agent.log"
    echo "window 1 (slot 0): fake" >> "$G/.corona/agent.log"
    exit 0
    ;;
esac
EOF
chmod +x "$tmp/guestbin/"*

export MOCK_TMP="$tmp"
export MOCK_MONITORS_JSON="$tmp/monitors.json"
export PATH="$tmp/bin:$PATH"
export WAYLAND_DISPLAY="wayland-mock"
export HYPRLAND_INSTANCE_SIGNATURE="mock-sig"
export REIMS_CTL="$tmp/bin/mock-reims-ctl"
export CORONA_GUEST_SH="$tmp/bin/mock-guest.sh"
export CORONA_STATE_DIR="$tmp/state"
export CORONA_QMP="$tmp/vm/qmp.sock"
export CORONA_CPU_SYSFS="$tmp/cpu-sym"
export CORONA_PORT=7097
export CORONA_NOCOPY_QEMU="$tmp/mock-qemu"
export CORONA_AGENT_BIN="$tmp/mock-winstream"
export CORONA_WIN_BIN="$tmp/bin/mock-corona-win"
export CORONA_MIN_MB=1
export CORONA_NO_SETTLE=1
export REIMS_PW_FILE="$tmp/pw"

set_monitor() {
  local w=$1 h=$2 s=$3
  cat > "$MOCK_MONITORS_JSON" <<EOF
[{"name":"DP-1","width":$w,"height":$h,"scale":$s,"focused":true,"disabled":false}]
EOF
}

check() {
  local name=$1; shift
  if eval "$@"; then
    echo "PASS: $name"
    pass=$((pass + 1))
  else
    echo "FAIL: $name"
    fails=$((fails + 1))
  fi
}

# Helper to test display_arg + reims_hide_size directly against sourced script functions
eval_display() {
  local w=$1 h=$2 s=$3 maxpx_arg=$4 scale_arg=${5:-}
  set_monitor "$w" "$h" "$s"
  bash -c '
    S="$1"; CORONA_STATE_DIR="$1"
    . "$2/scripts/corona-mode.sh"
    # Extract display_arg definition from scripts/corona
    eval "$(awk "/^display_arg\(\)/,/^\}/" "$2/scripts/corona")"
    scale="$3"
    maxpx="$4"
    export CORONA_MAX_PX="$maxpx"
    unset CORONA_DISPLAY CORONA_GUEST_ZOOM
    display_arg
    sz=$(reims_hide_size)
    printf "dispspec=%s|zoom=%s|hidpi=%s|hide=%s\n" "$dispspec" "${CORONA_GUEST_ZOOM:-<unset>}" "$hidpi" "$sz"
  ' _ "$tmp/state" "$root" "$scale_arg" "$maxpx_arg"
}

echo "=== 1. CORONA_MAX_PX / maxpx math: 5K (5120x2880 @ scale 2) ==="
r=$(eval_display 5120 2880 2.0 auto)
echo "  5K default (auto): $r"
check "5K auto: 2560x1470@1, zoom unset, hidpi=0, hide 2560 1470" '[ "$r" = "dispspec=2560x1470@1|zoom=<unset>|hidpi=0|hide=2560 1470" ]'

r=$(eval_display 5120 2880 2.0 0)
echo "  5K explicit maxpx=0: $r"
check "5K maxpx=0: 2560x1470@2, zoom unset, hidpi=1, hide 2560 1470" '[ "$r" = "dispspec=2560x1470@2|zoom=<unset>|hidpi=1|hide=2560 1470" ]'

r=$(eval_display 5120 2880 2.0 3200)
echo "  5K maxpx=3200: $r"
check "5K maxpx=3200: 1600x930@2 (3200x1860 px), zoom=0.625000, hidpi=1, hide=1600 930" '[ "$r" = "dispspec=1600x930@2|zoom=0.625000|hidpi=1|hide=1600 930" ]'

r=$(eval_display 5120 2880 2.0 3840)
echo "  5K maxpx=3840: $r"
check "5K maxpx=3840: 1920x1110@2 (3840x2220 px), zoom=0.750000, hidpi=1, hide=1920 1110" '[ "$r" = "dispspec=1920x1110@2|zoom=0.750000|hidpi=1|hide=1920 1110" ]'

r=$(eval_display 5120 2880 2.0 auto 1)
echo "  5K explicit scale=1 (auto): $r"
check "5K scale=1 auto: 2560x1470@1, zoom unset, hidpi=0, hide=2560 1470" '[ "$r" = "dispspec=2560x1470@1|zoom=<unset>|hidpi=0|hide=2560 1470" ]'

r=$(eval_display 5120 2880 2.0 1920 1)
echo "  5K explicit scale=1 maxpx=1920: $r"
check "5K scale=1 maxpx=1920: 1920x1110@1, zoom=0.750000, hidpi=0, hide=1920 1110" '[ "$r" = "dispspec=1920x1110@1|zoom=0.750000|hidpi=0|hide=1920 1110" ]'

r=$(eval_display 5120 2880 2.0 auto 2)
echo "  5K explicit scale=2 (auto): $r"
check "5K scale=2 auto: 1280x750@2, zoom=0.500000, hidpi=1, hide=1280 750" '[ "$r" = "dispspec=1280x750@2|zoom=0.500000|hidpi=1|hide=1280 750" ]'

r=$(eval_display 5120 2880 2.0 0 2)
echo "  5K explicit scale=2 maxpx=0: $r"
check "5K scale=2 maxpx=0: 2560x1470@2, zoom unset, hidpi=1, hide=2560 1470" '[ "$r" = "dispspec=2560x1470@2|zoom=<unset>|hidpi=1|hide=2560 1470" ]'

echo "=== 2. CORONA_MAX_PX / maxpx math: 4K (3840x2160 @ 1.5 and @ 2.0) ==="
r=$(eval_display 3840 2160 1.5 auto)
echo "  4K@1.5 default (auto): $r"
check "4K@1.5 auto: 2560x1470@1, zoom unset, hidpi=0, hide 2560 1470" '[ "$r" = "dispspec=2560x1470@1|zoom=<unset>|hidpi=0|hide=2560 1470" ]'

r=$(eval_display 3840 2160 2.0 auto)
echo "  4K@2 default (auto): $r"
check "4K@2 auto: 1920x1110@1, zoom unset, hidpi=0, hide 1920 1110" '[ "$r" = "dispspec=1920x1110@1|zoom=<unset>|hidpi=0|hide=1920 1110" ]'

r=$(eval_display 3840 2160 1.5 0)
echo "  4K@1.5 maxpx=0: $r"
check "4K@1.5 maxpx=0: 2560x1470@2, zoom unset, hidpi=1, hide 3413 1960 (k/s scaled)" '[ "$r" = "dispspec=2560x1470@2|zoom=<unset>|hidpi=1|hide=3413 1960" ]'

r=$(eval_display 3840 2160 1.5 3200)
echo "  4K@1.5 maxpx=3200: $r"
check "4K@1.5 maxpx=3200: 1600x930@2, zoom=0.625000, hidpi=1, hide=2133 1240 (scales cleanly for 1.5x)" '[ "$r" = "dispspec=1600x930@2|zoom=0.625000|hidpi=1|hide=2133 1240" ]'
check "4K@1.5 hide aspect ratio matches 1600/930 and backing px ~3200x1860" 'python3 -c "
hw, hh = 2133, 1240
gw, gh = 1600, 930
assert abs((hw / hh) - (gw / gh)) < 0.001
assert round(hw * 1.5) == 3200 and round(hh * 1.5) == 1860
"'

r=$(eval_display 3840 2160 1.5 3412)
echo "  4K@1.5 maxpx=3412: $r"
check "4K@1.5 maxpx=3412: 1706x990@2, zoom=0.666406, hidpi=1, hide=2275 1320" '[ "$r" = "dispspec=1706x990@2|zoom=0.666406|hidpi=1|hide=2275 1320" ]'

echo "=== 3. CORONA_MAX_PX / maxpx math: Laptop 3K (3024x1964 @ scale 2) & zoom clamp ==="
r=$(eval_display 3024 1964 2.0 auto)
echo "  3K@2 default (auto): $r"
check "3K@2 auto: native Retina 1512x1012@2, zoom unset, hidpi=1, hide=1512 1012" '[ "$r" = "dispspec=1512x1012@2|zoom=<unset>|hidpi=1|hide=1512 1012" ]'

r=$(eval_display 3024 1964 2.0 3200)
echo "  3K@2 maxpx=3200: $r"
check "3K@2 maxpx=3200: no cap (3024 <= 3200), 1512x1012@2, zoom unset, hidpi=1, hide=1512 1012" '[ "$r" = "dispspec=1512x1012@2|zoom=<unset>|hidpi=1|hide=1512 1012" ]'

r=$(eval_display 7680 4320 2.0 2000)
echo "  8K@2 maxpx=2000 (clamp): $r"
check "8K@2 maxpx=2000: zoom clamped to 0.400000, 1536x894@2, hidpi=1, hide=1536 894" '[ "$r" = "dispspec=1536x894@2|zoom=0.400000|hidpi=1|hide=1536 894" ]'

echo "=== 4. End-to-end auto 1440p, --stats, maxpx=3200/0, HIDPI env & mismatch note in corona open ==="
set_monitor 5120 2880 2.0
rm -f "$tmp/win.env" "$tmp/last.agent.args"
unset CORONA_STATS CORONA_MAX_PX CORONA_GUEST_ZOOM CORONA_DIRECT_TCP REIMS_VGPU_WINDOW_HIDPI REIMS_VGPU_WINDOW_BAR

ev_before=$(wc -l < "$tmp/events.log")
out=$("$CORONA" open Safari nocopy=fast 2>&1); rc=$?
check "5K default (auto) open exited 0" '[ "$rc" = "0" ]'
check "5K default open does NOT pass CORONA_STATS to corona-win" '! grep -q "^CORONA_STATS=" "$tmp/win.env"'
check "5K default open does NOT pass CORONA_GUEST_ZOOM to corona-win" '! grep -q "^CORONA_GUEST_ZOOM=" "$tmp/win.env"'
check "5K default open passes 1440p 1x display=2560x1470@1 to guest agent" 'grep -q "display=2560x1470@1" "$tmp/last.agent.args"'
check "5K default open starts VM with REIMS_VGPU_WINDOW_HIDPI=0 and BAR=1" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "reims_start:macos-nocopy:CORONA_STATS=<unset>:HIDPI=0:BAR=1"'
check "5K default open hides Reims at 2560 1470" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "size=\"2560 1470\""'
check "5K default open uses reverse tunnel (host=127.0.0.1)" 'grep -q "host=127.0.0.1" "$tmp/last.agent.args" && grep -q "^tunnel_start:" "$tmp/events.log"'

# Running VM has HIDPI=0; explicitly requesting maxpx=0 (HIDPI=1) should print a stderr note without killing the VM
rm -f "$tmp/win.env" "$tmp/last.agent.args"
qpid_before=$(cat "$tmp/vm/qemu.pid")
out=$("$CORONA" open Safari maxpx=0 nocopy=fast 2>&1); rc=$?
check "open maxpx=0 on running HIDPI=0 VM exited 0 without killing VM" '[ "$rc" = "0" ] && [ "$(cat "$tmp/vm/qemu.pid")" = "$qpid_before" ]'
check "open maxpx=0 printed HiDPI mismatch note telling user to run corona stop" 'echo "$out" | grep -q "REIMS_VGPU_WINDOW_HIDPI=0" && echo "$out" | grep -q "corona stop"'

# Stop VM and start fresh with --stats maxpx=3200 -> HIDPI=1, zoom=0.625000
"$CORONA" stop >/dev/null 2>&1
rm -f "$tmp/win.env" "$tmp/last.agent.args"
ev_before=$(wc -l < "$tmp/events.log")
out=$("$CORONA" open Safari --stats maxpx=3200 nocopy=fast 2>&1); rc=$?
check "open --stats maxpx=3200 exited 0" '[ "$rc" = "0" ]'
check "--stats forwards CORONA_STATS=1 to corona-win" 'grep -q "^CORONA_STATS=1$" "$tmp/win.env"'
check "maxpx=3200 forwards CORONA_GUEST_ZOOM=0.625000 to corona-win" 'grep -q "^CORONA_GUEST_ZOOM=0.625000$" "$tmp/win.env"'
check "maxpx=3200 passes capped display=1600x930@2 to guest agent" 'grep -q "display=1600x930@2" "$tmp/last.agent.args"'
check "maxpx=3200 starts VM with REIMS_VGPU_WINDOW_HIDPI=1 and BAR=1" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "reims_start:macos-nocopy:CORONA_STATS=1:HIDPI=1:BAR=1"'
check "maxpx=3200 hides Reims at capped 1600 930" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "size=\"1600 930\""'

rm -f "$tmp/win.env" "$tmp/last.agent.args"
out=$(CORONA_STATS=1 CORONA_MAX_PX=3200 "$CORONA" open Notes nocopy=fast 2>&1); rc=$?
check "env CORONA_STATS=1 CORONA_MAX_PX=3200 open exited 0" '[ "$rc" = "0" ]'
check "env CORONA_STATS=1 forwards CORONA_STATS=1 to corona-win" 'grep -q "^CORONA_STATS=1$" "$tmp/win.env"'
check "env CORONA_MAX_PX=3200 forwards CORONA_GUEST_ZOOM=0.625000 to corona-win" 'grep -q "^CORONA_GUEST_ZOOM=0.625000$" "$tmp/win.env"'

# Laptop 3K with default auto (and maxpx=3200): ensure stale CORONA_GUEST_ZOOM is cleared and HIDPI=1
"$CORONA" stop >/dev/null 2>&1
set_monitor 3024 1964 2.0
rm -f "$tmp/win.env" "$tmp/last.agent.args"
ev_before=$(wc -l < "$tmp/events.log")
out=$(CORONA_STATS=0 CORONA_GUEST_ZOOM=0.5 "$CORONA" open Safari nocopy=fast 2>&1); rc=$?
check "3K auto open exited 0" '[ "$rc" = "0" ]'
check "CORONA_STATS=0 does NOT leak CORONA_STATS to corona-win" '! grep -q "^CORONA_STATS=" "$tmp/win.env"'
check "3K auto unsets CORONA_GUEST_ZOOM in corona-win" '! grep -q "^CORONA_GUEST_ZOOM=" "$tmp/win.env"'
check "3K auto passes native Retina display=1512x1012@2" 'grep -q "display=1512x1012@2" "$tmp/last.agent.args"'
check "3K auto starts VM with REIMS_VGPU_WINDOW_HIDPI=1 and BAR=1" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "reims_start:macos-nocopy:.*:HIDPI=1:BAR=1"'

# Invalid maxpx rejected cleanly
out=$("$CORONA" open Safari maxpx=notanumber 2>&1); rc=$?
check "invalid maxpx exits 2" '[ "$rc" = "2" ] && echo "$out" | grep -qi "maxpx"'

echo "=== 5. --stats, maxpx=auto/0, scale=1/2 & HIDPI forwarding in corona desktop ==="
set_monitor 5120 2880 2.0
"$CORONA" stop >/dev/null 2>&1
ev_before=$(wc -l < "$tmp/events.log")
out=$("$CORONA" desktop --stats nocopy=fast 2>&1); rc=$?
check "5K corona desktop --stats (auto) exited 0" '[ "$rc" = "0" ]'
check "5K corona desktop --stats exported CORONA_STATS=1, HIDPI=0, BAR=1" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "reims_start:macos-nocopy:CORONA_STATS=1:HIDPI=0:BAR=1"'

# Running HIDPI=0 VM: explicit desktop maxpx=0 prints mismatch note without killing VM
qpid_before=$(cat "$tmp/vm/qemu.pid")
out=$("$CORONA" desktop maxpx=0 nocopy=fast 2>&1); rc=$?
check "5K corona desktop maxpx=0 on running HIDPI=0 VM exited 0 without killing VM" '[ "$rc" = "0" ] && [ "$(cat "$tmp/vm/qemu.pid")" = "$qpid_before" ]'
check "5K corona desktop maxpx=0 printed HiDPI mismatch note" 'echo "$out" | grep -q "REIMS_VGPU_WINDOW_HIDPI=0" && echo "$out" | grep -q "corona stop"'

"$CORONA" stop >/dev/null 2>&1
ev_before=$(wc -l < "$tmp/events.log")
out=$("$CORONA" desktop maxpx=0 nocopy=fast 2>&1); rc=$?
check "5K corona desktop maxpx=0 fresh start exited 0" '[ "$rc" = "0" ]'
check "5K corona desktop maxpx=0 starts VM with HIDPI=1 and BAR=1" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "reims_start:macos-nocopy:CORONA_STATS=<unset>:HIDPI=1:BAR=1"'

"$CORONA" stop >/dev/null 2>&1
ev_before=$(wc -l < "$tmp/events.log")
out=$(CORONA_STATS=1 "$CORONA" desktop nocopy=fast 2>&1); rc=$?
check "CORONA_STATS=1 corona desktop exited 0" '[ "$rc" = "0" ]'
check "CORONA_STATS=1 corona desktop preserved CORONA_STATS=1, HIDPI=0, BAR=1" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "reims_start:macos-nocopy:CORONA_STATS=1:HIDPI=0:BAR=1"'

# 3K laptop desktop with explicit scale=1 forces HIDPI=0
set_monitor 3024 1964 2.0
"$CORONA" stop >/dev/null 2>&1
ev_before=$(wc -l < "$tmp/events.log")
out=$("$CORONA" desktop scale=1 nocopy=fast 2>&1); rc=$?
check "3K corona desktop scale=1 exited 0 and passed HIDPI=0, BAR=1" '[ "$rc" = "0" ] && tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "reims_start:macos-nocopy:CORONA_STATS=<unset>:HIDPI=0:BAR=1"'

"$CORONA" stop >/dev/null 2>&1
ev_before=$(wc -l < "$tmp/events.log")
out=$(REIMS_VGPU_WINDOW_BAR=0 "$CORONA" desktop nocopy=fast 2>&1); rc=$?
check "REIMS_VGPU_WINDOW_BAR=0 override respected on desktop start" '[ "$rc" = "0" ] && tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "reims_start:macos-nocopy:CORONA_STATS=<unset>:HIDPI=1:BAR=0"'

out=$("$CORONA" desktop maxpx=bad 2>&1); rc=$?
check "corona desktop invalid maxpx exits 2" '[ "$rc" = "2" ] && echo "$out" | grep -qi "maxpx"'

echo "=== 6. Opt-in CORONA_DIRECT_TCP=1 skips ssh -R tunnel and targets 10.0.2.2 ==="
ev_before=$(wc -l < "$tmp/events.log")
rm -f "$tmp/last.agent.args"
out=$(CORONA_DIRECT_TCP=1 "$CORONA" open Safari nocopy=fast 2>&1); rc=$?
check "CORONA_DIRECT_TCP=1 open exited 0" '[ "$rc" = "0" ]'
check "CORONA_DIRECT_TCP=1 did not start guest.sh tunnel" '! tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "^tunnel_start:"'
check "CORONA_DIRECT_TCP=1 passed host=10.0.2.2 to guest agent" 'grep -q "host=10.0.2.2" "$tmp/last.agent.args"'

"$CORONA" stop >/dev/null 2>&1

echo ""
echo "SUMMARY: $pass passed, $fails failed"
[ "$fails" = 0 ]
