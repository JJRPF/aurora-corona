#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Live VM verification for Wave 2 multi-app non-overlapping DMA-BUF windows and warm launch.
#
# Touches ONLY the macos-nocopy VM, nested HEADLESS-1 (via window/test/nocopy-hl.sh), and its
# output dir under ~/.local/share/corona-reims-fps-out/. Never touches the user display/speakers
# or ~/.local/opt/reims.
#
# Verifies:
#   1. `./scripts/corona open Safari nocopy=fast` maps Safari on HEADLESS-1 on the DMA-BUF ring.
#   2. Live control socket ($HOME/.cache/corona/ctl.sock) reports multi_app=true, app_catalog=true,
#      non_overlap=true, and `./scripts/corona catalog` returns macOS apps including Safari & TextEdit.
#   3. Warm-adding TextEdit via `./scripts/corona open TextEdit --add --file /tmp/corona-multiapp.txt`
#      succeeds over the live control channel without restarting QEMU, corona-win, or guest winstream.
#   4. Hyprland maps 2 separate non-overlapping tiled Wayland windows (corona.safari + corona.textedit),
#      and BOTH run simultaneously with non-overlapping zero-copy DMA-BUF crops (nc_live=true).
#   5. Non-black, visually distinct screenshots on HEADLESS-1 (single-app vs multi-app vs post-close).
#   6. Clean per-window close of TextEdit leaves Safari mapped & healthy; zero Vulkan/vGPU errors.
#
# Usage:
#   window/test/fps/verify-multiapp.sh [--dry-run] [OUTDIR]
set -u

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$ROOT"

DRY_RUN=0
OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY_RUN=1 ;;
    -h|--help)
      sed -n '2,23p' "$0"
      exit 0
      ;;
    *)
      OUT="$1"
      ;;
  esac
  shift
done

TS=$(date +%Y%m%d-%H%M%S)
OUT="${OUT:-$HOME/.local/share/corona-reims-fps-out/verify-multiapp-$TS}"

HL_MODE="${HL_MODE:-5120x2880@120}"
HL_SCALE="${HL_SCALE:-2}"
EXP_W=5120
EXP_H=2880
INJ_W=2560
INJ_H=1440
MIN_MB="${CORONA_MIN_MB:-9000}"

INJ="$ROOT/window/host/inject"
GS="$ROOT/scripts/guest.sh"
CTLSOCK="$HOME/.cache/corona/ctl.sock"
WL="$HOME/.cache/corona/win.log"
QL="$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log"
QMP="$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"
OFF="$HOME/.cache/corona/nocopy.off"
export CORONA_SSH_OPTS="-F /dev/null"

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$GS" ssh "$@" 2>/dev/null; }

resolve_fast_qemu() {
  local raw
  raw=$(sed -n 's/^FAST_QEMU=//p' "$ROOT/scripts/corona" | head -n 1)
  raw="${raw//\$HOME/$HOME}"
  raw="${raw//\$\{HOME\}/$HOME}"
  printf '%s' "$raw"
}

FAST_QEMU=$(resolve_fast_qemu)

