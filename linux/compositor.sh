# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Sourceable bash library providing compositor detection and pluggable adapters
# for Corona across Hyprland, Sway, Niri, and generic Wayland desktops (KDE, GNOME, etc.).
#
# Public functions:
#   compositor_name
#   compositor_focused_monitor [extra_height]
#   compositor_hide_reims [width height]
#   compositor_show_reims
#   compositor_toggle_float [window_match]

if [[ -n "${_CORONA_COMPOSITOR_SH_LOADED:-}" ]]; then
  return 0 2>/dev/null || exit 0
fi
_CORONA_COMPOSITOR_SH_LOADED=1

_compositor_debug() {
  if [[ -n "${CORONA_DEBUG:-}" ]]; then
    printf 'corona-compositor: %s\n' "$*" >&2
  fi
}

# Detect the active Wayland compositor: hyprland, sway, niri, or generic.
# Respects CORONA_COMPOSITOR if explicitly set to a supported adapter name.
compositor_name() {
  local override="${CORONA_COMPOSITOR:-}"
  if [[ -n "$override" ]]; then
    override="${override,,}"
    case "$override" in
      hyprland|sway|niri|generic)
        printf '%s\n' "$override"
        return 0
        ;;
    esac
  fi

  if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
    printf 'hyprland\n'
    return 0
  fi
  if [[ -n "${SWAYSOCK:-}" ]]; then
    printf 'sway\n'
    return 0
  fi
  if [[ -n "${NIRI_SOCKET:-}" ]]; then
    printf 'niri\n'
    return 0
  fi

  local desktop="${XDG_CURRENT_DESKTOP:-}:${XDG_SESSION_DESKTOP:-}"
  desktop="${desktop,,}"
  if [[ "$desktop" == *hyprland* ]] && command -v hyprctl >/dev/null 2>&1; then
    printf 'hyprland\n'
    return 0
  fi
  if [[ "$desktop" == *sway* ]] && command -v swaymsg >/dev/null 2>&1; then
    printf 'sway\n'
    return 0
  fi
  if [[ "$desktop" == *niri* ]] && command -v niri >/dev/null 2>&1; then
    printf 'niri\n'
    return 0
  fi

  printf 'generic\n'
  return 0
}

# ---------------------------------------------------------------------------
# Hyprland adapter
# ---------------------------------------------------------------------------

_compositor_hyprland_focused_monitor() {
  local extra_h="${1:-0}"
  command -v hyprctl >/dev/null 2>&1 || return 1
  local raw
  raw=$(hyprctl monitors -j 2>/dev/null) || return 1
  [[ -n "$raw" ]] || return 1

  printf '%s' "$raw" | python3 -c '
import json, math, sys

extra_h = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 0
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(1)

monitors = [
    m for m in data
    if isinstance(m, dict)
    and m.get("width", 0) > 0
    and m.get("height", 0) > 0
    and m.get("disabled") is not True
]
mon = next((m for m in monitors if m.get("focused")), monitors[0] if monitors else None)
if not mon:
    sys.exit(1)

w = float(mon["width"])
h = float(mon["height"])
transform = int(mon.get("transform", 0) or 0)
if transform in (1, 3, 5, 7):
    w, h = h, w
scale = float(mon.get("scale", 1.0) or 1.0)
if scale <= 0:
    scale = 1.0
logical_w = max(1, int(round(w / scale)))
logical_h = max(1, int(round(h / scale))) + extra_h
scale_int = max(1, int(math.ceil(scale - 1e-6)))
print(f"{logical_w}x{logical_h}@{scale_int}")
' "$extra_h"
}

