#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# ab-track5-mrt.sh [--dry-run] [--mode 1440p|3k] [OUTDIR|TAG]:
# Reusable 2-arm A/B benchmark for Track 5 exact-size small-pass MRT batching
# on HEADLESS-1:
#
#   baseline : Track 5 clean MRT QEMU binary, promoted Track 4 defaults
#              (M2V_SMALL_PASS_MRT=0 REIMS_SMALL_PASS_MRT=0)
#   mrt      : + M2V_SMALL_PASS_MRT=1 REIMS_SMALL_PASS_MRT=1
#
# Display modes:
#   --mode 1440p (default) : HL_MODE=5120x2880@120 HL_SCALE=2 (guest 2560x1470@1, PNG 5120x2880)
#   --mode 3k              : HL_MODE=2880x1800@120 HL_SCALE=2 (guest 1440x930@2,  PNG 2880x1800)
#
# Fixed promoted Track 4 nocopy=fast env across both arms:
#   M2V_NO_FEEDBACK_LOOP=1 M2V_MULTIMIP_FEEDBACK_LOOP=1 M2V_INLINE_RENDER_AREA=0
#   M2V_SUBMIT_DEEP=1 M2V_LOCAL_READ=1 M2V_HALF_HOLD_EXT=1 REIMS_PASS_HOIST=1
#   REIMS_RING_ASYNC_FENCE=1 REIMS_RING_TILED_MOD=1 REIMS_ANSWER_EARLY=late REIMS_RING_SLOTS=8
#
# Bimodal regime mitigation & guard:
#   1. Gracefully quits auto-restored background GUI apps (Autodesk Fusion, Gemini) via
#      NSRunningApplication.terminate(), dismisses any crash reporter modal dialog, and activates
#      Safari.
#   2. Runs a 3s full.html regime probe right after the sidebar check to log delta_loop and
#      delta_shipw up front (optional retry if REGIME_RETRIES > 0; default 0 = 1 boot per arm).
#   3. Flags REGIME=SLOW in report.txt if probe or full.html loop > 50 or sh_ipw > 0.
#
# Safety invariants:
#   - Strictly HEADLESS-1 only (never touches user display or speakers).
#   - Never touches ~/.local/opt/reims (refuses if QEMU resolves there).
#   - Requires >= 9000 MiB available RAM and no active corona/QEMU session.
#   - Use --dry-run to validate paths, RAM, symbols, mode geometry, and arm matrix without booting.
set -u

usage() {
  cat <<'EOF'
Usage: ab-track5-mrt.sh [--dry-run] [--mode 1440p|3k] [OUTDIR|TAG]

Options:
  --mode 1440p|3k       Display mode (default: 1440p)
                          1440p : HL_MODE=5120x2880@120 HL_SCALE=2
                          3k    : HL_MODE=2880x1800@120 HL_SCALE=2
  --dry-run, -n         Validate preflight, symbols, and matrix without booting a VM
  --help, -h            Show this help

Environment overrides:
  ARMS                  Space-separated arms (default: "baseline mrt")
                        Valid: baseline mrt
  REGIME_RETRIES        Max retries per arm if early REGIME=SLOW probe trips (default: 0)
  CORONA_ROOT           Worktree with scripts/corona (default: script's repo root)
  CORONA_TRACK5_QEMU    Track 5 QEMU binary (default: ~/.local/share/corona-reims-fps-out/qemu-path-track5.txt)
  OUT                   Output directory or tag under ~/.local/share/corona-reims-fps-out
EOF
}

DRY_RUN=0
MODE="1440p"
POS_OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY_RUN=1 ;;
    --mode)
      shift
      if [ $# -eq 0 ]; then
        echo "REFUSING: --mode requires an argument (1440p or 3k)" >&2
        exit 2
      fi
      MODE="$1"
      ;;
    --mode=*)
      MODE="${1#--mode=}"
      ;;
    --help|-h) usage; exit 0 ;;
    -*)
      echo "REFUSING: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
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