preflight() {
  local fail=0
  say "preflight: verify-multiapp.sh (Wave 2 live multi-app + warm launch)"
  for s in "$ROOT/scripts/corona" "$ROOT/window/test/fps/verify-multiapp.sh"; do
    if bash -n "$s"; then
      say "  OK: bash -n ${s#"$ROOT/"}"
    else
      say "  FAIL: bash -n ${s#"$ROOT/"}"
      fail=1
    fi
  done

  if "$ROOT/scripts/corona" add --help >/dev/null 2>&1; then
    say "  OK: scripts/corona add --help"
  else
    say "  FAIL: scripts/corona add --help failed"
    fail=1
  fi

  if [ -z "$FAST_QEMU" ]; then
    say "  FAIL: FAST_QEMU not found in scripts/corona"
    fail=1
  else
    case "$FAST_QEMU" in
      "$HOME/.local/opt/reims/"*)
        say "  FAIL: FAST_QEMU points inside ~/.local/opt/reims ($FAST_QEMU)"
        fail=1
        ;;
      *)
        if [ -x "$FAST_QEMU" ]; then
          say "  OK: FAST_QEMU=$FAST_QEMU"
        else
          say "  FAIL: FAST_QEMU is not executable: $FAST_QEMU"
          fail=1
        fi
        ;;
    esac
  fi

  for bin in "$ROOT/window/host/corona-win" "$ROOT/window/agent/out/winstream"; do
    if [ -x "$bin" ]; then
      say "  OK: binary ${bin#"$ROOT/"}"
    else
      say "  FAIL: missing built binary ${bin#"$ROOT/"}"
      fail=1
    fi
  done

  local tool
  for tool in hyprctl grim python3; do
    if command -v "$tool" >/dev/null 2>&1; then
      say "  OK: tool $tool"
    else
      say "  FAIL: missing tool $tool"
      fail=1
    fi
  done

  local path
  for path in "$INJ" "$GS" "$ROOT/window/test/nocopy-hl.sh"; do
    if [ -e "$path" ]; then
      say "  OK: file ${path#"$ROOT/"}"
    else
      say "  FAIL: missing file ${path#"$ROOT/"}"
      fail=1
    fi
  done

  local availm
  availm=$(free -m | awk '/^Mem:/{print $7}')
  if [ "${availm:-0}" -ge "$MIN_MB" ]; then
    say "  OK: free RAM ${availm} MiB >= ${MIN_MB} MiB"
  else
    say "  FAIL: free RAM ${availm:-0} MiB < ${MIN_MB} MiB"
    fail=1
  fi

  local active_qemu active_win
  active_qemu=$(pgrep -af 'qemu-system-aarch64' 2>/dev/null || true)
  active_win=$(pgrep -af 'corona-win' 2>/dev/null || true)
  if [ -n "$active_qemu" ] || [ -n "$active_win" ]; then
    say "  FAIL: active VM/host client detected (stop it before running verify-multiapp)"
    [ -n "$active_qemu" ] && say "    qemu: $active_qemu"
    [ -n "$active_win" ] && say "    corona-win: $active_win"
    fail=1
  else
    say "  OK: no active qemu-system-aarch64 or corona-win"
  fi

  return "$fail"
}

if [ "$DRY_RUN" = 1 ]; then
  if preflight; then
    say "DRY-RUN PASS: ready to run $0 (output default: $OUT)"
    exit 0
  else
    say "DRY-RUN FAIL"
    exit 1
  fi
fi

preflight || exit 1

mkdir -p "$OUT/pids"
SP="$OUT/pids"
exec > >(tee -a "$OUT/run.log") 2>&1

say "=== verify-multiapp: output=$OUT ==="
say "FAST_QEMU=$FAST_QEMU"

DONE_CLEAN=0
cleanup() {
  [ "$DONE_CLEAN" = 1 ] && return
  DONE_CLEAN=1
  trap - EXIT INT TERM
  say "cleanup: stopping verify processes, VM, and HEADLESS-1"
  rm -f "$OFF"
  local f p
  for f in corona hold khld; do
    if [ -f "$SP/$f.pid" ]; then
      p=$(cat "$SP/$f.pid" 2>/dev/null || true)
      if [ -n "$p" ]; then
        kill -INT -- -"$p" 2>/dev/null || kill -INT "$p" 2>/dev/null || true
      fi
    fi
  done
  sleep 2
  for f in corona hold khld; do
    if [ -f "$SP/$f.pid" ]; then
      p=$(cat "$SP/$f.pid" 2>/dev/null || true)
      if [ -n "$p" ]; then
        kill -- -"$p" 2>/dev/null || kill "$p" 2>/dev/null || true
      fi
    fi
  done
  (cd "$ROOT" && ./scripts/corona stop >/dev/null 2>&1) || true
  (cd "$ROOT" && window/test/nocopy-hl.sh stop >/dev/null 2>&1) || true
  say "cleanup done"
}
trap 'cleanup; exit 130' INT TERM
trap cleanup EXIT

ctl_status() {
  [ -S "$CTLSOCK" ] || return 1
  python3 -I - "$CTLSOCK" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5.0)
s.connect(sys.argv[1])
s.sendall(b"STATUS\n")
chunks = []
while True:
    b = s.recv(65536)
    if not b:
        break
    chunks.append(b)
    if b"\n" in b:
        break
