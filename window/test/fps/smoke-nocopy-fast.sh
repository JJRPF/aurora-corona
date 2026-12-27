#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Focused smoke test for the promoted Track 4 stack via `./scripts/corona open Safari nocopy=fast`.
#
# Touches ONLY the macos-nocopy VM, HEADLESS-1 (via window/test/nocopy-hl.sh), and its output dir
# under ~/.local/share/corona-reims-fps-out/. Never touches the user display/speakers or ~/.local/opt/reims.
#
# Verifies:
#   1. Promoted FAST_QEMU binary and all 11 Track 4 env defaults on the live QEMU process
#      (with all M2V_*, REIMS_*, CORONA_NOCOPY_QEMU, CORONA_AGENT_ARGS unset before launch).
#   2. No-copy ring active (ring shows > 0, zero fallback to frames, sckidle=stop in guest args).
#   3. Non-black, visually distinct screenshots on HEADLESS-1 for scroll.html and full.html.
#   4. Scroll, full-page animation, and typing sanity (agent + corona-win stay healthy).
#   5. Zero Vulkan/vGPU errors in qemu.log (rt-refused-vulkan=0, command-buffers-failed-*=0).
#
# Usage:
#   window/test/fps/smoke-nocopy-fast.sh [--dry-run] [OUTDIR]
set -u

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$ROOT"

DRY_RUN=0
OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY_RUN=1 ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *)
      OUT="$1"
      ;;
  esac
  shift
done

TS=$(date +%Y%m%d-%H%M%S)
OUT="${OUT:-$HOME/.local/share/corona-reims-fps-out/smoke-nocopy-fast-$TS}"

EXPECTED_ENV=(
  "M2V_NO_FEEDBACK_LOOP=1"
  "M2V_SUBMIT_DEEP=1"
  "M2V_LOCAL_READ=1"
  "M2V_MULTIMIP_FEEDBACK_LOOP=1"
  "M2V_HALF_HOLD_EXT=1"
  "REIMS_PASS_HOIST=1"
  "M2V_SMALL_PASS_MRT=1"
  "REIMS_SMALL_PASS_MRT=1"
  "REIMS_VGPU_WINDOW_BAR=1"
  "REIMS_RING_ASYNC_FENCE=1"
  "REIMS_RING_TILED_MOD=1"
  "REIMS_ANSWER_EARLY=late"
  "REIMS_RING_SLOTS=8"
)

HL_MODE="${HL_MODE:-5120x2880@120}"
HL_SCALE="${HL_SCALE:-2}"
EXP_W=5120
EXP_H=2880
INJ_W=2560
INJ_H=1440
MIN_MB="${CORONA_MIN_MB:-9000}"

INJ="$ROOT/window/host/inject"
GS="$ROOT/scripts/guest.sh"
WL="$HOME/.cache/corona/win.log"
QL="$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log"
QMP="$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"
OFF="$HOME/.cache/corona/nocopy.off"
export CORONA_SSH_OPTS="-F /dev/null"

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$GS" ssh "$@" 2>/dev/null; }

# Extract FAST_QEMU directly from scripts/corona so the smoke verifies the real promoted path.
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
  say "preflight: scripts/corona syntax & promoted Track 4 defaults"
  if bash -n "$ROOT/scripts/corona"; then
    say "  OK: bash -n scripts/corona"
  else
    say "  FAIL: bash -n scripts/corona"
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

  local kv k v
  for kv in "${EXPECTED_ENV[@]}"; do
    k="${kv%%=*}"
    v="${kv#*=}"
    if grep -q "${k}=\${${k}:-${v}}" "$ROOT/scripts/corona"; then
      say "  OK: scripts/corona default ${k}=${v}"
    else
      say "  FAIL: scripts/corona missing default ${k}=\${${k}:-${v}}"
      fail=1
    fi
  done

  if grep -qE 'M2V_INLINE_RENDER_AREA=.*:-1' "$ROOT/scripts/corona"; then
    say "  FAIL: scripts/corona enables M2V_INLINE_RENDER_AREA=1 by default"
    fail=1
  else
    say "  OK: scripts/corona keeps M2V_INLINE_RENDER_AREA unset/0"
  fi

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
  for path in "$INJ" "$GS" "$ROOT/window/test/nocopy-hl.sh" "$ROOT/window/test/fps/repserver.py"; do
    if [ -e "$path" ]; then
      say "  OK: file $path"
    else
      say "  FAIL: missing file $path"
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
    say "  FAIL: active VM/host client detected (stop it before running smoke)"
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

