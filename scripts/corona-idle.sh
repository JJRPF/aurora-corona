#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# corona-idle.sh: configurable idle auto-pause / auto-stop watcher for Corona VMs.
# Reads idle_stop_min / idle_stop_minutes from ~/.config/corona/config.json (or
# $CORONA_CONFIG_FILE) when --minutes is omitted (default 20; 0 = disabled).
set -u

here=$(cd "$(dirname "$0")" && pwd)
CORONA_BIN_DEFAULT="$here/corona"
[ -x "$CORONA_BIN_DEFAULT" ] || CORONA_BIN_DEFAULT="corona"

MODE="once"
ACTION="stop"
MINUTES=""
STATE_DIR="${CORONA_STATE_DIR:-$HOME/.cache/corona}"
INTERVAL=30

say() {
  printf 'corona-idle: %s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
usage: corona idle [--once | --daemon] [--action stop|pause] [--minutes N] [--state-dir DIR] [--interval SEC] [-h|--help]

Watches `corona status --json` and pauses or stops the macOS VM after N minutes
with no active app tiles and Reims hidden (vm_state=running, mode=none).

Options:
  --once             Check once and exit (default).
  --daemon           Poll continuously every --interval seconds until SIGINT/SIGTERM.
  --action stop|pause
                     Action when idle threshold is reached (default: stop).
                     `pause` uses `reims-ctl pause <vm>` when supported, falling
                     back cleanly to `corona stop` if unsupported.
  --minutes N        Idle timeout in minutes (0 = disabled). Defaults to
                     CORONA_IDLE_STOP_MIN, then config.json idle_stop_min /
                     idle_stop_minutes, then 20.
  --state-dir DIR    State directory for idle-since marker (default: ~/.cache/corona).
  --interval SEC     Poll interval in seconds for --daemon (default: 30).
  -h, --help         Show this help text.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --once) MODE="once" ;;
    --daemon) MODE="daemon" ;;
    --action)
      shift
      [ $# -gt 0 ] || { say "missing argument for --action"; exit 2; }
      ACTION=$1
      ;;
    --action=*)
      ACTION=${1#--action=}
      ;;
    --minutes)
      shift
      [ $# -gt 0 ] || { say "missing argument for --minutes"; exit 2; }
      MINUTES=$1
      ;;
    --minutes=*)
      MINUTES=${1#--minutes=}
      ;;
    --state-dir)
      shift
      [ $# -gt 0 ] || { say "missing argument for --state-dir"; exit 2; }
      STATE_DIR=$1
      ;;
    --state-dir=*)
      STATE_DIR=${1#--state-dir=}
      ;;
    --interval)
      shift
      [ $# -gt 0 ] || { say "missing argument for --interval"; exit 2; }
      INTERVAL=$1
      ;;
    --interval=*)
      INTERVAL=${1#--interval=}
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      say "unknown option: $1"
      usage >&2
      exit 2
      ;;
  esac
  shift
done

case "$ACTION" in
  stop|pause) ;;
  *) say "invalid --action '$ACTION' (must be stop or pause)"; exit 2 ;;
esac

case "$INTERVAL" in
  ''|*[!0-9]*|0) say "invalid --interval '$INTERVAL' (must be positive integer)"; exit 2 ;;
esac

config_path() {
  if [ "${CORONA_CONFIG_FILE+x}" = "x" ]; then
    printf '%s\n' "$CORONA_CONFIG_FILE"
  elif [ -n "${XDG_CONFIG_HOME:-}" ]; then
    printf '%s\n' "$XDG_CONFIG_HOME/corona/config.json"
  else
    printf '%s\n' "$HOME/.config/corona/config.json"
  fi
}

read_idle_minutes_from_config() {
  local cfg
  cfg=$(config_path)
  [ -n "$cfg" ] && [ -f "$cfg" ] && [ -r "$cfg" ] || return 0
  python3 - "$cfg" 2>/dev/null <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        raw = f.read()
    if not raw.strip():
        sys.exit(0)
    d = json.loads(raw)
    if not isinstance(d, dict):
        sys.exit(0)
    val = d["idle_stop_min"] if "idle_stop_min" in d else d.get("idle_stop_minutes")
    if isinstance(val, (int, str)) and not isinstance(val, bool):
        s = str(val).strip()
        if s.isdigit():
            print(s)
except Exception:
    pass
PY
}

if [ -z "$MINUTES" ]; then
  if [ -n "${CORONA_IDLE_STOP_MIN:-}" ]; then
    MINUTES=$CORONA_IDLE_STOP_MIN
  else
    MINUTES=$(read_idle_minutes_from_config)
  fi
fi
[ -n "$MINUTES" ] || MINUTES=20

case "$MINUTES" in
  ''|*[!0-9]*) say "invalid --minutes '$MINUTES' (must be non-negative integer)"; exit 2 ;;