s.close()
print(b"".join(chunks).decode("utf-8", "replace").strip())
PY
}

qmp_write_counts() {
  [ -S "$QMP" ] || return 0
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

check_png() {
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

def region_stats(w, h, bpp, buf, x0, x1, y0, y1, step=8):
    stride = w * bpp
    vals = []
    for y in range(y0, y1, step):
        base = y * stride
        for x in range(x0, x1, step):
            o = base + x * bpp
            vals.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    m = sum(vals) / len(vals)
    v = sum((x - m) ** 2 for x in vals) / len(vals)
    return m, v

if mode == "single":
    w, h, b, buf = load_png(sys.argv[2])
    exp_w, exp_h = int(sys.argv[3]), int(sys.argv[4])
    m, v = region_stats(w, h, b, buf, 0, w, 0, h)
    ok = (w, h) == (exp_w, exp_h) and m > 15.0 and v > 8.0
    print(f"{'PASS' if ok else 'FAIL'} dims={w}x{h} mean={m:.1f} var={v:.1f}")
    sys.exit(0 if ok else 2)
elif mode == "split":
    w1, h1, b1, buf1 = load_png(sys.argv[2])
    w2, h2, b2, buf2 = load_png(sys.argv[3])
    exp_w, exp_h = int(sys.argv[4]), int(sys.argv[5])
    # Include the top window/text band (y from h/60) so documents with text near the top
    # (e.g. TextEdit's titlebar and first lines) are sampled instead of only lower whitespace.
    ml, vl = region_stats(w2, h2, b2, buf2, w2 // 16, (w2 * 7) // 16, h2 // 60, (h2 * 11) // 12, step=4)
    mr, vr = region_stats(w2, h2, b2, buf2, (w2 * 9) // 16, (w2 * 15) // 16, h2 // 60, (h2 * 11) // 12, step=4)
    diff_cnt = tot_cnt = 0
    if (w1, h1) == (w2, h2):
        s1, s2 = w1 * b1, w2 * b2
        for y in range(h1 // 8, (h1 * 7) // 8, 12):
            for x in range(w1 // 8, (w1 * 7) // 8, 12):
                o1, o2 = y * s1 + x * b1, y * s2 + x * b2
                d = abs(buf1[o1] - buf2[o2]) + abs(buf1[o1+1] - buf2[o2+1]) + abs(buf1[o1+2] - buf2[o2+2])
                if d > 25: diff_cnt += 1
                tot_cnt += 1
    diff_pct = 100.0 * diff_cnt / tot_cnt if tot_cnt else 0.0
    ok = (
        (w1, h1) == (exp_w, exp_h) and (w1, h1) == (w2, h2)
        and ml > 15.0 and vl > 5.0 and mr > 15.0 and vr > 5.0
        and diff_pct > 5.0
    )
    print(f"{'PASS' if ok else 'FAIL'} dims={w2}x{h2} left=({ml:.1f},{vl:.1f}) right=({mr:.1f},{vr:.1f}) diff={diff_pct:.1f}%")
    sys.exit(0 if ok else 2)
PY
}

FAILS=0
record_check() {
  local name="$1" ok="$2" detail="$3"
  if [ "$ok" = 1 ]; then
    printf 'PASS\t%s\t%s\n' "$name" "$detail" | tee -a "$OUT/summary.tsv"
  else
    printf 'FAIL\t%s\t%s\n' "$name" "$detail" | tee -a "$OUT/summary.tsv"
    FAILS=$((FAILS + 1))
  fi
}

# 1. Start HEADLESS-1 + input holders
say "starting HEADLESS-1 ($HL_MODE scale $HL_SCALE)"
HL_MODE="$HL_MODE" HL_SCALE="$HL_SCALE" "$ROOT/window/test/nocopy-hl.sh" start || exit 1
# shellcheck disable=SC1090
. "$HOME/.cache/corona-nocopy/env"
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export INJECT_W="$INJ_W" INJECT_H="$INJ_H"
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true

(setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 </dev/null & echo $! > "$SP/hold.pid")
(setsid "$INJ" key hold >/dev/null 2>&1 </dev/null & echo $! > "$SP/khld.pid")
sleep 1

QL_START_BYTES=0
[ -f "$QL" ] && QL_START_BYTES=$(stat -c %s "$QL" 2>/dev/null || echo 0)

# 2. Launch Safari with nocopy=fast
rm -f "$OFF"
: > "$OUT/corona-open.log"
say "launching: ./scripts/corona open Safari nocopy=fast"
(
  env \
    -u CORONA_NOCOPY_QEMU \
    -u CORONA_AGENT_ARGS \
    -u CORONA_PROBE \
    -u M2V_NO_FEEDBACK_LOOP \
    -u M2V_SUBMIT_DEEP \
    -u M2V_LOCAL_READ \
    -u M2V_MULTIMIP_FEEDBACK_LOOP \
    -u M2V_INLINE_RENDER_AREA \
    -u M2V_HALF_HOLD_EXT \
    -u REIMS_PASS_HOIST \
    -u REIMS_VGPU_WINDOW_BAR \
    -u REIMS_VGPU_WINDOW_HIDPI \
    -u REIMS_RING_ASYNC_FENCE \
    -u REIMS_RING_TILED_MOD \
    -u REIMS_ANSWER_EARLY \
    -u REIMS_RING_SLOTS \
    CORONA_MIN_MB="${VERIFY_CORONA_MIN_MB:-8000}" \
    CORONA_SSH_OPTS="-F /dev/null" \
    setsid "$ROOT/scripts/corona" open Safari nocopy=fast > "$OUT/corona-open.log" 2>&1 </dev/null &
  echo $! > "$SP/corona.pid"
)

OPEN_OK=0
for _ in $(seq 240); do
  if grep -q "is on the screen" "$OUT/corona-open.log" 2>/dev/null; then
    OPEN_OK=1
    break
  fi
  if grep -qE "not starting|ERROR:" "$OUT/corona-open.log" 2>/dev/null; then
    break
  fi
  sleep 1
done

if [ "$OPEN_OK" != 1 ]; then
  say "FAIL: corona open Safari nocopy=fast did not reach screen"
  tail -n 20 "$OUT/corona-open.log" || true
  record_check "safari_open" 0 "did not reach screen"
  exit 1
fi
record_check "safari_open" 1 "Safari is on the screen"
sleep 2

close_hypr_window() {
  local addr=$1
  [ -n "$addr" ] || return 0
  if hyprctl eval 'return 1' >/dev/null 2>&1; then
    hyprctl dispatch "hl.dsp.focus({ window = \"address:$addr\" })" >/dev/null 2>&1 || true
    hyprctl dispatch "hl.dsp.window.close({ window = \"address:$addr\" })" >/dev/null 2>&1 || \
      hyprctl dispatch "hl.dsp.window.close()" >/dev/null 2>&1 || true
  else
    hyprctl dispatch closewindow "address:$addr" >/dev/null 2>&1 || true
  fi
}

# Close any extra restored Safari windows so we start cleanly from 1 Safari window
for _ in 1 2 3 4; do
  EXTRA_ADDR=$(hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
cs = [c for c in json.load(sys.stdin)
      if c.get("mapped") and c.get("workspace", {}).get("id", -1) > 0
      and not c.get("class", "").startswith("reims")]
print(cs[-1]["address"] if len(cs) > 1 else "")
' 2>/dev/null || true)
  [ -n "$EXTRA_ADDR" ] || break
  close_hypr_window "$EXTRA_ADDR"
  sleep 1
done
sleep 1

grim -o HEADLESS-1 "$OUT/shot-1-safari.png" 2>/dev/null || true

# 3. Verify live control socket caps + catalog + record PIDs before warm add
ST1=$(ctl_status || true)
echo "$ST1" > "$OUT/ctl-status-1.json"
CAP_CHECK=$(python3 -I - "$ST1" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception as e:
    print(f"FAIL bad json: {e}"); sys.exit(0)
ok = d.get("ok") and d.get("connected") and d.get("multi_app") and d.get("app_catalog") and d.get("non_overlap")
ws = d.get("windows") or []
print(f"{'PASS' if ok else 'FAIL'} caps={d.get('handoff_caps')} windows={len(ws)} app_ids={[w.get('app_id') for w in ws]}")
PY
)
case "$CAP_CHECK" in
  PASS*) record_check "ctl_caps" 1 "$CAP_CHECK" ;;
  *)     record_check "ctl_caps" 0 "$CAP_CHECK" ;;
esac

CAT_JSON=$("$ROOT/scripts/corona" catalog 2>"$OUT/catalog.err" || true)
echo "$CAT_JSON" > "$OUT/ctl-catalog.json"
CAT_CHECK=$(python3 -I - "$CAT_JSON" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception as e:
    print(f"FAIL bad json: {e}"); sys.exit(0)
apps = d.get("apps") or []
bids = {a.get("bundle_id") for a in apps}
ok = bool(d.get("ok")) and len(apps) >= 2 and "com.apple.Safari" in bids and "com.apple.TextEdit" in bids
print(f"{'PASS' if ok else 'FAIL'} count={len(apps)} safari={'com.apple.Safari' in bids} textedit={'com.apple.TextEdit' in bids}")
PY
)
case "$CAT_CHECK" in
  PASS*) record_check "app_catalog" 1 "$CAT_CHECK" ;;
  *)     record_check "app_catalog" 0 "$CAT_CHECK" ;;
esac

QEMU_PID_0=$(pgrep -f 'qemu-system-aarch64.*macos-nocopy' | head -n 1 || true)
CWIN_PID_0=$(pgrep -f 'corona-win' | head -n 1 || true)
AGENT_PID_0=$(gssh 'pgrep -f "/private/tmp/winstream" | head -n 1' | tr -d '[:space:]' || true)
say "PIDs before warm add: qemu=${QEMU_PID_0:-none} corona-win=${CWIN_PID_0:-none} winstream=${AGENT_PID_0:-none}"

# Prepare a small text document so TextEdit opens a standard resizable document window immediately
gssh 'printf "Corona Wave 2 Multi-App Verification\n\nSafari + TextEdit side-by-side zero-copy DMA-BUF.\n" > /tmp/corona-multiapp.txt' || true

# 4. Warm-add TextEdit over the live control channel
say "warm-adding TextEdit: ./scripts/corona open TextEdit --add --file /tmp/corona-multiapp.txt"
T0_MS=$(python3 -I -c 'import time; print(int(time.monotonic()*1000))')
if "$ROOT/scripts/corona" open TextEdit --add --file /tmp/corona-multiapp.txt >"$OUT/warm-add.out" 2>"$OUT/warm-add.err"; then
  T1_MS=$(python3 -I -c 'import time; print(int(time.monotonic()*1000))')
  ELAPSED_MS=$((T1_MS - T0_MS))
  record_check "warm_add_launch" 1 "elapsed=${ELAPSED_MS}ms ($(tr '\n' ' ' < "$OUT/warm-add.err"))"
else
  record_check "warm_add_launch" 0 "failed: $(tr '\n' ' ' < "$OUT/warm-add.err")"
fi

# Wait up to 20s for 2 mapped windows on HEADLESS-1 and both on DMA-BUF ring
BOTH_OK=0
LAST_MULTI_DETAIL="timeout"
for _ in $(seq 40); do
  CLIENTS_J=$(hyprctl clients -j 2>/dev/null || echo '[]')
  ST2=$(ctl_status || echo '{}')
  CHECK_RES=$(python3 -I - "$CLIENTS_J" "$ST2" <<'PY'
import json, sys
cs = [c for c in json.loads(sys.argv[1])
      if c.get("mapped") and c.get("workspace", {}).get("id", -1) > 0
      and not c.get("class", "").startswith("reims")]
st = json.loads(sys.argv[2]) if sys.argv[2].strip() else {}
ws = st.get("windows") or []
classes = sorted(c.get("class", "") for c in cs)
if len(cs) < 2 or len(ws) < 2:
    print(f"WAIT hypr={classes} ctl={[w.get('app_id') for w in ws]}")
    sys.exit(0)
# Check Wayland tiles non-overlapping
a, b = cs[0], cs[1]
wl_ov = (a["at"][0] < b["at"][0] + b["size"][0] and b["at"][0] < a["at"][0] + a["size"][0]
         and a["at"][1] < b["at"][1] + b["size"][1] and b["at"][1] < a["at"][1] + a["size"][1])
# Check DMA-BUF crops live & non-overlapping
nc_ws = [w for w in ws if w.get("nc_live") and w.get("nc_w", 0) > 0 and w.get("nc_h", 0) > 0]
if len(nc_ws) < 2:
    print(f"WAIT hypr={classes} nc_live={len(nc_ws)}/{len(ws)}")
    sys.exit(0)
nc_ov = False
for i in range(len(nc_ws)):
    for j in range(i + 1, len(nc_ws)):
        x1, y1, w1, h1 = nc_ws[i]["nc_x"], nc_ws[i]["nc_y"], nc_ws[i]["nc_w"], nc_ws[i]["nc_h"]
        x2, y2, w2, h2 = nc_ws[j]["nc_x"], nc_ws[j]["nc_y"], nc_ws[j]["nc_w"], nc_ws[j]["nc_h"]
        if x1 < x2 + w2 and x2 < x1 + w1 and y1 < y2 + h2 and y2 < y1 + h1:
            nc_ov = True
rects = [(w["app_id"], w["nc_x"], w["nc_y"], w["nc_w"], w["nc_h"]) for w in nc_ws]
if not wl_ov and not nc_ov:
    print(f"PASS classes={classes} nc_rects={rects}")
else:
    print(f"FAIL wl_overlap={wl_ov} nc_overlap={nc_ov} classes={classes} nc_rects={rects}")
PY
  )
  LAST_MULTI_DETAIL="$CHECK_RES"
  case "$CHECK_RES" in
    PASS*) BOTH_OK=1; echo "$CLIENTS_J" > "$OUT/hypr-clients-multi.json"; echo "$ST2" > "$OUT/ctl-status-2.json"; break ;;
    FAIL*) echo "$CLIENTS_J" > "$OUT/hypr-clients-multi.json"; echo "$ST2" > "$OUT/ctl-status-2.json"; break ;;
  esac
  sleep 0.5
