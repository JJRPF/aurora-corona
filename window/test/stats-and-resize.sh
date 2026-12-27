#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline host tests for resize burst coalescing + live stats overlay (--stats, CORONA_STATS=1, F9 toggle, pointer passthrough).
# Runs against fake-guest in an isolated headless Hyprland session (no VM).
# usage: stats-and-resize.sh OUTDIR
set -u
here=$(cd "$(dirname "$0")" && pwd); host="$here/../host"; out=${1:?outdir}; mkdir -p "$out"; fails=0
rt=$(mktemp -d /tmp/corona-sr-hl.XXXXXX); chmod 700 "$rt"
export XDG_RUNTIME_DIR="$rt" AQ_BACKENDS=headless LIBSEAT_BACKEND=noop; unset HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY
pids=""; hypr=""; cleanup() { for p in $pids; do kill "$p" 2>/dev/null; done; sleep 0.3; [ -n "$hypr" ] && kill -KILL "$hypr" 2>/dev/null; sleep 0.3; rm -rf "$rt"; }; trap cleanup EXIT
Hyprland --config "$here/hyprland-test.lua" >"$out/hyprland.log" 2>&1 & hypr=$!
for i in $(seq 100); do ls "$rt" | grep -q '^wayland-[0-9]*$' && break; sleep 0.2; done
export WAYLAND_DISPLAY=$(ls "$rt" | grep '^wayland-[0-9]*$' | head -1); export HYPRLAND_INSTANCE_SIGNATURE=$(ls "$rt/hypr" | head -1)
for i in $(seq 100); do [ -S "$rt/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock" ] && break; sleep 0.2; done
hyprctl output create headless >/dev/null 2>&1; sleep 1
"$host/inject" pointer hold 0 0 >/dev/null 2>&1 & pids="$pids $!"
"$host/inject" key hold >/dev/null 2>&1 & pids="$pids $!"; sleep 0.5
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fails=$((fails+1)); fi; }
shot() { grim -o HEADLESS-1 "$out/$1.png"; }
move_at() { "$host/inject" move "$1" "$2"; "$host/inject" move $(($1 + 1)) "$2"; }
click_at() { move_at "$1" "$2"; "$host/inject" click $(($1 + 1)) "$2"; }
tile1_geom() {
	hyprctl clients -j | python3 -c "import json,sys;ws=sorted(json.load(sys.stdin),key=lambda w:(w['at'][0],w['at'][1]));print(ws[0]['at'][0],ws[0]['at'][1],ws[0]['size'][0],ws[0]['size'][1])"
}

PORT=7108
: > "$out/corona-win.log"
"$host/corona-win" "$PORT" --stats 2>>"$out/corona-win.log" & cpid=$!; pids="$pids $cpid"; sleep 0.5
"$host/fake-guest" port=$PORT secs=40 n=2 fps=20 2>"$out/fake-guest.log" & g=$!; pids="$pids $g"; sleep 2.2

read T1X T1Y T1W T1H <<< "$(tile1_geom)"
echo "tile1 initial: at=${T1X},${T1Y} size=${T1W}x${T1H}"

echo "== 1 --stats starts overlay ON and renders without crashing"
check "corona-win logged stats overlay ON at startup" 'grep -q "stats overlay ON" "$out/corona-win.log"'
check "corona-win alive with --stats" 'kill -0 "$cpid"'
shot sr1-stats-on

echo "== 2 Pointer passthrough over stats overlay (top-right, below BAR_H)"
clicks_before=$(grep -c "fake-guest: click id=1" "$out/fake-guest.log" || true)
ov_x=$((T1X + T1W - 80))
ov_y=$((T1Y + 60))
click_at "$ov_x" "$ov_y"; sleep 0.4
clicks_after=$(grep -c "fake-guest: click id=1" "$out/fake-guest.log" || true)
check "click over stats overlay passed straight through to guest" '[ "$clicks_after" -gt "$clicks_before" ]'

