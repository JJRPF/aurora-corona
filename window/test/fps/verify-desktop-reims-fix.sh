#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Live VM verification for Desktop Reims fix + Desktop clipboard sync + Fusion diagnostics.
#
# Touches ONLY the macos-nocopy VM, an isolated nested headless Hyprland (via
# window/test/nocopy-hl.sh), and its output dir under ~/.local/share/corona-reims-fps-out/.
# Never touches the user's real display, ~/.local/opt/reims, or ~/.local/share/corona-reims-fps.
#
# Verifies:
#   1. Boots Desktop mode: `./scripts/corona desktop nocopy=fast maxpx=2560 --clipboard`.
#   2. Confirms QEMU runs the promoted FAST_QEMU binary and has
#      `REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never` in `/proc/$QEMU_PID/environ`.
#   3. Triggers QMP degradation-counter dump and confirms `window-ring-no-peer > 0`
#      and `window-ring-copies == 0` in `qemu.log`.
#   4. Verifies bidirectional Desktop clipboard sync (host <-> guest) with harmless
#      marker tokens and confirms tokens never appear in desktop-clip.log.
#   5. Captures a `grim` screenshot of the Desktop window and checks it is non-black.
#   6. Runs a 15s Fusion diagnostic capture collecting
#      `log show --info --predicate 'subsystem == "ai.aneesiqbal.reims-graphics"' --last 2m --style compact`
#      (falling back to `log show --last 2m` if needed, capturing stderr to fusion-diag/reims-graphics.err)
#      and any new `~/Library/Logs/DiagnosticReports/Fusion*.ips` files into the output dir.
#   7. Stops the VM and nested Hyprland cleanly via trap on EXIT.
#
# Usage:
#   window/test/fps/verify-desktop-reims-fix.sh [--dry-run] [OUTDIR|TAG]
set -u

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$ROOT"

B="$HOME/.local/share/corona-reims-fps-out"
TS=$(date +%Y%m%d-%H%M%S)
DEFAULT_TAG="verify-desktop-reims-fix-$TS"

DRY_RUN=0
POS_OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY_RUN=1 ;;
    -h|--help)
      sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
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

HL_MODE="${HL_MODE:-5120x2880@120}"
HL_SCALE="${HL_SCALE:-2}"
MIN_MB="${CORONA_MIN_MB:-9000}"
FUSION_DIAG_SECS="${FUSION_DIAG_SECS:-15}"

GS="$ROOT/scripts/guest.sh"
CLIP_HELPER="$ROOT/scripts/corona-desktop-clip"
CLIP_PID_FILE="$HOME/.cache/corona/desktop-clip.pid"
CLIP_LOG="$HOME/.cache/corona/desktop-clip.log"
VMDIR="$HOME/.local/share/reims-ctl/vms/macos-nocopy"
QL="$VMDIR/logs/qemu.log"
QMP="$VMDIR/qmp.sock"
export CORONA_SSH_OPTS="-F /dev/null"

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$GS" ssh "$@" 2>/dev/null; }
gssh_raw() { CORONA_SSH_PORT=2223 "$GS" ssh "$@"; }
gscp() { CORONA_SSH_PORT=2223 "$GS" scp "$@" 2>/dev/null; }

resolve_fast_qemu() {
  local raw
  raw=$(sed -n 's/^FAST_QEMU=//p' "$ROOT/scripts/corona" | head -n 1)
  raw="${raw//\$HOME/$HOME}"
  raw="${raw//\$\{HOME\}/$HOME}"
  printf '%s' "$raw"
}

FAST_QEMU="${CORONA_NOCOPY_QEMU:-$(resolve_fast_qemu)}"