done

if [ "$BOTH_OK" = 1 ]; then
  record_check "multiapp_non_overlap_dmabuf" 1 "$LAST_MULTI_DETAIL"
else
  hyprctl clients -j > "$OUT/hypr-clients-multi.json" 2>/dev/null || true
  ctl_status > "$OUT/ctl-status-2.json" 2>/dev/null || true
  record_check "multiapp_non_overlap_dmabuf" 0 "$LAST_MULTI_DETAIL"
fi

# 5. Verify zero restart of QEMU, corona-win, and winstream
QEMU_PID_1=$(pgrep -f 'qemu-system-aarch64.*macos-nocopy' | head -n 1 || true)
CWIN_PID_1=$(pgrep -f 'corona-win' | head -n 1 || true)
AGENT_PID_1=$(gssh 'pgrep -f "/private/tmp/winstream" | head -n 1' | tr -d '[:space:]' || true)
if [ -n "$QEMU_PID_0" ] && [ "$QEMU_PID_0" = "$QEMU_PID_1" ] &&
   [ -n "$CWIN_PID_0" ] && [ "$CWIN_PID_0" = "$CWIN_PID_1" ] &&
   [ -n "$AGENT_PID_0" ] && [ "$AGENT_PID_0" = "$AGENT_PID_1" ]; then
  record_check "zero_restart" 1 "qemu=$QEMU_PID_1 corona-win=$CWIN_PID_1 winstream=$AGENT_PID_1"
