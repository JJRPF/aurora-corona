#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# verify-5k-1440p-default.sh [OUTDIR|TAG]: End-to-end 5K (5120x2880@120 scale 2, logical 2560x1440)
# verification of the 1440p default with 1:1 UI scaling across BOTH `corona open` and `corona desktop`,
# with NO `maxpx` argument passed:
#   Phase A: `corona open Safari nocopy=fast --stats` -> verify REIMS_VGPU_WINDOW_HIDPI=0,
#            winstream 2560x1470@1, tiled ring 2560x1470, CORONA_PROBE=0 scroll.html + full.html
#            metrics, shot-open-scroll.png + shot-open-full.png, top-30pt light->dark check, 0 forced.
#   Phase B: `corona desktop --fullscreen nocopy=fast` (reusing VM) -> verify macOS display is
#            2560x1440 scale 1 (not 5K!), Reims swapchain 2560x1440, fills 5K cleanly, shot-desktop-fs.png.
#   Phase C: `corona desktop nocopy=fast` (tiled, reusing VM) -> verify macOS stays scale 1 after
#            resize, shot-desktop-tiled.png, hover top center to reveal desktop bar pill
#            (shot-desktop-bar.png), verify float toggle + native Wayland drag move cleanly.
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
B="$HOME/.local/share/corona-reims-fps-out"
DEFAULT_TAG="verify-5k-1440p-default-$(date +%Y%m%d-%H%M)"
DRY_RUN=0
POS_OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY_RUN=1 ;;
    -h|--help)
      sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
      echo "Usage: $0 [--dry-run] [OUTDIR|TAG]"
      exit 0
      ;;
    -*)
      echo "REFUSING: unknown option '$1'" >&2
      exit 2
      ;;
    *)
      POS_OUT="$1"
      ;;
  esac
  shift