say "=== smoke-nocopy-fast: output=$OUT ==="
say "FAST_QEMU=$FAST_QEMU"

DONE_CLEAN=0
cleanup() {
  [ "$DONE_CLEAN" = 1 ] && return
  DONE_CLEAN=1
  trap - EXIT INT TERM
  say "cleanup: stopping smoke processes, VM, and HEADLESS-1"
  rm -f "$OFF"
  local f p
  for f in scroll corona hold khld http; do
    if [ -f "$SP/$f.pid" ]; then
      p=$(cat "$SP/$f.pid" 2>/dev/null || true)
      if [ -n "$p" ]; then
        kill -INT -- -"$p" 2>/dev/null || kill -INT "$p" 2>/dev/null || true
      fi
    fi
  done
  sleep 2
  for f in scroll corona hold khld http; do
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

wait_tile_mapped() {
  local i geom
  for i in $(seq 30); do
    geom=$(hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
cs = [c for c in json.load(sys.stdin)
      if c.get("mapped") and c.get("workspace", {}).get("id", -1) > 0
      and not c.get("class", "").startswith("reims") and c["size"][0] > 200]
if cs:
    c = cs[0]
    print(c["at"][0], c["at"][1], c["size"][0], c["size"][1])
' 2>/dev/null || true)
    if [ -n "$geom" ]; then
      echo "$geom"
      return 0
    fi
    sleep 0.5
  done
  return 1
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

def luma_stats(w, h, bpp, buf, step=8):
    stride = w * bpp
    vals = []
    for y in range(0, h, step):
        base = y * stride
        for x in range(0, w, step):
            o = base + x * bpp
            vals.append((buf[o] + buf[o+1] + buf[o+2]) / 3.0)
    m = sum(vals) / len(vals)
    v = sum((x - m) ** 2 for x in vals) / len(vals)
    return m, v

if mode == "single":
    w, h, b, buf = load_png(sys.argv[2])
    exp_w, exp_h = int(sys.argv[3]), int(sys.argv[4])
    m, v = luma_stats(w, h, b, buf)
    ok = (w, h) == (exp_w, exp_h) and m > 20.0 and v > 10.0
    print(f"{'PASS' if ok else 'FAIL'} dims={w}x{h} mean={m:.1f} var={v:.1f}")
    sys.exit(0 if ok else 2)
elif mode == "pair":
    w1, h1, b1, buf1 = load_png(sys.argv[2])
    w2, h2, b2, buf2 = load_png(sys.argv[3])
    exp_w, exp_h = int(sys.argv[4]), int(sys.argv[5])
    m1, v1 = luma_stats(w1, h1, b1, buf1)
    m2, v2 = luma_stats(w2, h2, b2, buf2)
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
    ok = (
        (w1, h1) == (exp_w, exp_h) and (w1, h1) == (w2, h2)
        and m1 > 20.0 and v1 > 10.0 and m2 > 20.0 and v2 > 10.0
        and diff_pct > 15.0
    )
    print(f"{'PASS' if ok else 'FAIL'} dims={w1}x{h1} m1={m1:.1f} v1={v1:.1f} m2={m2:.1f} v2={v2:.1f} diff={diff_pct:.1f}%")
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

# 1. Start HEADLESS-1 + local HTTP test server + input holders
say "starting HEADLESS-1 ($HL_MODE scale $HL_SCALE)"
HL_MODE="$HL_MODE" HL_SCALE="$HL_SCALE" "$ROOT/window/test/nocopy-hl.sh" start || exit 1
# shellcheck disable=SC1090
. "$HOME/.cache/corona-nocopy/env"
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export INJECT_W="$INJ_W" INJECT_H="$INJ_H"
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true

: > "$OUT/rep.log"
(setsid python3 "$ROOT/window/test/fps/repserver.py" 8099 "$OUT/rep.log" >/dev/null 2>&1 & echo $! > "$SP/http.pid")
(setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 </dev/null & echo $! > "$SP/hold.pid")
(setsid "$INJ" key hold >/dev/null 2>&1 </dev/null & echo $! > "$SP/khld.pid")
sleep 1

QL_START_BYTES=0
[ -f "$QL" ] && QL_START_BYTES=$(stat -c %s "$QL" 2>/dev/null || echo 0)

# 2. Launch exact user command with ALL overrides stripped so promoted defaults are tested cleanly
rm -f "$OFF"
: > "$OUT/corona-open.log"
say "launching: ./scripts/corona open Safari nocopy=fast (clean env)"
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
    -u M2V_SMALL_PASS_MRT \
    -u REIMS_SMALL_PASS_MRT \
    -u REIMS_VGPU_WINDOW_BAR \
    -u REIMS_VGPU_WINDOW_HIDPI \
    -u REIMS_RING_ASYNC_FENCE \
    -u REIMS_RING_TILED_MOD \
    -u REIMS_ANSWER_EARLY \
    -u REIMS_RING_SLOTS \
    CORONA_MIN_MB="${SMOKE_CORONA_MIN_MB:-8000}" \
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
  if ! kill -0 "$(cat "$SP/corona.pid" 2>/dev/null)" 2>/dev/null; then
    if grep -q "is on the screen" "$OUT/corona-open.log" 2>/dev/null; then
      OPEN_OK=1
    fi
    break
  fi
  sleep 1
done

if [ "$OPEN_OK" != 1 ]; then
  say "FAIL: corona open Safari nocopy=fast did not reach screen:"
  tail -n 20 "$OUT/corona-open.log" || true
  record_check "corona_open" 0 "did not reach screen"
  exit 1
fi
record_check "corona_open" 1 "Safari is on the screen"
sleep 2

# 3. Verify live QEMU binary path + all 11 Track 4 env vars + guest sckidle=stop
QP=$(pgrep -f 'qemu-system-aarch64.*macos-nocopy' | head -n 1 || true)
if [ -z "$QP" ] || [ ! -r "/proc/$QP/cmdline" ]; then
  record_check "qemu_binary" 0 "no live macos-nocopy qemu pid"
  record_check "qemu_env" 0 "no live macos-nocopy qemu pid"
else
  QBIN=$(tr '\0' '\n' < "/proc/$QP/cmdline" | head -n 1)
  tr '\0' '\n' < "/proc/$QP/environ" > "$OUT/qemu-environ.txt" 2>/dev/null || true
  if [ "$QBIN" = "$FAST_QEMU" ]; then
    record_check "qemu_binary" 1 "pid=$QP bin=$QBIN"
  else
    record_check "qemu_binary" 0 "expected=$FAST_QEMU actual=$QBIN"
  fi

  MISSING_ENV=()
  for kv in "${EXPECTED_ENV[@]}"; do
    if ! grep -Fxq "$kv" "$OUT/qemu-environ.txt"; then
      MISSING_ENV+=("$kv")
    fi
  done
  IRA_VAL=$(sed -n 's/^M2V_INLINE_RENDER_AREA=//p' "$OUT/qemu-environ.txt" | head -n 1 || true)
  if [ -n "$IRA_VAL" ] && [ "$IRA_VAL" != "0" ]; then
    MISSING_ENV+=("M2V_INLINE_RENDER_AREA!=unset/0(got:$IRA_VAL)")
  fi
  if [ "${#MISSING_ENV[@]}" -eq 0 ]; then
    record_check "qemu_env" 1 "all ${#EXPECTED_ENV[@]} Track 4 defaults exact (M2V_INLINE_RENDER_AREA=${IRA_VAL:-unset})"
  else
    record_check "qemu_env" 0 "missing/mismatch: ${MISSING_ENV[*]}"
  fi
fi

GARGS=$(gssh 'cat ~/.corona/args' || true)
if printf '%s' "$GARGS" | grep -q 'nocopy=1' && printf '%s' "$GARGS" | grep -q 'sckidle=stop'; then
  record_check "guest_args" 1 "$GARGS"
else
  record_check "guest_args" 0 "expected nocopy=1 & sckidle=stop; got: $GARGS"
fi

# Wait for Safari tile on HEADLESS-1 and close any extra restored windows
if ! read -r TX TY TW TH < <(wait_tile_mapped); then
  record_check "tile_mapped" 0 "no Safari tile mapped on HEADLESS-1"
  exit 1
fi
for _ in 1 2 3 4; do
  VICTIM=$(hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
w = [c for c in json.load(sys.stdin)
     if c.get("mapped") and c.get("workspace", {}).get("id", -1) > 0
     and not c.get("class", "").startswith("reims") and c["size"][0] > 200]
w.sort(key=lambda c: c["at"][0])
print("%d %d" % (w[-1]["at"][0] + w[-1]["size"][0]//2, w[-1]["at"][1] + 60) if len(w) > 1 else "")
' 2>/dev/null || true)
  [ -n "$VICTIM" ] || break
  "$INJ" click $VICTIM >/dev/null 2>&1; sleep 0.5
  "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 1.2
done
read -r TX TY TW TH < <(wait_tile_mapped) || { record_check "tile_mapped" 0 "tile lost"; exit 1; }
CX=$((TX + TW / 2))
CY=$((TY + TH / 2))
record_check "tile_mapped" 1 "x=$TX y=$TY w=$TW h=$TH"

# 4. scroll.html sanity + screenshot
say "running scroll.html sanity"
WIN_OFF0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
gssh "open -a Safari http://10.0.2.2:8099/scroll.html" || true
sleep 4
"$INJ" click "$CX" "$CY" >/dev/null 2>&1; sleep 0.3
(setsid bash -c 'dir=12; while true; do "'"$INJ"'" scroll '"$CX"' '"$CY"' $dir 120 16 >/dev/null 2>&1; [ "$dir" = 12 ] && dir=-12 || dir=12; done' & echo $! > "$SP/scroll.pid")
sleep 6
if [ -f "$SP/scroll.pid" ]; then
  kill -- -"$(cat "$SP/scroll.pid")" 2>/dev/null || kill "$(cat "$SP/scroll.pid")" 2>/dev/null || true
  rm -f "$SP/scroll.pid"
fi
sleep 0.5
grim -o HEADLESS-1 "$OUT/shot-scroll.png" 2>/dev/null || true

# 5. full.html sanity + screenshot
say "running full.html sanity"
gssh "open -a Safari http://10.0.2.2:8099/full.html" || true
sleep 5
grim -o HEADLESS-1 "$OUT/shot-full.png" 2>/dev/null || true

if [ -s "$OUT/shot-scroll.png" ] && [ -s "$OUT/shot-full.png" ]; then
  PAIR_OUT=$(check_png pair "$OUT/shot-scroll.png" "$OUT/shot-full.png" "$EXP_W" "$EXP_H" || true)
  case "$PAIR_OUT" in
    PASS*) record_check "visual_scroll_full" 1 "$PAIR_OUT" ;;
    *)     record_check "visual_scroll_full" 0 "${PAIR_OUT:-check_png failed}" ;;
  esac
else
  record_check "visual_scroll_full" 0 "missing shot-scroll.png or shot-full.png"
fi

# 6. Typing sanity (Cmd+L, type "corona fast", capture shot, Esc)
say "running typing sanity"
"$INJ" click "$CX" "$((TY + 38))" >/dev/null 2>&1; sleep 0.3
"$INJ" key +125 38 -125 >/dev/null 2>&1; sleep 0.4
for k in 46 24 19 24 49 30 57 33 30 31 20; do
  "$INJ" key "$k" >/dev/null 2>&1
  sleep 0.12
done
sleep 0.6
grim -o HEADLESS-1 "$OUT/shot-typing.png" 2>/dev/null || true
"$INJ" key 1 >/dev/null 2>&1; sleep 0.4

if [ -s "$OUT/shot-typing.png" ]; then
  TYPE_OUT=$(check_png single "$OUT/shot-typing.png" "$EXP_W" "$EXP_H" || true)
  case "$TYPE_OUT" in
    PASS*) record_check "visual_typing" 1 "$TYPE_OUT" ;;
    *)     record_check "visual_typing" 0 "${TYPE_OUT:-check_png failed}" ;;
  esac
else
  record_check "visual_typing" 0 "missing shot-typing.png"
fi

# 7. Check no-copy ring shows & zero fallback to frames + agent/corona-win health
tail -c +"$((WIN_OFF0 + 1))" "$WL" > "$OUT/win-smoke.log" 2>/dev/null || true
cp "$WL" "$OUT/win-full.log" 2>/dev/null || true
gssh 'cat ~/.corona/agent.log' > "$OUT/agent.log" || true

NOCOPY_CHECK=$(python3 - "$OUT/win-smoke.log" "$OUT/agent.log" <<'PY'
import re, sys
wtxt = open(sys.argv[1], errors="replace").read()
atxt = open(sys.argv[2], errors="replace").read()
shows = [float(m.group(1)) for m in re.finditer(r"ring shows\s+([0-9.]+)/s", wtxt)]
max_shows = max(shows) if shows else 0.0
drops_w = len(re.findall(r"back to frames|no-copy not possible", wtxt, re.I))
drops_a = len(re.findall(r"back to frames|host cannot use the no-copy", atxt, re.I))
fallback = drops_w + drops_a
ok = (len(shows) > 0 and max_shows > 5.0 and fallback == 0)
print(f"{'PASS' if ok else 'FAIL'} ring_samples={len(shows)} max_shows={max_shows:.1f}/s fallbacks={fallback}")
PY
)
case "$NOCOPY_CHECK" in
  PASS*) record_check "nocopy_active" 1 "$NOCOPY_CHECK" ;;
  *)     record_check "nocopy_active" 0 "$NOCOPY_CHECK" ;;