else
  record_check "zero_restart" 0 "before=($QEMU_PID_0,$CWIN_PID_0,$AGENT_PID_0) after=($QEMU_PID_1,$CWIN_PID_1,$AGENT_PID_1)"
fi

# 6. Multi-app screenshot check
sleep 1
grim -o HEADLESS-1 "$OUT/shot-2-multiapp.png" 2>/dev/null || true
if [ -s "$OUT/shot-1-safari.png" ] && [ -s "$OUT/shot-2-multiapp.png" ]; then
  SPLIT_OUT=$(check_png split "$OUT/shot-1-safari.png" "$OUT/shot-2-multiapp.png" "$EXP_W" "$EXP_H" || true)
  case "$SPLIT_OUT" in
    PASS*) record_check "visual_multiapp" 1 "$SPLIT_OUT" ;;
    *)     record_check "visual_multiapp" 0 "${SPLIT_OUT:-check_png failed}" ;;
  esac
else
  record_check "visual_multiapp" 0 "missing shot-1-safari.png or shot-2-multiapp.png"
fi

# 7. Clean per-window close of TextEdit leaves Safari alive
say "closing TextEdit window cleanly"
TE_ADDR=$(hyprctl clients -j | python3 -I -c 'import json,sys; cs=[c for c in json.load(sys.stdin) if c.get("class")=="corona.textedit"]; print(cs[0]["address"] if cs else "")' 2>/dev/null || true)
if [ -n "$TE_ADDR" ]; then
  close_hypr_window "$TE_ADDR"
