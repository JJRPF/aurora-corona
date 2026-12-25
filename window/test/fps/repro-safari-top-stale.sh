#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# repro-safari-top-stale.sh [OUTDIR|TAG]:
# Fast A/B repro for the Safari top-toolbar stale band on black<->white tab switch:
#   - Arms: noloop1 (M2V_NO_FEEDBACK_LOOP=1) vs noloop0 (M2V_NO_FEEDBACK_LOOP=0)
#   - Uses the new timestamped QEMU binary (qemu-path-def.txt, fallback qemu-path.txt)
#     with M2V_SUBMIT_DEEP=1 and REIMS_RING_ASYNC_FENCE=0 REIMS_RING_TILED_MOD=0
#   - Sets up a clean 2-tab Safari window:
#       Tab 1 (left):  http://10.0.2.2:8099/scroll.html (white toolbar/content)
#       Tab 2 (right): http://10.0.2.2:8099/full.html   (black toolbar/animated content)
#   - Switches tabs by clicking the tab bar (NEVER hovering the top toolbar above it),
#     takes a grim "before-hover" screenshot with cursor parked in the content area,
#     then sweeps the cursor across the top toolbar (below y=3pt so host bar.inc never opens),
#     returns cursor to the same parked spot, and takes an "after-hover" grim screenshot.
#   - Measures pixel diff and luma shift in the top toolbar strip before vs after hover.
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
B="$HOME/.local/share/corona-reims-fps-out"
DEFAULT_TAG="repro-safari-top-stale-$(date +%Y%m%d-%H%M)"
case "${1:-$DEFAULT_TAG}" in
  /*) OUT="$1" ;;
  *)  OUT="$B/${1:-$DEFAULT_TAG}" ;;
esac

QEMU="${CORONA_NOCOPY_QEMU:-$(cat "$B/qemu-path-def.txt" 2>/dev/null || cat "$B/qemu-path.txt" 2>/dev/null)}"
WL="$HOME/.cache/corona/win.log"
QL="$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log"
INJ="$ROOT/window/host/inject"

unset M2V_STALL_TRACE M2V_PASS_SCISSOR_LOG REIMS_PASS_DEPS_LOG REIMS_PASS_DEPS_ALWAYS M2V_PASS_TIMES REIMS_VGPU_TRACE

mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1
cd "$ROOT"

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }

# --- Pre-flight checks ---
avail=$(free -m | awk '/^Mem:/{print $7}')
[ "${avail:-0}" -ge 9500 ] || { say "REFUSING: ${avail} MB available, need 9500"; exit 1; }
pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && {
  say "REFUSING: a corona or QEMU session is already running"
  exit 1
}
[ -n "$QEMU" ] && [ -x "$QEMU" ] || { say "REFUSING: missing executable QEMU: ${QEMU:-<unset>}"; exit 1; }

if [ ! -x "$ROOT/window/host/corona-win" ] || [ ! -x "$ROOT/window/host/inject" ]; then
  say "building window/host helpers"
  make -C "$ROOT/window/host" || { say "FAILED: make -C window/host"; exit 1; }
fi
if [ ! -x "$ROOT/window/agent/out/winstream" ]; then
  say "building window/agent/out/winstream"
  "$ROOT/window/agent/build.sh" winstream || { say "FAILED: build.sh winstream"; exit 1; }
fi

say "REPRO Safari top-toolbar stale band | OUT=$OUT"
say "QEMU=$QEMU"

CUR_SP=""
WPID=""

stop_arm() {
  if [ -n "$WPID" ]; then
    kill "$WPID" 2>/dev/null || true
    wait "$WPID" 2>/dev/null || true
    WPID=""
  fi
  if [ -n "$CUR_SP" ] && [ -d "$CUR_SP" ]; then
    for f in corona hold khld http; do
      if [ -f "$CUR_SP/$f.pid" ]; then
        local p
        p=$(cat "$CUR_SP/$f.pid" 2>/dev/null || true)
        [ -n "$p" ] && kill "$p" 2>/dev/null || true
        rm -f "$CUR_SP/$f.pid"
      fi
    done
  fi
  gssh 'launchctl kill TERM gui/$(id -u)/corona.agent' >/dev/null 2>&1 || true
  sleep 2
  (cd "$ROOT" && ./scripts/corona stop >/dev/null 2>&1 || true; window/test/nocopy-hl.sh stop >/dev/null 2>&1 || true)
  for _ in $(seq 30); do
    pgrep -f "[q]emu-system-aarch64.*macos-nocopy" >/dev/null || break
    sleep 1
  done
  sleep 2
}

trap 'say "interrupted — cleaning up"; stop_arm; exit 130' INT TERM

pin_watcher() {
  local log="$1" envlog="$2"
  local pinned=""
  while true; do
    local pid
    pid=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -n 1)
    if [ -n "$pid" ] && [ "$pid" != "$pinned" ]; then
      taskset -apc 4-9 "$pid" >> "$log" 2>&1 || true
      tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | grep -E '^(M2V_|REIMS_)' | sort > "$envlog" || true
      pinned="$pid"
    elif [ -n "$pinned" ] && kill -0 "$pinned" 2>/dev/null; then
      taskset -apc 4-9 "$pinned" >/dev/null 2>&1 || true
    fi
    sleep 2
  done
}

hl_mon_info() {
  hyprctl monitors -j 2>/dev/null | python3 -c '
import json, sys
ms = json.load(sys.stdin)
hl = next((m for m in ms if m.get("name") == "HEADLESS-1"), None)
if not hl:
    print("-1 -1")
else:
    print(hl.get("id", -1), hl.get("activeWorkspace", {}).get("id", -1))
' 2>/dev/null || echo "-1 -1"
}

tile_list() {
  local hl_id hl_ws
  read -r hl_id hl_ws < <(hl_mon_info)
  hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
hl_id = int(sys.argv[1])
cs = [
    c for c in json.load(sys.stdin)
    if c.get("mapped")
    and not c.get("workspace", {}).get("name", "").startswith("special:")
    and not c.get("class", "").startswith("reims")
    and c.get("monitor") == hl_id
    and c.get("size", [0, 0])[0] > 200
    and c.get("size", [0, 0])[1] > 200
]
cs.sort(key=lambda c: c["at"][0])
for c in cs:
    print(c["address"], c["at"][0], c["at"][1], c["size"][0], c["size"][1])
' "$hl_id" 2>/dev/null || true
}

tile_geom() {
  local line
  line=$(tile_list | head -n 1)
  if [ -z "$line" ]; then
    echo "0 0 0 0 0"
  else
    read -r _addr x y w h <<< "$line"
    echo "$x $y $w $h 1"
  fi
}

ensure_on_headless() {
  local hl_id hl_ws
  read -r hl_id hl_ws < <(hl_mon_info)
  [ "$hl_id" -ge 0 ] && [ "$hl_ws" -ge 0 ] || { say "FATAL: HEADLESS-1 not found"; return 1; }
  local addrs
  addrs=$(hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
for c in json.load(sys.stdin):
    if c.get("mapped") and not c.get("workspace", {}).get("name", "").startswith("special:") and not c.get("class", "").startswith("reims"):
        print(c["address"])
' 2>/dev/null)
  for addr in $addrs; do
    hyprctl dispatch "hl.dsp.window.move({ workspace = '$hl_ws', window = 'address:$addr' })" >/dev/null 2>&1 || true
    hyprctl dispatch movetoworkspace "${hl_ws},address:${addr}" >/dev/null 2>&1 || true
  done
  hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true
  hyprctl dispatch focusmonitor HEADLESS-1 >/dev/null 2>&1 || true
  sleep 1.5
}

last_title() {
  grep -a "title id=" "$WL" 2>/dev/null | tail -n 1 | sed 's/.*title id=[0-9]* //' || echo "<none>"
}

analyze_pair() {
  local arm="$1" step="$2" p_before="$3" p_after="$4" tx="$5" ty="$6" tw="$7" th="$8" tsv="$9"
  python3 - "$arm" "$step" "$p_before" "$p_after" "$tx" "$ty" "$tw" "$th" "$tsv" <<'PY'
import struct, sys, zlib

arm, step, p_before, p_after, tx, ty, tw, th, tsv = sys.argv[1:]
tx, ty, tw, th = int(tx), int(ty), int(tw), int(th)

def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c

def load_png(path):
    data = open(path, "rb").read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"bad PNG: {path}"
    pos = 8
    idat = bytearray()
    w = h = bd = ct = 0
    while pos < len(data):
        ln, tp = struct.unpack(">I4s", data[pos:pos+8])
        chunk = data[pos+8:pos+8+ln]
        pos += 12 + ln
        if tp == b"IHDR":
            w, h, bd, ct = struct.unpack(">IIBB", chunk[:10])
        elif tp == b"IDAT":
            idat.extend(chunk)
        elif tp == b"IEND":
            break
    assert bd == 8 and ct in (2, 6), f"unsupported PNG bd={bd} ct={ct}"
    bpp = 3 if ct == 2 else 4
    stride = w * bpp
    raw = zlib.decompress(bytes(idat))
    # Only decode top 600 px rows (we analyze toolbar, tab bar, and upper content).
    max_y = min(h, (ty + 260) * 2 + 16)
    out = bytearray(max_y * stride)
    prev = bytes(stride)
    for y in range(max_y):
        flt = raw[y * (stride + 1)]
        row = bytearray(raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)])
        if flt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif flt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif flt == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + paeth(a, b, c)) & 0xFF
        elif flt != 0:
            raise ValueError(f"unknown filter {flt}")
        out[y * stride : (y + 1) * stride] = row
        prev = row
    return w, h, bpp, out

w1, h1, b1, buf1 = load_png(p_before)
w2, h2, b2, buf2 = load_png(p_after)
assert (w1, h1) == (w2, h2), f"size mismatch {w1}x{h1} vs {w2}x{h2}"
scale = 2 if w1 >= 2400 else 1

# Coordinates in output pixels (scale=2 on 3024x1964).
x0 = max(0, (tx + 80) * scale)
x1 = min(w1, (tx + tw - 80) * scale)
# Top Safari toolbar (URL bar / Liquid Glass area): ty+6 .. ty+48 pt -> y=36..120 px for ty=12
top_y0, top_y1 = (ty + 6) * scale, (ty + 48) * scale
# Tab bar: ty+56 .. ty+80 pt -> y=136..184 px for ty=12
tab_y0, tab_y1 = (ty + 56) * scale, (ty + 80) * scale
# Web content upper band: ty+110 .. ty+220 pt -> y=244..464 px
cnt_y0, cnt_y1 = (ty + 110) * scale, (ty + 220) * scale

def band_luma(buf, bpp, y0, y1):
    stride = w1 * bpp
    tot = cnt = 0
    for y in range(y0, y1, 2):
        base = y * stride
        for x in range(x0, x1, 4):
            o = base + x * bpp
            tot += (buf[o] * 77 + buf[o+1] * 150 + buf[o+2] * 29) >> 8
            cnt += 1
    return tot / max(cnt, 1)

def band_diff_pct(y0, y1, thresh=30):
    s1, s2 = w1 * b1, w2 * b2
    diff = tot = 0
    for y in range(y0, y1, 2):
        r1, r2 = y * s1, y * s2
        for x in range(x0, x1, 4):
            o1, o2 = r1 + x * b1, r2 + x * b2
            d = abs(buf1[o1] - buf2[o2]) + abs(buf1[o1+1] - buf2[o2+1]) + abs(buf1[o1+2] - buf2[o2+2])
            if d > thresh:
                diff += 1
            tot += 1
    return 100.0 * diff / max(tot, 1)

top_b = band_luma(buf1, b1, top_y0, top_y1)
top_a = band_luma(buf2, b2, top_y0, top_y1)
tab_b = band_luma(buf1, b1, tab_y0, tab_y1)
tab_a = band_luma(buf2, b2, tab_y0, tab_y1)
cnt_b = band_luma(buf1, b1, cnt_y0, cnt_y1)
top_diff = band_diff_pct(top_y0, top_y1, thresh=30)
tab_diff = band_diff_pct(tab_y0, tab_y1, thresh=30)
top_dluma = top_a - top_b
split_b = abs(top_b - tab_b)
split_a = abs(top_a - tab_a)

stale = (top_diff >= 10.0) or (abs(top_dluma) >= 25.0)
verdict = "STALE_REPRODUCED" if stale else "CLEAN"

print(
    f"  [{arm}/{step}] {verdict:16s} | top_luma {top_b:5.1f}->{top_a:5.1f} (d={top_dluma:+5.1f}) "
    f"top_diff={top_diff:5.1f}% | tab_luma {tab_b:5.1f}->{tab_a:5.1f} (diff={tab_diff:4.1f}%) "
    f"| |top-tab| {split_b:4.1f}->{split_a:4.1f} | content={cnt_b:5.1f}"
)
with open(tsv, "a") as out:
    out.write(
        f"{arm}\t{step}\t{verdict}\t{top_b:.1f}\t{top_a:.1f}\t{top_dluma:+.1f}\t{top_diff:.1f}\t"
        f"{tab_b:.1f}\t{tab_a:.1f}\t{tab_diff:.1f}\t{split_b:.1f}\t{split_a:.1f}\t{cnt_b:.1f}\n"
    )
PY
}

printf 'arm\tstep\tverdict\ttop_before\ttop_after\ttop_dluma\ttop_diff_pct\ttab_before\ttab_after\ttab_diff_pct\tsplit_before\tsplit_after\tcontent_luma\n' > "$OUT/results.tsv"
printf 'arm\tnoloop_env\tdeep_env\tbar_shown\ttile_geom\n' > "$OUT/env.tsv"

run_arm() {
  local arm="$1" noloop_val="$2"
  local adir="$OUT/$arm"
  CUR_SP="$adir/pids"
  mkdir -p "$CUR_SP"
  local rep_log="$adir/rep.log"
  local pin_log="$adir/pcore-pin.log"
  local env_log="$adir/qemu-env.txt"
  : > "$rep_log"

  say "================================================================="
  say "ARM $arm (M2V_NO_FEEDBACK_LOOP=$noloop_val)"
  say "================================================================="

  HL_MODE=3024x1964@120 HL_SCALE=2 window/test/nocopy-hl.sh start || { say "FAILED: nocopy-hl.sh start"; stop_arm; exit 1; }
  # shellcheck disable=SC1090
  . ~/.cache/corona-nocopy/env
  export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
  export INJECT_W=1512 INJECT_H=982
  hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true

  (setsid python3 "$ROOT/window/test/fps/repserver.py" 8099 "$rep_log" >/dev/null 2>&1 & echo $! > "$CUR_SP/http.pid")
  (setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 < /dev/null & echo $! > "$CUR_SP/hold.pid")
  (setsid "$INJ" key hold >/dev/null 2>&1 < /dev/null & echo $! > "$CUR_SP/khld.pid")
  sleep 1

  pin_watcher "$pin_log" "$env_log" &
  WPID=$!

  (env CORONA_NOCOPY_QEMU="$QEMU" \
       M2V_NO_FEEDBACK_LOOP="$noloop_val" \
       M2V_SUBMIT_DEEP=1 \
       REIMS_RING_ASYNC_FENCE=0 \
       REIMS_RING_TILED_MOD=0 \
       CORONA_AGENT_ARGS="sckidle=stop" \
       setsid ./scripts/corona open Safari nocopy=on > "$adir/open.log" 2>&1 < /dev/null & echo $! > "$CUR_SP/corona.pid")

  for _ in $(seq 150); do
    grep -qE "is on the screen|not starting|ERROR" "$adir/open.log" 2>/dev/null && break
    sleep 1
  done
  grep -q "is on the screen" "$adir/open.log" || {
    say "FAILED: corona open Safari on $arm"
    tail -n 20 "$adir/open.log"
    stop_arm
    exit 1
  }

  ensure_on_headless || { stop_arm; exit 1; }

  # Close any extra restored Safari windows so exactly 1 window sits on HEADLESS-1.
  for _ in 1 2 3 4; do
    local lines cnt
    lines=$(tile_list)
    cnt=$(printf '%s\n' "$lines" | grep -c .)
    [ "$cnt" -le 1 ] && break
    local victim_x victim_y
    read -r _va vx vy vw vh <<< "$(printf '%s\n' "$lines" | tail -n 1)"
    victim_x=$((vx + vw / 2)); victim_y=$((vy + vh / 2))
    say "  closing extra Safari window at $victim_x,$victim_y"
    "$INJ" click "$victim_x" "$victim_y" >/dev/null 2>&1; sleep 0.5
    "$INJ" key +125 +42 17 -42 -125 >/dev/null 2>&1; sleep 1.5
  done

  read -r old_addr tx ty tw th <<< "$(tile_list | head -n 1)"
  say "  initial tile: addr=${old_addr:-none} x=${tx:-0} y=${ty:-0} w=${tw:-0} h=${th:-0}"
  if [ -z "${old_addr:-}" ] || [ "${tw:-0}" -le 200 ] || [ "${th:-0}" -le 200 ]; then
    say "FATAL: invalid tile geometry on HEADLESS-1"
    stop_arm
    exit 1
  fi

  # Verify QEMU actually received the requested M2V_NO_FEEDBACK_LOOP value.
  local noloop_seen deep_seen
  noloop_seen=$(grep "^M2V_NO_FEEDBACK_LOOP=" "$env_log" 2>/dev/null || echo "MISSING")
  deep_seen=$(grep "^M2V_SUBMIT_DEEP=" "$env_log" 2>/dev/null || echo "MISSING")
  say "  QEMU env check: $noloop_seen | $deep_seen"
  if [ "$noloop_seen" != "M2V_NO_FEEDBACK_LOOP=$noloop_val" ]; then
    say "FATAL: expected M2V_NO_FEEDBACK_LOOP=$noloop_val in QEMU /proc/environ, got '$noloop_seen'"
    stop_arm
    exit 1
  fi

  # Open a brand new clean 1-tab Safari window (Cmd+N) and close the old restored window
  # so we have deterministic 2-tab positions (Tab 1 left = scroll.html, Tab 2 right = full.html).
  "$INJ" click "$((tx + tw / 2))" "$((ty + th / 2))" >/dev/null 2>&1; sleep 0.4
  "$INJ" key +125 49 -125 >/dev/null 2>&1
  local got_second=0
  for _ in $(seq 16); do
    if [ "$(tile_list | grep -c .)" -ge 2 ]; then
      got_second=1
      break
    fi
    sleep 0.5
  done
  if [ "$got_second" = 1 ]; then
    local ox oy ow oh
    read -r _oa ox oy ow oh <<< "$(tile_list | grep "^$old_addr " | head -n 1)"
    if [ -n "${ox:-}" ]; then
      say "  closing old restored Safari window ($old_addr) to keep clean 1-tab window"
      "$INJ" click "$((ox + ow / 2))" "$((oy + oh / 2))" >/dev/null 2>&1; sleep 0.4
      "$INJ" key +125 +42 17 -42 -125 >/dev/null 2>&1
      for _ in $(seq 12); do
        [ "$(tile_list | grep -c .)" -le 1 ] && break
        sleep 0.5
      done
    fi
  else
    say "  WARNING: Cmd+N did not open a second Safari window; continuing with existing window"
  fi

  read -r tx ty tw th on_hl < <(tile_geom)
  local cx=$((tx + tw / 2))
  local cy=$((ty + th / 2))
  local tab_y=$((ty + 67))
  local tab1_x=$((tx + tw / 4))
  local tab2_x=$((tx + 3 * tw / 4))
  local bar_y=$((ty + 26))
  say "  clean tile: x=$tx y=$ty w=$tw h=$th | neutral=($cx,$cy) tab1=($tab1_x,$tab_y) tab2=($tab2_x,$tab_y) toolbar_y=$bar_y"

  # Open scroll.html as Tab 2, then click Start Page (Tab 1) and Cmd+W it -> leaves only [scroll.html].
  "$INJ" click "$cx" "$cy" >/dev/null 2>&1; sleep 0.3
  gssh "open -a Safari http://10.0.2.2:8099/scroll.html" >/dev/null 2>&1 || true
  sleep 2.5
  if [ "$got_second" = 1 ]; then
    "$INJ" click "$tab1_x" "$tab_y" >/dev/null 2>&1; sleep 0.4
    "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 0.8
  fi
  # Open full.html as Tab 2 -> leaves exactly 2 tabs: [scroll.html (left, white) | full.html (right, dark)].
  gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
  sleep 2.5
  "$INJ" move "$cx" "$cy" >/dev/null 2>&1; sleep 0.8
  say "  setup complete, active title: $(last_title)"

  hover_toolbar_and_park() {
    # Sweep across Safari's top toolbar (y = ty + 26 pt, well below y < ty + 3 pt so host bar.inc never shows),
    # then return cursor to the same parked content spot (cx, cy).
    "$INJ" move "$((tx + tw / 3))" "$bar_y" >/dev/null 2>&1; sleep 0.25
    "$INJ" move "$((tx + tw / 2))" "$bar_y" >/dev/null 2>&1; sleep 0.25
    "$INJ" move "$((tx + 2 * tw / 3))" "$bar_y" >/dev/null 2>&1; sleep 0.25
    "$INJ" move "$cx" "$cy" >/dev/null 2>&1; sleep 0.7
  }

  do_transition() {
    local idx="$1" name="$2" click_x="$3"
    local p_bef="$adir/${idx}-${name}-before-hover.png"
    local p_aft="$adir/${idx}-${name}-after-hover.png"
    # Click tab bar (NEVER hovering toolbar above it), then immediately park cursor in content area.
    "$INJ" click "$click_x" "$tab_y" >/dev/null 2>&1; sleep 0.15
    "$INJ" move "$cx" "$cy" >/dev/null 2>&1; sleep 1.8
    say "  transition $idx ($name): clicked ($click_x,$tab_y) -> title=$(last_title)"
    grim -o HEADLESS-1 "$p_bef" 2>/dev/null || { say "FATAL: grim $p_bef failed"; stop_arm; exit 1; }
    hover_toolbar_and_park
    grim -o HEADLESS-1 "$p_aft" 2>/dev/null || { say "FATAL: grim $p_aft failed"; stop_arm; exit 1; }
    analyze_pair "$arm" "${idx}-${name}" "$p_bef" "$p_aft" "$tx" "$ty" "$tw" "$th" "$OUT/results.tsv"
  }

  do_transition "01" "dark-to-white"  "$tab1_x"
  do_transition "02" "white-to-dark"  "$tab2_x"
  do_transition "03" "dark-to-white2" "$tab1_x"
  do_transition "04" "white-to-dark2" "$tab2_x"

  local bar_shown
  bar_shown=$(grep -a -c "bar of id=.* shown" "$WL" 2>/dev/null || true)
  bar_shown=${bar_shown:-0}
  say "  [$arm] host bar.inc shown count: $bar_shown"
  printf '%s\t%s\t%s\t%s\t%s,%s,%s,%s\n' "$arm" "$noloop_seen" "$deep_seen" "$bar_shown" "$tx" "$ty" "$tw" "$th" >> "$OUT/env.tsv"

  cp "$WL" "$adir/win.log" 2>/dev/null || true
  gssh 'cat ~/.corona/agent.log' > "$adir/agent.log" 2>/dev/null || true
  cp "$QL" "$adir/qemu.log" 2>/dev/null || true

  stop_arm
}

run_arm noloop1 1
run_arm noloop0 0

python3 - "$OUT/results.tsv" "$OUT/env.tsv" <<'PY' | tee "$OUT/report.txt"
import csv, sys

res = list(csv.DictReader(open(sys.argv[1]), delimiter="\t"))
env = list(csv.DictReader(open(sys.argv[2]), delimiter="\t"))

print("\n============ SAFARI TOP-TOOLBAR STALE BAND REPRO SUMMARY ============")
print("\n-- Arms & Host Bar Check --")
for r in env:
    print(f"  {r['arm']:8s} | {r['noloop_env']:22s} | {r['deep_env']:18s} | host_bar_shown={r['bar_shown']} | tile={r['tile_geom']}")

print("\n-- Top Toolbar Before vs After Hover (y = ty+6..48 pt) --")
hdr = f"{'arm':8s} {'step':18s} {'verdict':16s} {'top_bef':>7s} {'top_aft':>7s} {'dLuma':>6s} {'topDiff':>7s} {'tab_bef':>7s} {'|top-tab|':>11s} {'content':>7s}"
print(hdr)
print("-" * len(hdr))
counts = {}
for r in res:
    counts.setdefault(r["arm"], [0, 0])
    counts[r["arm"]][1] += 1
    if r["verdict"] == "STALE_REPRODUCED":
        counts[r["arm"]][0] += 1
    sp = f"{float(r['split_before']):4.1f}->{float(r['split_after']):4.1f}"
    print(
        f"{r['arm']:8s} {r['step']:18s} {r['verdict']:16s} "
        f"{float(r['top_before']):7.1f} {float(r['top_after']):7.1f} {r['top_dluma']:>6s} "
        f"{float(r['top_diff_pct']):6.1f}% {float(r['tab_before']):7.1f} {sp:>11s} {float(r['content_luma']):7.1f}"
    )

print("\n-- Arm Verdict --")
for arm in ("noloop1", "noloop0"):
    if arm in counts:
        s, n = counts[arm]
        print(f"  {arm:8s}: {s}/{n} transitions showed stale top toolbar before hover")
print("=====================================================================")
PY

say "DONE: $OUT"
