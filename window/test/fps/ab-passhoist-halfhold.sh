#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# ab-passhoist-halfhold.sh [--dry-run] [OUTDIR|TAG]:
# Same-day 4-arm x 2-tier (1440p maxpx=auto + 3K maxpx=3072) A/B benchmark of
# Track 4 PR 4.3 (REIMS_PASS_HOIST=1) and PR 4.4 (M2V_HALF_HOLD_EXT=1) against
# the speed2-multimip-9038b93ac baseline, strictly on HEADLESS-1:
#
#   1440_baseline  / 3k_baseline  : speed2-multimip-9038b93ac,    M2V_MULTIMIP_FEEDBACK_LOOP=1
#   1440_passhoist / 3k_passhoist : qemu-path-passhoist-halfhold, M2V_MULTIMIP_FEEDBACK_LOOP=1 REIMS_PASS_HOIST=1
#   1440_halfhold  / 3k_halfhold  : qemu-path-passhoist-halfhold, M2V_MULTIMIP_FEEDBACK_LOOP=1 M2V_HALF_HOLD_EXT=1
#   1440_combined  / 3k_combined  : qemu-path-passhoist-halfhold, M2V_MULTIMIP_FEEDBACK_LOOP=1 REIMS_PASS_HOIST=1 M2V_HALF_HOLD_EXT=1
#
# Fixed nocopy=fast env across every arm (HL_MODE=5120x2880@120 HL_SCALE=2):
#   M2V_NO_FEEDBACK_LOOP=1 M2V_MULTIMIP_FEEDBACK_LOOP=1 M2V_SUBMIT_DEEP=1 M2V_LOCAL_READ=1
#   M2V_INLINE_RENDER_AREA=${INLINE_RA:-0} REIMS_RING_ASYNC_FENCE=1 REIMS_RING_TILED_MOD=1
#   REIMS_ANSWER_EARLY=late REIMS_RING_SLOTS=8
#
# Safety invariants:
#   - Strictly HEADLESS-1 only (never touches user display or speakers).
#   - Never touches ~/.local/opt/reims (refuses if either QEMU resolves there).
#   - Requires >= 9000 MiB available RAM and no active corona/QEMU session.
#   - Use --dry-run to validate paths, RAM, symbols, and arm matrix without booting a VM.
set -u

usage() {
  cat <<'EOF'
Usage: ab-passhoist-halfhold.sh [--dry-run] [OUTDIR|TAG]

Environment overrides:
  ARMS                      Space-separated arms (default: all 8 arms across 1440p + 3K)
                            Valid: 1440_baseline 1440_passhoist 1440_halfhold 1440_combined
                                   3k_baseline   3k_passhoist   3k_halfhold   3k_combined
  CORONA_ROOT               Worktree with scripts/corona (must support maxpx=)
  CORONA_BASELINE_QEMU      Baseline QEMU binary (default: speed2-multimip-9038b93ac)
  CORONA_PASSHOIST_QEMU     Track 4 QEMU binary (default: ~/.local/share/corona-reims-fps-out/qemu-path-passhoist-halfhold.txt)
  INLINE_RA                 Value for M2V_INLINE_RENDER_AREA across all arms (default: 0)
  OUT                       Output directory or tag under ~/.local/share/corona-reims-fps-out
EOF
}

DRY_RUN=0
POS_OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY_RUN=1 ;;
    --help|-h)    usage; exit 0 ;;
    -*)           echo "REFUSING: unknown option '$1'" >&2; usage >&2; exit 2 ;;
    *)
      if [ -n "$POS_OUT" ]; then
        echo "REFUSING: unexpected extra argument '$1'" >&2
        exit 2
      fi
      POS_OUT="$1"
      ;;
  esac
  shift
done

B="$HOME/.local/share/corona-reims-fps-out"
SCRIPT_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
if [ -n "${CORONA_ROOT:-}" ]; then
  ROOT="$CORONA_ROOT"
elif grep -q 'maxpx=\*)' "$SCRIPT_ROOT/scripts/corona" 2>/dev/null; then
  ROOT="$SCRIPT_ROOT"
elif [ -x "$HOME/dev/aurora-corona/quick-Wave2Integration/scripts/corona" ] && \
     grep -q 'maxpx=\*)' "$HOME/dev/aurora-corona/quick-Wave2Integration/scripts/corona" 2>/dev/null; then
  ROOT="$HOME/dev/aurora-corona/quick-Wave2Integration"
else
  ROOT="$HOME/dev/aurora-corona/GH-11-SixtyFps"
fi