case "$MODE" in
  1440p)
    HL_MODE="5120x2880@120"
    HL_SCALE="2"
    EXP_W=5120
    EXP_H=2880
    INJ_W=2560
    INJ_H=1440
    MODE_DESC="1440p (5120x2880@120 scale 2)"
    ;;
  3k)
    HL_MODE="2880x1800@120"
    HL_SCALE="2"
    EXP_W=2880
    EXP_H=1800
    INJ_W=1440
    INJ_H=900
    MODE_DESC="3k (2880x1800@120 scale 2)"
    ;;
  *)
    echo "REFUSING: unknown --mode '$MODE' (valid: 1440p, 3k)" >&2
    exit 2
    ;;
esac

B="$HOME/.local/share/corona-reims-fps-out"
SCRIPT_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
ROOT="${CORONA_ROOT:-$SCRIPT_ROOT}"

DEFAULT_OUT="$B/ab-track5-mrt-${MODE}-$(date +%Y%m%d-%H%M%S)"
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

QEMU_PTR="$B/qemu-path-track5.txt"
TRACK5_QEMU="${CORONA_TRACK5_QEMU:-$(cat "$QEMU_PTR" 2>/dev/null || true)}"
REGIME_RETRIES="${REGIME_RETRIES:-0}"
ARMS="${ARMS:-baseline mrt}"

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
      M2V_PER_MIP_READ M2V_TILE_IMAGE_NO_LOOP M2V_SUBMIT_DEEP \
      M2V_SMALL_PASS_MRT REIMS_SMALL_PASS_MRT \
      M2V_LOCAL_READ M2V_HALF_HOLD_EXT REIMS_PASS_HOIST \
      REIMS_RING_ASYNC_FENCE REIMS_RING_TILED_MOD REIMS_ANSWER_EARLY REIMS_RING_SLOTS

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" ssh "$@"; }
gscp() { CORONA_SSH_PORT=2223 "$ROOT/scripts/guest.sh" scp "$@"; }
now_ms() { date +%s%3N; }

arm_config() {
  # Prints: m2v_small_mrt reims_small_mrt
  case "$1" in
    baseline) echo "0 0" ;;
    mrt)      echo "1 1" ;;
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

# Validate requested arms and REGIME_RETRIES up front.
case "$REGIME_RETRIES" in
  ''|*[!0-9]*)
    say "REFUSING: REGIME_RETRIES must be a non-negative integer (got '$REGIME_RETRIES')"
    exit 2
    ;;
esac
for arm in $ARMS; do
  if ! arm_config "$arm" >/dev/null; then
    say "REFUSING: unknown arm '$arm' (valid: baseline mrt)"
    exit 2
  fi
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
[ -x "$ROOT/scripts/guest.sh" ] || check_fail "missing executable $ROOT/scripts/guest.sh"
[ -x "$ROOT/window/test/nocopy-hl.sh" ] || check_fail "missing executable $ROOT/window/test/nocopy-hl.sh"
[ -f "$ROOT/window/test/fps/repserver.py" ] || check_fail "missing $ROOT/window/test/fps/repserver.py"
[ -x "$ROOT/window/host/corona-win" ] && [ -x "$INJ" ] || check_fail "missing $ROOT/window/host/{corona-win,inject}"
[ -x "$ROOT/window/agent/out/winstream" ] || check_fail "missing $ROOT/window/agent/out/winstream"

opt_reims_status="PASS"
if is_under_opt_reims "$TRACK5_QEMU"; then
  check_fail "TRACK5_QEMU resolves under $OPT_REIMS ($TRACK5_QEMU)"
  opt_reims_status="FAIL"
fi

REQ_SYMS="M2V_SMALL_PASS_MRT REIMS_SMALL_PASS_MRT rt-mrt-passes-batched passes-mrt-batched REIMS_PASS_HOIST M2V_HALF_HOLD_EXT M2V_MULTIMIP_FEEDBACK_LOOP M2V_SUBMIT_DEEP M2V_LOCAL_READ REIMS_ANSWER_EARLY"
qemu_status="MISSING"
if [ -n "$TRACK5_QEMU" ] && [ -x "$TRACK5_QEMU" ]; then
  found_syms=$(strings "$TRACK5_QEMU" 2>/dev/null | grep -oE '(M2V_SMALL_PASS_MRT|REIMS_SMALL_PASS_MRT|rt-mrt-passes-batched|passes-mrt-batched|REIMS_PASS_HOIST|M2V_HALF_HOLD_EXT|M2V_MULTIMIP_FEEDBACK_LOOP|M2V_SUBMIT_DEEP|M2V_LOCAL_READ|REIMS_ANSWER_EARLY)' | sort -u || true)
  missing_syms=()
  for sym in $REQ_SYMS; do
    printf '%s\n' "$found_syms" | grep -qx "$sym" || missing_syms+=("$sym")
  done
  if [ "${#missing_syms[@]}" -gt 0 ]; then
    check_fail "TRACK5_QEMU lacks required symbols: ${missing_syms[*]} ($TRACK5_QEMU)"
    qemu_status="MISSING_SYMS(${missing_syms[*]})"
  else
    qemu_status="OK (all 10 Track 5 MRT + Track 4 symbols verified)"
  fi