_compositor_hyprland_hide_reims() {
  command -v hyprctl >/dev/null 2>&1 || return 0
  local w="${1:-}" h="${2:-}" sz=""
  if [[ -z "$w" || -z "$h" ]]; then
    local spec
    if spec=$(_compositor_hyprland_focused_monitor 30 2>/dev/null); then
      local dims="${spec%%@*}"
      w="${dims%%x*}"
      h="${dims##*x}"
    fi
  fi
  if [[ "$w" =~ ^[0-9]+$ && "$h" =~ ^[0-9]+$ ]]; then
    sz="$w $h"
  fi

  local rule_lua="hl.window_rule({name=\"corona-hide-reims\", match={class=\"^reims.*\"}, workspace=\"special:corona silent\""
  if [[ -n "$sz" ]]; then
    rule_lua+=", float=true, size=\"$sz\""
  fi
  rule_lua+="})"

  hyprctl eval "$rule_lua" >/dev/null 2>&1 \
    || hyprctl keyword windowrulev2 'workspace special:corona silent, class:^reims.*' >/dev/null 2>&1 \
    || _compositor_debug "hyprland: could not install reims hide rule"

  hyprctl dispatch movetoworkspacesilent 'special:corona,class:^reims.*' >/dev/null 2>&1 || true
  return 0
}

_compositor_hyprland_show_reims() {
  command -v hyprctl >/dev/null 2>&1 || return 0
  hyprctl dispatch movetoworkspace '+0,class:^reims.*' >/dev/null 2>&1 \
    || hyprctl dispatch togglespecialworkspace corona >/dev/null 2>&1 \
    || true
  return 0
}

_compositor_hyprland_toggle_float() {
  local match="${1:-}"
  command -v hyprctl >/dev/null 2>&1 || return 0
  if [[ -n "$match" ]]; then
    hyprctl dispatch togglefloating "$match" >/dev/null 2>&1
  else
    hyprctl dispatch togglefloating >/dev/null 2>&1
  fi
}

# ---------------------------------------------------------------------------
# Sway adapter
# ---------------------------------------------------------------------------

_compositor_sway_focused_monitor() {
  local extra_h="${1:-0}"
  command -v swaymsg >/dev/null 2>&1 || return 1
  local raw
  raw=$(swaymsg -t get_outputs 2>/dev/null) || return 1
  [[ -n "$raw" ]] || return 1

  printf '%s' "$raw" | python3 -c '
import json, math, sys

extra_h = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 0
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(1)

outputs = [o for o in data if isinstance(o, dict) and o.get("active", True)]
out = next((o for o in outputs if o.get("focused")), outputs[0] if outputs else None)
if not out:
    sys.exit(1)

scale = float(out.get("scale", 1.0) or 1.0)
if scale <= 0:
    scale = 1.0
rect = out.get("rect") or {}
if rect.get("width", 0) > 0 and rect.get("height", 0) > 0:
    logical_w = int(round(float(rect["width"])))
    logical_h = int(round(float(rect["height"]))) + extra_h
else:
    mode = out.get("current_mode") or {}
    if mode.get("width", 0) <= 0 or mode.get("height", 0) <= 0:
        sys.exit(1)
    logical_w = max(1, int(round(float(mode["width"]) / scale)))
    logical_h = max(1, int(round(float(mode["height"]) / scale))) + extra_h

scale_int = max(1, int(math.ceil(scale - 1e-6)))
print(f"{logical_w}x{logical_h}@{scale_int}")
' "$extra_h"
}

_compositor_sway_hide_reims() {
  command -v swaymsg >/dev/null 2>&1 || return 0
  local w="${1:-}" h="${2:-}" resize_cmd=""
  if [[ -z "$w" || -z "$h" ]]; then
    local spec
    if spec=$(_compositor_sway_focused_monitor 30 2>/dev/null); then
      local dims="${spec%%@*}"
      w="${dims%%x*}"
      h="${dims##*x}"
    fi
  fi
  if [[ "$w" =~ ^[0-9]+$ && "$h" =~ ^[0-9]+$ ]]; then
    resize_cmd=", resize set $w $h"
  fi

  swaymsg "for_window [app_id=\"^reims.*\"] floating enable${resize_cmd}, move scratchpad" >/dev/null 2>&1 || true
  swaymsg "[app_id=\"^reims.*\"] floating enable${resize_cmd}, move scratchpad" >/dev/null 2>&1 || true
  return 0
}

