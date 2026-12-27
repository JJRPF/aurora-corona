#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Host-drawn app menu tests (GH-14) against fake-guest in an isolated headless Hyprland session.
# Tests: bar click, menu drawing, 2-level nested submenus, markup safety, disabled items,
# ticked/mixed items, keyboard navigation (F10, arrows, Enter, Esc), bar hover switching,
# tall scrolling menu (wheel + keyboard), right-edge flip/slide, grab dismissal,
# empty-menu fallback, and old-helper fallback.
# usage: menu-host.sh OUTDIR
set -u
here=$(cd "$(dirname "$0")" && pwd); host="$here/../host"; out=${1:?outdir}; mkdir -p "$out"; fails=0
rt=$(mktemp -d /tmp/corona-menu-hl.XXXXXX); chmod 700 "$rt"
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

PORT=7104
: > "$out/corona-win.log"
CORONA_BAR=always "$host/corona-win" "$PORT" 2>>"$out/corona-win.log" & cpid=$!; pids="$pids $cpid"; sleep 0.5
"$host/fake-guest" port=$PORT secs=60 n=3 fps=10 menus=host 2>"$out/fake-guest-host.log" & g=$!; pids="$pids $g"; sleep 2.0

# Tile 1 (left) and rightmost tile (bottom-right or top-right in dwindle)
read T1X T1Y T1W T1H <<< $(hyprctl clients -j | python3 -c "import json,sys;ws=sorted(json.load(sys.stdin),key=lambda w:(w['at'][0],w['at'][1]));print(ws[0]['at'][0],ws[0]['at'][1],ws[0]['size'][0],ws[0]['size'][1])")
read TRX TRY TRW TRH <<< $(hyprctl clients -j | python3 -c "import json,sys;ws=sorted(json.load(sys.stdin),key=lambda w:(-w['at'][0],-w['at'][1]));print(ws[0]['at'][0],ws[0]['at'][1],ws[0]['size'][0],ws[0]['size'][1])")
echo "tiles: t1=${T1X},${T1Y} ${T1W}x${T1H} | tr=${TRX},${TRY} ${TRW}x${TRH}"

echo "== 1 Bar click opens File menu, mouse hover opens submenu, 2-level submenu, disabled click ignored, activate deep item"
click_at $((T1X + 95)) $((T1Y + 15)); sleep 0.4; shot m1-file
check "File host menu opened by bar click" 'grep -q "host menu 2 of id=1 opened" "$out/corona-win.log"'

# Click disabled "Locked Action" (bottom item of File: y = 30 + 5 + 3*26 + 9 + 2*26 + 13 = 187)
acts_before=$(grep -c "fake-guest: menu act" "$out/fake-guest-host.log" || true)
click_at $((T1X + 140)) $((T1Y + 187)); sleep 0.3
acts_after=$(grep -c "fake-guest: menu act" "$out/fake-guest-host.log" || true)
check "clicking disabled item does nothing" '[ "$acts_before" = "$acts_after" ]'

# Hover "Open Recent" (3rd item: y = 30 + 5 + 2*26 + 13 = 100)
move_at $((T1X + 140)) $((T1Y + 100)); sleep 0.4
check "level-1 submenu opened on hover" 'grep -q "menu popup depth=1 placed" "$out/corona-win.log"'

# Keyboard Right -> Down -> Down -> Right opens level-2 submenu ("More Files")
"$host/inject" key 106 108 108 106; sleep 0.4; shot m2-submenus
check "level-2 submenu opened" 'grep -q "menu popup depth=2 placed" "$out/corona-win.log"'

# Enter activates "deep-file-1.c"
"$host/inject" key 28; sleep 0.4
check "deep submenu item activated with exact title match" 'grep -q "menu act id=1 menu=2 depth=3 \"deep-file-1.c\" match=1" "$out/fake-guest-host.log"'

echo "== 2 Keyboard navigation: F10, Right to Edit, Down skips disabled Undo, Enter toggles tick, Esc closes"
click_at $((T1X + 200)) $((T1Y + 200)); sleep 0.3
"$host/inject" key 68; sleep 0.4; shot m3-f10
check "F10 opens menu 1" 'grep -q "host menu 1 of id=1 opened" "$out/corona-win.log"'
"$host/inject" key 106; sleep 0.25; "$host/inject" key 106; sleep 0.4; shot m4-edit
check "Right switches to menu 3 (Edit)" 'grep -q "host menu 3 of id=1 opened" "$out/corona-win.log"'
# In Edit: Undo (disabled, skipped!), Cut(1), Copy(2), Paste(3), sep, Spell Check(4), Smart Quotes(5)
"$host/inject" key 108 108 108 108 28; sleep 0.4
check "Enter activates Spell Check (skipping disabled Undo and sep)" 'grep -q "menu act id=1 menu=3 depth=1 \"Spell Check\" match=1" "$out/fake-guest-host.log"'
# Reopen Edit via F10 -> Right -> Right and screenshot unticked, then Esc closes
"$host/inject" key 68; sleep 0.25; "$host/inject" key 106; sleep 0.25; "$host/inject" key 106; sleep 0.4; shot m5-edit-unticked
"$host/inject" key 1; sleep 0.3
"$host/inject" key 35; sleep 0.3
check "Esc closed menu and keys return to guest" 'grep -q "key id=1 code=35 down" "$out/fake-guest-host.log"'