else
  check_fail "missing or non-executable TRACK5_QEMU: ${TRACK5_QEMU:-<unset>} (populate $QEMU_PTR or set CORONA_TRACK5_QEMU)"
fi

if [ "$DRY_RUN" = 1 ]; then
  say "=== DRY RUN (no VM booted, no Hyprland touched, no files written) ==="
  say "ROOT=$ROOT"
  say "OUT=$OUT"
  say "MODE=$MODE ($MODE_DESC | HL_MODE=$HL_MODE HL_SCALE=$HL_SCALE | exp=${EXP_W}x${EXP_H} inj=${INJ_W}x${INJ_H})"
  say "RAM=${avail:-0} MiB (need >= 9000 MiB) | PCORES=${PCORES:-symmetric}"
  say "OPT_REIMS guard ($OPT_REIMS): $opt_reims_status"
  say "TRACK5_QEMU [$qemu_status]: ${TRACK5_QEMU:-<unset>}"
  say "Fixed env: CORONA_PROBE=0 M2V_NO_FEEDBACK_LOOP=1 M2V_MULTIMIP_FEEDBACK_LOOP=1 M2V_INLINE_RENDER_AREA=0 M2V_SUBMIT_DEEP=1 M2V_LOCAL_READ=1 M2V_HALF_HOLD_EXT=1 REIMS_PASS_HOIST=1 REIMS_RING_ASYNC_FENCE=1 REIMS_RING_TILED_MOD=1 REIMS_ANSWER_EARLY=late REIMS_RING_SLOTS=8"
  say "Regime guard: graceful NSRunningApplication.terminate() for Fusion/Gemini + dismiss crash dialogs; 3s full.html probe retry (max $REGIME_RETRIES) if delta_loop > 50 or delta_shipw > 0"
  say "Arm matrix ($ARMS):"
  for arm in $ARMS; do
    read -r mm rm < <(arm_config "$arm")
    printf '  %-10s M2V_SMALL_PASS_MRT=%s REIMS_SMALL_PASS_MRT=%s (%s)\n' \
      "$arm" "$mm" "$rm" "${TRACK5_QEMU:-<missing>}"
  done
  if [ "$preflight_fail" != 0 ]; then
    say "DRY RUN FAILED (see REFUSING lines above)"
    exit 1
  fi
  say "DRY RUN PASSED"
  exit 0
fi

[ "$preflight_fail" = 0 ] || exit 1

export CORONA_MIN_MB=${CORONA_MIN_MB:-8000}
export CORONA_PROBE=0

mkdir -p "$OUT"
exec > >(tee -a "$OUT/run.log") 2>&1

say "ab-track5-mrt | mode=$MODE_DESC HEADLESS-1 | ARMS=[$ARMS] | REGIME_RETRIES=$REGIME_RETRIES | OUT=$OUT"
say "ROOT=$ROOT | PCORES=${PCORES:-symmetric} | avail=${avail}MiB | CORONA_MIN_MB=$CORONA_MIN_MB"
say "TRACK5_QEMU=$TRACK5_QEMU"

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
  local max_tries=50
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