esac

AGENT_ALIVE=$(gssh 'launchctl print gui/$(id -u)/corona.agent 2>&1 | grep -q "state = running" && echo 1 || echo 0' || echo 0)
WIN_ALIVE=$(pgrep -f 'corona-win' >/dev/null 2>&1 && echo 1 || echo 0)
if [ "$AGENT_ALIVE" = 1 ] && [ "$WIN_ALIVE" = 1 ]; then
  record_check "processes_alive" 1 "corona-win=up agent=running"
else
  record_check "processes_alive" 0 "corona-win=$WIN_ALIVE agent=$AGENT_ALIVE"
fi

# 8. Zero Vulkan / vGPU errors in qemu.log + degradation counters summary
qmp_write_counts
sleep 0.4
if [ -f "$QL" ]; then
  QL_NOW_BYTES=$(stat -c %s "$QL" 2>/dev/null || echo 0)
  if [ "$QL_NOW_BYTES" -lt "$QL_START_BYTES" ]; then
    QL_START_BYTES=0
  fi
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
hoist = counts.get("passes-hoisted", 0)
merge = counts.get("passes-merged", 0)
rcopy = counts.get("window-ring-copies", 0)
cskip = counts.get("window-ring-cursor-skipped", 0)
ok = (len(errs) == 0 and oom == 0 and cbfail == 0)
print(f"{'PASS' if ok else 'FAIL'} vk_err={len(errs)} oom={oom} cbfail={cbfail} hoist={hoist} merge={merge} rcopy={rcopy} cskip={cskip}")
PY
)
case "$VK_CHECK" in
  PASS*) record_check "vulkan_zero_errors" 1 "$VK_CHECK" ;;
  *)     record_check "vulkan_zero_errors" 0 "$VK_CHECK" ;;
esac

say "=== SUMMARY ($OUT/summary.tsv) ==="
cat "$OUT/summary.tsv"
if [ "$FAILS" -eq 0 ]; then
  say "SMOKE PASS (0 failures)"
  exit 0
else
  say "SMOKE FAIL ($FAILS failure(s))"
  exit 1
fi