echo "== 3 F9 toggles stats overlay OFF and back ON without forwarding F9 to guest"
f9_before=$(grep -c "code=67" "$out/fake-guest.log" || true)
"$host/inject" key 67; sleep 0.6; shot sr2-stats-off
check "F9 toggled stats overlay OFF" 'grep -q "stats overlay OFF" "$out/corona-win.log"'
"$host/inject" key 67; sleep 0.7; shot sr3-stats-back-on
check "second F9 toggled stats overlay back ON" '[ "$(grep -c "stats overlay ON" "$out/corona-win.log")" -ge 2 ]'
f9_after=$(grep -c "code=67" "$out/fake-guest.log" || true)
check "F9 hotkey was not forwarded to guest" '[ "$f9_before" = "$f9_after" ]'

echo "== 4 Visual pixel difference confirms overlay actually drew and hid"
check "stats ON vs OFF screenshot differs in top-right overlay box" 'python3 - "$out/sr1-stats-on.png" "$out/sr2-stats-off.png" "$out/sr3-stats-back-on.png" "$T1X" "$T1Y" "$T1W" << "PY"
import struct, zlib, sys

def read_png(path):
    data = open(path, "rb").read()
    pos = 8; ihdr = None; idat = bytearray()
    while pos < len(data):
        ln, typ = struct.unpack(">I4s", data[pos:pos+8])
        chunk = data[pos+8:pos+8+ln]; pos += 12 + ln
        if typ == b"IHDR": ihdr = struct.unpack(">IIBBBBB", chunk)
        elif typ == b"IDAT": idat.extend(chunk)
    w, h, bd, ct = ihdr[0], ihdr[1], ihdr[2], ihdr[3]
    bpp = 4 if ct == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(h * stride)
    for y in range(h):
        f = raw[y*(stride+1)]
        row = raw[y*(stride+1)+1:(y+1)*(stride+1)]
        dst = y * stride
        for x in range(stride):
            a = out[dst + x - bpp] if x >= bpp else 0
            b = out[dst - stride + x] if y > 0 else 0
            c = out[dst - stride + x - bpp] if (y > 0 and x >= bpp) else 0
            v = row[x]
            if f == 1: v = (v + a) & 0xff
            elif f == 2: v = (v + b) & 0xff
            elif f == 3: v = (v + ((a + b) >> 1)) & 0xff
            elif f == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                v = (v + pr) & 0xff
            out[dst + x] = v
    return w, h, bpp, out

def diff_box(p1, p2, x0, y0, x1, y1):
    w, h, bpp, d1 = read_png(p1)
    _, _, _, d2 = read_png(p2)
    changed = 0
    for y in range(max(0, y0), min(h, y1)):
        for x in range(max(0, x0), min(w, x1)):
            i = (y * w + x) * bpp
            if d1[i:i+3] != d2[i:i+3]:
                changed += 1
    return changed

tx, ty, tw = int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])
x0, y0, x1, y1 = tx + tw - 260, ty + 35, tx + tw - 5, ty + 130
d_on_off = diff_box(sys.argv[1], sys.argv[2], x0, y0, x1, y1)
d_off_on = diff_box(sys.argv[2], sys.argv[3], x0, y0, x1, y1)
print(f"overlay box diff pixels: on->off={d_on_off} off->on={d_off_on}")
sys.exit(0 if d_on_off > 500 and d_off_on > 500 else 1)
PY'

echo "== 5 Rapid Hyprland resize burst coalesces configures and lands on exact final size"
cfg_before=$(grep -c "configure id=1 " "$out/corona-win.log" || true)
for step in 1 2 3 4 5 6; do
	hyprctl dispatch "hl.dsp.window.resize({ x = 35, y = 0, relative = true })" >/dev/null 2>&1
	sleep 0.012
done
sleep 1.2
read N1X N1Y N1W N1H <<< "$(tile1_geom)"
cfg_after=$(grep -c "configure id=1 " "$out/corona-win.log" || true)
sent=$((cfg_after - cfg_before))
echo "resize burst: ${T1W}x${T1H} -> ${N1W}x${N1H}, sent ${sent} CW_CONFIGURE(s) for 6 rapid steps"
shot sr4-after-resize
check "rapid 6-step resize burst coalesced (<= 2 configures sent)" '[ "$sent" -ge 1 ] && [ "$sent" -le 2 ]'
check "guest converged to exact final tile size ${N1W}x${N1H}" 'grep -q "geom id=1 guest has ${N1W}x${N1H}" "$out/corona-win.log"'
check "corona-win still alive after resize with stats overlay" 'kill -0 "$cpid"'

