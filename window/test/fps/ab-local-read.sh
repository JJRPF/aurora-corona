#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# ab-local-read.sh [OUTDIR|TAG]: Same-day 3-arm A/B/C benchmark of M2V_LOCAL_READ +
# REIMS_ANSWER_EARLY + Items E/F on top of Item D using a single timestamped QEMU binary
# (qemu-path-def.txt, fallback qemu-path.txt):
#   Arm 1 (base):   REIMS_RING_ASYNC_FENCE=0 REIMS_RING_TILED_MOD=0 M2V_LOCAL_READ=0 REIMS_ANSWER_EARLY=off
#   Arm 2 (lr):     REIMS_RING_ASYNC_FENCE=0 REIMS_RING_TILED_MOD=0 M2V_LOCAL_READ=1 REIMS_ANSWER_EARLY=off
#   Arm 3 (lr_def): REIMS_RING_ASYNC_FENCE=1 REIMS_RING_TILED_MOD=1 M2V_LOCAL_READ=1 REIMS_ANSWER_EARLY=late
#
# All 3 arms run identically at 3024x1964@120 scale 2 (1512x982 logical), P-core pinned,
# CORONA_PROBE=0, M2V_NO_FEEDBACK_LOOP=1, M2V_SUBMIT_DEEP=1, CORONA_AGENT_ARGS="sckidle=stop",
# and all diagnostic probes OFF:
#   1) scroll.html (downward-first continuous scroll dir=12, 2.5 s warmup + 12 s measured)
#   2) full.html   (4.5 s settle + 12 s measured)
#   3) post-measurement grim screenshots (scroll -> full transition) + PNG visual check
#      (strictly AFTER all FPS measurements so wlr-screencopy cannot cap Safari to 30 fps)
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
B="$HOME/.local/share/corona-reims-fps-out"
DEFAULT_TAG="ab-local-read-$(date +%Y%m%d-%H%M)"
case "${1:-$DEFAULT_TAG}" in
  /*) OUT="$1" ;;
  *)  OUT="$B/${1:-$DEFAULT_TAG}" ;;
esac

QEMU="${CORONA_NOCOPY_QEMU:-$(cat "$B/qemu-path-def.txt" 2>/dev/null || cat "$B/qemu-path.txt" 2>/dev/null)}"
WL="$HOME/.cache/corona/win.log"
QL="$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log"
QMP="$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"
INJ="$ROOT/window/host/inject"

# Explicitly keep all diagnostic probes OFF for clean A/B/C timing.
unset M2V_STALL_TRACE M2V_PASS_SCISSOR_LOG REIMS_PASS_DEPS_LOG REIMS_PASS_DEPS_ALWAYS \
      M2V_PASS_TIMES REIMS_VGPU_TRACE REIMS_VGPU_WINDOW_EXPORT_STAMP

mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1
cd "$ROOT"

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }

# Detect host P-cores via scripts/corona-mode.sh (portable; empty on symmetric hosts).
PCORES=$(bash -c 'S="$1"; . "$2/scripts/corona-mode.sh"; detect_pcores' _ "$HOME/.cache/corona" "$ROOT" 2>/dev/null || true)

# --- Pre-flight checks ---
avail=$(free -m | awk '/^Mem:/{print $7}')
[ "${avail:-0}" -ge 9500 ] || { say "REFUSING: ${avail} MB available, need 9500"; exit 1; }
pgrep -f "[s]cripts/corona (open|start|_watch)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && {
  say "REFUSING: a corona or QEMU session is already running"
  exit 1
}
[ -n "$QEMU" ] && [ -x "$QEMU" ] || { say "REFUSING: missing executable QEMU: ${QEMU:-<unset>}"; exit 1; }
for sym in M2V_LOCAL_READ REIMS_ANSWER_EARLY M2V_SUBMIT_DEEP REIMS_RING_ASYNC_FENCE REIMS_RING_TILED_MOD; do
  strings "$QEMU" | grep -q "$sym" || { say "REFUSING: QEMU binary lacks $sym: $QEMU"; exit 1; }
done

# Auto-build host/agent helpers in this worktree if missing.
if [ ! -x "$ROOT/window/host/corona-win" ] || [ ! -x "$ROOT/window/host/inject" ]; then
  say "building window/host helpers"
  make -C "$ROOT/window/host" || { say "FAILED: make -C window/host"; exit 1; }
fi
if [ ! -x "$ROOT/window/agent/out/winstream" ]; then
  say "building window/agent/out/winstream"
  "$ROOT/window/agent/build.sh" winstream || { say "FAILED: build.sh winstream"; exit 1; }
fi

say "A/B/C base vs lr (M2V_LOCAL_READ=1) vs lr_def (+E/F+ANSWER_EARLY=late) | CORONA_PROBE=0 | OUT=$OUT"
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

# Optional periodic ring shows/s & given back/s if present in win.log; otherwise 0.0 (QMP presents/s + ring_copies/s + exit nc_stats carry ground truth).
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
    f"page_fps={page_fps:.1f} dpr={','.join(dprs) or '-'} y={yrange} drops={drops_w}/{drops_a}"
)
print(f"    ring_gpu_buckets: {b_str}")

with open(fps_tsv, "a") as out:
    out.write(
        f"{arm}\t{phase}\t{presents:.2f}\t{shows_avg:.2f}\t{back_avg:.2f}\t{ring_copy_fps:.2f}\t"
        f"{ip50:.2f}\t{ip99:.2f}\t{gp50:.2f}\t{gp99:.2f}\t{busy}\t{ring_gpu_ms:.3f}\t"
        f"{async_fences}\t{ring_copies}\t{tiled_slots}\t{ring_full}\t{ring_refused}\t{forced_n}\t"
        f"{page_fps:.1f}\t{','.join(dprs) or '-'}\t{yrange}\t{drops_w}/{drops_a}\n"
    )
with open(ring_tsv, "a") as out:
    out.write(
        f"{arm}\t{phase}\t{ring_copies}\t{ring_gpu_ms:.3f}\t{async_fences}\t{tiled_slots}\t{ring_full}\t{b_str}\n"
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
    for y in range(0, h, 4):
        base = y * stride
        for x in range(0, w, 4):
            o = base + x * bpp
            vals.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    mean = sum(vals) / len(vals)
    var = sum((v - mean) ** 2 for v in vals) / len(vals)
    # Crispness check: local horizontal gradient on scroll/full content (catches corrupted/blank tiles)
    for y in range(h // 6, (h * 5) // 6, 8):
        base = y * stride
        for x in range(w // 8, (w * 7) // 8 - 1, 4):
            o = base + x * bpp
            o2 = o + bpp
            edge_sum += abs(buf[o] - buf[o2]) + abs(buf[o+1] - buf[o2+1]) + abs(buf[o+2] - buf[o2+2])
            edge_cnt += 1
    grad = (edge_sum / (edge_cnt * 3.0)) if edge_cnt else 0.0
    # Top toolbar band sanity (catches black/corrupt Safari toolbar under M2V_LOCAL_READ=1).
    top = []
    for y in range(16, min(h, 96), 4):
        base = y * stride
        for x in range(w // 8, (w * 7) // 8, 8):
            o = base + x * bpp
            top.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    top_mean = sum(top) / len(top) if top else 0.0
    # Lower content band sanity.
    bot = []
    for y in range(max(0, h - 240), max(1, h - 160), 4):
        base = y * stride
        for x in range(w // 8, (w * 7) // 8, 8):
            o = base + x * bpp
            bot.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    bot_mean = sum(bot) / len(bot) if bot else 0.0
    # Right edge sanity.
    right = []
    for y in range(h // 4, (h * 3) // 4, 8):
        base = y * stride
        for x in range(max(0, w - 80), max(1, w - 32), 4):
            o = base + x * bpp
            right.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    right_mean = sum(right) / len(right) if right else 0.0
    return mean, var, top_mean, bot_mean, right_mean, grad

w1, h1, b1, buf1 = load_png_rgb(p_scroll)
w2, h2, b2, buf2 = load_png_rgb(p_full)
m1, v1, top1, bot1, r1, g1 = stats(w1, h1, b1, buf1)
m2, v2, top2, bot2, r2, g2 = stats(w2, h2, b2, buf2)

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

# full.html is a smooth color gradient (grad ~ 0.12), so require g1 > 0.3 and g2 > 0.05.
ok = (
    w1 >= 2000 and h1 >= 1200 and (w1, h1) == (w2, h2)
    and m1 > 20.0 and v1 > 10.0
    and m2 > 20.0 and v2 > 10.0
    and diff_pct > 25.0
    and bot1 > 20.0 and bot2 > 15.0
    and g1 > 0.3 and g2 > 0.05
)
status = "PASS" if ok else "FAIL"
print(
    f"  [{arm}/visual] {status} | {w1}x{h1} "
    f"scroll(mean={m1:.1f},top={top1:.1f},bot={bot1:.1f},right={r1:.1f},grad={g1:.2f}) "
    f"full(mean={m2:.1f},top={top2:.1f},bot={bot2:.1f},right={r2:.1f},grad={g2:.2f}) "
    f"scroll_vs_full_diff={diff_pct:.1f}%"
)
with open(tsv, "a") as out:
    out.write(f"{arm}\t{status}\t{w1}x{h1}\t{m1:.1f}\t{m2:.1f}\t{diff_pct:.1f}\t{top1:.1f}/{top2:.1f}\t{bot1:.1f}\t{bot2:.1f}\t{g1:.2f}/{g2:.2f}\n")
if not ok:
    sys.exit(2)
PY
}

printf 'arm\tphase\tpresents_fps\tshows_fps\tback_fps\tring_copies_fps\tint_p50_ms\tint_p99_ms\tgpu_p50_ms\tgpu_p99_ms\tgpu_busy_pct\tring_gpu_ms\tasync_fences\tring_copies\ttiled_slots\tring_full\tring_refused\tforced\tpage_fps\tdpr\ty_range\tdrops\n' > "$OUT/fps.tsv"
printf 'arm\tphase\tring_copies\tring_gpu_ms\tasync_fences\ttiled_slots\tring_full\tbuckets\n' > "$OUT/ring.tsv"
printf 'arm\tstatus\tsize\tscroll_luma\tfull_luma\tdiff_pct\ttop_luma\tscroll_bot\tfull_bot\tgrad\n' > "$OUT/visual.tsv"
printf 'arm\tenv_flags\tprobes_env\tmodifier\tplanes\tnc_exit\tpcore_pct\n' > "$OUT/env.tsv"

run_arm() {
  local arm="$1" async_val="$2" tiled_val="$3" lr_val="$4" ae_val="$5"
  local adir="$OUT/$arm"
  CUR_SP="$adir/pids"
  mkdir -p "$CUR_SP"
  local rep_log="$adir/rep.log"
  local pin_log="$adir/pcore-pin.log"
  local env_log="$adir/qemu-env.txt"
  : > "$rep_log"

  say "================================================================="
  say "ARM $arm (M2V_SUBMIT_DEEP=1 REIMS_RING_ASYNC_FENCE=$async_val REIMS_RING_TILED_MOD=$tiled_val M2V_LOCAL_READ=$lr_val REIMS_ANSWER_EARLY=$ae_val)"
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

  # Pass --fg because scripts/corona open detaches by default on quick-OpenDetach.
  (env CORONA_PROBE=0 \
       CORONA_NOCOPY_QEMU="$QEMU" \
       M2V_NO_FEEDBACK_LOOP=1 \
       M2V_SUBMIT_DEEP=1 \
       REIMS_RING_ASYNC_FENCE="$async_val" \
       REIMS_RING_TILED_MOD="$tiled_val" \
       M2V_LOCAL_READ="$lr_val" \
       REIMS_ANSWER_EARLY="$ae_val" \
       CORONA_AGENT_ARGS="sckidle=stop" \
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

  # Wait briefly if pin_watcher hasn't flushed qemu-env.txt yet, then verify QEMU /proc/environ.
  for _ in 1 2 3 4 5; do
    [ -s "$env_log" ] && break
    sleep 0.5
  done
  local deep_seen async_seen tiled_seen noloop_seen lr_seen ae_seen probes_seen
  deep_seen=$(grep "^M2V_SUBMIT_DEEP=" "$env_log" 2>/dev/null || echo "MISSING")
  async_seen=$(grep "^REIMS_RING_ASYNC_FENCE=" "$env_log" 2>/dev/null || echo "MISSING")
  tiled_seen=$(grep "^REIMS_RING_TILED_MOD=" "$env_log" 2>/dev/null || echo "MISSING")
  noloop_seen=$(grep "^M2V_NO_FEEDBACK_LOOP=" "$env_log" 2>/dev/null || echo "MISSING")
  lr_seen=$(grep "^M2V_LOCAL_READ=" "$env_log" 2>/dev/null || echo "MISSING")
  ae_seen=$(grep "^REIMS_ANSWER_EARLY=" "$env_log" 2>/dev/null || echo "MISSING")
  probes_seen=$(grep -E "^(M2V_STALL_TRACE|M2V_PASS_SCISSOR_LOG|REIMS_PASS_DEPS_LOG|REIMS_PASS_DEPS_ALWAYS|M2V_PASS_TIMES|REIMS_VGPU_TRACE|REIMS_VGPU_WINDOW_EXPORT_STAMP)=" "$env_log" 2>/dev/null | tr '\n' ',' || true)
  [ -z "$probes_seen" ] && probes_seen="none"
  local env_flags="$deep_seen,$async_seen,$tiled_seen,$noloop_seen,$lr_seen,$ae_seen"
  say "  QEMU env check: $env_flags | probes=$probes_seen"
  if [ "$deep_seen" != "M2V_SUBMIT_DEEP=1" ] || \
     [ "$async_seen" != "REIMS_RING_ASYNC_FENCE=$async_val" ] || \
     [ "$tiled_seen" != "REIMS_RING_TILED_MOD=$tiled_val" ] || \
     [ "$noloop_seen" != "M2V_NO_FEEDBACK_LOOP=1" ] || \
     [ "$lr_seen" != "M2V_LOCAL_READ=$lr_val" ] || \
     [ "$ae_seen" != "REIMS_ANSWER_EARLY=$ae_val" ]; then
    say "FATAL: QEMU /proc/environ mismatch on $arm: $env_flags"
    stop_arm
    exit 1
  fi

  # Log negotiated dmabuf modifier(s) seen so far in win.log.
  local mods planes
  mods=$(grep -aoE 'modifier 0x[0-9a-fA-F]+' "$WL" 2>/dev/null | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  planes=$(grep -aoE 'modifier 0x[0-9a-fA-F]+ planes [0-9]+' "$WL" 2>/dev/null | awk '{print $4}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  say "  negotiated ring buffers so far: modifier=${mods:-none} planes=${planes:-?}"

  # --- Phase 1: scroll.html (downward-first continuous scroll, 2.5s warmup + 12s measured) ---
  say "  Phase 1: scroll.html (cont, downward-first dir=12)"
  gssh "open -a Safari http://10.0.2.2:8099/scroll.html" > "$adir/open-scroll.log" 2>&1 || true
  sleep 4
  "$INJ" click "$cx" "$cy" >/dev/null 2>&1; sleep 0.4
  (setsid bash -c 'dir=12; while true; do "'"$INJ"'" scroll '"$cx"' '"$cy"' $dir 160 16 >/dev/null 2>&1; [ "$dir" = 12 ] && dir=-12 || dir=12; done' & echo $! > "$CUR_SP/scroll.pid")
  sleep 2.5   # warmup so steady-state scroll is already running before window opens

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

  # --- Phase 3: Post-measurement grim screenshots (AFTER all measurements!) ---
  say "  Phase 3: post-measurement grim screenshots (scroll -> full transition)"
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

  # Re-extract final modifiers/planes and exit nc_stats from full arm win.log.
  mods=$(grep -aoE 'modifier 0x[0-9a-fA-F]+' "$adir/win.log" 2>/dev/null | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  planes=$(grep -aoE 'modifier 0x[0-9a-fA-F]+ planes [0-9]+' "$adir/win.log" 2>/dev/null | awk '{print $4}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
  local nc_exit
  nc_exit=$(grep -a "corona-win: no-copy: [0-9]* shows," "$adir/win.log" 2>/dev/null | tail -n 1 | sed 's/^corona-win: no-copy: //' || true)
  [ -z "$nc_exit" ] && nc_exit="-"
  local reims_mod
  reims_mod=$(grep -a "window plane ring" "$adir/qemu.log" 2>/dev/null | tail -n 1 || true)
  [ -n "$reims_mod" ] && say "  Reims ring log: $reims_mod"

  # Summarize P-core pinning percentage from AFTER samples using detected PCORES set.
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
  say "  [$arm/end] modifier=${mods:-none} planes=${planes:-?} | exit: $nc_exit | pcore=$pcore_pct"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$arm" "$env_flags" "$probes_seen" "${mods:-none}" "${planes:-?}" "$nc_exit" "$pcore_pct" >> "$OUT/env.tsv"
}

run_arm base   0 0 0 off
run_arm lr     0 0 1 off
run_arm lr_def 1 1 1 late

# --- Side-by-side summary report ---
python3 - "$OUT/fps.tsv" "$OUT/ring.tsv" "$OUT/visual.tsv" "$OUT/env.tsv" <<'PY' | tee "$OUT/report.txt"
import csv, sys

fps_rows = list(csv.DictReader(open(sys.argv[1]), delimiter="\t"))
ring_rows = list(csv.DictReader(open(sys.argv[2]), delimiter="\t"))
vis_rows = list(csv.DictReader(open(sys.argv[3]), delimiter="\t"))
env_rows = list(csv.DictReader(open(sys.argv[4]), delimiter="\t"))

fps = {(r["arm"], r["phase"]): r for r in fps_rows}
arms = ("base", "lr", "lr_def")

print("\n==================== BASE vs LR vs LR_DEF SUMMARY ====================")
print("\n-- Environment, Negotiated Modifier & P-core Pinning --")
for r in env_rows:
    print(
        f"  {r['arm']:6s} | mod={r['modifier']:18s} planes={r['planes']:3s} | probes={r['probes_env']:5s} | "
        f"pcore={r['pcore_pct']:18s} | exit={r['nc_exit']}"
    )

print("\n-- FPS, Pacing & Ring Copy GPU Time (CORONA_PROBE=0, 3024x1964@120 scale 2) --")
hdr = (
    f"{'workload':7s} {'arm':6s} {'pres/s':>7s} {'rcpy/s':>7s} {'show/s':>7s} "
    f"{'int50':>6s} {'gpu50':>6s} {'busy':>5s} {'rgpu':>6s} {'async':>9s} {'tslot':>5s} "
    f"{'full':>4s} {'pgfps':>5s} {'y_range':>10s} {'drops':>5s}"
)
print(hdr)
print("-" * len(hdr))
for phase in ("scroll", "full"):
    for arm in arms:
        r = fps.get((arm, phase))
        if not r:
            continue
        async_ratio = f"{r['async_fences']}/{r['ring_copies']}"
        print(
            f"{phase:7s} {arm:6s} {float(r['presents_fps']):7.1f} {float(r['ring_copies_fps']):7.1f} "
            f"{float(r['shows_fps']):7.1f} {float(r['int_p50_ms']):6.1f} {float(r['gpu_p50_ms']):6.1f} "
            f"{int(r['gpu_busy_pct']):4d}% {float(r['ring_gpu_ms']):6.2f} {async_ratio:>9s} {int(r['tiled_slots']):5d} "
            f"{int(r['ring_full']):4d} {float(r['page_fps']):5.1f} {r['y_range']:>10s} {r['drops']:>5s}"
        )
    for a_name, b_name, label in (("base", "lr", "lr vs base    "), ("lr", "lr_def", "lr_def vs lr  "), ("base", "lr_def", "lr_def vs base")):
        a, b = fps.get((a_name, phase)), fps.get((b_name, phase))
        if a and b:
            ap, bp = float(a["presents_fps"]), float(b["presents_fps"])
            arc, brc = float(a["ring_copies_fps"]), float(b["ring_copies_fps"])
            ag, bg = float(a["gpu_p50_ms"]), float(b["gpu_p50_ms"])
            arg, brg = float(a["ring_gpu_ms"]), float(b["ring_gpu_ms"])
            pct_p = ((bp - ap) / ap * 100.0) if ap > 0 else 0.0
            pct_rc = ((brc - arc) / arc * 100.0) if arc > 0 else 0.0
            pct_rg = ((brg - arg) / arg * 100.0) if arg > 0 else 0.0
            print(
                f"  DELTA {label} | pres={bp - ap:+.1f}/s ({pct_p:+.1f}%) | rcpy={brc - arc:+.1f}/s ({pct_rc:+.1f}%) | "
                f"gpu_p50={bg - ag:+.1f}ms | ring_gpu={brg - arg:+.2f}ms ({pct_rg:+.1f}%)"
            )

print("\n-- Ring Copy GPU Time Buckets (per 12 s phase) --")
for r in ring_rows:
    print(
        f"  {r['arm']:6s}/{r['phase']:6s} | copies={r['ring_copies']:4s} mean={float(r['ring_gpu_ms']):.2f}ms "
        f"async={r['async_fences']:4s} tiled_slots={r['tiled_slots']:2s} full={r['ring_full']:2s} | {r['buckets']}"
    )

print("\n-- Post-measurement Visual Check (grim scroll -> full) --")
for r in vis_rows:
    print(
        f"  {r['arm']:6s} | {r['status']:4s} | {r['size']} | scroll_luma={r['scroll_luma']} full_luma={r['full_luma']} "
        f"diff={r['diff_pct']}% | top={r['top_luma']} | bot={r['scroll_bot']}/{r['full_bot']} | grad={r['grad']}"
    )
print("======================================================================")
PY

# Fail overall exit code if any visual check failed.
if grep -q $'\tFAIL\t' "$OUT/visual.tsv"; then
  say "FAIL: visual integrity check failed on one or more arms"
  exit 1
fi
say "DONE: $OUT"