extract_count_key() {
  local file="$1" key="$2"
  python3 - "$file" "$key" <<'PY'
import re, sys
txt = open(sys.argv[1], errors="replace").read() if len(sys.argv) > 1 else ""
key = sys.argv[2]
m = re.search(r"degradation counts:\s*(.*)$", txt, re.M)
if not m:
    print(0)
    sys.exit(0)
for part in m.group(1).split(","):
    part = part.strip()
    kv = part.rsplit(" ", 1)
    if len(kv) == 2 and kv[0].strip() == key and kv[1].isdigit():
        print(int(kv[1]))
        sys.exit(0)
print(0)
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
      gssh "osascript -l JavaScript -e '
        ObjC.import(\"AppKit\");
        var apps = \$.NSWorkspace.sharedWorkspace.runningApplications;
        var out = [];
        for (var i = 0; i < apps.count; i++) {
          var a = apps.objectAtIndex(i);
          if (a.activationPolicy <= 1) {
            out.push(a.processIdentifier + \" pol=\" + a.activationPolicy + \" hid=\" + (a.hidden ? 1 : 0) + \" act=\" + (a.active ? 1 : 0) + \" \" + (ObjC.unwrap(a.localizedName) || \"?\") + \" (\" + (ObjC.unwrap(a.bundleIdentifier) || \"?\") + \")\");
          }
        }
        out.join(\"\\n\");
      '" 2>&1 || true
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

mrt_rt = delta_any("rt-mrt-passes-batched")
mrt_rm = delta_any("passes-mrt-batched")
r_bfd = delta_any("rt-renderings-before-first-draw")
rcp = delta_any("rt-read-copies", "rt-attachment-read-copies")
loop_rd = delta_any("rt-attachment-loop-reads")
inp_rd = delta_any("rt-attachment-in-place-reads")
int_n = delta_any("rt-rendering-interrupts")
bar = delta_any("rt-pass-barriers", "rt-in-pass-barriers")
p_hoist = delta_any("passes-hoisted")
p_merge = delta_any("passes-merged")
wb = delta_any("rt-shape-written-back")
sh_ipw = delta_any("rt-shape-in-place-writes")
shows_pres = (shows_avg / presents) if presents > 0.0 else 0.0
oom = delta_any("rt-refused-vulkan")
cb_fail = delta_prefix("command-buffers-failed-")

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

regime_note = ""
if page == "full" and (loop_rd > 50 or sh_ipw > 0):
    regime_note = f" *** REGIME=SLOW (full loop={loop_rd} sh_ipw={sh_ipw}) ***"

print(
    f"  [{arm}/{page}] fps={page_fps:.1f} gap(p90={gap_p90:.0f}ms worst={gap_worst:.0f}ms) "
    f"pres={presents:.1f}/s shows={shows_avg:.1f}/s ({shows_pres:.2f}x) intv(p50={ip50:.1f}ms p99={ip99:.1f}ms) "
    f"gpu(p50={gp50:.1f}ms p99={gp99:.1f}ms busy={busy}%) frc={forced_n} drp={drops_w}/{drops_a} | "
    f"mrt(rt={mrt_rt} rm={mrt_rm}) r_bfd={r_bfd} | "
    f"hoist={p_hoist} merge={p_merge} loop={loop_rd} inp={inp_rd} bar={bar} sh_ipw={sh_ipw} wb={wb} | "
    f"oom={oom} cbfail={cb_fail} vkerr={vk_err}{regime_note}"
)

with open(tsv, "a") as out:
    out.write(
        f"{arm}\t{page}\t{page_fps:.1f}\t{gap_p90:.1f}\t{gap_worst:.1f}\t"
        f"{presents:.2f}\t{shows_avg:.2f}\t{ip50:.2f}\t{ip99:.2f}\t"
        f"{gp50:.2f}\t{gp99:.2f}\t{busy}\t{forced_n}\t{drops_w}/{drops_a}\t"
        f"{mrt_rt}\t{mrt_rm}\t{r_bfd}\t{rcp}\t{loop_rd}\t{inp_rd}\t{int_n}\t{bar}\t"
        f"{p_hoist}\t{p_merge}\t{sh_ipw}\t{wb}\t{oom}\t{cb_fail}\t{vk_err}\t{shows_pres:.2f}\n"
    )
PY
}

METRICS_TSV="$OUT/metrics.tsv"
VISUAL_TSV="$OUT/visual.tsv"
MODE_TSV="$OUT/modes.tsv"
printf 'arm\tpage\tpage_fps\tgap_p90_ms\tgap_worst_ms\tpresents_fps\tshows_fps\tintv_p50_ms\tintv_p99_ms\tgpu_p50_ms\tgpu_p99_ms\tgpu_busy_pct\tforced\tdrops\tmrt_rt\tmrt_rm\tr_bfd\trcp\tloop_rd\tinp_rd\tint\tbar\tp_hoist\tp_merge\tsh_ipw\twb\toom\tcb_fail\tvk_err\tshows_pres\n' > "$METRICS_TSV"
printf 'arm\tstatus\tdims\tscroll_mean\tscroll_var\tfull_mean\tfull_var\tdiff_pct\tscroll_shot\tfull_shot\n' > "$VISUAL_TSV"
printf 'arm\tm2v_mrt\treims_mrt\tattempt\tprobe_loop\tprobe_shipw\tqemu_tag\topen_sec\tsck_starts\traw_frames\trt_nsws\ttile_geom\tarm_vk_err\tdisplay_line\n' > "$MODE_TSV"

run_arm_once() {
  local arm="$1" attempt="$2" max_attempts="$3"
  local mm rm qemu_tag
  read -r mm rm < <(arm_config "$arm")
  qemu_tag=$(basename "$(dirname "$(dirname "$TRACK5_QEMU")")")

  local adir="$OUT/$arm"
  if [ "$attempt" -gt 1 ]; then
    rm -rf "$adir"
  fi
  mkdir -p "$adir/pids"
  CUR_PIDS="$adir/pids"

  say "========================================================================"
  say "=== ARM: $arm (mode=$MODE | attempt $attempt/$max_attempts | M2V_MRT=$mm REIMS_MRT=$rm qemu=$qemu_tag) ==="
  say "========================================================================"

  (cd "$ROOT" && HL_MODE="$HL_MODE" HL_SCALE="$HL_SCALE" window/test/nocopy-hl.sh start) || {
    say "FAILED: nocopy-hl.sh start for $arm ($HL_MODE scale $HL_SCALE)"
    stop_arm
    return 1
  }
  # shellcheck disable=SC1090
  . ~/.cache/corona-nocopy/env
  export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
  export INJECT_W="$INJ_W" INJECT_H="$INJ_H"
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
      CORONA_NOCOPY_QEMU="$TRACK5_QEMU" \
      M2V_NO_FEEDBACK_LOOP=1 \
      M2V_MULTIMIP_FEEDBACK_LOOP=1 \
      M2V_INLINE_RENDER_AREA=0 \
      M2V_SUBMIT_DEEP=1 \
      M2V_SMALL_PASS_MRT="$mm" \
      REIMS_SMALL_PASS_MRT="$rm" \
      M2V_LOCAL_READ=1 \
      M2V_HALF_HOLD_EXT=1 \
      REIMS_PASS_HOIST=1 \
      REIMS_RING_ASYNC_FENCE=1 \
      REIMS_RING_TILED_MOD=1 \
      REIMS_ANSWER_EARLY=late \
      REIMS_RING_SLOTS=8 \
      ./scripts/corona open Safari nocopy=fast --stats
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

  # Gracefully quit auto-restored background GUI apps (Fusion / Gemini) via
  # NSRunningApplication.terminate() (avoiding SIGTERM crash dialogs),
  # force-close any pre-existing crash reporter modal dialog, and activate Safari.
  gssh "osascript -l JavaScript -e '
    ObjC.import(\"AppKit\");
    var apps = \$.NSWorkspace.sharedWorkspace.runningApplications;
    for (var i = 0; i < apps.count; i++) {
      var a = apps.objectAtIndex(i);
      var name = ObjC.unwrap(a.localizedName) || \"\";
      var bid = ObjC.unwrap(a.bundleIdentifier) || \"\";
      if (/(Autodesk Fusion|Fusion 360|Gemini)/i.test(name) || /com\\.autodesk\\.mas\\.fusion|gemini/i.test(bid)) {
        a.terminate;
      }
      if (/(Fusion Error Report|Problem Reporter|CrashReporter|CER)/i.test(name) || /cer|crashreporter|ProblemReporter/i.test(bid)) {
        a.forceTerminate;
      }
    }
  '" >/dev/null 2>&1 || true
  sleep 2.0
  # Second pass: dismiss any crash reporter dialog that appeared and bring Safari to front.
  gssh "osascript -l JavaScript -e '
    ObjC.import(\"AppKit\");
    var apps = \$.NSWorkspace.sharedWorkspace.runningApplications;
    for (var i = 0; i < apps.count; i++) {
      var a = apps.objectAtIndex(i);
      var name = ObjC.unwrap(a.localizedName) || \"\";
      var bid = ObjC.unwrap(a.bundleIdentifier) || \"\";
      if (/(Fusion Error Report|Problem Reporter|CrashReporter|CER)/i.test(name) || /cer|crashreporter|ProblemReporter/i.test(bid)) {
        a.forceTerminate;
      }
      if (bid === \"com.apple.Safari\") {
        a.activateWithOptions(3);
      }
    }
  '; pkill -f 'Fusion Error Report|senddmp|Problem Reporter' >/dev/null 2>&1 || true" >/dev/null 2>&1 || true
  sleep 0.5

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
    say "  qemu env: $(grep -E '^(M2V_(NO_FEEDBACK_LOOP|MULTIMIP_FEEDBACK_LOOP|INLINE_RENDER_AREA|HALF_HOLD_EXT|SUBMIT_DEEP|SMALL_PASS_MRT|LOCAL_READ)|REIMS_(PASS_HOIST|SMALL_PASS_MRT|RING_ASYNC_FENCE|RING_TILED_MOD|ANSWER_EARLY|RING_SLOTS))=' "$adir/qemu-env.txt" | tr '\n' ' ')"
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
    sb=$(check_png_stats sidebar_strip "$adir/shot-sidebar-check.png" "$tx" "$ty" "$HL_SCALE" 2>/dev/null || echo "open=0")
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

  # --- Early 3s full.html regime probe (NORMAL has loop <= 50 and sh_ipw == 0) ---
  local p_loop0 p_loop1 p_shipw0 p_shipw1 probe_loop probe_shipw
  qmp_write_counts; sleep 0.25
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-probe-start.txt" || true
  sleep 3.0
  qmp_write_counts; sleep 0.25
  grep -a "degradation counts:" "$QL" 2>/dev/null | tail -n 1 > "$adir/counts-probe-end.txt" || true
  p_loop0=$(extract_count_key "$adir/counts-probe-start.txt" "rt-attachment-loop-reads")
  p_loop1=$(extract_count_key "$adir/counts-probe-end.txt" "rt-attachment-loop-reads")
  p_shipw0=$(extract_count_key "$adir/counts-probe-start.txt" "rt-shape-in-place-writes")
  p_shipw1=$(extract_count_key "$adir/counts-probe-end.txt" "rt-shape-in-place-writes")
  probe_loop=$((p_loop1 - p_loop0))
  [ "$probe_loop" -ge 0 ] || probe_loop=0
  probe_shipw=$((p_shipw1 - p_shipw0))
  [ "$probe_shipw" -ge 0 ] || probe_shipw=0
  say "  [$arm] 3s full.html regime probe: delta_loop=$probe_loop delta_shipw=$probe_shipw (NORMAL requires loop <= 50 and shipw == 0)"
  if { [ "$probe_loop" -gt 50 ] || [ "$probe_shipw" -gt 0 ]; } && [ "$attempt" -lt "$max_attempts" ]; then
    say "  [$arm] EARLY REGIME=SLOW GUARD TRIPPED (probe_loop=$probe_loop probe_shipw=$probe_shipw) — stopping and retrying arm cleanly"
    stop_arm
    return 42
  fi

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
    vrow=$(check_png_stats pair "$shot_scroll" "$shot_full" "$EXP_W" "$EXP_H" 2>/dev/null || printf 'FAIL\t0x0\t0\t0\t0\t0\t0')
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

  say "  [$arm] startup/errors: attempt=$attempt probe_loop=$probe_loop probe_shipw=$probe_shipw open_sec=${open_sec}s sck_starts=$sck_starts raw_frames=$raw_frames arm_vk_err=$arm_vk_err"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%sx%s+%s+%s\t%s\t%s\n' \
    "$arm" "$mm" "$rm" "$attempt" "$probe_loop" "$probe_shipw" "$qemu_tag" "$open_sec" "$sck_starts" "$raw_frames" "$rt_nsws" \
    "$tw" "$th" "$tx" "$ty" "$arm_vk_err" "$disp_line" >> "$MODE_TSV"

  stop_arm
  return 0
}

run_arm() {
  local arm="$1"
  local max_attempts=$((REGIME_RETRIES + 1))
  local attempt=1
  while [ "$attempt" -le "$max_attempts" ]; do
    run_arm_once "$arm" "$attempt" "$max_attempts"
    local rc=$?
    if [ "$rc" = 0 ]; then
      return 0
    elif [ "$rc" = 42 ]; then
      attempt=$((attempt + 1))
      continue
    else
      return "$rc"
    fi
  done
  return 1
}

OVERALL_RC=0
for arm in $ARMS; do
  if ! run_arm "$arm"; then
    say "ARM $arm FAILED"
    OVERALL_RC=1
  fi
done

# --- Render clean summary report.txt ---
python3 - "$METRICS_TSV" "$VISUAL_TSV" "$MODE_TSV" "$TRACK5_QEMU" "$MODE_DESC" "$OUT/report.txt" <<'PY'
import csv, sys

mpath, vpath, modpath, qemu_bin, mode_desc, rpath = sys.argv[1:]
mrows = list(csv.DictReader(open(mpath), delimiter="\t"))
vrows = list(csv.DictReader(open(vpath), delimiter="\t"))
modrows = list(csv.DictReader(open(modpath), delimiter="\t"))

by_key = {(r["arm"], r["page"]): r for r in mrows}
by_mod = {r["arm"]: r for r in modrows}

def arm_regime(arm):
    full = by_key.get((arm, "full"))
    mod = by_mod.get(arm)
    if not full:
        return "REGIME=UNKNOWN"
    probe_loop = int(mod["probe_loop"]) if mod else 0
    probe_shipw = int(mod["probe_shipw"]) if mod else 0
    if int(full["loop_rd"]) > 50 or int(full["sh_ipw"]) > 0 or probe_loop > 50 or probe_shipw > 0:
        return "REGIME=SLOW"
    return "REGIME=NORMAL"

lines = []
lines.append("ab-track5-mrt summary (Track 5 exact-size small-pass MRT batching)")
lines.append(f"Track 5 QEMU: {qemu_bin}")
lines.append(f"Display: HEADLESS-1 {mode_desc} | CORONA_PROBE=0")
lines.append(
    "Fixed Track 4 defaults: M2V_NO_FEEDBACK_LOOP=1 M2V_MULTIMIP_FEEDBACK_LOOP=1 M2V_INLINE_RENDER_AREA=0 "
    "M2V_SUBMIT_DEEP=1 M2V_LOCAL_READ=1 M2V_HALF_HOLD_EXT=1 REIMS_PASS_HOIST=1 "
    "REIMS_RING_ASYNC_FENCE=1 REIMS_RING_TILED_MOD=1 REIMS_ANSWER_EARLY=late REIMS_RING_SLOTS=8"
)
lines.append("Regime check: REGIME=SLOW if 3s full.html probe or full.html loop > 50 or rt-shape-in-place-writes > 0")
lines.append("")

lines.append("== Arm Configuration, Regime, Startup & Session Errors ==")
mhdr = f"{'arm':<10} {'mm':>2} {'rm':>2} {'try':>3} {'ploop':>5} {'pship':>5} {'regime':<14} {'open_s':>6} {'sck':>3} {'rawf':>4} {'vkerr':>5} {'tile':<16} qemu_tag"
lines.append(mhdr)
lines.append("-" * len(mhdr))
for r in modrows:
    reg = arm_regime(r["arm"])
    lines.append(
        f"{r['arm']:<10} {int(r['m2v_mrt']):>2d} {int(r['reims_mrt']):>2d} "
        f"{int(r['attempt']):>3d} {int(r['probe_loop']):>5d} {int(r['probe_shipw']):>5d} {reg:<14} "
        f"{float(r['open_sec']):>6.2f} {int(r['sck_starts']):>3d} {int(r['raw_frames']):>4d} "
        f"{int(r['arm_vk_err']):>5d} {r['tile_geom']:<16} {r['qemu_tag']}"
    )

lines.append("")
lines.append("== Performance, Exact-Size MRT Batching & Errors ==")
hdr = (
    f"{'arm':<10} {'page':<6} | "
    f"{'fps':>5} {'g_p90':>5} {'g_max':>5} {'pres/s':>6} {'shows':>6} {'sh/pr':>5} {'i_p50':>5} {'i_p99':>6} "
    f"{'gpu50':>5} {'gpu99':>5} {'busy':>4} {'frc':>3} {'drp':>5} | "
    f"{'mrt_rt':>6} {'mrt_rm':>6} {'r_bfd':>5} | "
    f"{'hoist':>5} {'merge':>5} {'loop':>5} {'inp':>5} {'shipw':>5} {'wb':>4} | {'oom':>3} {'cbf':>3} {'vke':>3}"
)
lines.append(hdr)
lines.append("-" * len(hdr))
for r in mrows:
    lines.append(
        f"{r['arm']:<10} {r['page']:<6} | "
        f"{float(r['page_fps']):>5.1f} {float(r['gap_p90_ms']):>5.0f} {float(r['gap_worst_ms']):>5.0f} "
        f"{float(r['presents_fps']):>6.1f} {float(r['shows_fps']):>6.1f} {float(r['shows_pres']):>4.2f}x "
        f"{float(r['intv_p50_ms']):>5.1f} {float(r['intv_p99_ms']):>6.1f} "
        f"{float(r['gpu_p50_ms']):>5.1f} {float(r['gpu_p99_ms']):>5.1f} "
        f"{int(r['gpu_busy_pct']):>3d}% {int(r['forced']):>3d} {r['drops']:>5} | "
        f"{int(r['mrt_rt']):>6d} {int(r['mrt_rm']):>6d} {int(r['r_bfd']):>5d} | "
        f"{int(r['p_hoist']):>5d} {int(r['p_merge']):>5d} {int(r['loop_rd']):>5d} {int(r['inp_rd']):>5d} "
        f"{int(r['sh_ipw']):>5d} {int(r['wb']):>4d} | "
        f"{int(r['oom']):>3d} {int(r['cb_fail']):>3d} {int(r['vk_err']):>3d}"
    )

lines.append("")
lines.append("== Deltas: mrt vs baseline (check regime column before interpreting!) ==")
dhdr = (
    f"{'arm':<10} {'page':<6} {'regime_cmp':<22} | "
    f"{'d_fps':>7} {'d_pres':>7} {'d_shows':>8} {'d_ip50':>7} {'d_ip99':>8} "
    f"{'d_gpu50':>8} {'d_busy':>7} | {'mrt_rt':>6} {'mrt_rm':>6} {'errs':>5}"
)
lines.append(dhdr)
lines.append("-" * len(dhdr))
base_reg = arm_regime("baseline").replace("REGIME=", "")
cur_reg = arm_regime("mrt").replace("REGIME=", "")
reg_cmp = f"{cur_reg} vs {base_reg}" + (" (!)" if cur_reg != base_reg or cur_reg == "SLOW" else "")
for page in ("scroll", "full"):
    base = by_key.get(("baseline", page))
    cur = by_key.get(("mrt", page))
    if not base or not cur:
        continue
    dfps = float(cur["page_fps"]) - float(base["page_fps"])
    dpres = float(cur["presents_fps"]) - float(base["presents_fps"])
    dsh = float(cur["shows_fps"]) - float(base["shows_fps"])
    dip50 = float(cur["intv_p50_ms"]) - float(base["intv_p50_ms"])
    dip99 = float(cur["intv_p99_ms"]) - float(base["intv_p99_ms"])
    dgpu50 = float(cur["gpu_p50_ms"]) - float(base["gpu_p50_ms"])
    dbusy = int(cur["gpu_busy_pct"]) - int(base["gpu_busy_pct"])
    errs = int(cur["oom"]) + int(cur["cb_fail"]) + int(cur["vk_err"])
    lines.append(
        f"{'mrt':<10} {page:<6} {reg_cmp:<22} | "
        f"{dfps:>+7.1f} {dpres:>+7.1f} {dsh:>+8.1f} {dip50:>+7.1f} {dip99:>+8.1f} "
        f"{dgpu50:>+8.1f} {dbusy:>+6d}% | {int(cur['mrt_rt']):>6d} {int(cur['mrt_rm']):>6d} {errs:>5d}"
    )

lines.append("")
lines.append("== Visual Verification (scroll -> full) ==")
vhdr = f"{'arm':<10} {'status':<6} {'dims':<10} {'scr_mean':>8} {'scr_var':>8} {'ful_mean':>8} {'ful_var':>8} {'diff%':>6}  shots"
lines.append(vhdr)
lines.append("-" * len(vhdr))
for v in vrows:
    lines.append(
        f"{v['arm']:<10} {v['status']:<6} {v['dims']:<10} "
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
