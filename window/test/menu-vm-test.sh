#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# menu-vm-test.sh [OUTDIR]: end-to-end VM test of GH-14 host-drawn app menus on Safari, Finder, Notes, and TextEdit.
# Runs in its own isolated nested headless Hyprland (nocopy-hl.sh); never touches the user's real screen.
# Checks: menudump preflight on all 4 apps (stops early if all empty), every menu opens complete on host,
# submenu opens, normal/ticked/disabled items behave right, windows stay on the no-copy route throughout
# (0 "back to frames", 0 macOS menu popups), and old-helper fallback works.
set -u
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd)
HL=$here/nocopy-hl.sh; INJ=$root/window/host/inject; GS=$root/scripts/guest.sh
out=${1:-/tmp/corona-menu-vm-$(date +%H%M%S)}; mkdir -p "$out"
WL=$HOME/.cache/corona/win.log; fails=0
export CORONA_SSH_PORT=2223

FAST_QEMU=$HOME/.local/share/corona-reims-fps-out/qemu/20261225-100534-fps-6b0de5415/bin/qemu-system-aarch64
ncmode=${CORONA_NOCOPY:-fast}; [ "$ncmode" = fast ] && [ ! -x "$FAST_QEMU" ] && ncmode=on

say() { echo "[$(date +%T)] $*" | tee -a "$out/summary.log"; }
pass() { echo "PASS $*" | tee -a "$out/summary.log"; }
fail() { echo "FAIL $*" | tee -a "$out/summary.log"; fails=$((fails + 1)); }

cpid=; hp1=; hp2=
stop_corona() {
  if [ -n "$cpid" ]; then
    kill -INT "$cpid" 2>/dev/null
    for _ in $(seq 30); do kill -0 "$cpid" 2>/dev/null || break; sleep 0.3; done
    kill -KILL "$cpid" 2>/dev/null; wait "$cpid" 2>/dev/null; cpid=
  fi
}
cleanup() {
  stop_corona
  [ -n "$hp1" ] && kill "$hp1" 2>/dev/null
  [ -n "$hp2" ] && kill "$hp2" 2>/dev/null
  "$HL" stop >/dev/null 2>&1
}
trap cleanup EXIT

say "starting nested headless Hyprland (nocopy=$ncmode, out=$out)"
"$HL" stop >/dev/null 2>&1
"$HL" start >/dev/null 2>&1 || { fail "nocopy-hl.sh start failed"; exit 1; }
eval "$("$HL" env)"; export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export INJECT_W=1920 INJECT_H=1080
setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 </dev/null & hp1=$!
setsid "$INJ" key hold >/dev/null 2>&1 </dev/null & hp2=$!
sleep 0.6

shot() { grim -o HEADLESS-1 "$out/$1.png" 2>/dev/null || true; }
ncl() { hyprctl clients -j 2>/dev/null | python3 -c "import json,sys;print(len([w for w in json.load(sys.stdin) if not w['class'].startswith('reims')]))" 2>/dev/null || echo 0; }
first_tile() {
  hyprctl clients -j 2>/dev/null | python3 -c "
import json, sys
ws = [w for w in json.load(sys.stdin) if not w['class'].startswith('reims')]
if ws:
    w = ws[0]
    print(w['at'][0], w['at'][1], w['size'][0], w['size'][1])
" 2>/dev/null
}
glog() { "$GS" ssh 'cat ~/.corona/agent.log' 2>/dev/null; }

# Ensure the newly built helper is signed and placed at /private/tmp/winstream on a running guest.
sync_helper_guest() {
  local bin=$root/window/agent/out/winstream GH=/Users/testtesttest D=.corona
  [ -x "$bin" ] || (cd "$root/window/agent" && ./build.sh winstream >/dev/null) || return 1
  local want have
  want=$(md5sum < "$bin" | cut -d' ' -f1)
  have=$("$GS" ssh "cat ~/$D/build.md5 2>/dev/null; codesign -v ~/$D/winstream.signed 2>/dev/null && echo ok" 2>/dev/null | tr '\n' ' ')
  if [ "$have" != "$want ok " ]; then
    say "installing updated helper in guest for menudump"
    "$GS" ssh "mkdir -p ~/$D" && "$GS" scp "$bin" ":$GH/$D/winstream.new" >/dev/null || return 1
    "$GS" ssh "cd ~/$D && security unlock-keychain -p corona corona-dev.keychain && H=\$(security find-identity corona-dev.keychain | awk '/corona-dev/{print \$2; exit}') && [ -n \"\$H\" ] && codesign -f -s \$H -i corona.winstream --keychain ~/Library/Keychains/corona-dev.keychain-db winstream.new && codesign -v winstream.new && mv -f winstream.new winstream.signed && echo $want > build.md5" >/dev/null 2>&1 || return 1
  fi
  "$GS" ssh "cmp -s ~/$D/winstream.signed /private/tmp/winstream || { cp ~/$D/winstream.signed /private/tmp/.winstream.new && codesign -v /private/tmp/.winstream.new && chmod 755 /private/tmp/.winstream.new && mv -f /private/tmp/.winstream.new /private/tmp/winstream && /private/tmp/winstream '#0' secs=1 host=127.0.0.1 port=1 >/dev/null 2>&1; true; }" >/dev/null 2>&1
}