done
case "${POS_OUT:-$DEFAULT_TAG}" in
  /*) OUT="$POS_OUT" ;;
  *)  OUT="$B/${POS_OUT:-$DEFAULT_TAG}" ;;
esac

QEMU="${CORONA_NOCOPY_QEMU:-}"
FAST_QEMU_DEFAULT=$(sed -n 's/^FAST_QEMU=//p' "$ROOT/scripts/corona" | head -n 1)
FAST_QEMU_DEFAULT="${FAST_QEMU_DEFAULT//\$HOME/$HOME}"
FAST_QEMU_DEFAULT="${FAST_QEMU_DEFAULT//\$\{HOME\}/$HOME}"
WL="$HOME/.cache/corona/win.log"
QL="$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log"
QMP="$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"
INJ="$ROOT/window/host/inject"

# Explicitly clear display/scaling overrides and diagnostic probes so pure default `auto` + promoted Track 5 defaults run.
unset CORONA_MAX_PX CORONA_GUEST_ZOOM CORONA_DISPLAY REIMS_VGPU_WINDOW_HIDPI REIMS_VGPU_WINDOW_BAR \
      M2V_NO_FEEDBACK_LOOP M2V_MULTIMIP_FEEDBACK_LOOP M2V_SUBMIT_DEEP M2V_LOCAL_READ \
      M2V_HALF_HOLD_EXT M2V_INLINE_RENDER_AREA REIMS_PASS_HOIST M2V_SMALL_PASS_MRT \
      REIMS_SMALL_PASS_MRT REIMS_RING_ASYNC_FENCE \
      REIMS_RING_TILED_MOD REIMS_ANSWER_EARLY REIMS_RING_SLOTS \
      M2V_STALL_TRACE M2V_PASS_SCISSOR_LOG REIMS_PASS_DEPS_LOG REIMS_PASS_DEPS_ALWAYS \
      M2V_PASS_TIMES REIMS_VGPU_TRACE REIMS_VGPU_WINDOW_EXPORT_STAMP

say() { echo "[$(date +%T)] $*"; }

if [ "$DRY_RUN" = 1 ]; then
  dfail=0
  eff_qemu="${QEMU:-$FAST_QEMU_DEFAULT}"
  say "dry-run: verify-5k-1440p-default (OUT=$OUT)"
  if bash -n "$ROOT/scripts/corona" && bash -n "$0"; then
    say "  OK: bash -n scripts/corona and verify-5k-1440p-default.sh"
  else
    say "  FAIL: bash -n failed"; dfail=1
  fi
  if [ -n "$eff_qemu" ] && [ -x "$eff_qemu" ]; then
    case "$eff_qemu" in
      "$HOME/.local/opt/reims/"*) say "  FAIL: QEMU inside ~/.local/opt/reims ($eff_qemu)"; dfail=1 ;;
      *) say "  OK: QEMU=$eff_qemu" ;;
    esac
  else
    say "  FAIL: missing executable QEMU: ${eff_qemu:-<empty>}"; dfail=1
  fi
  for kv in REIMS_PASS_HOIST=1 M2V_HALF_HOLD_EXT=1 M2V_SMALL_PASS_MRT=1 REIMS_SMALL_PASS_MRT=1 REIMS_VGPU_WINDOW_BAR=1 M2V_MULTIMIP_FEEDBACK_LOOP=1; do
    k="${kv%%=*}"; v="${kv#*=}"
    if grep -q "${k}=\${${k}:-${v}}" "$ROOT/scripts/corona"; then
      say "  OK: scripts/corona default ${k}=${v}"
    else
      say "  FAIL: scripts/corona missing default ${k}=${v}"; dfail=1
    fi
  done
  avail=$(free -m | awk '/^Mem:/{print $7}')
  if [ "${avail:-0}" -ge 9500 ]; then
    say "  OK: free RAM ${avail} MB >= 9500 MB"
  else
    say "  FAIL: free RAM ${avail:-0} MB < 9500 MB"; dfail=1
  fi
  if pgrep -f "[s]cripts/corona (open|start|_watch)|[c]orona-win|[q]emu-system-aarch64" >/dev/null; then
    say "  FAIL: active corona or QEMU session detected"; dfail=1
  else
    say "  OK: no active corona or QEMU session"
  fi
  [ "$dfail" = 0 ] && { say "DRY-RUN PASS"; exit 0; } || { say "DRY-RUN FAIL"; exit 1; }
fi

mkdir -p "$OUT/pids"
exec > >(tee -a "$OUT/run.log") 2>&1
cd "$ROOT"
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }

cur_pos() {
  hyprctl cursorpos 2>/dev/null | tr '\n' ' ' | sed 's/ *$//'
}

run_inj() {
  local out rc
  out=$("$INJ" "$@" 2>&1)
  rc=$?
  if [ "$rc" != 0 ] || [ -n "$out" ]; then
    say "  [inject $*] rc=$rc out=${out:-<empty>}"
  fi
  return "$rc"
}

move_and_verify() {
  local tx=$1 ty=$2 label=${3:-move} pos px py dx dy
  run_inj move "$tx" "$ty" || true
  pos=$(cur_pos)
  say "  [$label] move($tx,$ty) -> cursorpos=[$pos]"
  px=$(echo "$pos" | awk -F'[, ]+' '{print $1}')
  py=$(echo "$pos" | awk -F'[, ]+' '{print $2}')
  if [[ "$px" =~ ^-?[0-9]+$ ]] && [[ "$py" =~ ^-?[0-9]+$ ]]; then
    dx=$((px - tx)); [ "$dx" -lt 0 ] && dx=$((-dx))
    dy=$((py - ty)); [ "$dy" -lt 0 ] && dy=$((-dy))
    if [ "$dx" -gt 4 ] || [ "$dy" -gt 4 ]; then
      say "  [$label] WARN: cursorpos=($px,$py) missed target ($tx,$ty) by ($dx,$dy); retrying once"
      run_inj move "$tx" "$ty" || true
      pos=$(cur_pos)
      say "  [$label] retry move($tx,$ty) -> cursorpos=[$pos]"
    fi
  else
    say "  [$label] WARN: could not parse cursorpos=[$pos]; retrying once"
    run_inj move "$tx" "$ty" || true
    pos=$(cur_pos)
    say "  [$label] retry move($tx,$ty) -> cursorpos=[$pos]"
  fi
}

ensure_pointer_hold() {
  local hp=""
  [ -f "$OUT/pids/hold.pid" ] && hp=$(cat "$OUT/pids/hold.pid" 2>/dev/null || true)
  if [ -n "$hp" ] && kill -0 "$hp" 2>/dev/null; then
    say "  pointer hold alive (pid=$hp)"
  else
    say "  WARN: pointer hold dead (pid=${hp:-none}); restarting"
    (setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 < /dev/null & echo $! > "$OUT/pids/hold.pid")
    sleep 0.3
    hp=$(cat "$OUT/pids/hold.pid" 2>/dev/null || true)
    say "  pointer hold restarted (pid=${hp:-none})"
  fi
}

FAILS=0
CHECKS=()
rec_check() {
  local ok=$1 name=$2 detail=$3
  if [ "$ok" = 1 ]; then
    say "  PASS: $name ($detail)"
    CHECKS+=("PASS|$name|$detail")
  else
    say "  FAIL: $name ($detail)"
    CHECKS+=("FAIL|$name|$detail")
    FAILS=$((FAILS + 1))
  fi
}

# --- Pre-flight checks ---
avail=$(free -m | awk '/^Mem:/{print $7}')
[ "${avail:-0}" -ge 9500 ] || { say "REFUSING: ${avail} MB available, need 9500"; exit 1; }
# Preflight already verified >=9500 MB before 5K headless Hyprland allocates ~1.1 GB.
export CORONA_MIN_MB=${CORONA_MIN_MB:-8000}
pgrep -f "[s]cripts/corona (open|start|_watch)|[c]orona-win|[q]emu-system-aarch64" >/dev/null && {
  say "REFUSING: a corona or QEMU session is already running"
  exit 1
}
if [ -n "$QEMU" ] && [ ! -x "$QEMU" ]; then
  say "REFUSING: missing executable QEMU: $QEMU"
  exit 1
fi
if [ ! -x "$ROOT/window/host/corona-win" ] || [ ! -x "$ROOT/window/host/inject" ]; then
  say "building window/host helpers"
  make -C "$ROOT/window/host" || { say "FAILED: make -C window/host"; exit 1; }
fi
if [ ! -x "$ROOT/window/agent/out/winstream" ]; then
  say "building window/agent/out/winstream"
  "$ROOT/window/agent/build.sh" winstream || { say "FAILED: build.sh winstream"; exit 1; }
fi

say "verify-5k-1440p-default (5120x2880@120 scale 2, logical 2560x1440, NO maxpx arg) | OUT=$OUT"
say "QEMU=${QEMU:-<FAST_QEMU default>}"

cleanup() {
  for f in scroll hold khld http; do
    if [ -f "$OUT/pids/$f.pid" ]; then
      local p
      p=$(cat "$OUT/pids/$f.pid" 2>/dev/null || true)
      if [ -n "$p" ]; then
        [ "$f" = "scroll" ] && kill -- -"$p" 2>/dev/null || true
        kill "$p" 2>/dev/null || true
      fi
      rm -f "$OUT/pids/$f.pid"
    fi
  done
  gssh 'launchctl kill TERM gui/$(id -u)/corona.agent' >/dev/null 2>&1 || true
  sleep 1
  (cd "$ROOT" && ./scripts/corona stop >/dev/null 2>&1 || true; window/test/nocopy-hl.sh stop >/dev/null 2>&1 || true)
  for _ in $(seq 30); do
    pgrep -f "[q]emu-system-aarch64.*macos-nocopy" >/dev/null || break
    sleep 1
  done
}
trap 'say "interrupted — cleaning up"; cleanup; exit 130' INT TERM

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
  sleep 1.2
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

guest_display_info() {
  # Prints: pt_w pt_h px_w px_h scale (uses JXA osascript; macOS has no Xcode CLT python3)
  gssh 'osascript -l JavaScript -e "ObjC.import(\"AppKit\"); var s = \$.NSScreen.mainScreen; var f = s.frame; var sc = Math.round(s.backingScaleFactor); var w = Math.round(f.size.width); var h = Math.round(f.size.height); [w, h, Math.round(w * sc), Math.round(h * sc), sc].join(\" \")"' 2>/dev/null | tail -n 1
}

win_lines() { wc -l < "$WL" 2>/dev/null | tr -d ' \r\n' || echo 0; }
agent_lines() { gssh 'wc -l < ~/.corona/agent.log 2>/dev/null || echo 0' 2>/dev/null | tr -d ' \r\n' || echo 0; }
rep_lines() { wc -l < "$1" 2>/dev/null | tr -d ' \r\n' || echo 0; }

parse_phase() {
  local phase="$1" wseg="$2" aseg="$3" rseg="$4" c0_file="$5" c1_file="$6" pace_file="$7" fps_tsv="$8"
  python3 - "$phase" "$wseg" "$aseg" "$rseg" "$c0_file" "$c1_file" "$pace_file" "$fps_tsv" <<'PY'
import re, sys

phase, wseg, aseg, rseg, c0_f, c1_f, pace_f, fps_tsv = sys.argv[1:]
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
    shows_avg = back_avg = 0.0
    forced_n = len(re.findall(r"not released in 2 s", wtxt))

drops_w = len(re.findall(r"back to frames|no-copy not possible", wtxt))
drops_a = len(re.findall(r"back to frames|host cannot use the no-copy", atxt))

m_dur = re.search(r"pacing over ([\d.]+) s:", pace)
dur = float(m_dur.group(1)) if m_dur else 12.0
m_pres = re.search(r"presents ([\d.]+)/s", pace)
m_ip50 = re.search(r"interval p50 ([\d.]+) ms", pace)
m_gp50 = re.search(r"gpu per frame p50 ([\d.]+) ms", pace)
m_busy = re.search(r"busy (\d+)%", pace)

presents = float(m_pres.group(1)) if m_pres else 0.0
ip50 = float(m_ip50.group(1)) if m_ip50 else 0.0
gp50 = float(m_gp50.group(1)) if m_gp50 else 0.0
busy = int(m_busy.group(1)) if m_busy else 0

ring_copies = delta("window-ring-copies")
ring_copy_fps = ring_copies / dur if dur > 0 else 0.0
ring_copy_ns = delta("window-ring-copy-gpu-ns")
ring_gpu_ms = (ring_copy_ns / ring_copies / 1e6) if ring_copies > 0 else 0.0
ring_full = delta("window-ring-full")
tiled_slots = c1.get("window-ring-tiled-slots", 0)
read_copies = delta("rt-attachment-read-copies")
rc_per_f = (read_copies / (presents * dur)) if (presents > 0 and dur > 0) else 0.0
mrt_rt = delta("rt-mrt-passes-batched")
mrt_rm = delta("passes-mrt-batched")

page_fs = sorted(float(x) for x in re.findall(r"\bfps=([\d.]+)", rtxt))
page_fps = page_fs[len(page_fs) // 2] if page_fs else 0.0
dprs = sorted(set(re.findall(r"\bdpr=([\d.]+)", rtxt)))

print(
    f"  [open/{phase}] presents={presents:.1f}/s ring_copies={ring_copy_fps:.1f}/s shows={shows_avg:.1f}/s | "
    f"int_p50={ip50:.1f}ms gpu_p50={gp50:.1f}ms busy={busy}% | "
    f"ring_gpu={ring_gpu_ms:.2f}ms tiled_slots={tiled_slots} full={ring_full} forced={forced_n} | "
    f"read_copies={read_copies} ({rc_per_f:.1f}/f) mrt={mrt_rt}/{mrt_rm} | "
    f"page_fps={page_fps:.1f} dpr={','.join(dprs) or '-'} drops={drops_w}/{drops_a}"
)
with open(fps_tsv, "a") as out:
    out.write(
        f"{phase}\t{presents:.2f}\t{shows_avg:.2f}\t{back_avg:.2f}\t{ring_copy_fps:.2f}\t"
        f"{ip50:.2f}\t{gp50:.2f}\t{busy}\t{ring_gpu_ms:.3f}\t{tiled_slots}\t{ring_full}\t{forced_n}\t"
        f"{read_copies}\t{mrt_rt}\t{mrt_rm}\t{page_fps:.1f}\t{','.join(dprs) or '-'}\t{drops_w}/{drops_a}\n"
    )
PY
}

check_png_stats() {
  python3 - "$@" <<'PY'
import struct, sys, zlib

mode = sys.argv[1]

def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    return a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)

def load_png(path):
    data = open(path, "rb").read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"bad PNG: {path}"
    pos, idat = 8, bytearray()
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
    assert bd == 8 and ct in (2, 6), f"unsupported PNG bd={bd} ct={ct}"
    bpp = 3 if ct == 2 else 4
    stride = w * bpp
    raw = zlib.decompress(bytes(idat))
    out = bytearray(h * stride)
    prev = bytes(stride)
    for y in range(h):
        flt = raw[y * (stride + 1)]
        row = bytearray(raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)])
        if flt == 1:
            for i in range(bpp, stride): row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif flt == 2:
            for i in range(stride): row[i] = (row[i] + prev[i]) & 0xFF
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
        out[y * stride : (y + 1) * stride] = row
        prev = row
    return w, h, bpp, out

def region_luma(w, h, bpp, buf, x0, y0, x1, y1, step=8):
    stride = w * bpp
    vals = []
    for y in range(max(0, y0), min(h, y1), step):
        base = y * stride
        for x in range(max(0, x0), min(w, x1), step):
            o = base + x * bpp
            vals.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    if not vals:
        return 0.0, 0.0
    m = sum(vals) / len(vals)
    v = sum((x - m) ** 2 for x in vals) / len(vals)
    return m, v

if mode == "open_pair":
    w1, h1, b1, buf1 = load_png(sys.argv[2])
    w2, h2, b2, buf2 = load_png(sys.argv[3])
    m1, v1 = region_luma(w1, h1, b1, buf1, 0, 0, w1, h1, 8)
    m2, v2 = region_luma(w2, h2, b2, buf2, 0, 0, w2, h2, 8)
    top1, _ = region_luma(w1, h1, b1, buf1, w1 // 8, 4, (w1 * 7) // 8, min(h1, 60), 4)
    top2, _ = region_luma(w2, h2, b2, buf2, w2 // 8, 4, (w2 * 7) // 8, min(h2, 60), 4)
    diff_cnt = tot_cnt = 0
    if (w1, h1) == (w2, h2):
        s1, s2 = w1 * b1, w2 * b2
        for y in range(h1 // 6, (h1 * 5) // 6, 12):
            for x in range(w1 // 8, (w1 * 7) // 8, 12):
                o1, o2 = y * s1 + x * b1, y * s2 + x * b2
                d = abs(buf1[o1] - buf2[o2]) + abs(buf1[o1+1] - buf2[o2+1]) + abs(buf1[o1+2] - buf2[o2+2])
                if d > 30: diff_cnt += 1
                tot_cnt += 1
    diff_pct = 100.0 * diff_cnt / tot_cnt if tot_cnt else 0.0
    top_delta = abs(top1 - top2)
    ok = (
        (w1, h1) == (5120, 2880) and (w1, h1) == (w2, h2)
        and m1 > 20.0 and v1 > 10.0 and m2 > 20.0 and v2 > 10.0
        and diff_pct > 25.0 and top1 > 15.0 and top2 > 15.0 and top_delta > 2.0
    )
    print(f"status={'PASS' if ok else 'FAIL'} dims={w1}x{h1} scroll_mean={m1:.1f} full_mean={m2:.1f} diff={diff_pct:.1f}% top30pt={top1:.1f}->{top2:.1f} delta={top_delta:.1f}")
    sys.exit(0 if ok else 2)
elif mode == "desktop_single":
    w, h, b, buf = load_png(sys.argv[2])
    m, v = region_luma(w, h, b, buf, 0, 0, w, h, 8)
    top, _ = region_luma(w, h, b, buf, w // 4, 8, (w * 3) // 4, 64, 4)
    bot, _ = region_luma(w, h, b, buf, w // 4, h - 64, (w * 3) // 4, h - 8, 4)
    left, _ = region_luma(w, h, b, buf, 8, h // 4, 64, (h * 3) // 4, 4)
    right, _ = region_luma(w, h, b, buf, w - 64, h // 4, w - 8, (h * 3) // 4, 4)
    check_edges = sys.argv[3] == "fs"
    ok = (w, h) == (5120, 2880) and m > 15.0 and v > 10.0
    if check_edges:
        ok = ok and top > 5.0 and bot > 5.0 and left > 5.0 and right > 5.0
    print(f"status={'PASS' if ok else 'FAIL'} dims={w}x{h} mean={m:.1f} var={v:.1f} edges=T{top:.1f}/B{bot:.1f}/L{left:.1f}/R{right:.1f}")
    sys.exit(0 if ok else 2)
elif mode == "desktop_bar_diff":
    w1, h1, b1, buf1 = load_png(sys.argv[2])
    w2, h2, b2, buf2 = load_png(sys.argv[3])
    rx, ry, rw = int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])
    pw = max(112, min(240, rw - 16))
    px = rx + (rw - pw) // 2
    def box_diff_pct(x0, y0, x1, y1, step=2):
        if (w1, h1) != (w2, h2):
            return 0.0
        s1, s2 = w1 * b1, w2 * b2
        diff = tot = 0
        for y in range(max(0, y0), min(h1, y1), step):
            for x in range(max(0, x0), min(w1, x1), step):
                o1, o2 = y * s1 + x * b1, y * s2 + x * b2
                d = abs(buf1[o1] - buf2[o2]) + abs(buf1[o1+1] - buf2[o2+1]) + abs(buf1[o1+2] - buf2[o2+2])
                if d > 24:
                    diff += 1
                tot += 1
        return 100.0 * diff / tot if tot else 0.0
    # 5K@2 scale = 2 PNG pixels per logical point
    pill_pct = box_diff_pct((px + 4) * 2, (ry + 2) * 2, (px + pw - 4) * 2, (ry + 28) * 2)
    left_pct = box_diff_pct((rx + 40) * 2, (ry + 4) * 2, (rx + 240) * 2, (ry + 26) * 2)
    right_pct = box_diff_pct((rx + rw - 240) * 2, (ry + 4) * 2, (rx + rw - 40) * 2, (ry + 26) * 2)
    ok = (w1, h1) == (5120, 2880) and pill_pct >= 15.0 and left_pct < 20.0 and right_pct < 20.0
    print(f"status={'PASS' if ok else 'FAIL'} pill_diff={pill_pct:.1f}% left_diff={left_pct:.1f}% right_diff={right_pct:.1f}% pill={px},{ry}+{pw}x30")
    sys.exit(0 if ok else 2)
elif mode == "sidebar_strip":
    import math
    w, h, b, buf = load_png(sys.argv[2])
    tx, ty = int(sys.argv[3]), int(sys.argv[4])
    sc = max(1, round(w / 2560))
    lm, lv = region_luma(w, h, b, buf, (tx + 30) * sc, (ty + 180) * sc, (tx + 160) * sc, (ty + 600) * sc, 4)
    mm, mv = region_luma(w, h, b, buf, (tx + 800) * sc, (ty + 300) * sc, (tx + 1400) * sc, (ty + 900) * sc, 8)
    ls, ms = math.sqrt(lv), math.sqrt(mv)
    delta = lm - mm
    is_open = (lm > 200.0 and delta > 60.0 and ls < 60.0)
    print(f"open={1 if is_open else 0} left_mean={lm:.1f} left_std={ls:.1f} mid_mean={mm:.1f} mid_std={ms:.1f} delta={delta:.1f}")
    sys.exit(0)
PY
}

# --- Start nested 5K@120 scale 2 Hyprland ---
HL_MODE=5120x2880@120 HL_SCALE=2 window/test/nocopy-hl.sh start || { say "FAILED: nocopy-hl.sh start"; cleanup; exit 1; }
# shellcheck disable=SC1090
. ~/.cache/corona-nocopy/env
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export INJECT_W=2560 INJECT_H=1440
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true

rep_log="$OUT/rep.log"
: > "$rep_log"
(setsid python3 "$ROOT/window/test/fps/repserver.py" 8099 "$rep_log" >/dev/null 2>&1 & echo $! > "$OUT/pids/http.pid")
(setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 < /dev/null & echo $! > "$OUT/pids/hold.pid")
(setsid "$INJ" key hold >/dev/null 2>&1 < /dev/null & echo $! > "$OUT/pids/khld.pid")
sleep 1

printf 'phase\tpresents_fps\tshows_fps\tback_fps\tring_copies_fps\tint_p50_ms\tgpu_p50_ms\tgpu_busy_pct\tring_gpu_ms\ttiled_slots\tring_full\tforced\tread_copies\tmrt_rt\tmrt_rm\tpage_fps\tdpr\tdrops\n' > "$OUT/fps.tsv"

# =========================================================================
# PHASE A: `corona open Safari nocopy=fast --stats` (NO maxpx arg!)
# =========================================================================
say "=== PHASE A: corona open Safari nocopy=fast --stats (default 1440p on 5K@2) ==="
open_env=(CORONA_PROBE=0)
[ -n "$QEMU" ] && open_env+=(CORONA_NOCOPY_QEMU="$QEMU")
env "${open_env[@]}" ./scripts/corona open Safari nocopy=fast --stats > "$OUT/phase-a-open.log" 2>&1
rc_open=$?
rec_check "$([ "$rc_open" = 0 ] && echo 1 || echo 0)" "phase_a_open_rc" "rc=$rc_open"
if [ "$rc_open" != 0 ]; then
  tail -n 20 "$OUT/phase-a-open.log"
  cleanup
  exit 1
fi

ensure_on_headless || { cleanup; exit 1; }

# Close any extra restored Safari windows so 1 window sits on HEADLESS-1.
for _ in 1 2 3 4; do
  victim=$(hyprctl clients -j | python3 -c "
import json, sys
w = [c for c in json.load(sys.stdin) if c.get('mapped') and c.get('workspace',{}).get('id',-1) > 0 and not c.get('class','').startswith('reims') and c['size'][0] > 200]
w.sort(key=lambda c: c['at'][0])
print('%d %d' % (w[-1]['at'][0] + w[-1]['size'][0]//2, w[-1]['at'][1] + 60) if len(w) > 1 else '')
" 2>/dev/null)
  [ -n "$victim" ] || break
  "$INJ" click $victim >/dev/null 2>&1; sleep 0.6
  "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 1.5
done

read -r tx ty tw th on_hl < <(tile_geom)
cx=$((tx + tw / 2)); cy=$((ty + th / 2))
say "  Phase A tile_geom: x=$tx y=$ty w=$tw h=$th on_hl=$on_hl"

# Verify QEMU PID & /proc/environ REIMS_VGPU_WINDOW_HIDPI=0, REIMS_VGPU_WINDOW_BAR=1, and Track 4/5 defaults
QPID=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -n 1 || true)
hidpi_env="<missing>"
bar_env="<missing>"
hoist_env="<missing>"
halfhold_env="<missing>"
mrt_m2v_env="<missing>"
mrt_reims_env="<missing>"
ira_env="<unset>"
qbin_live="<missing>"
if [ -n "$QPID" ] && [ -r "/proc/$QPID/environ" ]; then
  qbin_live=$(tr '\0' '\n' < "/proc/$QPID/cmdline" 2>/dev/null | head -n 1)
  [ -z "$qbin_live" ] && qbin_live="<missing>"
  tr '\0' '\n' < "/proc/$QPID/environ" 2>/dev/null | grep -E '^(M2V_|REIMS_)' | sort > "$OUT/qemu-env.txt" || true
  hidpi_env=$(grep '^REIMS_VGPU_WINDOW_HIDPI=' "$OUT/qemu-env.txt" 2>/dev/null | head -n 1)
  [ -z "$hidpi_env" ] && hidpi_env="<missing>"
  bar_env=$(grep '^REIMS_VGPU_WINDOW_BAR=' "$OUT/qemu-env.txt" 2>/dev/null | head -n 1)
  [ -z "$bar_env" ] && bar_env="<missing>"
  hoist_env=$(grep '^REIMS_PASS_HOIST=' "$OUT/qemu-env.txt" 2>/dev/null | head -n 1)
  [ -z "$hoist_env" ] && hoist_env="<missing>"
  halfhold_env=$(grep '^M2V_HALF_HOLD_EXT=' "$OUT/qemu-env.txt" 2>/dev/null | head -n 1)
  [ -z "$halfhold_env" ] && halfhold_env="<missing>"
  mrt_m2v_env=$(grep '^M2V_SMALL_PASS_MRT=' "$OUT/qemu-env.txt" 2>/dev/null | head -n 1)
  [ -z "$mrt_m2v_env" ] && mrt_m2v_env="<missing>"
  mrt_reims_env=$(grep '^REIMS_SMALL_PASS_MRT=' "$OUT/qemu-env.txt" 2>/dev/null | head -n 1)
  [ -z "$mrt_reims_env" ] && mrt_reims_env="<missing>"
  ira_env=$(grep '^M2V_INLINE_RENDER_AREA=' "$OUT/qemu-env.txt" 2>/dev/null | head -n 1)
  [ -z "$ira_env" ] && ira_env="<unset>"
fi
exp_qemu="${QEMU:-$FAST_QEMU_DEFAULT}"
rec_check "$([ "$hidpi_env" = "REIMS_VGPU_WINDOW_HIDPI=0" ] && echo 1 || echo 0)" "phase_a_qemu_hidpi_0" "pid=${QPID:-none} $hidpi_env"
rec_check "$([ "$bar_env" = "REIMS_VGPU_WINDOW_BAR=1" ] && echo 1 || echo 0)" "phase_a_qemu_bar_1" "pid=${QPID:-none} $bar_env"
rec_check "$([ "$qbin_live" = "$exp_qemu" ] && [ "$hoist_env" = "REIMS_PASS_HOIST=1" ] && [ "$halfhold_env" = "M2V_HALF_HOLD_EXT=1" ] && { [ "$ira_env" = "<unset>" ] || [ "$ira_env" = "M2V_INLINE_RENDER_AREA=0" ]; } && echo 1 || echo 0)" "phase_a_track4_defaults" "bin=$qbin_live $hoist_env $halfhold_env $ira_env"
rec_check "$([ "$mrt_m2v_env" = "M2V_SMALL_PASS_MRT=1" ] && [ "$mrt_reims_env" = "REIMS_SMALL_PASS_MRT=1" ] && echo 1 || echo 0)" "phase_a_track5_mrt_defaults" "$mrt_m2v_env $mrt_reims_env"

# Verify corona-win has NO CORONA_GUEST_ZOOM and HAS CORONA_STATS=1
cwin_pid=$(cat "$HOME/.cache/corona/win.pid" 2>/dev/null || true)
cwin_zoom="unset"; cwin_stats="unset"
if [ -n "$cwin_pid" ] && [ -r "/proc/$cwin_pid/environ" ]; then
  cwin_zoom=$(tr '\0' '\n' < "/proc/$cwin_pid/environ" 2>/dev/null | sed -n 's/^CORONA_GUEST_ZOOM=//p' | head -n 1)
  [ -z "$cwin_zoom" ] && cwin_zoom="unset"
  cwin_stats=$(tr '\0' '\n' < "/proc/$cwin_pid/environ" 2>/dev/null | sed -n 's/^CORONA_STATS=//p' | head -n 1)
  [ -z "$cwin_stats" ] && cwin_stats="unset"
fi
rec_check "$([ "$cwin_zoom" = "unset" ] && echo 1 || echo 0)" "phase_a_no_guest_zoom" "CORONA_GUEST_ZOOM=$cwin_zoom"
rec_check "$([ "$cwin_stats" = "1" ] && echo 1 || echo 0)" "phase_a_stats_enabled" "CORONA_STATS=$cwin_stats"

# Verify winstream display=2560x1470@1 and macOS display 2560x1470@1
agent_args=$(gssh 'cat ~/.corona/args 2>/dev/null' 2>/dev/null | tr '\n' ' ')
open_disp=$(guest_display_info)
say "  Phase A agent args: $agent_args"
say "  Phase A guest display: $open_disp"
read -r ow oh opw oph osc <<< "${open_disp:-0 0 0 0 0}"
rec_check "$(echo "$agent_args" | grep -q 'display=2560x1470@1' && echo 1 || echo 0)" "phase_a_agent_display_arg" "args=$agent_args"
rec_check "$([ "$ow" = 2560 ] && [ "$oh" = 1470 ] && [ "$opw" = 2560 ] && [ "$oph" = 1470 ] && [ "$osc" = 1 ] && echo 1 || echo 0)" "phase_a_guest_2560x1470_1x" "pt=${ow}x${oh} px=${opw}x${oph} sc=$osc"

# Idempotently close Safari's left Tab/Bookmarks sidebar if open using a TCC-free pixel check
# on the dark full.html page (bright uniform left strip vs dark center content -> Cmd+Shift+L).
say "  Phase A0: checking Safari sidebar on full.html (TCC-free pixel check)"
gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
sleep 3.5
if grim -o HEADLESS-1 "$OUT/shot-sidebar-before.png" 2>/dev/null; then
  sb_before=$(check_png_stats sidebar_strip "$OUT/shot-sidebar-before.png" "$tx" "$ty" "$tw" "$th" 2>/dev/null || echo "open=0 err=1")
  say "  Safari sidebar before: $sb_before"
  case "$sb_before" in
    open=1*)
      say "  Safari sidebar detected open — clicking Safari center ($cx,$cy) and sending Cmd+Shift+L"
      run_inj click "$cx" "$cy" || true
      sleep 0.3
      run_inj key +125 +42 38 -42 -125 || true
      sleep 0.9
      if grim -o HEADLESS-1 "$OUT/shot-sidebar-after.png" 2>/dev/null; then
        sb_after=$(check_png_stats sidebar_strip "$OUT/shot-sidebar-after.png" "$tx" "$ty" "$tw" "$th" 2>/dev/null || echo "open=0 err=1")
        say "  Safari sidebar after:  $sb_after"
      else
        say "  Safari sidebar after: grim failed"
      fi
      ;;
    *)
      say "  Safari sidebar: already closed (no keystroke sent)"
      ;;
  esac
else
  say "  Safari sidebar: skipped (grim failed)"
fi
sleep 0.5

# Measure scroll.html (2.5s warmup + 12s)
say "  Phase A1: scroll.html (CORONA_PROBE=0, 12s)"
gssh "open -a Safari http://10.0.2.2:8099/scroll.html" >/dev/null 2>&1 || true
sleep 4
"$INJ" click "$cx" "$cy" >/dev/null 2>&1; sleep 0.4
(setsid bash -c 'dir=12; while true; do "'"$INJ"'" scroll '"$cx"' '"$cy"' $dir 160 16 >/dev/null 2>&1; [ "$dir" = 12 ] && dir=-12 || dir=12; done' & echo $! > "$OUT/pids/scroll.pid")
sleep 2.5

w0=$(win_lines); a0=$(agent_lines); r0=$(rep_lines "$rep_log")
qmp_write_counts; sleep 0.25
grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$OUT/counts-scroll-start.txt" || true
sleep 12
qmp_write_counts; sleep 0.3
w1=$(win_lines); a1=$(agent_lines); r1=$(rep_lines "$rep_log")
grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$OUT/counts-scroll-end.txt" || true
grep -a "pacing over" "$QL" 2>/dev/null | tail -n 1 > "$OUT/pace-scroll.txt" || true
if [ -f "$OUT/pids/scroll.pid" ]; then
  kill -- -"$(cat "$OUT/pids/scroll.pid")" 2>/dev/null || kill "$(cat "$OUT/pids/scroll.pid")" 2>/dev/null || true
  rm -f "$OUT/pids/scroll.pid"
fi
sleep 0.4
sed -n "$((w0 + 1)),${w1}p" "$WL" > "$OUT/win-scroll.log" 2>/dev/null || true
gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$OUT/agent-scroll.log" 2>/dev/null || true
sed -n "$((r0 + 1)),${r1}p" "$rep_log" > "$OUT/rep-scroll.log" 2>/dev/null || true
parse_phase "scroll" "$OUT/win-scroll.log" "$OUT/agent-scroll.log" "$OUT/rep-scroll.log" \
  "$OUT/counts-scroll-start.txt" "$OUT/counts-scroll-end.txt" "$OUT/pace-scroll.txt" "$OUT/fps.tsv"

# Measure full.html (4.5s settle + 12s)
say "  Phase A2: full.html (CORONA_PROBE=0, 12s)"
gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
sleep 4.5
w0=$(win_lines); a0=$(agent_lines); r0=$(rep_lines "$rep_log")
qmp_write_counts; sleep 0.25
grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$OUT/counts-full-start.txt" || true
sleep 12
qmp_write_counts; sleep 0.3
w1=$(win_lines); a1=$(agent_lines); r1=$(rep_lines "$rep_log")
grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$OUT/counts-full-end.txt" || true
grep -a "pacing over" "$QL" 2>/dev/null | tail -n 1 > "$OUT/pace-full.txt" || true
sed -n "$((w0 + 1)),${w1}p" "$WL" > "$OUT/win-full.log" 2>/dev/null || true
gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$OUT/agent-full.log" 2>/dev/null || true
sed -n "$((r0 + 1)),${r1}p" "$rep_log" > "$OUT/rep-full.log" 2>/dev/null || true
parse_phase "full" "$OUT/win-full.log" "$OUT/agent-full.log" "$OUT/rep-full.log" \
  "$OUT/counts-full-start.txt" "$OUT/counts-full-end.txt" "$OUT/pace-full.txt" "$OUT/fps.tsv"

# Verify Track 5 exact-size MRT pass batching is active in both runtime and Reims
mrt_summary=$(python3 - "$OUT/counts-scroll-start.txt" "$OUT/counts-scroll-end.txt" "$OUT/counts-full-start.txt" "$OUT/counts-full-end.txt" <<'PY'
import re, sys
def parse(p):
    txt = open(p, errors="replace").read()
    m = re.search(r"degradation counts:\s*(.*)$", txt)
    if not m:
        return {}
    out = {}
    for part in m.group(1).split(","):
        kv = part.strip().rsplit(" ", 1)
        if len(kv) == 2 and kv[1].isdigit():
            out[kv[0].strip()] = int(kv[1])
    return out
s0, s1, f0, f1 = (parse(p) for p in sys.argv[1:5])
srt = max(0, s1.get("rt-mrt-passes-batched", 0) - s0.get("rt-mrt-passes-batched", 0))
srm = max(0, s1.get("passes-mrt-batched", 0) - s0.get("passes-mrt-batched", 0))
frt = max(0, f1.get("rt-mrt-passes-batched", 0) - f0.get("rt-mrt-passes-batched", 0))
frm = max(0, f1.get("passes-mrt-batched", 0) - f0.get("passes-mrt-batched", 0))
ok = 1 if (srt + frt > 0 and srm + frm > 0) else 0
print(f"{ok}|scroll={srt}/{srm} full={frt}/{frm} total_rt={srt+frt} total_rm={srm+frm}")
PY
)
mrt_ok="${mrt_summary%%|*}"
mrt_detail="${mrt_summary#*|}"
rec_check "$([ "$mrt_ok" = 1 ] && echo 1 || echo 0)" "phase_a_mrt_batches_active" "$mrt_detail"

# Screenshots + top-30pt light->dark check
say "  Phase A3: screenshots (shot-open-scroll.png -> shot-open-full.png)"
gssh "open -a Safari http://10.0.2.2:8099/scroll.html" >/dev/null 2>&1 || true
sleep 3
grim -o HEADLESS-1 "$OUT/shot-open-scroll.png" 2>/dev/null || { say "FATAL: grim shot-open-scroll failed"; cleanup; exit 1; }
gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
sleep 3
grim -o HEADLESS-1 "$OUT/shot-open-full.png" 2>/dev/null || { say "FATAL: grim shot-open-full failed"; cleanup; exit 1; }
vis_open=$(check_png_stats open_pair "$OUT/shot-open-scroll.png" "$OUT/shot-open-full.png"); rc_vo=$?
rec_check "$([ "$rc_vo" = 0 ] && echo 1 || echo 0)" "phase_a_visual_and_top30pt" "$vis_open"

# Verify tiled ring 2560x1470 and 0 forced releases
ring_line=$(grep -a "window plane ring" "$QL" 2>/dev/null | tail -n 1 || true)
win_mods=$(grep -aoE 'modifier 0x[0-9a-fA-F]+' "$WL" 2>/dev/null | awk '{print $2}' | sort -u | tr '\n' ',' | sed 's/,$//' || true)
win_dims=$(grep -aoE '[0-9]{3,4}x[0-9]{3,4} modifier 0x[0-9a-fA-F]+' "$WL" 2>/dev/null | tail -n 1 || true)
forced_cnt=$(grep -aEc 'not released in 2 s' "$WL" 2>/dev/null || true); forced_cnt=${forced_cnt:-0}
rec_check "$(echo "$ring_line $win_dims" | grep -q '2560x1470' && [ -n "$win_mods" ] && [ "$win_mods" != "0x0" ] && echo 1 || echo 0)" "phase_a_tiled_ring_2560x1470" "ring=[$win_dims] mods=${win_mods:-none}"
rec_check "$([ "$forced_cnt" = 0 ] && echo 1 || echo 0)" "phase_a_zero_forced_releases" "forced=$forced_cnt"

gssh 'cat ~/.corona/agent.log' > "$OUT/phase-a-agent.log" 2>/dev/null || true
cp "$WL" "$OUT/phase-a-win.log" 2>/dev/null || true

# =========================================================================
# PHASE B: `corona desktop --fullscreen nocopy=fast` (reusing VM, NO maxpx)
# =========================================================================
say "=== PHASE B: corona desktop --fullscreen nocopy=fast (reusing VM) ==="
./scripts/corona desktop --fullscreen nocopy=fast > "$OUT/phase-b-desktop-fs.log" 2>&1
rc_dfs=$?
sleep 4
QPID_B=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -n 1 || true)
rec_check "$([ "$rc_dfs" = 0 ] && [ "$QPID_B" = "$QPID" ] && echo 1 || echo 0)" "phase_b_desktop_fs_reuse_vm" "rc=$rc_dfs pid=$QPID_B (was $QPID)"

dfs_disp=""
bw=0; bh=0; bpw=0; bph=0; bsc=0
for _ in $(seq 12); do
  dfs_disp=$(guest_display_info)
  read -r bw bh bpw bph bsc <<< "${dfs_disp:-0 0 0 0 0}"
  if [ "$bw" = 2560 ] && [ "$bh" = 1440 ] && [ "$bpw" = 2560 ] && [ "$bph" = 1440 ] && [ "$bsc" = 1 ]; then
    break
  fi
  sleep 0.5
done
say "  Phase B guest display: $dfs_disp"
rec_check "$([ "$bw" = 2560 ] && [ "$bh" = 1440 ] && [ "$bpw" = 2560 ] && [ "$bph" = 1440 ] && [ "$bsc" = 1 ] && echo 1 || echo 0)" "phase_b_desktop_fs_2560x1440_1x" "pt=${bw}x${bh} px=${bpw}x${bph} sc=$bsc"

reims_b_cli=$(hyprctl clients -j 2>/dev/null | python3 -c '
import json, re, sys
cs = [c for c in json.load(sys.stdin) if re.match(r"^reims", c.get("class") or "")]
if cs:
    c = cs[0]
    sz = c["size"]
    fs = c.get("fullscreen")
    flt = c.get("floating")
    print(f"size={sz[0]}x{sz[1]} fs={fs} flt={flt}")
else:
    print("none")
' 2>/dev/null || echo "none")
say "  Phase B Reims Hyprland client: $reims_b_cli"
hyprctl clients -j > "$OUT/phase-b-clients.json" 2>/dev/null || true

grim -o HEADLESS-1 "$OUT/shot-desktop-fs.png" 2>/dev/null || { say "FATAL: grim shot-desktop-fs failed"; cleanup; exit 1; }
vis_dfs=$(check_png_stats desktop_single "$OUT/shot-desktop-fs.png" fs); rc_vdfs=$?
rec_check "$([ "$rc_vdfs" = 0 ] && echo 1 || echo 0)" "phase_b_desktop_fs_visual" "$vis_dfs | client=$reims_b_cli"

# =========================================================================
# PHASE C: `corona desktop nocopy=fast` (tiled, reusing VM, NO maxpx)
# =========================================================================
say "=== PHASE C: corona desktop nocopy=fast (tiled, stays scale 1 after resize) ==="
./scripts/corona desktop nocopy=fast > "$OUT/phase-c-desktop-tiled.log" 2>&1
rc_dt=$?
sleep 4
QPID_C=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -n 1 || true)
rec_check "$([ "$rc_dt" = 0 ] && [ "$QPID_C" = "$QPID" ] && echo 1 || echo 0)" "phase_c_desktop_tiled_reuse_vm" "rc=$rc_dt pid=$QPID_C"

dt_disp=""
cw=0; ch=0; cpw=0; cph=0; csc=0
for _ in $(seq 12); do
  dt_disp=$(guest_display_info)
  read -r cw ch cpw cph csc <<< "${dt_disp:-0 0 0 0 0}"
  if [ "$csc" = 1 ] && [ "$cpw" = "$cw" ] && [ "$cph" = "$ch" ] && [ "$cpw" -gt 1000 ] && [ "$cpw" -le 2560 ] && [ "$cpw" -lt 2560 ]; then
    break
  fi
  sleep 0.5
done
say "  Phase C guest display: $dt_disp"
rec_check "$([ "$csc" = 1 ] && [ "$cpw" = "$cw" ] && [ "$cph" = "$ch" ] && [ "$cpw" -gt 1000 ] && [ "$cpw" -le 2560 ] && echo 1 || echo 0)" "phase_c_desktop_tiled_stays_scale_1" "pt=${cw}x${ch} px=${cpw}x${cph} sc=$csc"

hyprctl clients -j > "$OUT/phase-c-clients.json" 2>/dev/null || true
grim -o HEADLESS-1 "$OUT/shot-desktop-tiled.png" 2>/dev/null || { say "FATAL: grim shot-desktop-tiled failed"; cleanup; exit 1; }
vis_dt=$(check_png_stats desktop_single "$OUT/shot-desktop-tiled.png" tiled); rc_vdt=$?
rec_check "$([ "$rc_vdt" = 0 ] && echo 1 || echo 0)" "phase_c_desktop_tiled_visual" "$vis_dt"

# --- Phase C2: Desktop top-bar pill reveal, shot-desktop-bar.png, float toggle & drag ---
say "  Phase C2: desktop top-bar pill hover, screenshot, float toggle & drag"
reims_geom() {
  hyprctl clients -j 2>/dev/null | python3 -c '
import json, re, sys
cs = [c for c in json.load(sys.stdin) if re.match(r"^reims", c.get("class") or "")]
if not cs:
    print("none 0 0 0 0 0")
else:
    c = cs[0]
    print(c.get("address", "none"), c["at"][0], c["at"][1], c["size"][0], c["size"][1], 1 if c.get("floating") else 0)
' 2>/dev/null || echo "none 0 0 0 0 0"
}
focus_reims() {
  local addr=$1
  if [ -n "$addr" ] && [ "$addr" != "none" ]; then
    hyprctl dispatch "hl.dsp.focus({ window = 'address:$addr' })" >/dev/null 2>&1 || true
    hyprctl dispatch focuswindow "address:$addr" >/dev/null 2>&1 || true
  fi
  sleep 0.2
  local aw
  aw=$(hyprctl activewindow -j 2>/dev/null | python3 -c '
import json, sys
try:
    w = json.load(sys.stdin)
    cls = w.get("class", "")
    adr = w.get("address", "")
    ws = w.get("workspace", {}).get("id", "")
    print(f"class={cls} addr={adr} ws={ws}")
except Exception:
    print("parse_err")
' 2>/dev/null || echo "err")
  say "  focus_reims($addr): active=[$aw] cursorpos=[$(cur_pos)]"
}

ensure_pointer_hold
hyprctl monitors -j > "$OUT/phase-c2-monitors.json" 2>/dev/null || true
hyprctl activewindow -j > "$OUT/phase-c2-activewindow.json" 2>/dev/null || true
say "  Phase C2 monitors: $(python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)))' < "$OUT/phase-c2-monitors.json" 2>/dev/null || echo err)"
say "  Phase C2 activewindow (before focus): $(python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)))' < "$OUT/phase-c2-activewindow.json" 2>/dev/null || echo err)"
read -r raddr rx ry rw rh flt0 < <(reims_geom)
say "  Phase C2 reims_geom: addr=$raddr pos=${rx},${ry} size=${rw}x${rh} flt=$flt0"
focus_reims "$raddr"

bar_shown0=$(grep -aEc 'desktop bar shown' "$QL" 2>/dev/null || true); bar_shown0=${bar_shown0:-0}
bar_cx=$((rx + rw / 2))
# Cross the window boundary from the outer gap so Hyprland always emits a fresh wl_pointer.enter.
if [ "$rx" -ge 6 ] || [ "$ry" -ge 6 ]; then
  run_inj move 2 2 || true
  sleep 0.1
fi
run_inj move "$bar_cx" $((ry + 200)) || true
sleep 0.15
say "  [bar-approach] move($bar_cx,$((ry + 200))) -> cursorpos=[$(cur_pos)]"
move_and_verify "$bar_cx" $((ry + 3)) "bar-reveal"
sleep 1.0
bar_shown1=$(grep -aEc 'desktop bar shown' "$QL" 2>/dev/null || true); bar_shown1=${bar_shown1:-0}
if [ "$bar_shown1" -le "$bar_shown0" ]; then
  say "  [bar-diag] desktop bar shown stayed $bar_shown0->$bar_shown1 after 1s via inject; trying hyprctl dispatch movecursor comparison"
  hyprctl dispatch movecursor 2 2 >/dev/null 2>&1 || true
  sleep 0.15
  hyprctl dispatch movecursor "$bar_cx" $((ry + 200)) >/dev/null 2>&1 || true
  sleep 0.15
  hyprctl dispatch movecursor "$bar_cx" $((ry + 3)) >/dev/null 2>&1 || true
  sleep 0.6
  bar_shown_mc=$(grep -aEc 'desktop bar shown' "$QL" 2>/dev/null || true); bar_shown_mc=${bar_shown_mc:-0}
  say "  [bar-diag] after movecursor($bar_cx,$((ry+3))): cursorpos=[$(cur_pos)] shown=$bar_shown0->$bar_shown_mc"
  bar_shown1=$bar_shown_mc
fi
rec_check "$([ "$bar_shown1" -gt "$bar_shown0" ] && echo 1 || echo 0)" "phase_c_desktop_bar_shown" "shown=$bar_shown0->$bar_shown1 at=($bar_cx,$((ry+3))) cursorpos=[$(cur_pos)]"

grim -o HEADLESS-1 "$OUT/shot-desktop-bar.png" 2>/dev/null || { say "FATAL: grim shot-desktop-bar failed"; cleanup; exit 1; }
vis_bar=$(check_png_stats desktop_bar_diff "$OUT/shot-desktop-tiled.png" "$OUT/shot-desktop-bar.png" "$rx" "$ry" "$rw"); rc_vbar=$?
rec_check "$([ "$rc_vbar" = 0 ] && echo 1 || echo 0)" "phase_c_desktop_bar_visual" "$vis_bar"

# Click Float/Tile button on the pill (pill_w = clamp(rw - 16, 112, 240); float button is left of fullscreen button)
pill_w=$((rw - 16)); [ "$pill_w" -gt 240 ] && pill_w=240; [ "$pill_w" -lt 112 ] && pill_w=112
pill_x=$((rx + (rw - pill_w) / 2))
float_cx=$((pill_x + pill_w - 8 - 28 - 4 - 14))
say "  [float-click] clicking ($float_cx,$((ry + 15))) cursorpos_before=[$(cur_pos)]"
run_inj click "$float_cx" $((ry + 15)) || true
sleep 0.7
read -r raddr1 fx0 fy0 fw0 fh0 flt1 < <(reims_geom)
say "  [float-click] after cursorpos=[$(cur_pos)] geom=($raddr1 ${fx0},${fy0} ${fw0}x${fh0} flt=$flt1)"
rec_check "$([ "$flt1" != "$flt0" ] && echo 1 || echo 0)" "phase_c_desktop_bar_float_toggle" "floating=$flt0->$flt1 pos=${fx0},${fy0} size=${fw0}x${fh0}"

# Re-hover top center of the floating window and drag the pill grip (native xdg_toplevel_move)
if [ "$flt1" = 1 ] && [ "$fw0" -gt 200 ]; then
  focus_reims "$raddr1"
  f_cx=$((fx0 + fw0 / 2))
  if [ "$fx0" -ge 6 ] || [ "$fy0" -ge 6 ]; then
    run_inj move 2 2 || true
    sleep 0.1
  fi
  run_inj move "$f_cx" $((fy0 + 200)) || true
  sleep 0.15
  say "  [drag-approach] move($f_cx,$((fy0 + 200))) -> cursorpos=[$(cur_pos)]"
  move_and_verify "$f_cx" $((fy0 + 3)) "drag-bar-reveal"
  sleep 0.5
  drag_x=$((f_cx - 40))
  drag_y=$((fy0 + 15))
  say "  [drag] dragging ($drag_x,$drag_y)->($((drag_x + 110)),$((drag_y + 70))) cursorpos_before=[$(cur_pos)]"
  run_inj drag "$drag_x" "$drag_y" $((drag_x + 110)) $((drag_y + 70)) 12 || true
  sleep 0.5
  read -r _ fx1 fy1 fw1 fh1 flt2 < <(reims_geom)
  say "  [drag] after cursorpos=[$(cur_pos)] geom=(${fx1},${fy1} ${fw1}x${fh1} flt=$flt2)"
  dx=$((fx1 - fx0)); [ "$dx" -lt 0 ] && dx=$((-dx))
  dy=$((fy1 - fy0)); [ "$dy" -lt 0 ] && dy=$((-dy))
  rec_check "$([ "$dx" -ge 30 ] || [ "$dy" -ge 20 ] && echo 1 || echo 0)" "phase_c_desktop_bar_drag_move" "pos=${fx0},${fy0}->${fx1},${fy1} delta=${dx},${dy}"
else
  rec_check 0 "phase_c_desktop_bar_drag_move" "skipped: window not floating (flt1=$flt1 fw0=$fw0)"
fi

# Move pointer away from top edge and wait for auto-hide
run_inj move $((rx + rw / 2)) $((ry + rh / 2)) || true
sleep 0.8
say "  [desktop-bar qemu.log lines]"
grep -a 'desktop bar' "$QL" 2>/dev/null | tail -n 20 | sed 's/^/    /' || true

# Save final logs and tear down cleanly
cp "$QL" "$OUT/qemu.log" 2>/dev/null || true
cleanup

# --- Write report.txt ---
{
  echo "==================== VERIFY-5K-1440P-DEFAULT REPORT ===================="
  echo "Monitor: 5120x2880@120 scale 2 (logical 2560x1440), NO maxpx argument"
  echo "QEMU: ${QEMU:-<FAST_QEMU default>}"
  echo ""
  echo "-- Phase A: corona open Safari nocopy=fast --stats (CORONA_PROBE=0) --"
  column -t -s $'\t' "$OUT/fps.tsv" 2>/dev/null || cat "$OUT/fps.tsv"
  echo ""
  echo "-- Verification Checks --"
  for c in "${CHECKS[@]}"; do
    IFS='|' read -r st nm dt <<< "$c"
    printf "  %-4s %-34s %s\n" "$st" "$nm" "$dt"
  done
  echo ""
  echo "OVERALL: $([ "$FAILS" = 0 ] && echo PASS || echo "FAIL ($FAILS failed)")"
  echo "========================================================================"
} | tee "$OUT/report.txt"

[ "$FAILS" = 0 ]