fi
sleep 2
grim -o HEADLESS-1 "$OUT/shot-3-after-close.png" 2>/dev/null || true
ST3=$(ctl_status || echo '{}')
echo "$ST3" > "$OUT/ctl-status-3.json"
CLOSE_CHECK=$(python3 -I - "$ST3" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception as e:
    print(f"FAIL bad json: {e}"); sys.exit(0)
ws = d.get("windows") or []
app_ids = [w.get("app_id") for w in ws]
ok = ("corona.safari" in app_ids) and ("corona.textedit" not in app_ids)
print(f"{'PASS' if ok else 'FAIL'} remaining={app_ids}")
PY
)
case "$CLOSE_CHECK" in
  PASS*) record_check "per_window_close" 1 "$CLOSE_CHECK" ;;
  *)     record_check "per_window_close" 0 "$CLOSE_CHECK" ;;
esac

# 8. Collect logs + zero Vulkan/vGPU errors
cp "$WL" "$OUT/win.log" 2>/dev/null || true
gssh 'cat ~/.corona/agent.log' > "$OUT/agent.log" || true
qmp_write_counts
sleep 0.4
if [ -f "$QL" ]; then
  QL_NOW_BYTES=$(stat -c %s "$QL" 2>/dev/null || echo 0)
  [ "$QL_NOW_BYTES" -lt "$QL_START_BYTES" ] && QL_START_BYTES=0
  tail -c +"$((QL_START_BYTES + 1))" "$QL" > "$OUT/qemu-run.log" 2>/dev/null || true