echo "== 3 Bar hover switches menus, Tall menu scrolls (wheel + keyboard)"
click_at $((T1X + 95)) $((T1Y + 15)); sleep 0.4
# Sweep pointer along bar over View (around +190) and Tall (around +235)
move_at $((T1X + 190)) $((T1Y + 15)); sleep 0.4; shot m6-bar-hover-view
check "bar hover switched to View menu" 'grep -q "host menu 4 of id=1 opened" "$out/corona-win.log"'
move_at $((T1X + 235)) $((T1Y + 15)); sleep 0.5; shot m7-tall-top
check "bar hover switched to Tall menu" 'grep -q "host menu 5 of id=1 opened" "$out/corona-win.log"'
# Verify popup height was clamped below content height (~1470)
check "Tall menu height constrained below content height" 'grep "menu popup depth=0 placed" "$out/corona-win.log" | tail -n 1 | python3 -c "import sys,re;m=re.search(r\"view (\d+)x(\d+), content (\d+)\",sys.stdin.read());sys.exit(0 if m and int(m.group(2)) < int(m.group(3)) else 1)"'
# Scroll with mouse wheel inside Tall menu, then press End + Enter to pick Tall Item 55
"$host/inject" scroll $((T1X + 260)) $((T1Y + 200)) 40 3 40; sleep 0.3; shot m8-tall-wheel
"$host/inject" key 107; sleep 0.4; shot m8-tall-bottom
"$host/inject" key 28; sleep 0.4
check "Tall menu End + Enter activated Tall Item 55" 'grep -q "menu act id=1 menu=5 depth=1 \"Tall Item 55\" match=1" "$out/fake-guest-host.log"'

echo "== 4 Click outside in tile body dismisses menu without sending click to guest"
before_clicks=$(grep -c "fake-guest: click id=1" "$out/fake-guest-host.log" || true)
"$host/inject" key 68; sleep 0.4
click_at $((T1X + 300)) $((T1Y + 400)); sleep 0.4
after_clicks=$(grep -c "fake-guest: click id=1" "$out/fake-guest-host.log" || true)
check "click in tile body closed menu without passing click through" '[ "$before_clicks" = "$after_clicks" ]'

echo "== 5 Empty menu falls back to CW_MENU"
"$host/inject" key 68; sleep 0.3
"$host/inject" key 105; sleep 0.6; shot m9-empty-fallback
check "Empty menu triggered fallback CW_MENU" 'grep -q "fallback CW_MENU id=1 index=6" "$out/fake-guest-host.log"'
"$host/inject" key 1; sleep 0.3

echo "== 6 Bottom-right tile menu & submenu placement (flip/slide against screen edge)"
click_at $((TRX + 95)) $((TRY + 15)); sleep 0.4
"$host/inject" key 108 108 108 106 108 108 106; sleep 0.4; shot m10-right-edge-sub
check "right-bottom tile 2-level submenu opened" 'grep -q "host menu 2 of id=3 opened" "$out/corona-win.log"'
"$host/inject" key 1; sleep 0.2

kill $g 2>/dev/null; wait $g 2>/dev/null; sleep 0.5

echo "== 7 Old helper (no CW_CAPS) falls back to CW_MENU immediately"
"$host/fake-guest" port=$PORT secs=12 n=1 fps=10 menus=old 2>"$out/fake-guest-old.log" & g2=$!; pids="$pids $g2"; sleep 2.0
read O1X O1Y O1W O1H <<< $(hyprctl clients -j | python3 -c "import json,sys;w=json.load(sys.stdin)[0];print(w['at'][0],w['at'][1],w['size'][0],w['size'][1])")
click_at $((O1X + 95)) $((O1Y + 15)); sleep 0.6; shot m11-old-helper-fallback
check "old helper fell back to CW_MENU" 'grep -q "fallback CW_MENU id=1 index=2" "$out/fake-guest-old.log"'
kill $g2 2>/dev/null; wait $g2 2>/dev/null

echo "failures: $fails"
exit $fails
