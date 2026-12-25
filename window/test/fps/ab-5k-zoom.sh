#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# ab-5k-zoom.sh [OUTDIR|TAG]: Focused 2-arm 5K (5120x2880@120 scale 2, logical 2560x1440)
# benchmark & visual verification script comparing:
#   Arm 1 (native_5k): default native 5K (CORONA_MAX_PX=0, no render cap)
#   Arm 2 (zoom_3200): CORONA_MAX_PX=3200 (guest renders ~3200x1860 with CORONA_GUEST_ZOOM=0.625000
#                      scaled up to 5120x2880 by Hyprland viewport)
#
# Optional overrides:
#   ARMS="native_5k zoom_3200"
#   ZOOM_MAX_PX=3200
#   M2V_NO_FEEDBACK_LOOP / M2V_SUBMIT_DEEP / M2V_LOCAL_READ / REIMS_RING_ASYNC_FENCE /
#   REIMS_RING_TILED_MOD / REIMS_ANSWER_EARLY / REIMS_RING_SLOTS /
#   M2V_NO_IMPLICIT_SRGB_MUTABLE / M2V_LOCAL_READ_TRUST_CLEAR /
#   M2V_SCOPED_RENDER_AREA / REIMS_NO_SPLIT
#
# Per arm:
#   1) scroll.html (downward-first continuous scroll dir=12, 2.5 s warmup + 12 s measured)
#   2) full.html   (4.5 s settle + 12 s measured)
#   3) post-measurement grim screenshots (scroll -> full transition): verifies 5120x2880
#      host output resolution, top-30pt band luma delta between white scroll tab and dark
#      full tab, and guest buffer size vs host output size.
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
B="$HOME/.local/share/corona-reims-fps-out"
DEFAULT_TAG="ab-5k-zoom-$(date +%Y%m%d-%H%M)"
case "${1:-$DEFAULT_TAG}" in
  /*) OUT="$1" ;;
  *)  OUT="$B/${1:-$DEFAULT_TAG}" ;;
esac

QEMU="${CORONA_NOCOPY_QEMU:-$(cat "$B/qemu-path-speed2.txt" 2>/dev/null || cat "$B/qemu-path-def.txt" 2>/dev/null)}"
ARMS="${ARMS:-native_5k zoom_3200}"
ZOOM_MAX_PX="${ZOOM_MAX_PX:-3200}"
WL="$HOME/.cache/corona/win.log"
QL="$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log"
QMP="$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"
INJ="$ROOT/window/host/inject"

# Default M2V/REIMS flags (overridable via environment).
M2V_NO_FEEDBACK_LOOP="${M2V_NO_FEEDBACK_LOOP:-1}"
M2V_SUBMIT_DEEP="${M2V_SUBMIT_DEEP:-1}"
M2V_LOCAL_READ="${M2V_LOCAL_READ:-1}"
REIMS_RING_ASYNC_FENCE="${REIMS_RING_ASYNC_FENCE:-1}"
REIMS_RING_TILED_MOD="${REIMS_RING_TILED_MOD:-1}"
REIMS_ANSWER_EARLY="${REIMS_ANSWER_EARLY:-late}"
REIMS_RING_SLOTS="${REIMS_RING_SLOTS:-8}"
M2V_NO_IMPLICIT_SRGB_MUTABLE="${M2V_NO_IMPLICIT_SRGB_MUTABLE:-0}"
M2V_LOCAL_READ_TRUST_CLEAR="${M2V_LOCAL_READ_TRUST_CLEAR:-0}"
M2V_SCOPED_RENDER_AREA="${M2V_SCOPED_RENDER_AREA:-0}"
REIMS_NO_SPLIT="${REIMS_NO_SPLIT:-0}"
AGENT_ARGS="${CORONA_AGENT_ARGS:-sckidle=stop}"

# Explicitly keep all diagnostic probes OFF for clean timing.
unset M2V_STALL_TRACE M2V_PASS_SCISSOR_LOG REIMS_PASS_DEPS_LOG REIMS_PASS_DEPS_ALWAYS \
      M2V_PASS_TIMES REIMS_VGPU_TRACE REIMS_VGPU_WINDOW_EXPORT_STAMP

mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1
cd "$ROOT"

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }

# Detect host P-cores via scripts/corona-mode.sh (portable; empty on symmetric hosts).
PCORES=$(bash -c 'S="$1"; . "$2/scripts/corona-mode.sh"; detect_pcores' _ "$HOME/.cache/corona" "$ROOT" 2>/dev/null || true)

# Validate ARMS selection up front.
for arm in $ARMS; do
  case "$arm" in
    native_5k|zoom_3200) ;;
    *) say "REFUSING: unknown arm '$arm' (valid: native_5k zoom_3200)"; exit 2 ;;
  esac
done

# --- Pre-flight checks ---
avail=$(free -m | awk '/^Mem:/{print $7}')
[ "${avail:-0}" -ge 9500 ] || { say "REFUSING: ${avail} MB available, need 9500"; exit 1; }
pgrep -f "[s]cripts/corona (open|start|_watch)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && {
  say "REFUSING: a corona or QEMU session is already running"
  exit 1
}
[ -n "$QEMU" ] && [ -x "$QEMU" ] || { say "REFUSING: missing executable QEMU: ${QEMU:-<unset>}"; exit 1; }

# Auto-build host/agent helpers in this worktree if missing.
if [ ! -x "$ROOT/window/host/corona-win" ] || [ ! -x "$ROOT/window/host/inject" ]; then
  say "building window/host helpers"
  make -C "$ROOT/window/host" || { say "FAILED: make -C window/host"; exit 1; }
fi
if [ ! -x "$ROOT/window/agent/out/winstream" ]; then
  say "building window/agent/out/winstream"
  "$ROOT/window/agent/build.sh" winstream || { say "FAILED: build.sh winstream"; exit 1; }
fi

say "ab-5k-zoom (5120x2880@120 scale 2, logical 2560x1440) | ARMS=[$ARMS] | ZOOM_MAX_PX=$ZOOM_MAX_PX | CORONA_PROBE=0 | OUT=$OUT"
say "QEMU=$QEMU | PCORES=${PCORES:-symmetric}"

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
      if [ -n "$PCORES" ] && command -v taskset >/dev/null 2>&1; then
        echo "=== PIN [$(date +%T)] taskset -apc $PCORES $pid ===" >> "$log"
        taskset -apc "$PCORES" "$pid" >> "$log" 2>&1 || true
      fi
      tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | grep -E '^(M2V_|REIMS_)' | sort > "$envlog" || true
      pinned="$pid"
    elif [ -n "$pinned" ] && kill -0 "$pinned" 2>/dev/null; then
      if [ -n "$PCORES" ] && command -v taskset >/dev/null 2>&1; then
        taskset -apc "$PCORES" "$pinned" >/dev/null 2>&1 || true
      fi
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

parse_phase() {
  local arm="$1" phase="$2" wseg="$3" aseg="$4" rseg="$5" c0_file="$6" c1_file="$7" pace_file="$8" fps_tsv="$9" ring_tsv="${10}"
  python3 - "$arm" "$phase" "$wseg" "$aseg" "$rseg" "$c0_file" "$c1_file" "$pace_file" "$fps_tsv" "$ring_tsv" <<'PY'
import re, sys

arm, phase, wseg, aseg, rseg, c0_f, c1_f, pace_f, fps_tsv, ring_tsv = sys.argv[1:]
wtxt = open(wseg, errors="replace").read()
atxt = open(aseg, errors="replace").read()
rtxt = open(rseg, errors="replace").read()
c0_txt = open(c0_f, errors="replace").read()
c1_txt = open(c1_f, errors="replace").read()
pace = open(pace_f, errors="replace").read().strip()

def parse_counts(line):
    m = re.search(r"degradation counts:\s*(.*)$", line)
    if not m:
        return {}
    out = {}
    for part in m.group(1).split(","):
        part = part.strip()
        if not part:
            continue
        kv = part.rsplit(" ", 1)
        if len(kv) == 2 and kv[1].isdigit():
            out[kv[0].strip()] = int(kv[1])
    return out

c0 = parse_counts(c0_txt)
c1 = parse_counts(c1_txt)
def delta(k):
    return max(0, c1.get(k, 0) - c0.get(k, 0))

rates = [tuple(map(float, m)) for m in re.findall(
    r"no-copy: ring shows ([\d.]+)/s, given back ([\d.]+)/s, forced (\d+)", wtxt)]
if rates:
    shows_avg = sum(r[0] for r in rates) / len(rates)
    back_avg = sum(r[1] for r in rates) / len(rates)
    forced_n = int(sum(r[2] for r in rates))
else:
    pr = [tuple(map(float, m)) for m in re.findall(
        r"ring shows ([\d.]+)/s, of them with a different picture [\d.]+/s \(Reims sent [\d.]+/s, given back ([\d.]+)/s\)", wtxt)]
    shows_avg = sum(r[0] for r in pr) / len(pr) if pr else 0.0
    back_avg = sum(r[1] for r in pr) / len(pr) if pr else 0.0
    forced_n = len(re.findall(r"not released in 2 s", wtxt))

drops_w = len(re.findall(r"back to frames|no-copy not possible", wtxt))
drops_a = len(re.findall(r"back to frames|host cannot use the no-copy", atxt))

m_dur = re.search(r"pacing over ([\d.]+) s:", pace)
dur = float(m_dur.group(1)) if m_dur else 12.0
m_pres = re.search(r"presents ([\d.]+)/s", pace)
m_ip50 = re.search(r"interval p50 ([\d.]+) ms", pace)
m_ip99 = re.search(r"interval p50 [\d.]+ ms p99 ([\d.]+) ms", pace)
m_gp50 = re.search(r"gpu per frame p50 ([\d.]+) ms", pace)
m_gp99 = re.search(r"gpu per frame p50 [\d.]+ ms p99 ([\d.]+) ms", pace)
m_busy = re.search(r"busy (\d+)%", pace)

presents = float(m_pres.group(1)) if m_pres else 0.0
ip50 = float(m_ip50.group(1)) if m_ip50 else 0.0
ip99 = float(m_ip99.group(1)) if m_ip99 else 0.0
gp50 = float(m_gp50.group(1)) if m_gp50 else 0.0
gp99 = float(m_gp99.group(1)) if m_gp99 else 0.0
busy = int(m_busy.group(1)) if m_busy else 0

ring_copies = delta("window-ring-copies")
ring_copy_fps = ring_copies / dur if dur > 0 else 0.0
ring_copy_ns = delta("window-ring-copy-gpu-ns")
ring_gpu_ms = (ring_copy_ns / ring_copies / 1e6) if ring_copies > 0 else 0.0
async_fences = delta("window-ring-async-fences")
tiled_slots = c1.get("window-ring-tiled-slots", 0)
ring_full = delta("window-ring-full")
ring_refused = delta("window-ring-refused") + delta("window-ring-draw-refused")
rt_barriers = delta("rt-in-pass-barriers")
rt_read_copies = delta("rt-attachment-read-copies")
rt_passes_most = c1.get("rt-render-passes-most", 0)

buckets = [
    ("0-0.5ms", delta("window-ring-gpu-0-0.5ms")),
    ("0.5-1ms", delta("window-ring-gpu-0.5-1ms")),
    ("1-1.5ms", delta("window-ring-gpu-1-1.5ms")),
    ("1.5-2ms", delta("window-ring-gpu-1.5-2ms")),
    ("2-3ms", delta("window-ring-gpu-2-3ms")),
    ("3-5ms", delta("window-ring-gpu-3-5ms")),
    ("5-10ms", delta("window-ring-gpu-5-10ms")),
    ("10ms+", delta("window-ring-gpu-10ms-up")),
]
b_str = " ".join(f"{k}={v}" for k, v in buckets if v > 0) or "-"

page_fs = sorted(float(x) for x in re.findall(r"\bfps=([\d.]+)", rtxt))
page_fps = page_fs[len(page_fs) // 2] if page_fs else 0.0
dprs = sorted(set(re.findall(r"\bdpr=([\d.]+)", rtxt)))
ys = [int(x) for x in re.findall(r"\by=(\d+)", rtxt)]
yrange = f"{min(ys)}..{max(ys)}" if ys else "-"

print(
    f"  [{arm}/{phase}] presents={presents:.1f}/s ring_copies={ring_copy_fps:.1f}/s shows={shows_avg:.1f}/s | "
    f"int_p50={ip50:.1f}ms gpu_p50={gp50:.1f}ms busy={busy}% | "
    f"ring_gpu={ring_gpu_ms:.2f}ms async={async_fences}/{ring_copies} tiled_slots={tiled_slots} full={ring_full} forced={forced_n} | "
    f"rt_bar={rt_barriers} rt_rcopy={rt_read_copies} rt_most={rt_passes_most} | "
    f"page_fps={page_fps:.1f} dpr={','.join(dprs) or '-'} y={yrange} drops={drops_w}/{drops_a}"
)
print(f"    ring_gpu_buckets: {b_str}")

with open(fps_tsv, "a") as out:
    out.write(
        f"{arm}\t{phase}\t{presents:.2f}\t{shows_avg:.2f}\t{back_avg:.2f}\t{ring_copy_fps:.2f}\t"
        f"{ip50:.2f}\t{ip99:.2f}\t{gp50:.2f}\t{gp99:.2f}\t{busy}\t{ring_gpu_ms:.3f}\t"
        f"{async_fences}\t{ring_copies}\t{tiled_slots}\t{ring_full}\t{ring_refused}\t{forced_n}\t"
        f"{rt_barriers}\t{rt_read_copies}\t{rt_passes_most}\t"
        f"{page_fps:.1f}\t{','.join(dprs) or '-'}\t{yrange}\t{drops_w}/{drops_a}\n"
    )
with open(ring_tsv, "a") as out:
    out.write(
        f"{arm}\t{phase}\t{ring_copies}\t{ring_gpu_ms:.3f}\t{async_fences}\t{tiled_slots}\t{ring_full}\t"
        f"{rt_barriers}\t{rt_read_copies}\t{rt_passes_most}\t{b_str}\n"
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
    vals = []
    edge_sum = edge_cnt = 0
    for y in range(0, h, 8):
        base = y * stride
        for x in range(0, w, 8):
            o = base + x * bpp
            vals.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    mean = sum(vals) / len(vals)
    var = sum((v - mean) ** 2 for v in vals) / len(vals)
    for y in range(h // 6, (h * 5) // 6, 12):
        base = y * stride
        for x in range(w // 8, (w * 7) // 8 - 1, 8):
            o = base + x * bpp
            o2 = o + bpp
            edge_sum += abs(buf[o] - buf[o2]) + abs(buf[o+1] - buf[o2+1]) + abs(buf[o+2] - buf[o2+2])
            edge_cnt += 1
    grad = (edge_sum / (edge_cnt * 3.0)) if edge_cnt else 0.0
    # Top 30pt (= 60px at scale 2) band: detects stale/black top-30pt toolbar band between white scroll and dark full tabs.
    top60 = []
    for y in range(4, min(h, 60), 4):
        base = y * stride
        for x in range(w // 8, (w * 7) // 8, 8):
            o = base + x * bpp
            top60.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    top60_mean = sum(top60) / len(top60) if top60 else 0.0
    bot = []
    for y in range(max(0, h - 240), max(1, h - 160), 8):
        base = y * stride
        for x in range(w // 8, (w * 7) // 8, 8):
            o = base + x * bpp
            bot.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    bot_mean = sum(bot) / len(bot) if bot else 0.0
    right = []
    for y in range(h // 4, (h * 3) // 4, 12):
        base = y * stride
        for x in range(max(0, w - 80), max(1, w - 32), 4):
            o = base + x * bpp
            right.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    right_mean = sum(right) / len(right) if right else 0.0
    return mean, var, top60_mean, bot_mean, right_mean, grad

w1, h1, b1, buf1 = load_png_rgb(p_scroll)
w2, h2, b2, buf2 = load_png_rgb(p_full)
m1, v1, top1, bot1, r1, g1 = stats(w1, h1, b1, buf1)
m2, v2, top2, bot2, r2, g2 = stats(w2, h2, b2, buf2)

diff_cnt = tot_cnt = 0
if (w1, h1) == (w2, h2):
    s1, s2 = w1 * b1, w2 * b2
    for y in range(h1 // 6, (h1 * 5) // 6, 12):
        for x in range(w1 // 8, (w1 * 7) // 8, 12):
            o1, o2 = y * s1 + x * b1, y * s2 + x * b2
            d = abs(buf1[o1] - buf2[o2]) + abs(buf1[o1+1] - buf2[o2+1]) + abs(buf1[o1+2] - buf2[o2+2])
            if d > 30:
                diff_cnt += 1
            tot_cnt += 1
diff_pct = 100.0 * diff_cnt / tot_cnt if tot_cnt else 0.0
top_delta = abs(top1 - top2)

# Verify exact 5120x2880 host output, live tab switch, non-black top-30pt band with luma delta, and full.html gradient (g2 > 0.05).
ok = (
    (w1, h1) == (5120, 2880) and (w1, h1) == (w2, h2)
    and m1 > 20.0 and v1 > 10.0
    and m2 > 20.0 and v2 > 10.0
    and diff_pct > 25.0
    and top1 > 15.0 and top2 > 15.0 and top_delta > 2.0
    and bot1 > 20.0 and bot2 > 15.0
    and g1 > 0.3 and g2 > 0.05
)
status = "PASS" if ok else "FAIL"
print(
    f"  [{arm}/visual] {status} | host_out={w1}x{h1} "
    f"scroll(mean={m1:.1f},top30pt={top1:.1f},bot={bot1:.1f},right={r1:.1f},grad={g1:.2f}) "
    f"full(mean={m2:.1f},top30pt={top2:.1f},bot={bot2:.1f},right={r2:.1f},grad={g2:.2f}) "
    f"top30pt_delta={top_delta:.1f} scroll_vs_full_diff={diff_pct:.1f}%"
)
with open(tsv, "a") as out:
    out.write(
        f"{arm}\t{status}\t{w1}x{h1}\t{m1:.1f}\t{m2:.1f}\t{diff_pct:.1f}\t"
        f"{top1:.1f}/{top2:.1f}\t{top_delta:.1f}\t{bot1:.1f}\t{bot2:.1f}\t{g1:.2f}/{g2:.2f}\n"
    )
if not ok:
    sys.exit(2)
PY
}

printf 'arm\tphase\tpresents_fps\tshows_fps\tback_fps\tring_copies_fps\tint_p50_ms\tint_p99_ms\tgpu_p50_ms\tgpu_p99_ms\tgpu_busy_pct\tring_gpu_ms\tasync_fences\tring_copies\ttiled_slots\tring_full\tring_refused\tforced\trt_barriers\trt_read_copies\trt_passes_most\tpage_fps\tdpr\ty_range\tdrops\n' > "$OUT/fps.tsv"
printf 'arm\tphase\tring_copies\tring_gpu_ms\tasync_fences\ttiled_slots\tring_full\trt_barriers\trt_read_copies\trt_passes_most\tbuckets\n' > "$OUT/ring.tsv"
printf 'arm\tstatus\thost_out\tscroll_luma\tfull_luma\tdiff_pct\ttop30pt_luma\ttop30pt_delta\tscroll_bot\tfull_bot\tgrad\n' > "$OUT/visual.tsv"
printf 'arm\tmax_px\tguest_zoom\tguest_buf\thost_out\tmodifier\tplanes\trelease_mode\tpl_detach\tforced_exit\tnc_exit\tpcore_pct\n' > "$OUT/env.tsv"

run_arm() {
  local arm="$1" max_px="$2"
  local adir="$OUT/$arm"
  CUR_SP="$adir/pids"
  mkdir -p "$CUR_SP"
  local rep_log="$adir/rep.log"
  local pin_log="$adir/pcore-pin.log"
  local env_log="$adir/qemu-env.txt"
  : > "$rep_log"

  say "================================================================="
  say "ARM $arm (5K 5120x2880@120 scale 2, CORONA_MAX_PX=$max_px)"
  say "================================================================="

  HL_MODE=5120x2880@120 HL_SCALE=2 window/test/nocopy-hl.sh start || { say "FAILED: nocopy-hl.sh start"; stop_arm; exit 1; }
  # shellcheck disable=SC1090
  . ~/.cache/corona-nocopy/env
  export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
  export INJECT_W=2560 INJECT_H=1440
  hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true

  (setsid python3 "$ROOT/window/test/fps/repserver.py" 8099 "$rep_log" >/dev/null 2>&1 & echo $! > "$CUR_SP/http.pid")
  (setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 < /dev/null & echo $! > "$CUR_SP/hold.pid")
  (setsid "$INJ" key hold >/dev/null 2>&1 < /dev/null & echo $! > "$CUR_SP/khld.pid")
  sleep 1

  pin_watcher "$pin_log" "$env_log" &
  WPID=$!

  # Pass --fg because scripts/corona open detaches by default on quick-OpenDetach.
  (env -u CORONA_GUEST_ZOOM \
       CORONA_PROBE=0 \
       CORONA_NOCOPY_QEMU="$QEMU" \
       CORONA_MAX_PX="$max_px" \
       M2V_NO_FEEDBACK_LOOP="$M2V_NO_FEEDBACK_LOOP" \
       M2V_SUBMIT_DEEP="$M2V_SUBMIT_DEEP" \
       M2V_LOCAL_READ="$M2V_LOCAL_READ" \
       REIMS_RING_ASYNC_FENCE="$REIMS_RING_ASYNC_FENCE" \
       REIMS_RING_TILED_MOD="$REIMS_RING_TILED_MOD" \
       REIMS_ANSWER_EARLY="$REIMS_ANSWER_EARLY" \
       REIMS_RING_SLOTS="$REIMS_RING_SLOTS" \
       M2V_NO_IMPLICIT_SRGB_MUTABLE="$M2V_NO_IMPLICIT_SRGB_MUTABLE" \
       M2V_LOCAL_READ_TRUST_CLEAR="$M2V_LOCAL_READ_TRUST_CLEAR" \
       M2V_SCOPED_RENDER_AREA="$M2V_SCOPED_RENDER_AREA" \
       REIMS_NO_SPLIT="$REIMS_NO_SPLIT" \
       CORONA_AGENT_ARGS="$AGENT_ARGS" \
       setsid ./scripts/corona open Safari --fg nocopy=on > "$adir/open.log" 2>&1 < /dev/null & echo $! > "$CUR_SP/corona.pid")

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

  # Inspect corona-win's CORONA_GUEST_ZOOM and QEMU's /proc/environ.
  local cwin_pid guest_zoom="unset"
  cwin_pid=$(cat "$HOME/.cache/corona/win.pid" 2>/dev/null || true)
  if [ -n "$cwin_pid" ] && [ -r "/proc/$cwin_pid/environ" ]; then
    guest_zoom=$(tr '\0' '\n' < "/proc/$cwin_pid/environ" 2>/dev/null | sed -n 's/^CORONA_GUEST_ZOOM=//p' | head -n 1)
    [ -z "$guest_zoom" ] && guest_zoom="unset"
  fi
  for _ in 1 2 3 4 5; do
    [ -s "$env_log" ] && break
    sleep 0.5
  done
  local env_ok=1 env_flags="" kv k got probes_seen
  for kv in \
    "M2V_NO_FEEDBACK_LOOP=$M2V_NO_FEEDBACK_LOOP" \
    "M2V_SUBMIT_DEEP=$M2V_SUBMIT_DEEP" \
    "M2V_LOCAL_READ=$M2V_LOCAL_READ" \
    "REIMS_RING_ASYNC_FENCE=$REIMS_RING_ASYNC_FENCE" \
    "REIMS_RING_TILED_MOD=$REIMS_RING_TILED_MOD" \
    "REIMS_ANSWER_EARLY=$REIMS_ANSWER_EARLY" \
    "REIMS_RING_SLOTS=$REIMS_RING_SLOTS" \
    "M2V_NO_IMPLICIT_SRGB_MUTABLE=$M2V_NO_IMPLICIT_SRGB_MUTABLE" \
    "M2V_LOCAL_READ_TRUST_CLEAR=$M2V_LOCAL_READ_TRUST_CLEAR" \
    "M2V_SCOPED_RENDER_AREA=$M2V_SCOPED_RENDER_AREA" \
    "REIMS_NO_SPLIT=$REIMS_NO_SPLIT"
  do
    k=${kv%%=*}
    got=$(grep "^${k}=" "$env_log" 2>/dev/null | head -n 1 || echo "${k}=MISSING")
    env_flags="${env_flags:+${env_flags},}${got}"
    [ "$got" = "$kv" ] || env_ok=0
  done
  probes_seen=$(grep -E "^(M2V_STALL_TRACE|M2V_PASS_SCISSOR_LOG|REIMS_PASS_DEPS_LOG|REIMS_PASS_DEPS_ALWAYS|M2V_PASS_TIMES|REIMS_VGPU_TRACE|REIMS_VGPU_WINDOW_EXPORT_STAMP)=" "$env_log" 2>/dev/null | tr '\n' ',' || true)
  [ -z "$probes_seen" ] && probes_seen="none"
  say "  QEMU env: $env_flags | probes=$probes_seen | CORONA_GUEST_ZOOM=$guest_zoom"
  if [ "$env_ok" != 1 ]; then
    say "FATAL: QEMU /proc/environ mismatch on $arm: $env_flags"
    stop_arm
    exit 1
  fi

  local mods planes rel_mode
  mods=$(grep -aoE 'modifier 0x[0-9a-fA-F]+' "$WL" 2>/dev/null | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  planes=$(grep -aoE 'planes[ =][0-9]+' "$WL" 2>/dev/null | sed 's/planes[ =]//' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  rel_mode=$(grep -aoE 'release=(eventfd|poll)' "$WL" 2>/dev/null | sed 's/^release=//' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  say "  negotiated ring so far: modifier=${mods:-none} planes=${planes:-?} release=${rel_mode:-unknown}"

  # --- Phase 1: scroll.html (downward-first continuous scroll, 2.5s warmup + 12s measured) ---
  say "  Phase 1: scroll.html (cont, downward-first dir=12)"
  gssh "open -a Safari http://10.0.2.2:8099/scroll.html" > "$adir/open-scroll.log" 2>&1 || true
  sleep 4
  "$INJ" click "$cx" "$cy" >/dev/null 2>&1; sleep 0.4
  (setsid bash -c 'dir=12; while true; do "'"$INJ"'" scroll '"$cx"' '"$cy"' $dir 160 16 >/dev/null 2>&1; [ "$dir" = 12 ] && dir=-12 || dir=12; done' & echo $! > "$CUR_SP/scroll.pid")
  sleep 2.5

  local w0 a0 r0 w1 a1 r1
  w0=$(win_lines); a0=$(agent_lines); r0=$(rep_lines "$rep_log")
  qmp_write_counts
  sleep 0.25
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-scroll-start.txt" || true
  sleep 12
  qmp_write_counts
  sleep 0.3
  w1=$(win_lines); a1=$(agent_lines); r1=$(rep_lines "$rep_log")
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-scroll-end.txt" || true
  grep -a "pacing over" "$QL" 2>/dev/null | tail -n 1 > "$adir/pace-scroll.txt" || true
  if [ -f "$CUR_SP/scroll.pid" ]; then
    kill -- -"$(cat "$CUR_SP/scroll.pid")" 2>/dev/null || kill "$(cat "$CUR_SP/scroll.pid")" 2>/dev/null || true
    rm -f "$CUR_SP/scroll.pid"
  fi
  sleep 0.4

  sed -n "$((w0 + 1)),${w1}p" "$WL" > "$adir/win-scroll.log" 2>/dev/null || true
  gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$adir/agent-scroll.log" 2>/dev/null || true
  sed -n "$((r0 + 1)),${r1}p" "$rep_log" > "$adir/rep-scroll.log" 2>/dev/null || true
  parse_phase "$arm" "scroll" "$adir/win-scroll.log" "$adir/agent-scroll.log" "$adir/rep-scroll.log" \
    "$adir/counts-scroll-start.txt" "$adir/counts-scroll-end.txt" "$adir/pace-scroll.txt" \
    "$OUT/fps.tsv" "$OUT/ring.tsv"

  # --- Phase 2: full.html (4.5s settle + 12s measured) ---
  say "  Phase 2: full.html"
  gssh "open -a Safari http://10.0.2.2:8099/full.html" > "$adir/open-full.log" 2>&1 || true
  sleep 4.5

  w0=$(win_lines); a0=$(agent_lines); r0=$(rep_lines "$rep_log")
  qmp_write_counts
  sleep 0.25
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-full-start.txt" || true
  sleep 12
  qmp_write_counts
  sleep 0.3
  w1=$(win_lines); a1=$(agent_lines); r1=$(rep_lines "$rep_log")
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-full-end.txt" || true
  grep -a "pacing over" "$QL" 2>/dev/null | tail -n 1 > "$adir/pace-full.txt" || true

  sed -n "$((w0 + 1)),${w1}p" "$WL" > "$adir/win-full.log" 2>/dev/null || true
  gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$adir/agent-full.log" 2>/dev/null || true
  sed -n "$((r0 + 1)),${r1}p" "$rep_log" > "$adir/rep-full.log" 2>/dev/null || true
  parse_phase "$arm" "full" "$adir/win-full.log" "$adir/agent-full.log" "$adir/rep-full.log" \
    "$adir/counts-full-start.txt" "$adir/counts-full-end.txt" "$adir/pace-full.txt" \
    "$OUT/fps.tsv" "$OUT/ring.tsv"

  # --- Phase 3: Post-measurement grim screenshots (scroll <-> full tab switch) ---
  say "  Phase 3: post-measurement grim screenshots (scroll -> full transition at 5120x2880)"
  gssh "open -a Safari http://10.0.2.2:8099/scroll.html" >/dev/null 2>&1 || true
  sleep 3
  grim -o HEADLESS-1 "$adir/shot-scroll.png" 2>/dev/null || { say "FATAL: grim shot-scroll failed"; stop_arm; exit 1; }
  gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
  sleep 3
  grim -o HEADLESS-1 "$adir/shot-full-after-scroll.png" 2>/dev/null || { say "FATAL: grim shot-full failed"; stop_arm; exit 1; }
  check_screenshots "$arm" "$adir/shot-scroll.png" "$adir/shot-full-after-scroll.png" "$OUT/visual.tsv" || {
    say "WARNING: visual check flagged an anomaly on $arm"
  }

  # Save guest agent log while SSH is still up, then stop arm so corona-win flushes nc_stats() to win.log.
  gssh 'cat ~/.corona/agent.log' > "$adir/agent.log" 2>/dev/null || true
  stop_arm
  cp "$WL" "$adir/win.log" 2>/dev/null || true
  cp "$QL" "$adir/qemu.log" 2>/dev/null || true

  # Re-extract final modifiers/planes, release mode, PL_DETACH, forced releases, and guest buffer size vs host output size.
  mods=$(grep -aoE 'modifier 0x[0-9a-fA-F]+' "$adir/win.log" 2>/dev/null | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  planes=$(grep -aoE 'planes[ =][0-9]+' "$adir/win.log" 2>/dev/null | sed 's/planes[ =]//' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  rel_mode=$(grep -aoE 'release=(eventfd|poll)' "$adir/win.log" 2>/dev/null | sed 's/^release=//' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  local pl_detach forced_exit nc_exit guest_buf host_out
  pl_detach=$(grep -aEc 'PL_DETACH|the plane is detached' "$adir/qemu.log" 2>/dev/null || true)
  pl_detach=${pl_detach:-0}
  nc_exit=$(grep -a "corona-win: no-copy: [0-9]* shows," "$adir/win.log" 2>/dev/null | tail -n 1 | sed 's/^corona-win: no-copy: //' || true)
  forced_exit=$(echo "${nc_exit:-}" | sed -n 's/.*\([0-9][0-9]*\) forced.*/\1/p')
  if [ -z "$forced_exit" ]; then
    forced_exit=$(grep -aEc 'not released in 2 s' "$adir/win.log" 2>/dev/null || true)
    forced_exit=${forced_exit:-0}
  fi
  [ -z "$nc_exit" ] && nc_exit="-"
  guest_buf=$(grep -aE '^[[:space:]]*display:' "$adir/agent.log" 2>/dev/null | tail -n 1 | sed -n 's/.* \([0-9][0-9]*x[0-9][0-9]*\) pixels.*/\1/p')
  if [ -z "$guest_buf" ]; then
    guest_buf=$(grep -a "window plane ring" "$adir/qemu.log" 2>/dev/null | tail -n 1 | grep -oE '[0-9]{3,4}x[0-9]{3,4}' | head -n 1 || true)
  fi
  [ -z "$guest_buf" ] && guest_buf="unknown"
  host_out=$(awk -F'\t' -v a="$arm" '$1==a{print $3}' "$OUT/visual.tsv" 2>/dev/null | tail -n 1)
  [ -z "$host_out" ] && host_out="unknown"

  local reims_mod
  reims_mod=$(grep -a "window plane ring" "$adir/qemu.log" 2>/dev/null | tail -n 1 || true)
  [ -n "$reims_mod" ] && say "  Reims ring log: $reims_mod"

  local pcore_pct
  pcore_pct=$(python3 - "$pin_log" "$PCORES" <<'PY'
import sys
log_path, pcores_s = sys.argv[1], sys.argv[2]
pset = {int(x) for x in pcores_s.split(",") if x.isdigit()}
tot = pc = 0
in_after = False
try:
    for line in open(log_path, errors="replace"):
        if line.startswith("=== AFTER"):
            in_after = True; continue
        if line.startswith("=== "):
            in_after = False; continue
        if in_after:
            parts = line.split()
            if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                tot += 1
                if not pset or int(parts[1]) in pset:
                    pc += 1
except OSError:
    pass
print(f"{100.0 * pc / tot:.1f}% ({pc}/{tot})" if tot > 0 else "0.0% (0/0)")
PY
)
  say "  [$arm/end] guest_buf=$guest_buf -> host_out=$host_out (zoom=$guest_zoom) | mod=${mods:-none} planes=${planes:-?} rel=${rel_mode:-unknown} pl_detach=$pl_detach forced=$forced_exit | exit: $nc_exit | pcore=$pcore_pct"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$arm" "$max_px" "$guest_zoom" "$guest_buf" "$host_out" "${mods:-none}" "${planes:-?}" "${rel_mode:-unknown}" "$pl_detach" "$forced_exit" "$nc_exit" "$pcore_pct" >> "$OUT/env.tsv"
}