_compositor_sway_show_reims() {
  command -v swaymsg >/dev/null 2>&1 || return 0
  swaymsg '[app_id="^reims.*"] scratchpad show' >/dev/null 2>&1 || true
  return 0
}

_compositor_sway_toggle_float() {
  local match="${1:-}"
  command -v swaymsg >/dev/null 2>&1 || return 0
  if [[ -z "$match" ]]; then
    swaymsg 'floating toggle' >/dev/null 2>&1
  elif [[ "$match" == \[*\] ]]; then
    swaymsg "$match floating toggle" >/dev/null 2>&1
  else
    swaymsg "[app_id=\"$match\"] floating toggle" >/dev/null 2>&1
  fi
}

# ---------------------------------------------------------------------------
# Niri adapter
# ---------------------------------------------------------------------------

_compositor_niri_focused_monitor() {
  local extra_h="${1:-0}"
  command -v niri >/dev/null 2>&1 || return 1
  local raw
  raw=$(niri msg -j focused-output 2>/dev/null) || raw=""
  if [[ -z "$raw" || "$raw" == "null" ]]; then
    raw=$(niri msg -j outputs 2>/dev/null) || return 1
  fi
  [[ -n "$raw" && "$raw" != "null" ]] || return 1

  printf '%s' "$raw" | python3 -c '
import json, math, sys

extra_h = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 0
data = json.load(sys.stdin)

out = None
if isinstance(data, dict):
    if "logical" in data or "modes" in data:
        out = data
    else:
        for candidate in data.values():
            if isinstance(candidate, dict) and (candidate.get("logical") or candidate.get("modes")):
                out = candidate
                break

if not out:
    sys.exit(1)

logical = out.get("logical") or {}
if logical.get("width", 0) > 0 and logical.get("height", 0) > 0:
    scale = float(logical.get("scale", 1.0) or 1.0)
    logical_w = int(round(float(logical["width"])))
    logical_h = int(round(float(logical["height"]))) + extra_h
else:
    modes = out.get("modes") or []
    idx = out.get("current_mode")
    if isinstance(idx, int) and 0 <= idx < len(modes):
        mode = modes[idx]
    elif modes:
        mode = modes[0]
    else:
        sys.exit(1)
    scale = 1.0
    logical_w = int(mode.get("width", 0))
    logical_h = int(mode.get("height", 0)) + extra_h
    if logical_w <= 0 or logical_h <= 0:
        sys.exit(1)

if scale <= 0:
    scale = 1.0
scale_int = max(1, int(math.ceil(scale - 1e-6)))
print(f"{logical_w}x{logical_h}@{scale_int}")
' "$extra_h"
}

_compositor_niri_reims_window_ids() {
  command -v niri >/dev/null 2>&1 || return 1
  local raw
  raw=$(niri msg -j windows 2>/dev/null) || return 1
  [[ -n "$raw" ]] || return 1

  printf '%s' "$raw" | python3 -c '
import json, sys

data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(0)
for win in data:
    if not isinstance(win, dict):
        continue
    app_id = str(win.get("app_id") or "").lower()
    if app_id.startswith("reims") and win.get("id") is not None:
        print(win["id"])
'
}

_compositor_niri_hide_reims() {
  command -v niri >/dev/null 2>&1 || return 0
  local ids id
  ids=$(_compositor_niri_reims_window_ids 2>/dev/null) || return 0
  for id in $ids; do
    niri msg action move-window-to-floating --id "$id" >/dev/null 2>&1 || true
    niri msg action move-window-to-workspace --window-id "$id" --focus false corona-hidden >/dev/null 2>&1 || true
  done
  return 0
}