DEFAULT_OUT="$B/ab-passhoist-halfhold-$(date +%Y%m%d-%H%M%S)"
if [ -n "${OUT:-}" ]; then
  case "$OUT" in
    /*) ;;
    *)  OUT="$B/$OUT" ;;
  esac
elif [ -n "$POS_OUT" ]; then
  case "$POS_OUT" in
    /*) OUT="$POS_OUT" ;;
    *)  OUT="$B/$POS_OUT" ;;
  esac
else
  OUT="$DEFAULT_OUT"
fi

BASE_QEMU_DEFAULT="$B/qemu/20261226-084947-speed2-multimip-9038b93ac/bin/qemu-system-aarch64"
NEW_QEMU_PTR="$B/qemu-path-passhoist-halfhold.txt"
BASE_QEMU="${CORONA_BASELINE_QEMU:-$BASE_QEMU_DEFAULT}"
NEW_QEMU="${CORONA_PASSHOIST_QEMU:-$(cat "$NEW_QEMU_PTR" 2>/dev/null || true)}"
INLINE_RA="${INLINE_RA:-0}"

ARMS="${ARMS:-1440_baseline 1440_passhoist 1440_halfhold 1440_combined 3k_baseline 3k_passhoist 3k_halfhold 3k_combined}"
WL="$HOME/.cache/corona/win.log"
QL="$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log"
QMP="$HOME/.local/share/reims-ctl/vms/macos-nocopy/qmp.sock"
INJ="$ROOT/window/host/inject"
OPT_REIMS="$HOME/.local/opt/reims"

# Clear display/scaling overrides, diagnostic probes, and M2V/REIMS knobs so each arm is isolated.
unset CORONA_MAX_PX CORONA_GUEST_ZOOM CORONA_DISPLAY REIMS_VGPU_WINDOW_HIDPI REIMS_VGPU_WINDOW_BAR \
      M2V_STALL_TRACE M2V_PASS_SCISSOR_LOG REIMS_PASS_DEPS_LOG REIMS_PASS_DEPS_ALWAYS \
      M2V_PASS_TIMES REIMS_VGPU_TRACE REIMS_VGPU_WINDOW_EXPORT_STAMP \
      M2V_NO_FEEDBACK_LOOP M2V_MULTIMIP_FEEDBACK_LOOP M2V_INLINE_RENDER_AREA \
      M2V_PER_MIP_READ M2V_TILE_IMAGE_NO_LOOP M2V_SUBMIT_DEEP M2V_LOCAL_READ \
      M2V_HALF_HOLD_EXT REIMS_PASS_HOIST \
      REIMS_RING_ASYNC_FENCE REIMS_RING_TILED_MOD REIMS_ANSWER_EARLY REIMS_RING_SLOTS

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }
gscp() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" scp "$@"; }
now_ms() { date +%s%3N; }

arm_config() {
  # Prints: tier maxpx qemu_kind pass_hoist half_hold
  case "$1" in
    1440_baseline)  echo "1440 auto base 0 0" ;;
    1440_passhoist) echo "1440 auto new  1 0" ;;
    1440_halfhold)  echo "1440 auto new  0 1" ;;
    1440_combined)  echo "1440 auto new  1 1" ;;
    3k_baseline)    echo "3k   3072 base 0 0" ;;
    3k_passhoist)   echo "3k   3072 new  1 0" ;;
    3k_halfhold)    echo "3k   3072 new  0 1" ;;
    3k_combined)    echo "3k   3072 new  1 1" ;;
    *) return 1 ;;
  esac
}

is_under_opt_reims() {
  local p="$1"
  [ -n "$p" ] || return 1
  local rp opt_rp
  rp=$(readlink -f "$p" 2>/dev/null || printf '%s' "$p")
  opt_rp=$(readlink -f "$OPT_REIMS" 2>/dev/null || printf '%s' "$OPT_REIMS")
  case "$rp" in
    "$opt_rp"|"$opt_rp"/*) return 0 ;;
    *) return 1 ;;
  esac
}

# Validate requested arms up front.
NEED_BASE=0
NEED_NEW=0
for arm in $ARMS; do
  if ! read -r _tier _mx _qkind _ph _hh < <(arm_config "$arm"); then
    say "REFUSING: unknown arm '$arm' (valid: 1440_baseline 1440_passhoist 1440_halfhold 1440_combined 3k_baseline 3k_passhoist 3k_halfhold 3k_combined)"
    exit 2
  fi
  [ "$_qkind" = "base" ] && NEED_BASE=1
  [ "$_qkind" = "new" ] && NEED_NEW=1
done

# --- Pre-flight checks ---
avail=$(free -m | awk '/^Mem:/{print $7}')
PCORES=$(bash -c 'S="$1"; . "$2/scripts/corona-mode.sh"; detect_pcores' _ "$HOME/.cache/corona" "$ROOT" 2>/dev/null || true)

preflight_fail=0
check_fail() {
  say "REFUSING: $*"
  preflight_fail=1
}

[ "${avail:-0}" -ge 9000 ] || check_fail "${avail:-0} MiB available RAM, need >= 9000 MiB"

if pgrep -f "[s]cripts/corona (open|start|_watch)|[c]orona-win|[q]emu-system-aarch64" >/dev/null; then
  check_fail "a corona or QEMU session is already running"
fi

[ -d "$ROOT" ] && [ -x "$ROOT/scripts/corona" ] || check_fail "missing executable $ROOT/scripts/corona"
grep -q 'maxpx=\*)' "$ROOT/scripts/corona" 2>/dev/null || check_fail "$ROOT/scripts/corona lacks maxpx= support (set CORONA_ROOT)"
[ -x "$ROOT/scripts/guest.sh" ] || check_fail "missing executable $ROOT/scripts/guest.sh"
[ -x "$ROOT/window/test/nocopy-hl.sh" ] || check_fail "missing executable $ROOT/window/test/nocopy-hl.sh"
[ -f "$ROOT/window/test/fps/repserver.py" ] || check_fail "missing $ROOT/window/test/fps/repserver.py"
[ -x "$ROOT/window/host/corona-win" ] && [ -x "$INJ" ] || check_fail "missing $ROOT/window/host/{corona-win,inject}"
[ -x "$ROOT/window/agent/out/winstream" ] || check_fail "missing $ROOT/window/agent/out/winstream"

opt_reims_status="PASS"
if is_under_opt_reims "$BASE_QEMU"; then
  check_fail "BASE_QEMU resolves under $OPT_REIMS ($BASE_QEMU)"
  opt_reims_status="FAIL"
fi
if is_under_opt_reims "$NEW_QEMU"; then
  check_fail "NEW_QEMU resolves under $OPT_REIMS ($NEW_QEMU)"
  opt_reims_status="FAIL"
fi

base_status="SKIP"
if [ "$NEED_BASE" = 1 ]; then
  if [ -n "$BASE_QEMU" ] && [ -x "$BASE_QEMU" ]; then
    missing_base=()
    for sym in M2V_MULTIMIP_FEEDBACK_LOOP REIMS_ANSWER_EARLY; do
      strings "$BASE_QEMU" | grep -q "$sym" || missing_base+=("$sym")
    done
    if [ "${#missing_base[@]}" -gt 0 ]; then
      check_fail "BASE_QEMU lacks required symbols: ${missing_base[*]} ($BASE_QEMU)"
      base_status="MISSING_SYMS(${missing_base[*]})"
    else
      base_status="OK"
    fi
  else
    check_fail "missing or non-executable BASE_QEMU: ${BASE_QEMU:-<unset>}"
    base_status="MISSING"
  fi
fi

new_status="SKIP"
if [ "$NEED_NEW" = 1 ]; then
  if [ -n "$NEW_QEMU" ] && [ -x "$NEW_QEMU" ]; then
    missing_new=()
    for sym in M2V_MULTIMIP_FEEDBACK_LOOP REIMS_PASS_HOIST M2V_HALF_HOLD_EXT REIMS_ANSWER_EARLY; do
      strings "$NEW_QEMU" | grep -q "$sym" || missing_new+=("$sym")
    done
    if [ "${#missing_new[@]}" -gt 0 ]; then
      check_fail "NEW_QEMU lacks required symbols: ${missing_new[*]} ($NEW_QEMU)"
      new_status="MISSING_SYMS(${missing_new[*]})"
    else
      new_status="OK"
    fi
  elif [ "$DRY_RUN" = 1 ]; then
    new_status="PENDING (not built yet: $NEW_QEMU_PTR)"
  else
    check_fail "missing or non-executable NEW_QEMU: ${NEW_QEMU:-<unset>} (populate $NEW_QEMU_PTR or set CORONA_PASSHOIST_QEMU)"
    new_status="MISSING"
  fi
fi

if [ "$DRY_RUN" = 1 ]; then
  say "=== DRY RUN (no VM booted, no Hyprland touched, no files written) ==="
  say "ROOT=$ROOT (maxpx=OK)"
  say "OUT=$OUT"
  say "RAM=${avail:-0} MiB (need >= 9000 MiB) | PCORES=${PCORES:-symmetric}"
  say "OPT_REIMS guard ($OPT_REIMS): $opt_reims_status"
  say "BASE_QEMU [$base_status]: ${BASE_QEMU:-<unset>}"
  say "NEW_QEMU  [$new_status]: ${NEW_QEMU:-<unset>}"
  say "Fixed env: HL_MODE=5120x2880@120 HL_SCALE=2 CORONA_PROBE=0 M2V_NO_FEEDBACK_LOOP=1 M2V_MULTIMIP_FEEDBACK_LOOP=1 M2V_INLINE_RENDER_AREA=$INLINE_RA M2V_SUBMIT_DEEP=1 M2V_LOCAL_READ=1 REIMS_RING_ASYNC_FENCE=1 REIMS_RING_TILED_MOD=1 REIMS_ANSWER_EARLY=late REIMS_RING_SLOTS=8"
  say "Arm matrix (${ARMS}):"
  for arm in $ARMS; do
    read -r tier mx qkind ph hh < <(arm_config "$arm")
    qbin="$NEW_QEMU"
    [ "$qkind" = "base" ] && qbin="$BASE_QEMU"
    printf '  %-15s tier=%-4s maxpx=%-4s qemu=%-4s REIMS_PASS_HOIST=%s M2V_HALF_HOLD_EXT=%s (%s)\n' \
      "$arm" "$tier" "$mx" "$qkind" "$ph" "$hh" "${qbin:-<pending>}"
  done
  if [ "$preflight_fail" != 0 ]; then
    say "DRY RUN FAILED (see REFUSING lines above)"
    exit 1
  fi
  say "DRY RUN PASSED"
  exit 0
fi

[ "$preflight_fail" = 0 ] || exit 1

# Preflight verified >= 9000 MiB before headless Hyprland allocates ~1.1 GiB.
export CORONA_MIN_MB=${CORONA_MIN_MB:-8000}
export CORONA_PROBE=0

mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1

say "ab-passhoist-halfhold | 1440p (maxpx=auto) + 3K (maxpx=3072) | ARMS=[$ARMS] | OUT=$OUT"
say "ROOT=$ROOT | PCORES=${PCORES:-symmetric} | avail=${avail}MiB | CORONA_MIN_MB=$CORONA_MIN_MB | INLINE_RA=$INLINE_RA"
say "BASE_QEMU=$BASE_QEMU"
say "NEW_QEMU=$NEW_QEMU"

CUR_PIDS=""
WPID=""
CLEANED=0

stop_arm() {
  if [ -n "$WPID" ]; then
    kill "$WPID" 2>/dev/null || true
    wait "$WPID" 2>/dev/null || true
    WPID=""
  fi
  if [ -n "$CUR_PIDS" ] && [ -d "$CUR_PIDS" ]; then
    for f in scroll hold khld http; do
      if [ -f "$CUR_PIDS/$f.pid" ]; then
        local p
        p=$(cat "$CUR_PIDS/$f.pid" 2>/dev/null || true)
        if [ -n "$p" ]; then
          [ "$f" = "scroll" ] && kill -- -"$p" 2>/dev/null || true
          kill "$p" 2>/dev/null || true
        fi
        rm -f "$CUR_PIDS/$f.pid"
      fi
    done
  fi
  gssh 'launchctl kill TERM gui/$(id -u)/corona.agent' >/dev/null 2>&1 || true
  sleep 1.5
  (cd "$ROOT" && ./scripts/corona stop >/dev/null 2>&1 || true; window/test/nocopy-hl.sh stop >/dev/null 2>&1 || true)
  for _ in $(seq 30); do
    pgrep -f "[q]emu-system-aarch64.*macos-nocopy" >/dev/null || break
    sleep 1
  done
  sleep 2
}

cleanup_all() {
  [ "$CLEANED" = 1 ] && return
  CLEANED=1
  stop_arm
}
trap 'say "interrupted — cleaning up"; cleanup_all; exit 130' INT TERM
trap 'cleanup_all' EXIT

pin_watcher() {
  local envlog="$1"
  local pinned=""
  while true; do
    local pid
    pid=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -n 1 || true)
    if [ -n "$pid" ] && [ "$pid" != "$pinned" ]; then
      if [ -n "$PCORES" ] && command -v taskset >/dev/null 2>&1; then
        taskset -apc "$PCORES" "$pid" >/dev/null 2>&1 || true
      fi
      tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | grep -E '^(M2V_|REIMS_)' | sort > "$envlog" || true
      pinned="$pid"
    elif [ -n "$pinned" ] && kill -0 "$pinned" 2>/dev/null; then
      if [ -n "$PCORES" ] && command -v taskset >/dev/null 2>&1; then
        taskset -apc "$PCORES" "$pid" >/dev/null 2>&1 || true
      fi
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

move_tiles_to_headless() {
  local hl_id hl_ws
  read -r hl_id hl_ws < <(hl_mon_info)
  [ "$hl_id" -ge 0 ] && [ "$hl_ws" -ge 0 ] || return 1
  local addrs
  addrs=$(hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
hl_id = int(sys.argv[1])
for c in json.load(sys.stdin):
    if c.get("mapped") and not c.get("workspace", {}).get("name", "").startswith("special:") and not c.get("class", "").startswith("reims") and c.get("monitor") != hl_id:
        print(c["address"])
' "$hl_id" 2>/dev/null)
  for addr in $addrs; do
    hyprctl dispatch "hl.dsp.window.move({ workspace = '$hl_ws', window = 'address:$addr' })" >/dev/null 2>&1 || true
    hyprctl dispatch movetoworkspace "${hl_ws},address:${addr}" >/dev/null 2>&1 || true
  done
  hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true
  hyprctl dispatch focusmonitor HEADLESS-1 >/dev/null 2>&1 || true
  return 0
}

ensure_on_headless() {
  local hl_id hl_ws
  read -r hl_id hl_ws < <(hl_mon_info)
  [ "$hl_id" -ge 0 ] && [ "$hl_ws" -ge 0 ] || { say "FATAL: HEADLESS-1 not found"; return 1; }
  move_tiles_to_headless || return 1
  sleep 0.3
}

wait_tile_mapped() {
  local max_tries=50 # 50 * 0.3s = 15s
  local tx=0 ty=0 tw=0 th=0 on_hl=0
  for _ in $(seq 1 "$max_tries"); do
    read -r tx ty tw th on_hl < <(tile_geom)
    if [ "$on_hl" = "1" ] && [ "$tw" -gt 200 ] && [ "$th" -gt 200 ]; then
      printf '%s %s %s %s %s\n' "$tx" "$ty" "$tw" "$th" "$on_hl"
      return 0
    fi
    move_tiles_to_headless >/dev/null 2>&1 || true
    sleep 0.3
  done
  printf '%s %s %s %s %s\n' "$tx" "$ty" "$tw" "$th" "$on_hl"
  return 1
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
qemu_lines() { wc -l < "$QL" 2>/dev/null | tr -d ' \r\n' || echo 0; }
agent_lines() { gssh 'wc -l < ~/.corona/agent.log 2>/dev/null || echo 0' 2>/dev/null | tr -d ' \r\n' || echo 0; }
rep_lines() { wc -l < "$1" 2>/dev/null | tr -d ' \r\n' || echo 0; }

capture_guest_state() {
  local out_file="$1"
  local winlist_local="$ROOT/window/agent/out/winlist"
  local winlist_deployed=0

  if [ -x "$winlist_local" ]; then
    if gssh 'mkdir -p ~/.corona' >/dev/null 2>&1 && \
       gscp "$winlist_local" :.corona/winlist >/dev/null 2>&1 && \
       gssh 'chmod +x ~/.corona/winlist' >/dev/null 2>&1; then
      winlist_deployed=1
    fi
  fi

  local rt_nsws
  rt_nsws=$(gssh "osascript -l JavaScript -e 'ObjC.import(\"AppKit\"); \$.NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency'" 2>/dev/null | tr -d ' \r\n' || true)
  [ -n "$rt_nsws" ] || rt_nsws="unknown"

  {
    echo "=== guest-state snapshot ($(date -Is)) ==="
    echo "rt_nsws=$rt_nsws"
    echo ""
    echo "=== 1. Onscreen macOS windows (winlist) ==="
    if [ "$winlist_deployed" = 1 ]; then
      if ! gssh '~/.corona/winlist' 2>&1; then
        echo "(winlist exited non-zero; falling back to osascript)"
        winlist_deployed=0
      fi
    fi
    if [ "$winlist_deployed" = 0 ]; then
      gssh 'osascript -e "tell application \"System Events\" to get {name, unix id} of every application process whose visible is true" 2>&1 || true' 2>&1 || true
    fi
    echo ""
    echo "=== 2. NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency ==="
    echo "$rt_nsws"
    echo ""
    echo "=== 3. Top 20 processes by CPU ==="
    gssh 'ps -eo pid,pcpu,rss,comm | sort -k2 -rn | head -n 20' 2>&1 || true
  } > "$out_file"
}

parse_agent_startup_metrics() {
  python3 - "$1" <<'PY'
import re, sys

txt = open(sys.argv[1], errors="replace").read() if len(sys.argv) > 1 else ""
sck_starts = len(re.findall(r"sck: display stream started", txt))

sent_matches = [int(x) for x in re.findall(r"window \d+: sent (\d+) frames", txt)]
if sent_matches:
    raw_frames = sum(sent_matches)
else:
    rates = [float(x) for x in re.findall(r"perf: [\d.]+ captures/s, ([\d.]+) frames sent/s", txt)]
    raw_frames = sum(int(round(r * 2.0)) for r in rates if r > 0.0)
    if raw_frames == 0 and any(r > 0.0 for r in rates):
        raw_frames = sum(1 for r in rates if r > 0.0)

print(f"{sck_starts} {raw_frames}")
PY
}

check_png_stats() {
  python3 - "$@" <<'PY'
import math, struct, sys, zlib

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

if mode == "pair":
    w1, h1, b1, buf1 = load_png(sys.argv[2])
    w2, h2, b2, buf2 = load_png(sys.argv[3])
    exp_w = int(sys.argv[4]) if len(sys.argv) > 4 else 5120
    exp_h = int(sys.argv[5]) if len(sys.argv) > 5 else 2880
    m1, v1 = region_luma(w1, h1, b1, buf1, 0, 0, w1, h1, 8)
    m2, v2 = region_luma(w2, h2, b2, buf2, 0, 0, w2, h2, 8)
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
        and diff_pct > 20.0
    )
    print(f"{'PASS' if ok else 'FAIL'}\t{w1}x{h1}\t{m1:.1f}\t{v1:.1f}\t{m2:.1f}\t{v2:.1f}\t{diff_pct:.1f}")
    sys.exit(0 if ok else 2)
elif mode == "sidebar_strip":
    w, h, b, buf = load_png(sys.argv[2])
    tx, ty = int(sys.argv[3]), int(sys.argv[4])
    sc = int(sys.argv[5]) if len(sys.argv) > 5 else max(1, round(w / 2560))
    lw = w // max(1, sc)
    lh = h // max(1, sc)
    lm, lv = region_luma(w, h, b, buf, (tx + 30) * sc, (ty + 180) * sc, (tx + 160) * sc, min(h, (ty + 600) * sc), 4)
    mx0 = (tx + max(300, lw // 3)) * sc
    mx1 = min(w, (tx + max(500, (lw * 2) // 3)) * sc)
    my0 = (ty + max(180, lh // 4)) * sc
    my1 = min(h, (ty + max(350, (lh * 3) // 4)) * sc)
    mm, mv = region_luma(w, h, b, buf, mx0, my0, mx1, my1, 8)
    ls = math.sqrt(lv)
    delta = lm - mm
    is_open = (lm > 200.0 and delta > 60.0 and ls < 60.0)
    print(f"open={1 if is_open else 0} left_mean={lm:.1f} left_std={ls:.1f} mid_mean={mm:.1f} delta={delta:.1f}")
PY
}

parse_workload() {
  local arm="$1" page="$2" wseg="$3" aseg="$4" rseg="$5" qseg="$6" c0_file="$7" c1_file="$8" pace_file="$9" err_file="${10}" tsv="${11}"
  python3 - "$arm" "$page" "$wseg" "$aseg" "$rseg" "$qseg" "$c0_file" "$c1_file" "$pace_file" "$err_file" "$tsv" <<'PY'
import re, sys

arm, page, wseg, aseg, rseg, qseg, c0_f, c1_f, pace_f, err_f, tsv = sys.argv[1:]
wtxt = open(wseg, errors="replace").read()
atxt = open(aseg, errors="replace").read()
rtxt = open(rseg, errors="replace").read()
qtxt = open(qseg, errors="replace").read()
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

def delta_any(*keys):
    for k in keys:
        if k in c1 or k in c0:
            return max(0, c1.get(k, 0) - c0.get(k, 0))
    return 0

def delta_prefix(prefix):
    keys = set(k for k in c0 if k.startswith(prefix)) | set(k for k in c1 if k.startswith(prefix))
    return sum(max(0, c1.get(k, 0) - c0.get(k, 0)) for k in keys)

rates = [tuple(map(float, m)) for m in re.findall(
    r"no-copy: ring shows ([\d.]+)/s, given back ([\d.]+)/s, forced (\d+)", wtxt)]
if rates:
    shows_avg = sum(r[0] for r in rates) / len(rates)
    forced_n = int(sum(r[2] for r in rates))
else:
    pr = [tuple(map(float, m)) for m in re.findall(
        r"ring shows ([\d.]+)/s, of them with a different picture [\d.]+/s \(Reims sent [\d.]+/s, given back ([\d.]+)/s\)", wtxt)]
    shows_avg = sum(r[0] for r in pr) / len(pr) if pr else 0.0
    forced_n = len(re.findall(r"not released in 2 s", wtxt))

drops_w = len(re.findall(r"back to frames|no-copy not possible", wtxt))
drops_a = len(re.findall(r"back to frames|host cannot use the no-copy", atxt))

m_pres = re.search(r"presents ([\d.]+)/s", pace)
m_ip50 = re.search(r"interval\s+p50\s+([\d.]+)\s*ms", pace)
m_ip99 = re.search(r"interval\s+p50\s+[\d.]+\s*ms\s+p9[59]\s+([\d.]+)\s*ms", pace)
m_gp50 = re.search(r"gpu per frame\b[^;]*\bp50\s+([\d.]+)\s*ms", pace)
m_gp99 = re.search(r"gpu per frame\b[^;]*\bp9[59]\s+([\d.]+)\s*ms", pace)
m_busy = re.search(r"busy (\d+)%", pace)

presents = float(m_pres.group(1)) if m_pres else 0.0
ip50 = float(m_ip50.group(1)) if m_ip50 else 0.0
ip99 = float(m_ip99.group(1)) if m_ip99 else 0.0
gp50 = float(m_gp50.group(1)) if m_gp50 else 0.0
gp99 = float(m_gp99.group(1)) if m_gp99 else 0.0
busy = int(m_busy.group(1)) if m_busy else 0

page_fs = sorted(float(x) for x in re.findall(r"\bfps=([\d.]+)", rtxt))
page_fps = page_fs[len(page_fs) // 2] if page_fs else 0.0
p90s = sorted(float(x) for x in re.findall(r"\bp90=([\d.]+)", rtxt))
gap_p90 = p90s[len(p90s) // 2] if p90s else 0.0
worsts = [float(x) for x in re.findall(r"\bworst=([\d.]+)", rtxt)]
gap_worst = max(worsts) if worsts else 0.0

rcp = delta_any("rt-read-copies", "rt-attachment-read-copies")
loop_rd = delta_any("rt-attachment-loop-reads")
inp_rd = delta_any("rt-attachment-in-place-reads")
int_n = delta_any("rt-rendering-interrupts")
bar = delta_any("rt-pass-barriers", "rt-in-pass-barriers")
sc_unp = delta_any("rt-shadow-copy-multi-mip-unproven")
p_hoist = delta_any("passes-hoisted")
p_merge = delta_any("passes-merged")
fills_cv = delta_any("rt-fills-cache-view")
cursor_skip = delta_any("window-ring-cursor-skipped")
shows_pres = (shows_avg / presents) if presents > 0.0 else 0.0
oom = delta_any("rt-refused-vulkan")
cb_fail = delta_prefix("command-buffers-failed-")

# Scan the workload slice of qemu.log for explicit Vulkan / vGPU errors (excluding summary count lines).
err_pat = re.compile(
    r"(VK_ERROR_[A-Z0-9_]+|ERROR_DEVICE_LOST|VALIDATION\s+ERROR|command buffer fault|"
    r"faulted|refused \(rt-refused-vulkan\)|panicked at|SIGSEGV|SIGABRT|ASSERTION FAILED)",
    re.IGNORECASE,
)
err_lines = [
    ln for ln in qtxt.splitlines()
    if err_pat.search(ln) and "degradation counts:" not in ln
]
with open(err_f, "w") as ef:
    for ln in err_lines:
        ef.write(ln + "\n")
vk_err = len(err_lines)

print(
    f"  [{arm}/{page}] fps={page_fps:.1f} gap(p90={gap_p90:.0f}ms worst={gap_worst:.0f}ms) "
    f"pres={presents:.1f}/s shows={shows_avg:.1f}/s ({shows_pres:.2f}x) intv(p50={ip50:.1f}ms p99={ip99:.1f}ms) "
    f"gpu(p50={gp50:.1f}ms p99={gp99:.1f}ms busy={busy}%) frc={forced_n} drp={drops_w}/{drops_a} | "
    f"rcp={rcp} loop={loop_rd} inp={inp_rd} int={int_n} bar={bar} sc_unp={sc_unp} | "
    f"hoist={p_hoist} merge={p_merge} | cfill={fills_cv} cskip={cursor_skip} | oom={oom} cbfail={cb_fail} vkerr={vk_err}"
)

with open(tsv, "a") as out:
    out.write(
        f"{arm}\t{page}\t{page_fps:.1f}\t{gap_p90:.1f}\t{gap_worst:.1f}\t"
        f"{presents:.2f}\t{shows_avg:.2f}\t{ip50:.2f}\t{ip99:.2f}\t"
        f"{gp50:.2f}\t{gp99:.2f}\t{busy}\t{forced_n}\t{drops_w}/{drops_a}\t"
        f"{rcp}\t{loop_rd}\t{inp_rd}\t{int_n}\t{bar}\t{sc_unp}\t"
        f"{p_hoist}\t{p_merge}\t{oom}\t{cb_fail}\t{vk_err}\t"
        f"{shows_pres:.2f}\t{fills_cv}\t{cursor_skip}\n"
    )
PY
}

METRICS_TSV="$OUT/metrics.tsv"
VISUAL_TSV="$OUT/visual.tsv"
MODE_TSV="$OUT/modes.tsv"
printf 'arm\tpage\tpage_fps\tgap_p90_ms\tgap_worst_ms\tpresents_fps\tshows_fps\tintv_p50_ms\tintv_p99_ms\tgpu_p50_ms\tgpu_p99_ms\tgpu_busy_pct\tforced\tdrops\trcp\tloop_rd\tinp_rd\tint\tbar\tsc_unp\tp_hoist\tp_merge\toom\tcb_fail\tvk_err\tshows_pres\tfills_cv\tcursor_skip\n' > "$METRICS_TSV"
printf 'arm\tstatus\tdims\tscroll_mean\tscroll_var\tfull_mean\tfull_var\tdiff_pct\tscroll_shot\tfull_shot\n' > "$VISUAL_TSV"
printf 'arm\ttier\tmaxpx\tqemu_tag\tpass_hoist\thalf_hold\topen_sec\tsck_starts\traw_frames\trt_nsws\ttile_geom\tarm_vk_err\tdisplay_line\n' > "$MODE_TSV"

run_arm() {
  local arm="$1"
  local tier maxpx_val qkind ph hh qemu_bin qemu_tag
  read -r tier maxpx_val qkind ph hh < <(arm_config "$arm")
  if [ "$qkind" = "base" ]; then
    qemu_bin="$BASE_QEMU"
  else
    qemu_bin="$NEW_QEMU"
  fi
  qemu_tag=$(basename "$(dirname "$(dirname "$qemu_bin")")")

  local hl_mode="5120x2880@120" hl_scale="2" exp_w=5120 exp_h=2880 inj_w=2560 inj_h=1440
  local adir="$OUT/$arm"
  mkdir -p "$adir/pids"
  CUR_PIDS="$adir/pids"

  say "========================================================================"
  say "=== ARM: $arm (tier=$tier maxpx=$maxpx_val qemu=$qemu_tag REIMS_PASS_HOIST=$ph M2V_HALF_HOLD_EXT=$hh) ==="
  say "========================================================================"

  (cd "$ROOT" && HL_MODE="$hl_mode" HL_SCALE="$hl_scale" window/test/nocopy-hl.sh start) || {
    say "FAILED: nocopy-hl.sh start for $arm ($hl_mode scale $hl_scale)"
    stop_arm
    return 1
  }
  # shellcheck disable=SC1090
  . ~/.cache/corona-nocopy/env
  export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
  export INJECT_W="$inj_w" INJECT_H="$inj_h"
  hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true

  local rep_log="$adir/rep.log"
  : > "$rep_log"
  (setsid python3 "$ROOT/window/test/fps/repserver.py" 8099 "$rep_log" >/dev/null 2>&1 & echo $! > "$adir/pids/http.pid")
  (setsid "$INJ" pointer hold 0 0 >/dev/null 2>&1 < /dev/null & echo $! > "$adir/pids/hold.pid")
  (setsid "$INJ" key hold >/dev/null 2>&1 < /dev/null & echo $! > "$adir/pids/khld.pid")
  pin_watcher "$adir/qemu-env.txt" &
  WPID=$!
  sleep 1

  local t_open_start t_open_end open_sec
  t_open_start=$(now_ms)
  (
    cd "$ROOT" && env \
      CORONA_PROBE=0 \
      CORONA_MIN_MB="$CORONA_MIN_MB" \
      CORONA_NOCOPY_QEMU="$qemu_bin" \
      M2V_NO_FEEDBACK_LOOP=1 \
      M2V_MULTIMIP_FEEDBACK_LOOP=1 \
      M2V_INLINE_RENDER_AREA="$INLINE_RA" \
      M2V_SUBMIT_DEEP=1 \
      M2V_LOCAL_READ=1 \
      M2V_HALF_HOLD_EXT="$hh" \
      REIMS_PASS_HOIST="$ph" \
      REIMS_RING_ASYNC_FENCE=1 \
      REIMS_RING_TILED_MOD=1 \
      REIMS_ANSWER_EARLY=late \
      REIMS_RING_SLOTS=8 \
      ./scripts/corona open Safari nocopy=fast --stats "maxpx=$maxpx_val"
  ) > "$adir/open.log" 2>&1
  local rc_open=$?
  t_open_end=$(now_ms)
  open_sec=$(awk -v a="$t_open_start" -v b="$t_open_end" 'BEGIN { printf "%.2f", (b - a) / 1000.0 }')
  say "  corona open Safari: rc=$rc_open open_sec=${open_sec}s"
  if [ "$rc_open" != 0 ]; then
    say "  FAIL: corona open rc=$rc_open"
    tail -n 20 "$adir/open.log"
    stop_arm
    return 1
  fi

  ensure_on_headless || { stop_arm; return 1; }

  local tx ty tw th on_hl cx cy
  if ! read -r tx ty tw th on_hl < <(wait_tile_mapped); then
    say "  FAIL: Safari tile did not map on HEADLESS-1 within 15s (x=$tx y=$ty w=$tw h=$th on_hl=$on_hl)"
    stop_arm
    return 1
  fi

  # Close any extra restored Safari windows so 1 window sits on HEADLESS-1.
  for _ in 1 2 3 4; do
    local victim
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

  if ! read -r tx ty tw th on_hl < <(wait_tile_mapped); then
    say "  FAIL: Safari tile disappeared after closing extra windows (x=$tx y=$ty w=$tw h=$th on_hl=$on_hl)"
    stop_arm
    return 1
  fi
  cx=$((tx + tw / 2)); cy=$((ty + th / 2))
  say "  tile_geom: x=$tx y=$ty w=$tw h=$th on_hl=$on_hl"

  if [ -s "$adir/qemu-env.txt" ]; then
    say "  qemu env: $(grep -E '^(M2V_(NO_FEEDBACK_LOOP|MULTIMIP_FEEDBACK_LOOP|INLINE_RENDER_AREA|HALF_HOLD_EXT|SUBMIT_DEEP|LOCAL_READ)|REIMS_(PASS_HOIST|RING_ASYNC_FENCE|RING_TILED_MOD|ANSWER_EARLY|RING_SLOTS))=' "$adir/qemu-env.txt" | tr '\n' ' ')"
  fi

  capture_guest_state "$adir/guest-state.txt"
  local disp_line win_summary rt_nsws
  disp_line=$(grep -m1 '^display:.*points,.*pixels' "$adir/guest-state.txt" 2>/dev/null || echo "(unknown)")
  win_summary=$(grep -m1 '^[0-9][0-9]* windows$' "$adir/guest-state.txt" 2>/dev/null || echo "(no winlist count)")
  rt_nsws=$(grep -m1 '^rt_nsws=' "$adir/guest-state.txt" 2>/dev/null | cut -d= -f2- || echo "unknown")
  [ -n "$rt_nsws" ] || rt_nsws="unknown"
  say "  display mode: $disp_line | guest windows: $win_summary | rt_nsws=$rt_nsws"

  # Idempotently close Safari's left sidebar if open.
  gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
  sleep 3.5
  if grim -o HEADLESS-1 "$adir/shot-sidebar-check.png" 2>/dev/null; then
    local sb
    sb=$(check_png_stats sidebar_strip "$adir/shot-sidebar-check.png" "$tx" "$ty" "$hl_scale" 2>/dev/null || echo "open=0")
    case "$sb" in
      open=1*)
        say "  Safari sidebar open ($sb) — closing with Cmd+Shift+L"
        "$INJ" click "$cx" "$cy" >/dev/null 2>&1 || true
        sleep 0.3
        "$INJ" key +125 +42 38 -42 -125 >/dev/null 2>&1 || true
        sleep 0.9
        ;;
    esac
    rm -f "$adir/shot-sidebar-check.png"
  fi
  sleep 0.5

  # --- Workload 1: scroll.html (downward-first continuous scroll, 2.5s warmup + 12s) ---
  say "  [$arm] scroll.html (2.5s warmup + 12s)"
  gssh "open -a Safari http://10.0.2.2:8099/scroll.html" >/dev/null 2>&1 || true
  sleep 4
  "$INJ" click "$cx" "$cy" >/dev/null 2>&1; sleep 0.4
  (setsid bash -c 'dir=12; while true; do "'"$INJ"'" scroll '"$cx"' '"$cy"' $dir 160 16 >/dev/null 2>&1; [ "$dir" = 12 ] && dir=-12 || dir=12; done' & echo $! > "$adir/pids/scroll.pid")
  sleep 2.5

  local w0 a0 r0 q0 w1 a1 r1 q1
  w0=$(win_lines); a0=$(agent_lines); r0=$(rep_lines "$rep_log"); q0=$(qemu_lines)
  qmp_write_counts; sleep 0.25
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-scroll-start.txt" || true
  sleep 12
  qmp_write_counts; sleep 0.3
  w1=$(win_lines); a1=$(agent_lines); r1=$(rep_lines "$rep_log"); q1=$(qemu_lines)
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-scroll-end.txt" || true
  grep -a "pacing over" "$QL" 2>/dev/null | tail -n 1 > "$adir/pace-scroll.txt" || true
  if [ -f "$adir/pids/scroll.pid" ]; then
    kill -- -"$(cat "$adir/pids/scroll.pid")" 2>/dev/null || kill "$(cat "$adir/pids/scroll.pid")" 2>/dev/null || true
    rm -f "$adir/pids/scroll.pid"
  fi
  sleep 0.4
  sed -n "$((w0 + 1)),${w1}p" "$WL" > "$adir/win-scroll.log" 2>/dev/null || true
  gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$adir/agent-scroll.log" 2>/dev/null || true
  sed -n "$((r0 + 1)),${r1}p" "$rep_log" > "$adir/rep-scroll.log" 2>/dev/null || true
  sed -n "$((q0 + 1)),${q1}p" "$QL" > "$adir/qemu-scroll.log" 2>/dev/null || true
  parse_workload "$arm" "scroll" "$adir/win-scroll.log" "$adir/agent-scroll.log" "$adir/rep-scroll.log" \
    "$adir/qemu-scroll.log" "$adir/counts-scroll-start.txt" "$adir/counts-scroll-end.txt" \
    "$adir/pace-scroll.txt" "$adir/errors-scroll.txt" "$METRICS_TSV"

  # --- Workload 2: full.html (4.5s settle + 12s) ---
  say "  [$arm] full.html (4.5s settle + 12s)"
  gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
  sleep 4.5
  w0=$(win_lines); a0=$(agent_lines); r0=$(rep_lines "$rep_log"); q0=$(qemu_lines)
  qmp_write_counts; sleep 0.25
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-full-start.txt" || true
  sleep 12
  qmp_write_counts; sleep 0.3
  w1=$(win_lines); a1=$(agent_lines); r1=$(rep_lines "$rep_log"); q1=$(qemu_lines)
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-full-end.txt" || true
  grep -a "pacing over" "$QL" 2>/dev/null | tail -n 1 > "$adir/pace-full.txt" || true
  sed -n "$((w0 + 1)),${w1}p" "$WL" > "$adir/win-full.log" 2>/dev/null || true
  gssh "sed -n '$((a0 + 1)),${a1}p' ~/.corona/agent.log" > "$adir/agent-full.log" 2>/dev/null || true
  sed -n "$((r0 + 1)),${r1}p" "$rep_log" > "$adir/rep-full.log" 2>/dev/null || true
  sed -n "$((q0 + 1)),${q1}p" "$QL" > "$adir/qemu-full.log" 2>/dev/null || true
  parse_workload "$arm" "full" "$adir/win-full.log" "$adir/agent-full.log" "$adir/rep-full.log" \
    "$adir/qemu-full.log" "$adir/counts-full-start.txt" "$adir/counts-full-end.txt" \
    "$adir/pace-full.txt" "$adir/errors-full.txt" "$METRICS_TSV"

  # --- Post-measurement visual screenshots (strictly after FPS collection) ---
  local shot_scroll="$OUT/shot-${arm}-scroll.png"
  local shot_full="$OUT/shot-${arm}-full.png"
  say "  [$arm] capturing shot-${arm}-scroll.png and shot-${arm}-full.png"
  gssh "open -a Safari http://10.0.2.2:8099/scroll.html" >/dev/null 2>&1 || true
  sleep 3
  grim -o HEADLESS-1 "$shot_scroll" 2>/dev/null || true
  gssh "open -a Safari http://10.0.2.2:8099/full.html" >/dev/null 2>&1 || true
  sleep 3
  grim -o HEADLESS-1 "$shot_full" 2>/dev/null || true

  if [ -s "$shot_scroll" ] && [ -s "$shot_full" ]; then
    local vrow
    vrow=$(check_png_stats pair "$shot_scroll" "$shot_full" "$exp_w" "$exp_h" 2>/dev/null || printf 'FAIL\t0x0\t0\t0\t0\t0\t0')
    printf '%s\t%s\t%s\t%s\n' "$arm" "$vrow" "$shot_scroll" "$shot_full" >> "$VISUAL_TSV"
    say "  [$arm] visual: $vrow"
  else
    printf '%s\tFAIL\tmissing\t0\t0\t0\t0\t0\t%s\t%s\n' "$arm" "$shot_scroll" "$shot_full" >> "$VISUAL_TSV"
    say "  [$arm] visual: FAIL (missing PNG)"
  fi

  gssh 'cat ~/.corona/agent.log 2>/dev/null || true' > "$adir/agent-session.log" 2>/dev/null || : > "$adir/agent-session.log"
  local sck_starts raw_frames
  read -r sck_starts raw_frames < <(parse_agent_startup_metrics "$adir/agent-session.log")

  cp "$QL" "$adir/qemu.log" 2>/dev/null || : > "$adir/qemu.log"
  grep -a -iE 'VK_ERROR_[A-Z0-9_]+|ERROR_DEVICE_LOST|VALIDATION[[:space:]]+ERROR|command buffer fault|faulted|refused \(rt-refused-vulkan\)|panicked at|SIGSEGV|SIGABRT|ASSERTION FAILED' "$adir/qemu.log" 2>/dev/null \
    | grep -av 'degradation counts:' > "$adir/errors-arm.txt" || true
  local arm_vk_err
  arm_vk_err=$(wc -l < "$adir/errors-arm.txt" 2>/dev/null | tr -d ' \r\n' || echo 0)

  say "  [$arm] startup/errors: open_sec=${open_sec}s sck_starts=$sck_starts raw_frames=$raw_frames arm_vk_err=$arm_vk_err"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%sx%s+%s+%s\t%s\t%s\n' \
    "$arm" "$tier" "$maxpx_val" "$qemu_tag" "$ph" "$hh" "$open_sec" "$sck_starts" "$raw_frames" "$rt_nsws" \
    "$tw" "$th" "$tx" "$ty" "$arm_vk_err" "$disp_line" >> "$MODE_TSV"

  stop_arm
}

OVERALL_RC=0
for arm in $ARMS; do
  if ! run_arm "$arm"; then
    say "ARM $arm FAILED"
    OVERALL_RC=1
  fi
done

# --- Render clean summary report.txt ---
python3 - "$METRICS_TSV" "$VISUAL_TSV" "$MODE_TSV" "$BASE_QEMU" "$NEW_QEMU" "$INLINE_RA" "$OUT/report.txt" <<'PY'
import csv, sys

mpath, vpath, modpath, base_q, new_q, inline_ra, rpath = sys.argv[1:]
mrows = list(csv.DictReader(open(mpath), delimiter="\t"))
vrows = list(csv.DictReader(open(vpath), delimiter="\t"))
modrows = list(csv.DictReader(open(modpath), delimiter="\t"))
mod_by_arm = {r["arm"]: r for r in modrows}

lines = []
lines.append("ab-passhoist-halfhold summary (Track 4 PR 4.3 + PR 4.4)")
lines.append(f"Baseline QEMU: {base_q}")
lines.append(f"Track 4  QEMU: {new_q}")
lines.append(
    f"Display: HEADLESS-1 5120x2880@120 scale 2 | 1440p (maxpx=auto) + 3K (maxpx=3072) | "
    f"CORONA_PROBE=0 | M2V_MULTIMIP_FEEDBACK_LOOP=1 | M2V_INLINE_RENDER_AREA={inline_ra}"
)
lines.append(
    "Fixed nocopy=fast env: M2V_NO_FEEDBACK_LOOP=1 M2V_SUBMIT_DEEP=1 M2V_LOCAL_READ=1 "
    "REIMS_RING_ASYNC_FENCE=1 REIMS_RING_TILED_MOD=1 REIMS_ANSWER_EARLY=late REIMS_RING_SLOTS=8"
)
lines.append("")

lines.append("== Arm Configuration, Startup & Session Errors ==")
mhdr = (
    f"{'arm':<15} {'tier':<4} {'mxpx':<4} {'ph':>2} {'hh':>2} {'open_s':>6} "
    f"{'sck':>3} {'rawf':>4} {'vkerr':>5} {'tile':<16} qemu_tag"
)
lines.append(mhdr)
lines.append("-" * len(mhdr))
for r in modrows:
    lines.append(
        f"{r['arm']:<15} {r['tier']:<4} {r['maxpx']:<4} {r['pass_hoist']:>2} {r['half_hold']:>2} "
        f"{float(r['open_sec']):>6.2f} {int(r['sck_starts']):>3d} {int(r['raw_frames']):>4d} "
        f"{int(r['arm_vk_err']):>5d} {r['tile_geom']:<16} {r['qemu_tag']}"
    )

lines.append("")
lines.append("== Performance, Frame Gaps, Shadow Copies, Pass Hoist & Errors ==")
hdr = (
    f"{'arm':<15} {'page':<6} | "
    f"{'fps':>5} {'g_p90':>5} {'g_max':>5} {'pres/s':>6} {'shows':>6} {'sh/pr':>5} {'i_p50':>5} {'i_p99':>6} "
    f"{'gpu50':>5} {'gpu99':>5} {'busy':>4} {'frc':>3} {'drp':>5} | "
    f"{'rcp':>5} {'loop':>5} {'inp':>5} {'int':>5} {'bar':>5} {'sc_u':>4} | "
    f"{'hoist':>5} {'merge':>5} | {'cfill':>5} {'cskip':>5} | {'oom':>3} {'cbf':>3} {'vke':>3}"
)
lines.append(hdr)
lines.append("-" * len(hdr))
for r in mrows:
    lines.append(
        f"{r['arm']:<15} {r['page']:<6} | "
        f"{float(r['page_fps']):>5.1f} {float(r['gap_p90_ms']):>5.0f} {float(r['gap_worst_ms']):>5.0f} "
        f"{float(r['presents_fps']):>6.1f} {float(r['shows_fps']):>6.1f} {float(r['shows_pres']):>4.2f}x "
        f"{float(r['intv_p50_ms']):>5.1f} {float(r['intv_p99_ms']):>6.1f} "
        f"{float(r['gpu_p50_ms']):>5.1f} {float(r['gpu_p99_ms']):>5.1f} "
        f"{int(r['gpu_busy_pct']):>3d}% {int(r['forced']):>3d} {r['drops']:>5} | "
        f"{int(r['rcp']):>5d} {int(r['loop_rd']):>5d} {int(r['inp_rd']):>5d} "
        f"{int(r['int']):>5d} {int(r['bar']):>5d} {int(r['sc_unp']):>4d} | "
        f"{int(r['p_hoist']):>5d} {int(r['p_merge']):>5d} | "
        f"{int(r['fills_cv']):>5d} {int(r['cursor_skip']):>5d} | "
        f"{int(r['oom']):>3d} {int(r['cb_fail']):>3d} {int(r['vk_err']):>3d}"
    )

lines.append("")
lines.append("== Scroll Deltas vs Tier Baseline ==")
by_key = {(r["arm"], r["page"]): r for r in mrows}
dhdr = f"{'arm':<15} {'d_fps':>7} {'d_pres':>7} {'d_shows':>8} {'sh/pr':>6} {'cfill':>6} {'d_gmax':>7} {'d_ip99':>8} {'d_gpu50':>8} {'d_rcp':>7} {'hoist':>6} {'merge':>6} {'errs':>5}"
lines.append(dhdr)
lines.append("-" * len(dhdr))
for tier in ("1440", "3k"):
    base = by_key.get((f"{tier}_baseline", "scroll"))
    if not base:
        continue
    for variant in ("passhoist", "halfhold", "combined"):
        cur = by_key.get((f"{tier}_{variant}", "scroll"))
        if not cur:
            continue
        dfps = float(cur["page_fps"]) - float(base["page_fps"])
        dpres = float(cur["presents_fps"]) - float(base["presents_fps"])
        dsh = float(cur["shows_fps"]) - float(base["shows_fps"])
        dgmax = float(cur["gap_worst_ms"]) - float(base["gap_worst_ms"])
        dip99 = float(cur["intv_p99_ms"]) - float(base["intv_p99_ms"])
        dgpu = float(cur["gpu_p50_ms"]) - float(base["gpu_p50_ms"])
        drcp = int(cur["rcp"]) - int(base["rcp"])
        errs = int(cur["oom"]) + int(cur["cb_fail"]) + int(cur["vk_err"])
        lines.append(
            f"{tier + '_' + variant:<15} {dfps:>+7.1f} {dpres:>+7.1f} {dsh:>+8.1f} "
            f"{float(cur['shows_pres']):>5.2f}x {int(cur['fills_cv']):>6d} {dgmax:>+7.0f} "
            f"{dip99:>+8.1f} {dgpu:>+8.1f} {drcp:>+7d} "
            f"{int(cur['p_hoist']):>6d} {int(cur['p_merge']):>6d} {errs:>5d}"
        )

lines.append("")
lines.append("== Visual Verification (scroll -> full) ==")
vhdr = f"{'arm':<15} {'status':<6} {'dims':<10} {'scr_mean':>8} {'scr_var':>8} {'ful_mean':>8} {'ful_var':>8} {'diff%':>6}  shots"
lines.append(vhdr)
lines.append("-" * len(vhdr))
for v in vrows:
    lines.append(
        f"{v['arm']:<15} {v['status']:<6} {v['dims']:<10} "
        f"{float(v['scroll_mean']):>8.1f} {float(v['scroll_var']):>8.1f} "
        f"{float(v['full_mean']):>8.1f} {float(v['full_var']):>8.1f} {float(v['diff_pct']):>6.1f}  "
        f"{v['scroll_shot']} , {v['full_shot']}"
    )

text = "\n".join(lines) + "\n"
open(rpath, "w").write(text)
print(text, end="")
PY

if grep -q $'\tFAIL\t' "$VISUAL_TSV"; then
  say "VISUAL CHECK FAILED for one or more arms (see $OUT/report.txt)"
  OVERALL_RC=1
fi

say "Done. Report written to $OUT/report.txt (exit=$OVERALL_RC)"
exit "$OVERALL_RC"