for arm in $ARMS; do
  case "$arm" in
    native_5k) run_arm native_5k 0 ;;
    zoom_3200) run_arm zoom_3200 "$ZOOM_MAX_PX" ;;
  esac
done

# --- Side-by-side summary report ---
python3 - "$OUT/fps.tsv" "$OUT/ring.tsv" "$OUT/visual.tsv" "$OUT/env.tsv" <<'PY' | tee "$OUT/report.txt"
import csv, sys

fps_rows = list(csv.DictReader(open(sys.argv[1]), delimiter="\t"))
ring_rows = list(csv.DictReader(open(sys.argv[2]), delimiter="\t"))
vis_rows = list(csv.DictReader(open(sys.argv[3]), delimiter="\t"))
env_rows = list(csv.DictReader(open(sys.argv[4]), delimiter="\t"))

fps = {(r["arm"], r["phase"]): r for r in fps_rows}
vis = {r["arm"]: r for r in vis_rows}
arms = [r["arm"] for r in env_rows]

print("\n==================== AB-5K-ZOOM SUMMARY (5120x2880@120 scale 2) ====================")
print("\n-- Geometry, Negotiated Modifier, Release Mode & Detaches --")
for r in env_rows:
    print(
        f"  {r['arm']:10s} | maxpx={r['max_px']:4s} zoom={r['guest_zoom']:8s} | "
        f"guest_buf={r['guest_buf']:10s} -> host_out={r['host_out']:9s} | "
        f"mod={r['modifier']:18s} planes={r['planes']:3s} rel={r['release_mode']:15s} "
        f"pl_detach={r['pl_detach']:3s} forced={r['forced_exit']:3s} | pcore={r['pcore_pct']}"
    )
    print(f"             | exit={r['nc_exit']}")