_compositor_niri_show_reims() {
  command -v niri >/dev/null 2>&1 || return 0
  local ids id
  ids=$(_compositor_niri_reims_window_ids 2>/dev/null) || return 0
  for id in $ids; do
    niri msg action focus-window --id "$id" >/dev/null 2>&1 || true
  done
  return 0
}

_compositor_niri_toggle_float() {
  local match="${1:-}"
  command -v niri >/dev/null 2>&1 || return 0
  if [[ "$match" =~ ^[0-9]+$ ]]; then
    niri msg action toggle-window-floating --id "$match" >/dev/null 2>&1
  else
    niri msg action toggle-window-floating >/dev/null 2>&1
  fi
}

# ---------------------------------------------------------------------------
# Generic adapter (KDE Plasma, GNOME, Weston, cosmic, headless, etc.)
# ---------------------------------------------------------------------------

_compositor_generic_focused_monitor() {
  local extra_h="${1:-0}"
  if command -v wlr-randr >/dev/null 2>&1; then
    local raw
    if raw=$(wlr-randr --json 2>/dev/null) && [[ -n "$raw" ]]; then
      printf '%s' "$raw" | python3 -c '
import json, math, sys

extra_h = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 0
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit(1)
enabled = [o for o in data if isinstance(o, dict) and o.get("enabled", True)]
if not enabled:
    sys.exit(1)
out = enabled[0]
mode = next((m for m in (out.get("modes") or []) if m.get("current")), None)
if not mode:
    sys.exit(1)
scale = float(out.get("scale", 1.0) or 1.0)
if scale <= 0:
    scale = 1.0
logical_w = max(1, int(round(float(mode["width"]) / scale)))
logical_h = max(1, int(round(float(mode["height"]) / scale))) + extra_h
scale_int = max(1, int(math.ceil(scale - 1e-6)))
print(f"{logical_w}x{logical_h}@{scale_int}")
' "$extra_h"
      return $?
    fi
  fi

  _compositor_debug "generic: no monitor query tool available"
  return 1
}

_compositor_generic_hide_reims() {
  _compositor_debug "generic: hide_reims is a no-op on generic Wayland compositors"
  return 0
}

_compositor_generic_show_reims() {
  _compositor_debug "generic: show_reims is a no-op on generic Wayland compositors"
  return 0
}

_compositor_generic_toggle_float() {
  _compositor_debug "generic: toggle_float is a no-op on generic Wayland compositors"
  return 0
}

# ---------------------------------------------------------------------------
# Public pluggable dispatchers
# ---------------------------------------------------------------------------

compositor_focused_monitor() {
  local extra_h="${1:-0}"
  if [[ -n "${CORONA_DISPLAY:-}" ]]; then
    printf '%s\n' "$CORONA_DISPLAY"
    return 0
  fi
  if [[ ! "$extra_h" =~ ^[0-9]+$ ]]; then
    extra_h=0
  fi
  local comp fn
  comp=$(compositor_name)
  fn="_compositor_${comp}_focused_monitor"
  if declare -F "$fn" >/dev/null 2>&1; then
    "$fn" "$extra_h"
  else
    _compositor_generic_focused_monitor "$extra_h"
  fi
}

compositor_hide_reims() {
  local comp fn
  comp=$(compositor_name)
  fn="_compositor_${comp}_hide_reims"
  if declare -F "$fn" >/dev/null 2>&1; then
    "$fn" "$@"
  else
    _compositor_generic_hide_reims "$@"
  fi
}

compositor_show_reims() {
  local comp fn
  comp=$(compositor_name)
  fn="_compositor_${comp}_show_reims"
  if declare -F "$fn" >/dev/null 2>&1; then
    "$fn" "$@"
  else
    _compositor_generic_show_reims "$@"
  fi
}

compositor_toggle_float() {
  local comp fn
  comp=$(compositor_name)
  fn="_compositor_${comp}_toggle_float"
  if declare -F "$fn" >/dev/null 2>&1; then
    "$fn" "$@"
  else
    _compositor_generic_toggle_float "$@"
  fi
}
