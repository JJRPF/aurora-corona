#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# ab-submit-deep.sh [OUTDIR|TAG]: Same-day A/B test of M2V_SUBMIT_DEEP=0 vs 1
# (desk-8.md Item D) on a single timestamped QEMU build with all diagnostic probes OFF,
# QEMU threads pinned to M2 Pro P-cores (4-9), 1 VM boot per arm (~5 min total):
#   1) scroll.html (FPS_SCROLL=cont, downward-first dir=12, 2.5 s warmup + 12 s measured)
#   2) full.html   (5 s settle + 12 s measured)
#   3) type.html   (18 keys @ 150 ms -> input-to-picture probe-sample latency)
#   4) post-measurement grim screenshots (scroll -> full transition) + PNG sanity check
#      (strictly AFTER all FPS/latency measurements so wlr-screencopy cannot cap Safari to 30 fps)
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
B="$HOME/.local/share/corona-reims-fps-out"
DEFAULT_TAG="ab-submit-deep-$(date +%Y%m%d-%H%M)"
case "${1:-$DEFAULT_TAG}" in
  /*) OUT="$1" ;;
  *)  OUT="$B/${1:-$DEFAULT_TAG}" ;;
esac

QEMU="${CORONA_NOCOPY_QEMU:-$(cat "$B/qemu-path-submit-deep.txt" 2>/dev/null || cat "$B/qemu-path.txt" 2>/dev/null)}"
WL="$HOME/.cache/corona/win.log"
QL="$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log"
QMP="$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"
INJ="$ROOT/window/host/inject"

# Explicitly keep all diagnostic probes OFF for clean A/B timing.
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
strings "$QEMU" | grep -q "M2V_SUBMIT_DEEP" || { say "REFUSING: QEMU binary lacks M2V_SUBMIT_DEEP: $QEMU"; exit 1; }

# Auto-build host/agent helpers in this worktree if missing.
if [ ! -x "$ROOT/window/host/corona-win" ] || [ ! -x "$ROOT/window/host/inject" ]; then
  say "building window/host helpers"
  make -C "$ROOT/window/host" || { say "FAILED: make -C window/host"; exit 1; }
fi
if [ ! -x "$ROOT/window/agent/out/winstream" ]; then
  say "building window/agent/out/winstream"
  "$ROOT/window/agent/build.sh" winstream || { say "FAILED: build.sh winstream"; exit 1; }
fi

say "A/B M2V_SUBMIT_DEEP=0 vs 1 | OUT=$OUT"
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
    for f in scroll corona hold khld http; do
      if [ -f "$CUR_SP/$f.pid" ]; then
        local p
        p=$(cat "$CUR_SP/$f.pid" 2>/dev/null || true)
        if [ -n "$p" ]; then
          [ "$f" = "scroll" ] && kill -- -"$p" 2>/dev/null || true
          kill "$p" 2>/dev/null || true
        fi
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
      echo "=== BEFORE [$(date +%T)] found QEMU pid=$pid ===" >> "$log"
      ps -L -o tid,psr,comm -p "$pid" >> "$log" 2>&1 || true
      echo "=== PIN [$(date +%T)] taskset -apc 4-9 $pid ===" >> "$log"
      taskset -apc 4-9 "$pid" >> "$log" 2>&1 || true
      tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | grep -E '^(M2V_|REIMS_)' | sort > "$envlog" || true
      pinned="$pid"
    elif [ -n "$pinned" ] && kill -0 "$pinned" 2>/dev/null; then
      taskset -apc 4-9 "$pinned" >/dev/null 2>&1 || true
      echo "=== AFTER [$(date +%T)] ===" >> "$log"
      ps -L -o tid,psr,comm -p "$pinned" >> "$log" 2>&1 || true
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

tile_geom() {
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
if not cs:
    print("0 0 0 0 0")
else:
    c = cs[0]
    print(c["at"][0], c["at"][1], c["size"][0], c["size"][1], 1)
' "$hl_id" 2>/dev/null || echo "0 0 0 0 0"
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

qmp_write_counts() {
  python3 - "$QMP" <<'PY' >/dev/null 2>&1 || true
import json, socket, sys
s = socket.socket(socket.AF_UNIX)
s.settimeout(3.0)
s.connect(sys.argv[1])
f = s.makefile("rw")
f.readline()
def cmd(c):
    f.write(json.dumps(c) + "\n")
    f.flush()
    while True:
        l = json.loads(f.readline())
        if "return" in l or "error" in l:
            return l
cmd({"execute": "qmp_capabilities"})
cmd({"execute": "qom-set", "arguments": {"path": "/machine/peripheral/gfx", "property": "x-write-counts", "value": True}})
PY
}

win_lines() { wc -l < "$WL" 2>/dev/null | tr -d ' \r\n' || echo 0; }
agent_lines() { gssh 'wc -l < ~/.corona/agent.log 2>/dev/null || echo 0' 2>/dev/null | tr -d ' \r\n' || echo 0; }
rep_lines() { wc -l < "$1" 2>/dev/null | tr -d ' \r\n' || echo 0; }

parse_fps_phase() {
  local arm="$1" phase="$2" wseg="$3" aseg="$4" rseg="$5" pace="$6" tsv="$7"
  python3 - "$arm" "$phase" "$wseg" "$aseg" "$rseg" "$pace" "$tsv" <<'PY'
import re, sys

arm, phase, wseg, aseg, rseg, pace, tsv = sys.argv[1:]
wtxt = open(wseg, errors="replace").read()
atxt = open(aseg, errors="replace").read()
rtxt = open(rseg, errors="replace").read()

rates = [tuple(map(float, m)) for m in re.findall(
    r"ring shows ([\d.]+)/s, of them with a different picture ([\d.]+)/s", wtxt)]
gaps = [tuple(map(float, m)) for m in re.findall(
    r"gaps between different pictures: p50 ([\d.]+) ms p95 ([\d.]+) ms longest ([\d.]+) ms \(n=(\d+)\)", wtxt)]
drops_w = len(re.findall(r"back to frames|no-copy not possible", wtxt))
drops_a = len(re.findall(r"back to frames|host cannot use the no-copy", atxt))

shows_avg = sum(r[0] for r in rates) / len(rates) if rates else 0.0
diff_avg = sum(r[1] for r in rates) / len(rates) if rates else 0.0
stale_pct = (100.0 * max(0.0, shows_avg - diff_avg) / shows_avg) if shows_avg > 0 else 0.0

p50s = sorted(g[0] for g in gaps)
p95s = [g[1] for g in gaps]
longs = [g[2] for g in gaps]
p50_med = p50s[len(p50s) // 2] if p50s else 0.0
p95_max = max(p95s) if p95s else 0.0
long_max = max(longs) if longs else 0.0

m_pres = re.search(r"presents ([\d.]+)/s", pace)
m_gpf = re.search(r"gpu per frame p50 ([\d.]+) ms", pace)
presents = float(m_pres.group(1)) if m_pres else 0.0
gpf = float(m_gpf.group(1)) if m_gpf else 0.0

page_fs = sorted(float(x) for x in re.findall(r"\bfps=([\d.]+)", rtxt))
page_fps = page_fs[len(page_fs) // 2] if page_fs else 0.0
dprs = sorted(set(re.findall(r"\bdpr=([\d.]+)", rtxt)))
ys = [int(x) for x in re.findall(r"\by=(\d+)", rtxt)]
yrange = f"{min(ys)}..{max(ys)}" if ys else "-"

print(
    f"  [{arm}/{phase}] shows={shows_avg:.1f}/s diff={diff_avg:.1f}/s stale={stale_pct:.1f}% "
    f"p50={p50_med:.1f}ms p95={p95_max:.1f}ms longest={long_max:.1f}ms | "
    f"presents={presents:.1f}/s gpu_p50={gpf:.1f}ms | page_fps={page_fps:.1f} dpr={','.join(dprs) or '-'} y={yrange} "
    f"drops={drops_w}/{drops_a} (n_rates={len(rates)})"
)
with open(tsv, "a") as out:
    out.write(
        f"{arm}\t{phase}\t{shows_avg:.2f}\t{diff_avg:.2f}\t{stale_pct:.2f}\t"
        f"{p50_med:.2f}\t{p95_max:.2f}\t{long_max:.2f}\t{presents:.2f}\t{gpf:.2f}\t"
        f"{page_fps:.1f}\t{yrange}\t{drops_w}/{drops_a}\n"
    )
PY
}

parse_typing_phase() {
  local arm="$1" wseg="$2" aseg="$3" tsv="$4"
  python3 - "$arm" "$wseg" "$aseg" "$tsv" <<'PY'
import re, sys

arm, wseg, aseg, tsv = sys.argv[1:]
wtxt = open(wseg, errors="replace").read()
atxt = open(aseg, errors="replace").read()

ring = [float(m) for m in re.findall(r"probe-sample id=\d+ ring ([0-9.]+) ms", wtxt)]
frm = [float(m) for m in re.findall(r"probe-sample id=\d+ frames ([0-9.]+) ms", wtxt)]
drops_w = len(re.findall(r"back to frames|no-copy not possible", wtxt))
drops_a = len(re.findall(r"back to frames|host cannot use the no-copy", atxt))

xs = ring if ring else frm
route = "ring" if ring else ("frames" if frm else "none")
if xs:
    s = sorted(xs)
    first = xs[0]
    p50 = s[len(s) // 2]
    p95 = s[min(len(s) - 1, int(len(s) * 0.95))]
    mx = s[-1]
else:
    first = p50 = p95 = mx = 0.0

print(
    f"  [{arm}/typing] route={route} ring_n={len(ring)} frm_n={len(frm)} "
    f"first={first:.1f}ms p50={p50:.1f}ms p95={p95:.1f}ms max={mx:.1f}ms drops={drops_w}/{drops_a}"
)
with open(tsv, "a") as out:
    out.write(
        f"{arm}\t{route}\t{len(ring)}\t{len(frm)}\t{first:.2f}\t{p50:.2f}\t{p95:.2f}\t{mx:.2f}\t{drops_w}/{drops_a}\n"
    )
PY
}

check_screenshots() {
  local arm="$1" p_scroll="$2" p_full="$3" tsv="$4"
  python3 - "$arm" "$p_scroll" "$p_full" "$tsv" <<'PY'
import struct, sys, zlib

arm, p_scroll, p_full, tsv = sys.argv[1:]

def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c

def load_png_rgb(path):
    data = open(path, "rb").read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"bad PNG signature: {path}"
    pos = 8
    idat = bytearray()
    w = h = bd = ct = None
    while pos < len(data):
        ln = struct.unpack(">I", data[pos:pos+4])[0]
        ctype = data[pos+4:pos+8]
        chunk = data[pos+8:pos+8+ln]
        pos += 12 + ln
        if ctype == b"IHDR":
            w, h, bd, ct = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bd == 8 and ct in (2, 6), f"unsupported PNG format bd={bd} ct={ct}"
    bpp = 3 if ct == 2 else 4
    stride = w * bpp
    raw = zlib.decompress(bytes(idat))
    out = bytearray(h * stride)
    prev = bytes(stride)
    for y in range(h):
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
            raise ValueError(f"unknown PNG filter {flt}")
        out[y * stride : (y + 1) * stride] = row
        prev = row
    return w, h, bpp, out

def stats(w, h, bpp, buf):
    stride = w * bpp
    # Sample on a 4x4 grid for speed.
    vals = []
    for y in range(0, h, 4):
        base = y * stride
        for x in range(0, w, 4):
            o = base + x * bpp
            vals.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    mean = sum(vals) / len(vals)
    var = sum((v - mean) ** 2 for v in vals) / len(vals)
    # Sample lower content band (above any 57 pt / 114 px Dock margin on pre-f1d9d2e trees).
    bot = []
    for y in range(max(0, h - 240), max(1, h - 160), 4):
        base = y * stride
        for x in range(w // 8, (w * 7) // 8, 8):
            o = base + x * bpp
            bot.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    bot_mean = sum(bot) / len(bot) if bot else 0.0
    # Horizontal right-edge sanity: mean luma in rightmost 40px of content area (not clipped black).
    right = []
    for y in range(h // 4, (h * 3) // 4, 8):
        base = y * stride
        for x in range(max(0, w - 80), max(1, w - 32), 4):
            o = base + x * bpp
            right.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    right_mean = sum(right) / len(right) if right else 0.0
    return mean, var, bot_mean, right_mean

w1, h1, b1, buf1 = load_png_rgb(p_scroll)
w2, h2, b2, buf2 = load_png_rgb(p_full)
m1, v1, bot1, r1 = stats(w1, h1, b1, buf1)
m2, v2, bot2, r2 = stats(w2, h2, b2, buf2)

# Compare scroll vs full sampled pixels to verify transition happened cleanly.
diff_cnt = tot_cnt = 0
if (w1, h1) == (w2, h2):
    s1, s2 = w1 * b1, w2 * b2
    for y in range(h1 // 6, (h1 * 5) // 6, 8):
        for x in range(w1 // 8, (w1 * 7) // 8, 8):
            o1, o2 = y * s1 + x * b1, y * s2 + x * b2
            d = abs(buf1[o1] - buf2[o2]) + abs(buf1[o1+1] - buf2[o2+1]) + abs(buf1[o1+2] - buf2[o2+2])
            if d > 30:
                diff_cnt += 1
            tot_cnt += 1
diff_pct = 100.0 * diff_cnt / tot_cnt if tot_cnt else 0.0

ok = (
    w1 >= 2000 and h1 >= 1200 and (w1, h1) == (w2, h2)
    and m1 > 20.0 and v1 > 10.0
    and m2 > 20.0 and v2 > 10.0
    and diff_pct > 25.0
    and bot1 > 20.0 and bot2 > 15.0
)
status = "PASS" if ok else "FAIL"
print(
    f"  [{arm}/visual] {status} | {w1}x{h1} "
    f"scroll(mean={m1:.1f},bot={bot1:.1f},right={r1:.1f}) "
    f"full(mean={m2:.1f},bot={bot2:.1f},right={r2:.1f}) "
    f"scroll_vs_full_diff={diff_pct:.1f}%"
)
with open(tsv, "a") as out:
    out.write(f"{arm}\t{status}\t{w1}x{h1}\t{m1:.1f}\t{m2:.1f}\t{diff_pct:.1f}\t{bot1:.1f}\t{bot2:.1f}\n")
if not ok:
    sys.exit(2)
PY
}

printf 'arm\tphase\tshows_fps\tdiff_fps\tstale_pct\tp50_ms\tp95_ms\tlongest_ms\tpresents_fps\tgpu_p50_ms\tpage_fps\ty_range\tdrops\n' > "$OUT/fps.tsv"
printf 'arm\troute\tring_n\tfrm_n\tfirst_ms\tp50_ms\tp95_ms\tmax_ms\tdrops\n' > "$OUT/typing.tsv"
printf 'arm\tstatus\tsize\tscroll_luma\tfull_luma\tdiff_pct\tscroll_bot\tfull_bot\n' > "$OUT/visual.tsv"
printf 'arm\tdeep_env\tprobes_env\tpcore_pct\n' > "$OUT/env.tsv"

KEYS="30 48 46 32 18 33 34 35 23 36 37 38 50 49 24 25 16 19"

run_arm() {
  local arm="$1" deep_val="$2"
  local adir="$OUT/$arm"
  CUR_SP="$adir/pids"
  mkdir -p "$CUR_SP"
  local rep_log="$adir/rep.log"
  local pin_log="$adir/pcore-pin.log"
  local env_log="$adir/qemu-env.txt"
  : > "$rep_log"

  say "================================================================="
  say "ARM $arm (M2V_SUBMIT_DEEP=$deep_val)"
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

  (env CORONA_PROBE=1 \
       CORONA_NOCOPY_QEMU="$QEMU" \
       M2V_NO_FEEDBACK_LOOP=1 \
       M2V_SUBMIT_DEEP="$deep_val" \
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
  read -r tx ty tw th on_hl < <(tile_geom)
  say "  tile_geom: x=$tx y=$ty w=$tw h=$th on_hl=$on_hl"
  if [ "$on_hl" != 1 ] || [ "$tw" -le 200 ] || [ "$th" -le 200 ]; then
    say "FATAL: invalid tile geometry on HEADLESS-1 ($tx $ty $tw $th $on_hl)"
    hyprctl monitors -j > "$adir/monitors.json" 2>/dev/null || true
    hyprctl clients -j > "$adir/clients.json" 2>/dev/null || true
    stop_arm
    exit 1
  fi

  # Close any extra restored Safari windows so exactly 1 window sits on HEADLESS-1.
  for _ in 1 2 3 4; do
    victim=$(hyprctl clients -j | python3 -c "
import json, sys
w = [c for c in json.load(sys.stdin) if c.get('mapped') and c.get('workspace',{}).get('id',-1) > 0 and not c.get('class','').startswith('reims') and c['size'][0] > 200]
w.sort(key=lambda c: c['at'][0])
print('%d %d' % (w[-1]['at'][0] + w[-1]['size'][0]//2, w[-1]['at'][1] + 60) if len(w) > 1 else '')
" 2>/dev/null)
    [ -n "$victim" ] || break
    say "  closing extra window at $victim"
    "$INJ" click $victim >/dev/null 2>&1; sleep 0.6
    "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 1.5
  done

  read -r tx ty tw th on_hl < <(tile_geom)
  local cx=$((tx + tw / 2)) cy=$((ty + th / 2))
  hyprctl monitors -j > "$adir/monitors.json" 2>/dev/null || true
  hyprctl clients -j > "$adir/clients.json" 2>/dev/null || true

  # Verify QEMU actually received M2V_SUBMIT_DEEP and zero diagnostic probes.
  local deep_seen probes_seen
  deep_seen=$(grep "^M2V_SUBMIT_DEEP=" "$env_log" 2>/dev/null || echo "MISSING")
  probes_seen=$(grep -E "^(M2V_STALL_TRACE|M2V_PASS_SCISSOR_LOG|REIMS_PASS_DEPS_LOG|REIMS_PASS_DEPS_ALWAYS|M2V_PASS_TIMES|REIMS_VGPU_TRACE)=" "$env_log" 2>/dev/null | tr '\n' ',' || true)
  [ -z "$probes_seen" ] && probes_seen="none"
  say "  QEMU env check: $deep_seen | probes=$probes_seen"
  if [ "$deep_seen" != "M2V_SUBMIT_DEEP=$deep_val" ]; then
    say "FATAL: expected M2V_SUBMIT_DEEP=$deep_val in QEMU /proc/environ, got '$deep_seen'"
    stop_arm
    exit 1
  fi

  # --- Phase 1: scroll.html (downward-first continuous scroll, 2.5s warmup + 12s measured) ---
  say "  Phase 1: scroll.html (cont, downward-first dir=12)"
  gssh "open -a Safari http://10.0.2.2:8099/scroll.html" > "$adir/open-scroll.log" 2>&1 || true
  sleep 5
  "$INJ" click "$cx" "$cy" >/dev/null 2>&1; sleep 0.5
  (setsid bash -c 'dir=12; while true; do "'"$INJ"'" scroll '"$cx"' '"$cy"' $dir 160 16 >/dev/null 2>&1; [ "$dir" = 12 ] && dir=-12 || dir=12; done' & echo $! > "$CUR_SP/scroll.pid")
  sleep 2.5   # warmup so steady-state scroll is already running before window opens

  local w0 a0 r0 w1 a1 r1 pace
  w0=$(win_lines); a0=$(agent_lines); r0=$(rep_lines "$rep_log")
  qmp_write_counts
  sleep 12
  qmp_write_counts
  sleep 0.3
  w1=$(win_lines); a1=$(agent_lines); r1=$(rep_lines "$rep_log")
  pace=$(grep -a "pacing over" "$QL" 2>/dev/null | tail -n 1 || true)
  if [ -f "$CUR_SP/scroll.pid" ]; then
    kill -- -"$(cat "$CUR_SP/scroll.pid")" 2>/dev/null || kill "$(cat "$CUR_SP/scroll.pid")" 2>/dev/null || true
    rm -f "$CUR_SP/scroll.pid"
  fi
  sleep 0.5

  sed -n "$((w0 + 1)),${w1}p" "$WL" > "$adir/win-scroll.log" 2>/dev/null || true
  gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$adir/agent-scroll.log" 2>/dev/null || true
  sed -n "$((r0 + 1)),${r1}p" "$rep_log" > "$adir/rep-scroll.log" 2>/dev/null || true
  printf '%s\n' "$pace" > "$adir/pace-scroll.txt"
  parse_fps_phase "$arm" "scroll" "$adir/win-scroll.log" "$adir/agent-scroll.log" "$adir/rep-scroll.log" "$pace" "$OUT/fps.tsv"

  # --- Phase 2: full.html (5s settle + 12s measured) ---
  say "  Phase 2: full.html"
  gssh "open -a Safari http://10.0.2.2:8099/full.html" > "$adir/open-full.log" 2>&1 || true
  sleep 5

  w0=$(win_lines); a0=$(agent_lines); r0=$(rep_lines "$rep_log")
  qmp_write_counts
  sleep 12
  qmp_write_counts
  sleep 0.3
  w1=$(win_lines); a1=$(agent_lines); r1=$(rep_lines "$rep_log")
  pace=$(grep -a "pacing over" "$QL" 2>/dev/null | tail -n 1 || true)

  sed -n "$((w0 + 1)),${w1}p" "$WL" > "$adir/win-full.log" 2>/dev/null || true
  gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$adir/agent-full.log" 2>/dev/null || true
  sed -n "$((r0 + 1)),${r1}p" "$rep_log" > "$adir/rep-full.log" 2>/dev/null || true
  printf '%s\n' "$pace" > "$adir/pace-full.txt"
  parse_fps_phase "$arm" "full" "$adir/win-full.log" "$adir/agent-full.log" "$adir/rep-full.log" "$pace" "$OUT/fps.tsv"

  # --- Phase 3: type.html (input-to-picture latency, 18 keys @ 150ms) ---
  say "  Phase 3: type.html (18 keys @ 150ms)"
  gssh "open -a Safari http://10.0.2.2:8099/type.html" > "$adir/open-type.log" 2>&1 || true
  sleep 3.5
  "$INJ" click "$((tx + tw / 3))" "$((ty + th / 3))" >/dev/null 2>&1; sleep 0.5
  "$INJ" key 57 >/dev/null 2>&1; sleep 0.3
  "$INJ" key 14 >/dev/null 2>&1; sleep 1.0

  w0=$(win_lines); a0=$(agent_lines)
  for k in $KEYS; do
    "$INJ" key "$k" >/dev/null 2>&1
    sleep 0.15
  done
  sleep 0.8
  w1=$(win_lines); a1=$(agent_lines)

  sed -n "$((w0 + 1)),${w1}p" "$WL" > "$adir/win-typing.log" 2>/dev/null || true
  gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$adir/agent-typing.log" 2>/dev/null || true
  parse_typing_phase "$arm" "$adir/win-typing.log" "$adir/agent-typing.log" "$OUT/typing.tsv"

  # --- Phase 4: Post-measurement grim screenshots (AFTER all measurements!) ---
  say "  Phase 4: post-measurement grim screenshots (scroll -> full transition)"
  gssh "open -a Safari http://10.0.2.2:8099/scroll.html" >/dev/null 2>&1 || true
  sleep 3.5
  grim -o HEADLESS-1 "$adir/shot-scroll.png" 2>/dev/null || { say "FATAL: grim shot-scroll failed"; stop_arm; exit 1; }
  gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
  sleep 3.5
  grim -o HEADLESS-1 "$adir/shot-full-after-scroll.png" 2>/dev/null || { say "FATAL: grim shot-full failed"; stop_arm; exit 1; }
  check_screenshots "$arm" "$adir/shot-scroll.png" "$adir/shot-full-after-scroll.png" "$OUT/visual.tsv" || {
    say "WARNING: visual check flagged an anomaly on $arm"
  }

  # Save full arm logs before stopping.
  cp "$WL" "$adir/win.log" 2>/dev/null || true
  gssh 'cat ~/.corona/agent.log' > "$adir/agent.log" 2>/dev/null || true
  cp "$QL" "$adir/qemu.log" 2>/dev/null || true

  stop_arm

  # Summarize P-core pinning percentage from AFTER samples.
  local pcore_pct
  pcore_pct=$(awk '
    /^=== AFTER/{s=1; next}
    /^=== /{s=0; next}
    s && /^[[:space:]]*[0-9]+/ {
      tot++
      if ($2 >= 4 && $2 <= 9) pc++
    }
    END { if (tot > 0) printf "%.1f%% (%d/%d)", 100.0 * pc / tot, pc, tot; else print "0.0% (0/0)" }
  ' "$pin_log" 2>/dev/null)
  say "  [$arm/pcore] P-core (CPUs 4-9) after-pin share: $pcore_pct"
  printf '%s\t%s\t%s\t%s\n' "$arm" "$deep_seen" "$probes_seen" "$pcore_pct" >> "$OUT/env.tsv"
}

run_arm base 0
run_arm deep 1

# --- Side-by-side summary report ---
python3 - "$OUT/fps.tsv" "$OUT/typing.tsv" "$OUT/visual.tsv" "$OUT/env.tsv" <<'PY' | tee "$OUT/report.txt"
import csv, sys

fps_rows = list(csv.DictReader(open(sys.argv[1]), delimiter="\t"))
typ_rows = list(csv.DictReader(open(sys.argv[2]), delimiter="\t"))
vis_rows = list(csv.DictReader(open(sys.argv[3]), delimiter="\t"))
env_rows = list(csv.DictReader(open(sys.argv[4]), delimiter="\t"))

fps = {(r["arm"], r["phase"]): r for r in fps_rows}
typ = {r["arm"]: r for r in typ_rows}

print("\n==================== M2V_SUBMIT_DEEP A/B SUMMARY ====================")
print("\n-- Environment & P-core pinning --")
for r in env_rows:
    print(f"  {r['arm']:5s} | {r['deep_env']:18s} | probes={r['probes_env']:6s} | pcore={r['pcore_pct']}")

print("\n-- FPS & Pacing (shows vs diff, stale%, gaps, QMP presents & GPU/frame) --")
hdr = f"{'workload':8s} {'arm':5s} {'shows/s':>7s} {'diff/s':>7s} {'stale%':>7s} {'p50ms':>6s} {'p95ms':>6s} {'longms':>7s} {'pres/s':>7s} {'gpu_p50':>7s} {'pgfps':>6s} {'y_range':>10s} {'drops':>5s}"
print(hdr)
print("-" * len(hdr))
for phase in ("scroll", "full"):
    for arm in ("base", "deep"):
        r = fps.get((arm, phase))
        if not r:
            continue
        print(
            f"{phase:8s} {arm:5s} {float(r['shows_fps']):7.1f} {float(r['diff_fps']):7.1f} {float(r['stale_pct']):6.1f}% "
            f"{float(r['p50_ms']):6.1f} {float(r['p95_ms']):6.1f} {float(r['longest_ms']):7.1f} "
            f"{float(r['presents_fps']):7.1f} {float(r['gpu_p50_ms']):7.1f} {float(r['page_fps']):6.1f} "
            f"{r['y_range']:>10s} {r['drops']:>5s}"
        )
    b, d = fps.get(("base", phase)), fps.get(("deep", phase))
    if b and d:
        bd, dd = float(b["diff_fps"]), float(d["diff_fps"])
        bp, dp = float(b["presents_fps"]), float(d["presents_fps"])
        pct_d = ((dd - bd) / bd * 100.0) if bd > 0 else 0.0
        pct_p = ((dp - bp) / bp * 100.0) if bp > 0 else 0.0
        print(
            f"{phase:8s} DELTA diff={dd - bd:+.1f}/s ({pct_d:+.1f}%) | presents={dp - bp:+.1f}/s ({pct_p:+.1f}%) | "
            f"p50={float(d['p50_ms']) - float(b['p50_ms']):+.1f}ms | longest={float(d['longest_ms']) - float(b['longest_ms']):+.1f}ms"
        )

print("\n-- Input-to-Picture Latency (type.html, 18 keys @ 150 ms) --")
for arm in ("base", "deep"):
    r = typ.get(arm)
    if not r:
        continue
    print(
        f"  {arm:5s} | route={r['route']:6s} ring_n={r['ring_n']:2s} frm_n={r['frm_n']:2s} | "
        f"first={float(r['first_ms']):5.1f}ms p50={float(r['p50_ms']):5.1f}ms p95={float(r['p95_ms']):5.1f}ms max={float(r['max_ms']):5.1f}ms | drops={r['drops']}"
    )
if "base" in typ and "deep" in typ:
    bt, dt = typ["base"], typ["deep"]
    print(
        f"  DELTA | p50={float(dt['p50_ms']) - float(bt['p50_ms']):+.1f}ms "
        f"p95={float(dt['p95_ms']) - float(bt['p95_ms']):+.1f}ms "
        f"max={float(dt['max_ms']) - float(bt['max_ms']):+.1f}ms"
    )

print("\n-- Post-measurement Visual Check (grim scroll -> full) --")
for r in vis_rows:
    print(
        f"  {r['arm']:5s} | {r['status']:4s} | {r['size']} | scroll_luma={r['scroll_luma']} full_luma={r['full_luma']} "
        f"diff={r['diff_pct']}% | bot_luma(scroll/full)={r['scroll_bot']}/{r['full_bot']}"
    )
print("=====================================================================")
PY

# Fail overall exit code if either visual check failed.
if grep -q $'\tFAIL\t' "$OUT/visual.tsv"; then
  say "FAIL: visual integrity check failed on one or more arms"
  exit 1
fi
say "DONE: $OUT"