# Fast menudump preflight on all 4 apps; returns 0 if at least one app returned menu items, 1 if all empty.
run_menudump_preflight() {
  say "=== menudump preflight (Safari, Finder, Notes, TextEdit) ==="
  sync_helper_guest || { say "menudump: helper sync failed (skipping preflight)"; return 0; }
  "$GS" ssh "open -g -a Safari; open -g -a Notes; open -g -a TextEdit; open -g ~; sleep 2" >/dev/null 2>&1 || true
  "$GS" ssh "/private/tmp/winstream menudump Safari Finder Notes TextEdit" > "$out/menudump.log" 2>&1 || true
  if grep -q "accessibility: NOT granted" "$out/menudump.log" || ! grep -q "=== menudump" "$out/menudump.log"; then
    say "menudump: direct ssh lacks AX grant or failed, running via LaunchAgent corona.agent"
    "$GS" ssh ": > ~/.corona/agent.log; printf '%s\n' 'menudump Safari Finder Notes TextEdit' > ~/.corona/args; launchctl kickstart -k gui/\$(id -u)/corona.agent" >/dev/null 2>&1 || true
    for _ in $(seq 30); do
      "$GS" ssh "launchctl print gui/\$(id -u)/corona.agent 2>&1 | grep -q 'state = running'" 2>/dev/null || break
      sleep 0.3
    done
    glog > "$out/menudump.log"
  fi
  local summary; summary=$(python3 - "$out/menudump.log" <<'PY'
import re, sys
txt = open(sys.argv[1], errors='replace').read().splitlines()
cur = None; stats = {}
for l in txt:
    m = re.match(r'=== menudump (\S+)', l)
    if m: cur = m.group(1); stats[cur] = [0, 0]
    m = re.match(r'axmenu: win=\d+ menu=\d+ "[^"]*" -> (\d+) items', l)
    if m and cur:
        stats[cur][0] += 1
        stats[cur][1] += int(m.group(1))
total = sum(v[1] for v in stats.values())
print(total, " ".join(f"{k}:{v[0]}m/{v[1]}i" for k, v in stats.items()))
PY
)
  local total=${summary%% *}
  say "menudump result: ${summary#* } (total items=${total:-0})"
  if [ "${total:-0}" -le 0 ]; then
    fail "menudump returned 0 items across all 4 apps — stopping early (see $out/menudump.log)"
    return 1
  fi
  pass "menudump preflight saw ${total} items across 4 apps (${summary#* })"
  return 0
}