esac

if [ "$MINUTES" -eq 0 ]; then
  say "idle watcher disabled (minutes=0)"
  exit 0
fi

mkdir -p "$STATE_DIR"
IDLE_FILE="$STATE_DIR/idle-since"
CORONA_CMD="${CORONA_BIN:-$CORONA_BIN_DEFAULT}"

resolve_reims_ctl() {
  if [ -n "${REIMS_CTL:-}" ]; then
    printf '%s\n' "$REIMS_CTL"
    return 0
  fi
  local found
  found=$(ls "$HOME"/.local/opt/reims/pkg/*/bin/reims-ctl 2>/dev/null | tail -1)
  if [ -n "$found" ] && [ -x "$found" ]; then
    printf '%s\n' "$found"
    return 0
  fi
  if command -v reims-ctl >/dev/null 2>&1; then
    command -v reims-ctl
    return 0
  fi
  return 0
}

reims_supports_pause() {
  local ctl=$1
  [ -n "$ctl" ] && [ -x "$ctl" ] || return 1
  "$ctl" --help 2>&1 | grep -qw pause && return 0
  "$ctl" help 2>&1 | grep -qw pause && return 0
  return 1
}

perform_idle_action() {
  local vm=$1 elapsed=$2 ctl
  if [ "$ACTION" = "pause" ]; then
    ctl=$(resolve_reims_ctl)
    if reims_supports_pause "$ctl"; then
      say "VM '$vm' idle for ${elapsed}s (>= $((MINUTES * 60))s); pausing via reims-ctl"
      if "$ctl" pause "$vm"; then
        rm -f "$IDLE_FILE"
        return 0
      fi
      say "warning: reims-ctl pause failed for '$vm'; falling back to corona stop"
    else
      say "note: reims-ctl pause not supported; falling back to corona stop"
    fi
  else
    say "VM '$vm' idle for ${elapsed}s (>= $((MINUTES * 60))s); stopping via corona stop"
  fi
  if "$CORONA_CMD" stop; then
    rm -f "$IDLE_FILE"
    return 0
  fi
  say "error: corona stop failed"
  return 1
}

check_once() {
  local status_json parsed vm_state vm mode now since elapsed threshold
  status_json=$("$CORONA_CMD" status --json 2>/dev/null) || {
    say "warning: could not query '$CORONA_CMD status --json'"
    return 0
  }
  parsed=$(printf '%s' "$status_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    if not isinstance(d, dict):
        sys.exit(1)
    vm_state = str(d.get("vm_state") or "stopped").strip() or "stopped"
    vm = str(d.get("vm") or "").strip() or "-"
    mode = str(d.get("mode") or "none").strip() or "none"
    print(f"{vm_state}\t{vm}\t{mode}")
except Exception:
    sys.exit(1)
' 2>/dev/null) || {
    say "warning: invalid JSON from '$CORONA_CMD status --json'"
    return 0
  }

  IFS=$'\t' read -r vm_state vm mode <<< "$parsed"
  [ "$vm" = "-" ] && vm=""

  if [ "$vm_state" != "running" ]; then
    rm -f "$IDLE_FILE"
    return 0
  fi

  if [ "$mode" = "app" ] || [ "$mode" = "desktop" ]; then
    rm -f "$IDLE_FILE"
    return 0
  fi

  # Running with mode=none: track idle duration in $STATE_DIR/idle-since
  now=${CORONA_NOW:-$(date +%s)}
  case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac

  since=""
  if [ -f "$IDLE_FILE" ]; then
    since=$(cat "$IDLE_FILE" 2>/dev/null | tr -d '[:space:]')
    case "$since" in ''|*[!0-9]*) since="" ;; esac
  fi

  if [ -z "$since" ] || [ "$now" -lt "$since" ]; then
    printf '%s\n' "$now" > "$IDLE_FILE"
    say "VM '${vm:-unknown}' idle (0s / $((MINUTES * 60))s)"
    return 0
  fi

  elapsed=$((now - since))
  threshold=$((MINUTES * 60))
  if [ "$elapsed" -ge "$threshold" ]; then
    perform_idle_action "${vm:-macos}" "$elapsed"
    return $?
  fi

  say "VM '${vm:-unknown}' idle (${elapsed}s / ${threshold}s)"
  return 0
}

if [ "$MODE" = "once" ]; then
  check_once
  exit $?
fi

stop_daemon=0
sleep_pid=""
trap 'stop_daemon=1; [ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null || true' INT TERM
while [ "$stop_daemon" = 0 ]; do
  check_once || true
  [ "$stop_daemon" = 0 ] || break
  sleep "$INTERVAL" &
  sleep_pid=$!
  wait "$sleep_pid" 2>/dev/null || true
  sleep_pid=""
done
exit 0