# Click over the repositioned stats overlay to verify passthrough still works after resize
clicks_before=$(grep -c "fake-guest: click id=1" "$out/fake-guest.log" || true)
click_at $((N1X + N1W - 80)) $((N1Y + 60)); sleep 0.4
clicks_after=$(grep -c "fake-guest: click id=1" "$out/fake-guest.log" || true)
check "pointer passthrough still works after resize" '[ "$clicks_after" -gt "$clicks_before" ]'

kill $g 2>/dev/null; wait $g 2>/dev/null
kill $cpid 2>/dev/null; wait $cpid 2>/dev/null

echo "== 6 CORONA_STATS=1 env var enables overlay without --stats flag"
: > "$out/corona-win-env.log"
CORONA_STATS=1 "$host/corona-win" $((PORT + 1)) 2>>"$out/corona-win-env.log" & cpid2=$!; pids="$pids $cpid2"; sleep 0.5
"$host/fake-guest" port=$((PORT + 1)) secs=15 n=2 fps=15 menus=host 2>"$out/fake-guest-env.log" & g2=$!; pids="$pids $g2"; sleep 2.0
check "CORONA_STATS=1 logged stats overlay ON" 'grep -q "stats overlay ON" "$out/corona-win-env.log"'
check "corona-win alive with CORONA_STATS=1" 'kill -0 "$cpid2"'

echo "== 7 Top-edge bar reveal: p_enter at y=6 without follow-up motion + horizontal drift in y<8"
read S1X S1Y S1W S1H S2X S2Y S2W S2H <<< "$(hyprctl clients -j | python3 -c "import json,sys;ws=sorted(json.load(sys.stdin),key=lambda w:(w['at'][0],w['at'][1]));print(ws[0]['at'][0],ws[0]['at'][1],ws[0]['size'][0],ws[0]['size'][1],ws[1]['at'][0],ws[1]['at'][1],ws[1]['size'][0],ws[1]['size'][1])")"
# 7a) Wide strip (y=5..7) + horizontal drift (+45pt) on tile 1: must reveal within ~240ms without resetting dwell
"$host/inject" move $((S1X + S1W / 2)) $((S1Y + S1H / 2))
sleep 0.7
bars_b0=$(grep -c "bar of id=1 shown" "$out/corona-win-env.log" || true)
"$host/inject" move $((S1X + 120)) $((S1Y + 6))
sleep 0.04
"$host/inject" move $((S1X + 145)) $((S1Y + 5))
sleep 0.04
"$host/inject" move $((S1X + 165)) $((S1Y + 7))
sleep 0.16
bars_b1=$(grep -c "bar of id=1 shown" "$out/corona-win-env.log" || true)
check "bar reveals within ~240ms on y=5..7 with horizontal drift (+45pt)" '[ "$bars_b1" -gt "$bars_b0" ]'

# 7b) Single jump from tile 1 center straight onto tile 2 top edge (y=6) with ZERO follow-up motion -> exercises p_enter path!
"$host/inject" move $((S1X + S1W / 2)) $((S1Y + S1H / 2))
sleep 0.75
bars_b2=$(grep -c "bar of id=2 shown" "$out/corona-win-env.log" || true)
"$host/inject" move $((S2X + 100)) $((S2Y + 6))
sleep 0.25
bars_b3=$(grep -c "bar of id=2 shown" "$out/corona-win-env.log" || true)
check "bar reveals on single p_enter at y=6 without follow-up motion" '[ "$bars_b3" -gt "$bars_b2" ]'

kill $g2 2>/dev/null; wait $g2 2>/dev/null
kill $cpid2 2>/dev/null; wait $cpid2 2>/dev/null

echo "failures: $fails"
exit $fails