preflight() {
  local fail=0
  say "preflight: verify-desktop-reims-fix.sh (Desktop Reims fix + clipboard + Fusion diag)"

  for s in "$ROOT/scripts/corona" "$ROOT/scripts/corona-mode.sh" "$0"; do
    if bash -n "$s"; then
      say "  OK: bash -n ${s#"$ROOT/"}"
    else
      say "  FAIL: bash -n ${s#"$ROOT/"}"
      fail=1
    fi
  done

  if [ -x "$CLIP_HELPER" ] && python3 -m py_compile "$CLIP_HELPER"; then
    say "  OK: scripts/corona-desktop-clip executable and compiles"
  else
    say "  FAIL: scripts/corona-desktop-clip missing, non-executable, or syntax error"
    fail=1
  fi

  if "$ROOT/scripts/corona" desktop --help 2>&1 | grep -q -- "--clipboard"; then
    say "  OK: scripts/corona desktop --help advertises --clipboard"
  else
    say "  FAIL: scripts/corona desktop --help missing --clipboard"
    fail=1
  fi

  if grep -q 'REIMS_VGPU_WINDOW_GRAB_KEYBOARD="\${REIMS_VGPU_WINDOW_GRAB_KEYBOARD:-never}"' "$ROOT/scripts/corona"; then
    say "  OK: scripts/corona defaults REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never"
  else
    say "  FAIL: scripts/corona missing REIMS_VGPU_WINDOW_GRAB_KEYBOARD default"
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

  local tool
  for tool in hyprctl grim wl-paste wl-copy python3; do
    if command -v "$tool" >/dev/null 2>&1; then
      say "  OK: tool $tool"
    else
      say "  FAIL: missing tool $tool"
      fail=1
    fi
  done

  local path
  for path in "$GS" "$ROOT/window/test/nocopy-hl.sh"; do
    if [ -x "$path" ]; then
      say "  OK: script ${path#"$ROOT/"}"
    else
      say "  FAIL: missing executable ${path#"$ROOT/"}"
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
  active_qemu=$(pgrep -af '(^|/)qemu-system-aarch64([[:space:]]|$)' 2>/dev/null | grep -E '^[0-9]+[[:space:]]+([^[:space:]]*/)?qemu-system-aarch64([[:space:]]|$)' || true)
  active_win=$(pgrep -af '(^|/)corona-win([[:space:]]|$)' 2>/dev/null | grep -E '^[0-9]+[[:space:]]+([^[:space:]]*/)?corona-win([[:space:]]|$)' || true)
  if [ -n "$active_qemu" ] || [ -n "$active_win" ]; then
    say "  FAIL: active VM/host client detected (stop it before running verify-desktop-reims-fix)"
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

mkdir -p "$OUT/fusion-diag"
exec > >(tee -a "$OUT/run.log") 2>&1

say "=== verify-desktop-reims-fix: output=$OUT ==="
say "FAST_QEMU=$FAST_QEMU"

DONE_CLEAN=0
cleanup() {
  [ "$DONE_CLEAN" = 1 ] && return
  DONE_CLEAN=1
  trap - EXIT INT TERM
  say "cleanup: stopping Corona VM and nested headless Hyprland"
  (cd "$ROOT" && ./scripts/corona stop >/dev/null 2>&1) || true
  (cd "$ROOT" && window/test/nocopy-hl.sh stop >/dev/null 2>&1) || true
  for _ in $(seq 30); do
    pgrep -f '^([^[:space:]]*/)?qemu-system-aarch64.*macos-nocopy' >/dev/null || break
    sleep 1
  done
  say "cleanup done"
}
trap 'cleanup; exit 130' INT TERM
trap cleanup EXIT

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

find_qemu_pid() {
  local p=""
  if [ -s "$VMDIR/qemu.pid" ]; then
    p=$(cat "$VMDIR/qemu.pid" 2>/dev/null || true)
  fi
  if [ -z "$p" ] || ! kill -0 "$p" 2>/dev/null; then
    p=$(pgrep -f '^([^[:space:]]*/)?qemu-system-aarch64.*macos-nocopy' 2>/dev/null | head -n 1 || true)
  fi
  printf '%s' "$p"
}

check_png_nonblack() {
  python3 - "$1" <<'PY'
import struct, sys, zlib

path = sys.argv[1]
data = open(path, "rb").read()
if not data.startswith(b"\x89PNG\r\n\x1a\n"):
    print("INVALID_PNG")
    sys.exit(1)

pos = 8
w = h = bd = ct = 0
idat = bytearray()
while pos + 8 <= len(data):
    length, ctype = struct.unpack(">I4s", data[pos:pos + 8])
    chunk = data[pos + 8:pos + 8 + length]
    pos += 12 + length
    if ctype == b"IHDR":
        w, h, bd, ct = struct.unpack(">IIBB", chunk[:10])
    elif ctype == b"IDAT":
        idat.extend(chunk)
    elif ctype == b"IEND":
        break

bpp = {2: 3, 6: 4}.get(ct, 4)
if bd != 8 or w <= 0 or h <= 0:
    print(f"UNSUPPORTED w={w} h={h} bd={bd} ct={ct}")
    sys.exit(1)

raw = zlib.decompress(bytes(idat))
stride = w * bpp

def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c

prev = bytearray(stride)
nonblack = 0
total = 0
idx = 0
step_y = max(1, h // 120)
step_x = max(1, w // 160)
for y in range(h):
    f = raw[idx]
    idx += 1
    row = bytearray(raw[idx:idx + stride])
    idx += stride
    if f == 1:
        for i in range(bpp, stride):
            row[i] = (row[i] + row[i - bpp]) & 0xff
    elif f == 2:
        for i in range(stride):
            row[i] = (row[i] + prev[i]) & 0xff
    elif f == 3:
        for i in range(stride):
            a = row[i - bpp] if i >= bpp else 0
            row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xff
    elif f == 4:
        for i in range(stride):
            a = row[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            row[i] = (row[i] + paeth(a, b, c)) & 0xff
    if y % step_y == 0:
        for x in range(0, w, step_x):
            off = x * bpp
            if row[off] > 8 or row[off + 1] > 8 or row[off + 2] > 8:
                nonblack += 1
            total += 1
    prev = row

pct = (100.0 * nonblack / total) if total else 0.0
print(f"{w}x{h} nonblack={pct:.1f}%")
sys.exit(0 if pct >= 1.0 else 1)
PY
}

# --- Step 1: Start isolated nested headless Hyprland and boot Desktop mode ---
say "step 1: starting isolated nested HEADLESS-1 ($HL_MODE scale=$HL_SCALE)"
HL_MODE="$HL_MODE" HL_SCALE="$HL_SCALE" window/test/nocopy-hl.sh start >/dev/null
eval "$(window/test/nocopy-hl.sh env)"
say "  nested Wayland: WAYLAND_DISPLAY=$WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE=$HYPRLAND_INSTANCE_SIGNATURE"

# Preflight already verified >=9000 MiB before nested Hyprland allocated buffers.
export CORONA_MIN_MB="${CORONA_MIN_MB:-8000}"
unset REIMS_VGPU_WINDOW_GRAB_KEYBOARD CORONA_CLIPBOARD

say "step 1: booting Desktop mode (nocopy=fast maxpx=2560 --clipboard)"
if ./scripts/corona desktop nocopy=fast maxpx=2560 --clipboard; then
  rec_check 1 "desktop_boot" "corona desktop nocopy=fast maxpx=2560 --clipboard exited 0"
else
  rec_check 0 "desktop_boot" "corona desktop failed"
  exit 1
fi

# --- Step 2: Verify FAST_QEMU + REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never in /proc/$QEMU_PID/environ ---
say "step 2: verifying QEMU binary and REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never"
QEMU_PID=$(find_qemu_pid)
if [ -n "$QEMU_PID" ] && [ -r "/proc/$QEMU_PID/environ" ]; then
  QBIN=$(readlink -f "/proc/$QEMU_PID/exe" 2>/dev/null || true)
  WANT_QBIN=$(readlink -f "$FAST_QEMU" 2>/dev/null || printf '%s' "$FAST_QEMU")
  if [ "$QBIN" = "$WANT_QBIN" ]; then
    rec_check 1 "qemu_binary" "pid=$QEMU_PID exe=$QBIN"
  else
    rec_check 0 "qemu_binary" "pid=$QEMU_PID expected=$WANT_QBIN actual=${QBIN:-unknown}"
  fi

  tr '\0' '\n' < "/proc/$QEMU_PID/environ" | grep -E '^(REIMS_|M2V_)' | sort > "$OUT/qemu-reims-env.txt" || true
  if grep -qx 'REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never' "$OUT/qemu-reims-env.txt"; then
    rec_check 1 "grab_keyboard_never" "REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never present in /proc/$QEMU_PID/environ"
  else
    actual_grab=$(grep '^REIMS_VGPU_WINDOW_GRAB_KEYBOARD=' "$OUT/qemu-reims-env.txt" | head -n 1 || true)
    rec_check 0 "grab_keyboard_never" "expected never, got ${actual_grab:-<unset>}"
  fi
else
  rec_check 0 "qemu_pid" "could not locate live QEMU PID or read /proc/\$QEMU_PID/environ"
fi

# --- Step 3: Confirm window-ring-no-peer > 0 and window-ring-copies == 0 in qemu.log ---
say "step 3: collecting qemu.log degradation counters"
sleep 3
qmp_write_counts
sleep 1
deg_line=$(grep -a 'degradation counts:' "$QL" 2>/dev/null | tail -n 1 || true)
printf '%s\n' "$deg_line" > "$OUT/degradation-counts.txt"
if [ -n "$deg_line" ]; then
  read -r no_peer ring_copies < <(
    python3 - "$deg_line" <<'PY'
import re, sys
line = sys.argv[1]
m = re.search(r"degradation counts:\s*(.*)$", line)
counts = {}
if m:
    for part in m.group(1).split(","):
        part = part.strip()
        if not part:
            continue
        kv = part.rsplit(" ", 1)
        if len(kv) == 2 and kv[1].isdigit():
            counts[kv[0].strip()] = int(kv[1])
# reims-vgpu omits zero counters, so an absent window-ring-copies means 0.
print(counts.get("window-ring-no-peer", -1), counts.get("window-ring-copies", 0))
PY
  )
  if [ "${no_peer:-0}" -gt 0 ] && [ "${ring_copies:--1}" = "0" ]; then
    rec_check 1 "degradation_counters" "window-ring-no-peer=$no_peer (>0), window-ring-copies=$ring_copies (==0)"
  else
    rec_check 0 "degradation_counters" "window-ring-no-peer=${no_peer:-missing}, window-ring-copies=${ring_copies:-missing}"
  fi
else
  rec_check 0 "degradation_counters" "no 'degradation counts:' line found in $QL"
fi

# --- Step 4: Verify bidirectional Desktop clipboard sync with harmless marker tokens ---
say "step 4: verifying bidirectional Desktop clipboard sync"
if [ -s "$CLIP_PID_FILE" ] && kill -0 "$(cat "$CLIP_PID_FILE" 2>/dev/null || true)" 2>/dev/null; then
  rec_check 1 "desktop_clip_pid" "alive pid=$(cat "$CLIP_PID_FILE")"
else
  rec_check 0 "desktop_clip_pid" "desktop-clip.pid missing or not running ($CLIP_PID_FILE)"
fi

TOK_H2G="corona-verify-h2g-${TS}-$$"
TOK_G2H="corona-verify-g2h-${TS}-$$"

# Host -> Guest
printf '%s' "$TOK_H2G" | wl-copy --type text/plain\;charset=utf-8
h2g_ok=0
for _ in $(seq 20); do
  got_guest=$(gssh 'LANG=en_US.UTF-8 LC_CTYPE=UTF-8 pbpaste' || true)
  if [ "$got_guest" = "$TOK_H2G" ]; then
    h2g_ok=1
    break
  fi
  sleep 0.5
done
rec_check "$h2g_ok" "clipboard_host_to_guest" "synced harmless marker host -> guest"

# Guest -> Host
gssh "printf '%s' '$TOK_G2H' | LANG=en_US.UTF-8 LC_CTYPE=UTF-8 pbcopy" || true
g2h_ok=0
for _ in $(seq 20); do
  got_host=$(wl-paste --no-newline 2>/dev/null || true)
  if [ "$got_host" = "$TOK_G2H" ]; then
    g2h_ok=1
    break
  fi
  sleep 0.5
done
rec_check "$g2h_ok" "clipboard_guest_to_host" "synced harmless marker guest -> host"

# Confirm clipboard contents were NEVER logged
if [ -f "$CLIP_LOG" ] && { grep -qF "$TOK_H2G" "$CLIP_LOG" || grep -qF "$TOK_G2H" "$CLIP_LOG"; }; then
  rec_check 0 "clipboard_no_log_leak" "marker token leaked into $CLIP_LOG"
else
  rec_check 1 "clipboard_no_log_leak" "no clipboard text logged in desktop-clip.log"
fi
wl-copy --clear 2>/dev/null || true

# --- Step 5: Capture grim screenshot ---
say "step 5: capturing grim screenshot"
SHOT="$OUT/desktop.png"
if grim -o HEADLESS-1 "$SHOT" 2>/dev/null || grim "$SHOT" 2>/dev/null; then
  if shot_info=$(check_png_nonblack "$SHOT" 2>&1); then
    rec_check 1 "grim_screenshot" "$SHOT ($shot_info)"
  else
    rec_check 0 "grim_screenshot" "$SHOT appears black or invalid ($shot_info)"
  fi
else
  rec_check 0 "grim_screenshot" "grim failed to capture $SHOT"
fi

# --- Step 6: 15s Fusion diagnostic capture ---
say "step 6: running ${FUSION_DIAG_SECS}s Fusion diagnostic capture"
before_ips=$(gssh 'ls -1 ~/Library/Logs/DiagnosticReports/Fusion*.ips 2>/dev/null | sort' || true)
printf '%s\n' "$before_ips" > "$OUT/fusion-diag/ips-before.txt"

fusion_launched=$(gssh '
if open -Ra "Autodesk Fusion" >/dev/null 2>&1; then
  open -a "Autodesk Fusion" >/dev/null 2>&1 && echo "Autodesk Fusion"
elif open -Ra "Fusion" >/dev/null 2>&1; then
  open -a "Fusion" >/dev/null 2>&1 && echo "Fusion"
else
  echo "not-installed"
fi
' || echo "ssh-error")
say "  Fusion launch status: $fusion_launched"
sleep "$FUSION_DIAG_SECS"

# Collect unified log for ai.aneesiqbal.reims-graphics (feed script via stdin to avoid SSH quote stripping)
reims_log="$OUT/fusion-diag/reims-graphics.log"
reims_err="$OUT/fusion-diag/reims-graphics.err"
if gssh_raw 'sh -s' <<'EOF' > "$reims_log" 2> "$reims_err"
log show --info --predicate 'subsystem == "ai.aneesiqbal.reims-graphics"' --last 2m --style compact
EOF
then
  log_lines=$(wc -l < "$reims_log" | tr -d ' ')
  rec_check 1 "fusion_reims_log" "captured $log_lines lines into fusion-diag/reims-graphics.log"
else
  primary_rc=$?
  primary_err=$(tr '\n' ' ' < "$reims_err" | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//')
  say "  WARN: predicate log show failed (rc=$primary_rc): ${primary_err:-<empty stderr>}; trying fallback 'log show --last 2m'"
  printf '\n--- fallback: log show --last 2m ---\n' >> "$reims_err"
  if gssh_raw 'sh -s' <<'EOF' > "$reims_log" 2>> "$reims_err"
log show --last 2m
EOF
  then
    log_lines=$(wc -l < "$reims_log" | tr -d ' ')
    rec_check 1 "fusion_reims_log" "fallback 'log show --last 2m' captured $log_lines lines into fusion-diag/reims-graphics.log (primary rc=$primary_rc: ${primary_err:-no stderr})"
  else
    fb_rc=$?
    all_err=$(tr '\n' ' ' < "$reims_err" | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//')
    rec_check 0 "fusion_reims_log" "log show failed (primary rc=$primary_rc, fallback rc=$fb_rc): ${all_err:-<empty stderr>}"
  fi
fi

# Collect any new ~/Library/Logs/DiagnosticReports/Fusion*.ips
after_ips=$(gssh 'ls -1 ~/Library/Logs/DiagnosticReports/Fusion*.ips 2>/dev/null | sort' || true)
printf '%s\n' "$after_ips" > "$OUT/fusion-diag/ips-after.txt"
new_ips=$(comm -13 <(printf '%s\n' "$before_ips" | sed '/^$/d') <(printf '%s\n' "$after_ips" | sed '/^$/d'))
printf '%s\n' "$new_ips" > "$OUT/fusion-diag/new-ips.txt"

new_ips_count=0
while IFS= read -r ips_path; do
  [ -n "$ips_path" ] || continue
  new_ips_count=$((new_ips_count + 1))
  base=$(basename "$ips_path")
  if gscp ":$ips_path" "$OUT/fusion-diag/$base"; then
    say "  collected new crash report: fusion-diag/$base"
  else
    say "  WARN: failed to copy $ips_path"
  fi
done <<< "$new_ips"
say "  Fusion diagnostic capture complete: new Fusion*.ips count=$new_ips_count"

# Copy sanitized qemu.log tail for offline inspection
tail -n 200 "$QL" > "$OUT/qemu-tail.log" 2>/dev/null || true

# --- Summary ---
{
  echo "verify-desktop-reims-fix summary ($TS)"
  echo "OUT=$OUT"
  echo "FAST_QEMU=$FAST_QEMU"
  echo "FUSION_LAUNCH=$fusion_launched"
  echo "NEW_FUSION_IPS=$new_ips_count"
  echo ""
  for row in "${CHECKS[@]}"; do
    echo "$row"
  done
  echo ""
  echo "FAILS=$FAILS"
} > "$OUT/summary.txt"

say "=== SUMMARY: ${#CHECKS[@]} checks, $FAILS failed (summary: $OUT/summary.txt) ==="
[ "$FAILS" = 0 ]