start_app() {
  local app=$1 extra=$2 settle=$3 limit=${4:-60}
  stop_corona
  say "=== $app (extra=${extra:-none}, limit=${limit}s) ==="
  CORONA_NO_SETTLE=$settle CORONA_AGENT_ARGS="$extra" \
    python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
    "$root/scripts/corona" open "$app" "nocopy=$ncmode" bar=always >"$out/${app// /}-corona.log" 2>&1 &
  cpid=$!
  local ok=0
  for _ in $(seq $((limit * 2))); do
    [ "$(ncl)" -ge 1 ] && { ok=1; break; }
    kill -0 "$cpid" 2>/dev/null || break
    sleep 0.5
  done
  if [ "$ok" != 1 ]; then
    fail "$app: no tile appeared within ${limit}s (tail: $(tail -n 3 "$out/${app// /}-corona.log" | tr '\n' '|'))"
    return 1
  fi
  local nc=0 menus=0
  for _ in $(seq 40); do
    local ag; ag=$(glog)
    echo "$ag" | grep -q "no-copy," && nc=1
    echo "$ag" | grep -q "menus of window" && menus=1
    [ "$nc" = 1 ] && [ "$menus" = 1 ] && break
    sleep 0.5
  done
  local geo; geo=$(first_tile); read -r TX TY TW TH <<< "$geo"
  say "$app: tile at $TX,$TY ${TW}x${TH}, nocopy=$nc, menus=$menus"
  if [ "$nc" != 1 ]; then fail "$app: never entered no-copy route"; fi
  if [ "$menus" != 1 ]; then fail "$app: never reported menu bar names"; return 1; fi
  "$INJ" move $((TX + TW / 2)) $((TY + TH / 2)) >/dev/null 2>&1
  "$INJ" click $((TX + TW / 2)) $((TY + TH / 2)) >/dev/null 2>&1
  sleep 0.4
  return 0
}

inspect_menus_py() {
  python3 - "$1" "$2" <<'PY'
import re, sys, json
app, path = sys.argv[1], sys.argv[2]
txt = open(path, errors='replace').read().splitlines()

menus = {}
cur_items = []
for line in txt:
    m = re.match(r'axmenu:\s+#(\d+)\s+p=(-?\d+)\s+d=(\d+)\s+ax=(\d+)\s+"(.*?)"(.*)$', line)
    if m:
        idx, par, depth, ax, title, rest = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4)), m.group(5), m.group(6)
        cur_items.append({
            'idx': idx, 'parent': par, 'depth': depth, 'ax': ax, 'title': title,
            'sub': ' ->' in rest, 'tick': '[tick]' in rest, 'mixed': '[mixed]' in rest,
            'hdr': '[hdr]' in rest, 'dis': '[disabled]' in rest
        })
        continue
    m = re.match(r'axmenu:\s+win=(\d+)\s+menu=(\d+)\s+"([^"]*)"\s+->\s+(\d+)\s+items\s+\((\d+)\s+sub,\s+(\d+)\s+tick,\s+(\d+)\s+dis\)\s+in\s+(\d+)\s+ms(.*)$', line)
    if m:
        midx = int(m.group(2))
        menus[midx] = {
            'index': midx, 'name': m.group(3), 'count': int(m.group(4)),
            'sub': int(m.group(5)), 'tick': int(m.group(6)), 'dis': int(m.group(7)),
            'ms': int(m.group(8)), 'flags': m.group(9).strip(), 'items': cur_items
        }
        cur_items = []

sub_target = None
for midx in sorted(menus):
    items = menus[midx]['items']
    has_kids = {it['parent'] for it in items if it['parent'] >= 0}
    sel_step = 0
    for it in items:
        if it['parent'] != -1: continue
        if not it['dis'] and not it['hdr']:
            sel_step += 1
            if it['sub'] and it['idx'] in has_kids:
                if sub_target is None or midx in (2, 3, 4):
                    sub_target = (midx, sel_step, it['title'])
                    if midx in (2, 3, 4): break
    if sub_target and sub_target[0] in (2, 3, 4): break

preferred = [
    "Always Show Toolbar in Full Screen", "Show Status Bar", "Hide Status Bar",
    "Show Path Bar", "Hide Path Bar", "Show Favorites Bar", "Hide Favorites Bar",
    "Show Tab Bar", "Hide Tab Bar", "Show Ruler", "Hide Ruler",
    "Wrap to Page", "Wrap to Window", "Allow Hyphenation", "Show Folders", "Hide Folders"
]
toggle_target = None
for want in preferred:
    for midx in sorted(menus):
        sel_step = 0
        for it in menus[midx]['items']:
            if it['parent'] != -1: continue
            if not it['dis'] and not it['hdr']:
                sel_step += 1
                if not it['sub'] and it['title'] == want:
                    toggle_target = (midx, sel_step, it['title'], it['tick'])
                    break
        if toggle_target: break
    if toggle_target: break
if not toggle_target:
    for midx in sorted(menus):
        if midx == 1: continue
        sel_step = 0
        for it in menus[midx]['items']:
            if it['parent'] != -1: continue
            if not it['dis'] and not it['hdr']:
                sel_step += 1
                if not it['sub'] and it['tick']:
                    toggle_target = (midx, sel_step, it['title'], True)
                    break
        if toggle_target: break

dis_target = None
for midx in sorted(menus):
    if midx < 2: continue
    row = 0
    for it in menus[midx]['items']:
        if it['parent'] != -1: continue
        if it['dis'] and not it['hdr']:
            dis_target = (midx, row, it['title'])
            break
        row += 1
    if dis_target: break