print("\n-- FPS, Pacing & Ring Counters (CORONA_PROBE=0, 5120x2880@120 scale 2) --")
hdr = (
    f"{'work':6s} {'arm':10s} {'pres/s':>7s} {'rcpy/s':>7s} "
    f"{'int50':>6s} {'gpu50':>6s} {'busy':>5s} {'rgpu':>6s} {'full':>4s} {'frc':>3s} "
    f"{'rt_bar':>7s} {'rt_rcp':>7s} {'pgfps':>5s} {'vis':>4s} {'drops':>5s}"
)
print(hdr)
print("-" * len(hdr))
for phase in ("scroll", "full"):
    for arm in arms:
        r = fps.get((arm, phase))
        if not r:
            continue
        v = vis.get(arm, {}).get("status", "-")
        print(
            f"{phase:6s} {arm:10s} {float(r['presents_fps']):7.1f} {float(r['ring_copies_fps']):7.1f} "
            f"{float(r['int_p50_ms']):6.1f} {float(r['gpu_p50_ms']):6.1f} {int(r['gpu_busy_pct']):4d}% "
            f"{float(r['ring_gpu_ms']):6.2f} {int(r['ring_full']):4d} {int(r['forced']):3d} "
            f"{int(r['rt_barriers']):7d} {int(r['rt_read_copies']):7d} {float(r['page_fps']):5.1f} {v:>4s} {r['drops']:>5s}"
        )
    a, b = fps.get(("native_5k", phase)), fps.get(("zoom_3200", phase))
    if a and b:
        ap, bp = float(a["presents_fps"]), float(b["presents_fps"])
        arc, brc = float(a["ring_copies_fps"]), float(b["ring_copies_fps"])
        ag, bg = float(a["gpu_p50_ms"]), float(b["gpu_p50_ms"])
        arg, brg = float(a["ring_gpu_ms"]), float(b["ring_gpu_ms"])
        pct_p = ((bp - ap) / ap * 100.0) if ap > 0 else 0.0
        pct_rc = ((brc - arc) / arc * 100.0) if arc > 0 else 0.0
        pct_rg = ((brg - arg) / arg * 100.0) if arg > 0 else 0.0
        print(
            f"  DELTA zoom_3200 vs native_5k | pres={bp - ap:+.1f}/s ({pct_p:+.1f}%) | "
            f"rcpy={brc - arc:+.1f}/s ({pct_rc:+.1f}%) | gpu_p50={bg - ag:+.1f}ms | "
            f"ring_gpu={brg - arg:+.2f}ms ({pct_rg:+.1f}%)"
        )

print("\n-- Ring Copy GPU Time Buckets (per 12 s phase) --")
for r in ring_rows:
    print(
        f"  {r['arm']:10s}/{r['phase']:6s} | copies={r['ring_copies']:4s} mean={float(r['ring_gpu_ms']):.2f}ms "
        f"async={r['async_fences']:4s} tslot={r['tiled_slots']:2s} full={r['ring_full']:2s} | {r['buckets']}"
    )

print("\n-- Post-measurement Visual Check (grim scroll -> full at 5120x2880) --")
for r in vis_rows:
    print(
        f"  {r['arm']:10s} | {r['status']:4s} | host_out={r['host_out']} | "
        f"scroll_luma={r['scroll_luma']} full_luma={r['full_luma']} diff={r['diff_pct']}% | "
        f"top30pt={r['top30pt_luma']} (delta={r['top30pt_delta']}) | "
        f"bot={r['scroll_bot']}/{r['full_bot']} | grad={r['grad']}"
    )
print("====================================================================================")
PY

# Fail overall exit code if any visual check failed.
if grep -q $'\tFAIL\t' "$OUT/visual.tsv"; then
  say "FAIL: visual integrity check failed on one or more arms"
  exit 1
fi
say "DONE: $OUT"