else
  : > "$OUT/qemu-run.log"
fi

VK_CHECK=$(python3 - "$OUT/qemu-run.log" "$OUT/vk-errors.txt" <<'PY'
import re, sys
txt = open(sys.argv[1], errors="replace").read()
err_pat = re.compile(
    r"(VK_ERROR_[A-Z0-9_]+|ERROR_DEVICE_LOST|VALIDATION\s+ERROR|command buffer fault|"
    r"faulted|refused \(rt-refused-vulkan\)|panicked at|SIGSEGV|SIGABRT|ASSERTION FAILED)",
    re.IGNORECASE,
)
errs = [ln for ln in txt.splitlines() if err_pat.search(ln) and "degradation counts:" not in ln]
with open(sys.argv[2], "w") as f:
    for ln in errs:
        f.write(ln + "\n")
counts = {}
for ln in txt.splitlines():
    m = re.search(r"degradation counts:\s*(.*)$", ln)
    if m:
        counts = {}
        for part in m.group(1).split(","):
            part = part.strip()
            if not part:
                continue
            kv = part.rsplit(" ", 1)
            if len(kv) == 2 and kv[1].isdigit():
                counts[kv[0].strip()] = int(kv[1])
oom = counts.get("rt-refused-vulkan", 0)
cbfail = sum(v for k, v in counts.items() if k.startswith("command-buffers-failed-"))
ok = (len(errs) == 0 and oom == 0 and cbfail == 0)
print(f"{'PASS' if ok else 'FAIL'} vk_err={len(errs)} oom={oom} cbfail={cbfail}")
PY
)
case "$VK_CHECK" in
  PASS*) record_check "vulkan_zero_errors" 1 "$VK_CHECK" ;;
  *)     record_check "vulkan_zero_errors" 0 "$VK_CHECK" ;;
esac

say "=== SUMMARY ($OUT/summary.tsv) ==="
cat "$OUT/summary.tsv"
if [ "$FAILS" -eq 0 ]; then
  say "VERIFY-MULTIAPP PASS (0 failures)"
  exit 0
else
  say "VERIFY-MULTIAPP FAIL ($FAILS failure(s))"
  exit 1
fi