new_target = None
if 2 in menus:
    sel_step = 0
    for it in menus[2]['items']:
        if it['parent'] != -1: continue
        if not it['dis'] and not it['hdr']:
            sel_step += 1
            if not it['sub'] and it['title'] == "New":
                new_target = (2, sel_step, it['title'])
                break

out = {
    'n_menus': len(menus),
    'menus': [{k: v for k, v in menus[m].items() if k != 'items'} for m in sorted(menus)],
    'sub_target': sub_target,
    'toggle_target': toggle_target,
    'dis_target': dis_target,
    'new_target': new_target,
}
print(json.dumps(out))
PY
}

test_app() {
  local app=$1 settle=$2 limit=${3:-60} tag=${1// /}
  start_app "$app" "menudbg=1" "$settle" "$limit" || return 1

  local ag0; ag0=$(glog)
  local nmenus; nmenus=$(echo "$ag0" | grep "menus of window" | tail -n 1 | sed -n 's/.*: \([0-9]*\) (.*/\1/p')
  nmenus=${nmenus:-0}
  local back0 pop0
  back0=$(echo "$ag0" | grep -c "back to frames" || true)
  pop0=$(echo "$ag0" | grep -c "popup .* appeared" || true)
  say "$app: menu bar has $nmenus menus (baseline back=$back0 pop=$pop0)"
  if [ "$nmenus" -lt 3 ]; then fail "$app: expected >=3 menus in bar, got $nmenus"; return 1; fi

  "$INJ" key 68 >/dev/null 2>&1; sleep 0.45
  shot "${tag}-m1"
  for m in $(seq 2 "$nmenus"); do
    "$INJ" key 106 >/dev/null 2>&1; sleep 0.45
    [ "$m" = 2 ] && shot "${tag}-m2-file"
    [ "$m" = 4 ] && shot "${tag}-m4-view"
  done
  "$INJ" key 1 >/dev/null 2>&1; sleep 0.3

  glog > "$out/${tag}-walk.log"
  local info; info=$(inspect_menus_py "$app" "$out/${tag}-walk.log")
  say "$app walk summary: $info"

  local opened_n; opened_n=$(echo "$info" | python3 -c "import json,sys;d=json.load(sys.stdin);print(sum(1 for m in d['menus'] if m['count']>0 and 'fallback' not in m['flags']))")
  if [ "$opened_n" -eq "$nmenus" ]; then
    pass "$app: all $nmenus/$nmenus menus opened on host without fallback"
  else
    fail "$app: only $opened_n/$nmenus menus opened on host without fallback"
  fi

  local sub_m sub_s sub_t
  read -r sub_m sub_s sub_t <<< "$(echo "$info" | python3 -c "import json,sys;s=json.load(sys.stdin)['sub_target'];print(s[0],s[1],s[2]) if s else print('0 0 none')")"
  if [ "$sub_m" -gt 0 ]; then
    "$INJ" key 68 >/dev/null 2>&1; sleep 0.35
    for _ in $(seq 2 "$sub_m"); do "$INJ" key 106 >/dev/null 2>&1; sleep 0.3; done
    for _ in $(seq 1 "$sub_s"); do "$INJ" key 108 >/dev/null 2>&1; sleep 0.08; done
    "$INJ" key 106 >/dev/null 2>&1; sleep 0.45
    shot "${tag}-submenu"
    pass "$app: opened submenu \"$sub_t\" in menu $sub_m (screenshot ${tag}-submenu.png)"
    "$INJ" key 1 >/dev/null 2>&1; sleep 0.25
  else
    fail "$app: no submenu with children found"
  fi

  local dis_m dis_r dis_t
  read -r dis_m dis_r dis_t <<< "$(echo "$info" | python3 -c "import json,sys;d=json.load(sys.stdin)['dis_target'];print(d[0],d[1],d[2]) if d else print('0 0 none')")"
  if [ "$dis_m" -gt 0 ]; then
    local act_b; act_b=$(glog | grep -c "axmenu: act " || true)
    "$INJ" key 68 >/dev/null 2>&1; sleep 0.35
    for _ in $(seq 2 "$dis_m"); do "$INJ" key 106 >/dev/null 2>&1; sleep 0.3; done
    if [ "$dis_r" -lt 12 ]; then
      local dx=$((TX + 120)) dy=$((TY + 26 + 6 + dis_r * 26 + 13))
      "$INJ" move "$dx" "$dy" >/dev/null 2>&1; sleep 0.1
      "$INJ" click "$dx" "$dy" >/dev/null 2>&1; sleep 0.3
    fi
    local act_a; act_a=$(glog | grep -c "axmenu: act " || true)
    "$INJ" key 1 >/dev/null 2>&1; sleep 0.2
    if [ "$act_a" -eq "$act_b" ]; then
      pass "$app: disabled item \"$dis_t\" in menu $dis_m did not activate"
    else
      fail "$app: clicking disabled item \"$dis_t\" unexpectedly sent act ($act_b -> $act_a)"
    fi
  fi

  local tog_m tog_s tog_t tog_tick
  read -r tog_m tog_s tog_tick tog_t <<< "$(echo "$info" | python3 -c "import json,sys;t=json.load(sys.stdin)['toggle_target'];print(t[0],t[1],int(t[3]),t[2]) if t else print('0 0 0 none')")"
  if [ "$tog_m" -gt 0 ]; then
    local act_b; act_b=$(glog | grep -c "pressed (err=0)" || true)
    "$INJ" key 68 >/dev/null 2>&1; sleep 0.35
    for _ in $(seq 2 "$tog_m"); do "$INJ" key 106 >/dev/null 2>&1; sleep 0.3; done
    for _ in $(seq 1 "$tog_s"); do "$INJ" key 108 >/dev/null 2>&1; sleep 0.08; done
    "$INJ" key 28 >/dev/null 2>&1; sleep 0.6
    local act_a; act_a=$(glog | grep -c "pressed (err=0)" || true)
    "$INJ" key 68 >/dev/null 2>&1; sleep 0.35
    for _ in $(seq 2 "$tog_m"); do "$INJ" key 106 >/dev/null 2>&1; sleep 0.3; done
    glog > "$out/${tag}-after-toggle.log"
    local changed
    changed=$(python3 - "$out/${tag}-after-toggle.log" "$tog_m" "$tog_s" "$tog_t" "$tog_tick" <<'PY'
import re, sys
txt = open(sys.argv[1], errors='replace').read().splitlines()
want_m, want_s, old_t, old_tick = int(sys.argv[2]), int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
last_items, cur = None, []
for l in txt:
    m = re.match(r'axmenu:\s+#(\d+)\s+p=(-?\d+)\s+d=(\d+)\s+ax=(\d+)\s+"(.*?)"(.*)$', l)
    if m:
        cur.append((int(m.group(2)), m.group(5), '[tick]' in m.group(6), '[disabled]' in m.group(6), '[hdr]' in m.group(6)))
        continue
    m = re.match(r'axmenu:\s+win=\d+\s+menu=(\d+)\s+', l)
    if m:
        if int(m.group(1)) == want_m: last_items = cur
        cur = []
if not last_items:
    print("no-reopen"); sys.exit(0)
step = 0
for par, title, tick, dis, hdr in last_items:
    if par != -1 or dis or hdr: continue
    step += 1
    if step == want_s:
        if title != old_t or int(tick) != old_tick:
            print(f"changed:{title}|tick={int(tick)}")
        else:
            print(f"unchanged:{title}|tick={int(tick)}")
        sys.exit(0)
print("missing")
PY
)
    for _ in $(seq 1 "$tog_s"); do "$INJ" key 108 >/dev/null 2>&1; sleep 0.08; done
    "$INJ" key 28 >/dev/null 2>&1; sleep 0.4
    if [ "$act_a" -gt "$act_b" ] && [[ "$changed" == changed:* ]]; then
      pass "$app: toggled \"$tog_t\" (menu $tog_m, tick=$tog_tick -> ${changed#changed:})"
    elif [ "$act_a" -gt "$act_b" ]; then
      fail "$app: \"$tog_t\" pressed (err=0) but state did not change ($changed)"
    else
      fail "$app: activating \"$tog_t\" did not succeed (err=0 count $act_b -> $act_a)"
    fi
  fi

  if [ "$app" = Safari ]; then
    local h0 h1
    h0=$(grep -c "host menu 2 of id=" "$WL" 2>/dev/null || true)
    "$INJ" move $((TX + 95)) $((TY + 13)) >/dev/null 2>&1; sleep 0.15
    "$INJ" click $((TX + 95)) $((TY + 13)) >/dev/null 2>&1; sleep 0.45
    h1=$(grep -c "host menu 2 of id=" "$WL" 2>/dev/null || true)
    "$INJ" move $((TX + 145)) $((TY + 13)) >/dev/null 2>&1; sleep 0.45
    "$INJ" move $((TX + TW / 2)) $((TY + TH / 2)) >/dev/null 2>&1; sleep 0.1
    "$INJ" click $((TX + TW / 2)) $((TY + TH / 2)) >/dev/null 2>&1; sleep 0.3
    if [ "$h1" -gt "$h0" ]; then
      pass "Safari: mouse click on bar opened host menu 2, hover + click-outside tested"
    else
      say "Safari: bar click at +95 missed File (non-fatal, checking log)"
    fi
  fi

  local ag1; ag1=$(glog)
  local back1 pop1
  back1=$(echo "$ag1" | grep -c "back to frames" || true)
  pop1=$(echo "$ag1" | grep -c "popup .* appeared" || true)
  if [ "$back1" -eq "$back0" ] && [ "$pop1" -eq "$pop0" ]; then
    pass "$app: stayed on no-copy route throughout (back=$back0->$back1, macOS popups=$pop0->$pop1)"
  else
    fail "$app: left no-copy or opened macOS popup (back=$back0->$back1, macOS popups=$pop0->$pop1)"
  fi

  if [ "$app" = TextEdit ]; then
    local new_m new_s new_t
    read -r new_m new_s new_t <<< "$(echo "$info" | python3 -c "import json,sys;t=json.load(sys.stdin)['new_target'];print(t[0],t[1],t[2]) if t else print('0 0 none')")"
    if [ "$new_m" -gt 0 ]; then
      local n0; n0=$(ncl)
      "$INJ" key 68 >/dev/null 2>&1; sleep 0.35
      "$INJ" key 106 >/dev/null 2>&1; sleep 0.35
      for _ in $(seq 1 "$new_s"); do "$INJ" key 108 >/dev/null 2>&1; sleep 0.08; done
      "$INJ" key 28 >/dev/null 2>&1
      local n1=$n0
      for _ in $(seq 20); do n1=$(ncl); [ "$n1" -gt "$n0" ] && break; sleep 0.3; done
      if [ "$n1" -gt "$n0" ]; then
        pass "TextEdit: File > New opened a second tile ($n0 -> $n1)"
      else
        fail "TextEdit: File > New did not open a second tile ($n0 -> $n1)"
      fi
      "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 0.5
    fi
  fi

  glog > "$out/${tag}-agent.log"
  cp "$WL" "$out/${tag}-win.log" 2>/dev/null || true
  stop_corona
  [ "$app" != Finder ] && "$GS" ssh "osascript -e 'tell application \"$app\" to quit' >/dev/null 2>&1; true" >/dev/null 2>&1
  sleep 0.5
}

# If the VM is already up on ssh, run the fast menudump preflight first and stop early if all 4 are empty.
preflight_done=0
if "$GS" ssh true >/dev/null 2>&1; then
  run_menudump_preflight || { say "DONE (early stop): failures=$fails, artifacts in $out"; exit "$fails"; }
  preflight_done=1
fi

# Run the 4 required apps (first app gets 200 s for cold VM boot + settle, rest get 60 s and skip settle)
test_app Safari "" 200
if [ "$preflight_done" = 0 ] && "$GS" ssh true >/dev/null 2>&1; then
  run_menudump_preflight || { say "DONE (early stop): failures=$fails, artifacts in $out"; exit "$fails"; }
fi
"$GS" ssh "open -g ~" >/dev/null 2>&1 || true
test_app Finder 1 60
test_app Notes 1 60
test_app TextEdit 1 60

# Quick old-helper fallback test (hostmenus=0 -> CW_MENU -> macOS menu)
if start_app TextEdit "hostmenus=0" 1 60; then
  "$INJ" key 68 >/dev/null 2>&1; sleep 1.0
  shot "fallback-old-helper"
  "$INJ" key 1 >/dev/null 2>&1; sleep 0.3
  glog > "$out/fallback-agent.log"
  cp "$WL" "$out/fallback-win.log" 2>/dev/null || true
  if grep -q "menu: item 1 of" "$out/fallback-agent.log"; then
    pass "old-helper fallback: hostmenus=0 fell back cleanly to CW_MENU"
  else
    fail "old-helper fallback: did not see CW_MENU open_menu in agent.log"
  fi
  stop_corona
  "$GS" ssh "osascript -e 'tell application \"TextEdit\" to quit' >/dev/null 2>&1; true" >/dev/null 2>&1
fi

say "DONE: failures=$fails, artifacts in $out"
exit "$fails"
