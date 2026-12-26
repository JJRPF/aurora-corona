# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# corona-mode.sh: sourced by scripts/corona for GH-15 (full macOS desktop,
# switching apps without restarting the VM, Dock/DND save & restore, status --json).
# Kept separate from scripts/corona to keep diffs small.

# ---- state file ($S/state.json) and transition lock ----
STATE_FILE=$S/state.json
LOCK_FILE=$S/switch.lock
LOCK_HELD=0

lock_acquire() {
  [ "$LOCK_HELD" = 1 ] && return 0
  exec 9>"$LOCK_FILE"
  flock 9
  LOCK_HELD=1
}

lock_release() {
  [ "$LOCK_HELD" = 1 ] || return 0
  flock -u 9 2>/dev/null || true
  exec 9>&-
  LOCK_HELD=0
}

state_read() {
  [ -f "$STATE_FILE" ] || return 0
  python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    v = d.get(sys.argv[2])
    if v is not None and v is not False:
        print("true" if v is True else v)
except Exception:
    pass
' "$STATE_FILE" "$1" 2>/dev/null
}

state_write() {
  # state_write MODE APP VMNAME SPEED FULLSCREEN [OWNER_PID]
  local tmp=$STATE_FILE.tmp.$$
  python3 -c '
import json, sys
mode, app, vm, speed, fs, pid = sys.argv[1:7]
p = int(pid) if pid.isdigit() else None
d = {
    "mode": mode or "none",
    "app": app or None,
    "vm": vm or None,
    "speed": speed or None,
    "fullscreen": fs in ("1", "true", "True"),
    "owner_pid": p,
    "pid": p,
}
with open(sys.argv[7], "w") as f:
    json.dump(d, f)
    f.write("\n")
' "$1" "$2" "$3" "$4" "${5:-0}" "${6:-}" "$tmp" 2>/dev/null && mv -f "$tmp" "$STATE_FILE" || rm -f "$tmp"
}

# ---- Portable P-core detection & QEMU pinning ----
# Prints a comma-separated list of the highest-capacity online CPUs (e.g. "4,5,6,7,8,9")
# when distinct capacity tiers exist; prints nothing on symmetric or non-capacity systems.
detect_pcores() {
  local sysfs=${1:-${CORONA_CPU_SYSFS:-/sys/devices/system/cpu}}
  local d cpu cap max=0 min=0 count=0
  local -a cpus=() caps=()
  for d in "$sysfs"/cpu[0-9]*; do
    [ -f "$d/cpu_capacity" ] || continue
    cpu=${d##*/cpu}
    case "$cpu" in ''|*[!0-9]*) continue;; esac
    if [ -f "$d/online" ] && [ "$(cat "$d/online" 2>/dev/null)" = "0" ]; then continue; fi
    cap=$(cat "$d/cpu_capacity" 2>/dev/null)
    case "$cap" in ''|*[!0-9]*) continue;; esac
    [ "$cap" -gt 0 ] || continue
    cpus+=("$cpu")
    caps+=("$cap")
    if [ "$count" = 0 ]; then
      max=$cap; min=$cap
    else
      [ "$cap" -gt "$max" ] && max=$cap
      [ "$cap" -lt "$min" ] && min=$cap
    fi
    count=$((count + 1))
  done
  [ "$count" -ge 2 ] && [ "$max" -gt "$min" ] || return 0
  local i out=""
  for i in "${!cpus[@]}"; do
    [ "${caps[$i]}" = "$max" ] && out+="${cpus[$i]}"$'\n'
  done
  printf '%s' "$out" | sort -n | paste -sd, -
}

vm_qemu_pid() {
  local v=${1:-$VM} p qdir
  qdir=$(dirname "${QMP:-$HOME/.local/share/reims-ctl/vms/$v/qmp.sock}")
  if [ -s "$qdir/qemu.pid" ]; then
    p=$(cat "$qdir/qemu.pid" 2>/dev/null)
    case "$p" in ''|*[!0-9]*) p=;; esac
    if [ -n "$p" ] && pid_alive "$p"; then echo "$p"; return 0; fi
  fi
  p=$(pgrep -f "qemu-system-aarch64.*/$v(/|[[:space:]]|$)" 2>/dev/null | head -1)
  [ -n "$p" ] || p=$(pgrep -f "qemu-system-aarch64.*$v" 2>/dev/null | head -1)
  [ -n "$p" ] && echo "$p"
}

pin_vm_pcores() {
  local v=${1:-$VM} pcores qp
  command -v taskset >/dev/null 2>&1 || return 0
  pcores=$(detect_pcores)
  [ -n "$pcores" ] || return 0
  qp=$(vm_qemu_pid "$v")
  [ -n "$qp" ] || return 0
  if taskset -apc "$pcores" "$qp" >/dev/null 2>&1; then
    say "pinned VM $v (pid $qp) to P-cores $pcores"
  fi
  return 0
}

active_vm() {
  if vm_running "$NCVM"; then echo "$NCVM"
  elif vm_running macos; then echo macos
  fi
}

vm_ssh_port() {
  if [ "$1" = "$NCVM" ]; then echo "$NCPORT"; else echo 2222; fi
}

detect_speed() {
  local v=$1
  if [ "$v" = macos ]; then echo copy; return; fi
  if [ "$v" = "$NCVM" ]; then
    local qp; qp=$(pgrep -f "qemu-system-aarch64.*$NCVM" 2>/dev/null | head -1)
    if [ -n "$qp" ] && [ -r "/proc/$qp/environ" ]; then
      if tr '\0' '\n' < "/proc/$qp/environ" 2>/dev/null | grep -q '^M2V_NO_FEEDBACK_LOOP=1$'; then
        echo fast; return
      fi
      echo nocopy; return
    fi
    local s; s=$(state_read speed)
    case "$s" in fast|nocopy) echo "$s";; *) echo nocopy;; esac
  fi
}

# ---- Hyprland / Reims window control ----
is_hyprland() {
  [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] && command -v hyprctl >/dev/null 2>&1 && hyprctl activeworkspace -j >/dev/null 2>&1
}

hypr_has_lua() {
  hyprctl eval 'return 1' >/dev/null 2>&1
}

# Shared display/scaling resolver for both `corona open` and `corona desktop`.
# Prints: dispspec zoom_or_dash hidpi hide_w hide_h (or empty if no monitor).
_display_scaling_plan() {
  hyprctl monitors -j 2>/dev/null | python3 -c '
import json, math, sys
ms = [m for m in json.load(sys.stdin) if m.get("width", 0) > 0 and m.get("height", 0) > 0 and m.get("disabled") is not True]
m = next((x for x in ms if x.get("focused")), ms[0] if ms else None)
if not m:
    sys.exit(0)
s = float(m["scale"])
pts_w = m["width"] / s
pts_h = m["height"] / s
scale_arg = sys.argv[1].strip()
raw_maxpx = sys.argv[2].strip()
zoom_override = sys.argv[3].strip() if len(sys.argv) > 3 else ""

k_auto = max(1, int(math.ceil(s - 1e-6)))
native_px_w_auto = pts_w * k_auto
if raw_maxpx == "0":
    eff_maxpx = 0
elif raw_maxpx in ("", "auto"):
    eff_maxpx = 2560 if native_px_w_auto > 3200 else 0
else:
    eff_maxpx = int(raw_maxpx)

z = None
if scale_arg:
    k = int(scale_arg)
    hidpi = 1 if k > 1 else 0
    if k == 1:
        if eff_maxpx > 0 and pts_w > eff_maxpx:
            z = max(0.4, min(1.0, eff_maxpx / pts_w))
    else:
        if eff_maxpx > 0 and pts_w * k > eff_maxpx:
            z = max(0.4, min(1.0, eff_maxpx / (pts_w * k)))
else:
    k = k_auto
    native_px_w = pts_w * k
    if k > 1 and eff_maxpx > 0 and native_px_w > eff_maxpx:
        if pts_w >= 1800 and pts_w <= eff_maxpx and (eff_maxpx <= 2560 or eff_maxpx < pts_w * 1.15):
            k = 1
            hidpi = 0
        else:
            hidpi = 1
            z = max(0.4, min(1.0, eff_maxpx / native_px_w))
    else:
        hidpi = 1 if k > 1 else 0
        if k == 1 and eff_maxpx > 0 and pts_w > eff_maxpx:
            z = max(0.4, min(1.0, eff_maxpx / pts_w))

if z is None and zoom_override:
    try:
        zv = float(zoom_override)
        if 0.0 < zv < 1.0:
            z = zv
    except ValueError:
        pass

if z is not None:
    gw = round(pts_w * z)
    gh = round(pts_h * z) + 30
    zoom_str = "%.6f" % z
else:
    gw = round(pts_w)
    gh = round(pts_h) + 30
    zoom_str = "-"

dispspec = "%dx%d@%d" % (gw, gh, k)
if hidpi == 0:
    hw, hh = gw, gh
else:
    if z is not None or abs(k - s) > 1e-6:
        hw, hh = round(gw * k / s), round(gh * k / s)
    else:
        hw, hh = gw, gh
print("%s %s %d %d %d" % (dispspec, zoom_str, hidpi, hw, hh))
' "${1:-}" "${2:-auto}" "${3:-}" 2>/dev/null
}

validate_display_opts() {
  case "${scale:-}" in ""|1|2|3) ;; *) say "scale must be 1 or 2"; exit 1;; esac
  case "${maxpx:-auto}" in
    auto) ;;
    ""|*[!0-9]*) say "maxpx must be auto or a non-negative integer"; exit 2;;
  esac
}

resolve_display_scaling() {
  dispspec=; guest_zoom=; hidpi=1
  if [ -n "${CORONA_DISPLAY:-}" ]; then
    dispspec=$CORONA_DISPLAY
    case "$dispspec" in *@1) hidpi=0;; *) hidpi=1;; esac
    unset CORONA_GUEST_ZOOM
    return 0
  fi
  local plan z _hw _hh
  plan=$(_display_scaling_plan "${scale:-}" "${maxpx:-${CORONA_MAX_PX:-auto}}")
  if [ -n "$plan" ]; then
    read -r dispspec z hidpi _hw _hh <<< "$plan"
    if [ -n "$z" ] && [ "$z" != "-" ]; then
      guest_zoom=$z
      export CORONA_GUEST_ZOOM="$guest_zoom"
    else
      guest_zoom=
      unset CORONA_GUEST_ZOOM
    fi
  else
    unset CORONA_GUEST_ZOOM
  fi
}

check_running_hidpi_mismatch() {
  [ "${VM:-}" = "$NCVM" ] || return 0
  [ "${maxpx_explicit:-0}" = 1 ] || [ "${scale_explicit:-0}" = 1 ] || return 0
  vm_running "$NCVM" || return 0
  local qp cur_raw cur_hidpi want_raw want_hidpi
  qp=$(vm_qemu_pid "$NCVM")
  [ -n "$qp" ] && [ -r "/proc/$qp/environ" ] || return 0
  cur_raw=$(tr '\0' '\n' < "/proc/$qp/environ" 2>/dev/null | awk -F= '$1=="REIMS_VGPU_WINDOW_HIDPI"{print $2; exit}')
  case "${cur_raw,,}" in 0|false|off|no) cur_hidpi=0;; *) cur_hidpi=1;; esac
  want_raw=${REIMS_VGPU_WINDOW_HIDPI:-${hidpi:-1}}
  case "${want_raw,,}" in 0|false|off|no) want_hidpi=0;; *) want_hidpi=1;; esac
  if [ "$cur_hidpi" != "$want_hidpi" ]; then
    say "note: VM $NCVM is already running with REIMS_VGPU_WINDOW_HIDPI=$cur_hidpi (requested $want_hidpi); run 'corona stop' first to switch HiDPI mode"
  fi
}

reims_hide_size() {
  local plan _ds _z _hi hw hh
  plan=$(_display_scaling_plan "${scale:-}" "${maxpx:-${CORONA_MAX_PX:-auto}}" "${CORONA_GUEST_ZOOM:-}")
  [ -n "$plan" ] || return 0
  read -r _ds _z _hi hw hh <<< "$plan"
  printf '%s %s\n' "$hw" "$hh"
}

# Prints: address<TAB>workspace_name<TAB>floating<TAB>w<TAB>h<TAB>fullscreen (or empty if none)
reims_win_info() {
  is_hyprland || return 0
  hyprctl clients -j 2>/dev/null | python3 -c '
import json, re, sys
for c in json.load(sys.stdin):
    if re.match(r"^reims", c.get("class") or ""):
        ws = (c.get("workspace") or {}).get("name", "")
        sz = c.get("size") or [0, 0]
        print("%s\t%s\t%s\t%d\t%d\t%s" % (
            c.get("address", ""), ws,
            "1" if c.get("floating") else "0",
            int(sz[0]), int(sz[1]),
            int(c.get("fullscreen") or 0),
        ))
        break
' 2>/dev/null
}

reims_is_visible() {
  local info ws
  info=$(reims_win_info)
  [ -n "$info" ] || return 1
  ws=$(printf '%s' "$info" | cut -f2)
  case "$ws" in special:*) return 1;; "") return 1;; *) return 0;; esac
}

# Set the hide rule AND move any already-existing Reims window back to special:corona.
# Sets reims_moved=1 when an existing Reims window had to be moved or resized.
hide_reims() {
  reims_moved=0
  is_hyprland || return 0
  local sz sw sh
  sz=$(reims_hide_size)
  sw=${sz%% *}; sh=${sz##* }
  if hypr_has_lua; then
    hyprctl eval 'hl.window_rule({name="corona-hide-reims", enabled=true, match={class="^reims.*"}, workspace="special:corona silent"'"${sz:+, float=true, size=\"$sz\"}"'})' >/dev/null 2>&1 \
      || say "cannot hide Reims' window: no Hyprland rule could be set"
  else
    hyprctl keyword windowrulev2 'workspace special:corona silent, class:^reims.*' >/dev/null 2>&1 \
      || say "cannot hide Reims' window: no Hyprland rule could be set"
  fi
  local info addr ws fl rw rh fs
  info=$(reims_win_info)
  [ -n "$info" ] || return 0
  IFS=$'\t' read -r addr ws fl rw rh fs <<< "$info"
  if [ "$ws" != "special:corona" ] || [ "$fl" != 1 ] || [ "$fs" != 0 ] || { [ -n "$sz" ] && { [ "$rw" != "$sw" ] || [ "$rh" != "$sh" ]; }; }; then
    if hypr_has_lua; then
      [ "$fs" != 0 ] && hyprctl dispatch "hl.dsp.window.fullscreen({ mode = \"fullscreen\", action = \"unset\", window = \"address:$addr\" })" >/dev/null 2>&1
      [ "$fl" != 1 ] && hyprctl dispatch "hl.dsp.window.float({ action = \"on\", window = \"address:$addr\" })" >/dev/null 2>&1
      [ -n "$sz" ] && hyprctl dispatch "hl.dsp.window.resize({ x = $sw, y = $sh, relative = false, window = \"address:$addr\" })" >/dev/null 2>&1
      [ "$ws" != "special:corona" ] && hyprctl dispatch "hl.dsp.window.move({ workspace = \"special:corona\", follow = false, window = \"address:$addr\" })" >/dev/null 2>&1
    else
      [ "$fs" != 0 ] && hyprctl dispatch fullscreenstate "0 0" >/dev/null 2>&1
      [ "$fl" != 1 ] && hyprctl dispatch setfloating "address:$addr" >/dev/null 2>&1
      [ -n "$sz" ] && hyprctl dispatch resizewindowpixel "exact $sw $sh,address:$addr" >/dev/null 2>&1
      [ "$ws" != "special:corona" ] && hyprctl dispatch movetoworkspacesilent "special:corona,address:$addr" >/dev/null 2>&1
    fi
    reims_moved=1
  fi
}

# Bring Reims' window onto the active Hyprland workspace (tiled, or full screen if $1=1).
show_reims() {
  local want_fs=${1:-0} wait_win=${2:-0}
  local info addr ws fl rw rh fs active_ws tries=1
  [ "$wait_win" = 1 ] && tries=40
  for i in $(seq "$tries"); do
    info=$(reims_win_info)
    [ -n "$info" ] && break
    [ "$i" -lt "$tries" ] && nap 0.25
  done
  [ -n "$info" ] || return 1
  IFS=$'\t' read -r addr ws fl rw rh fs <<< "$info"
  active_ws=$(hyprctl activeworkspace -j 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("id",""))' 2>/dev/null)
  [ -n "$active_ws" ] || return 1
  if hypr_has_lua; then
    hyprctl eval 'hl.window_rule({name="corona-hide-reims", enabled=false})' >/dev/null 2>&1 || true
    [ "$ws" != "$active_ws" ] && hyprctl dispatch "hl.dsp.window.move({ workspace = \"$active_ws\", follow = false, window = \"address:$addr\" })" >/dev/null 2>&1
    [ "$fl" != 0 ] && hyprctl dispatch "hl.dsp.window.float({ action = \"off\", window = \"address:$addr\" })" >/dev/null 2>&1
    if [ "$want_fs" = 1 ]; then
      hyprctl dispatch "hl.dsp.window.fullscreen({ mode = \"fullscreen\", action = \"set\", window = \"address:$addr\" })" >/dev/null 2>&1
    elif [ "$fs" != 0 ]; then
      hyprctl dispatch "hl.dsp.window.fullscreen({ mode = \"fullscreen\", action = \"unset\", window = \"address:$addr\" })" >/dev/null 2>&1
    fi
    hyprctl dispatch "hl.dsp.focus({ window = \"address:$addr\" })" >/dev/null 2>&1
  else
    [ "$ws" != "$active_ws" ] && hyprctl dispatch movetoworkspacesilent "$active_ws,address:$addr" >/dev/null 2>&1
    [ "$fl" != 0 ] && hyprctl dispatch settiled "address:$addr" >/dev/null 2>&1
    hyprctl dispatch focuswindow "address:$addr" >/dev/null 2>&1
    if [ "$want_fs" = 1 ]; then
      hyprctl dispatch fullscreenstate "2 0" >/dev/null 2>&1
    elif [ "$fs" != 0 ]; then
      hyprctl dispatch fullscreenstate "0 0" >/dev/null 2>&1
    fi
  fi
  return 0
}

# Sync macOS's display mode to Reims's actual window size and HiDPI scale after show_reims,
# preventing macOS WindowServer from latching onto a stale saved smaller mode (e.g. 1920x1080
# matching Reims's 3/4 smaller-mode step for 2560x1440@1x).
sync_desktop_display() {
  local want_fs=${1:-0}
  is_hyprland || return 0
  local info="" addr="" ws="" fl="" rw=0 rh=0 rfs=0 i
  for i in $(seq 15); do
    info=$(reims_win_info)
    if [ -n "$info" ]; then
      IFS=$'\t' read -r addr ws fl rw rh rfs <<< "$info"
      if [ "${rw:-0}" -gt 0 ] && [ "${rh:-0}" -gt 0 ]; then
        if [ "$want_fs" = 1 ] && [ "${rfs:-0}" != 0 ]; then break; fi
        if [ "$want_fs" = 0 ] && [ "${rfs:-0}" = 0 ]; then break; fi
      fi
    fi
    nap 0.1
  done
  [ "${rw:-0}" -gt 0 ] && [ "${rh:-0}" -gt 0 ] || return 0
  nap 0.7

  local qp cur_raw eff_hidpi want_s
  eff_hidpi=${hidpi:-1}
  qp=$(vm_qemu_pid "$VM")
  if [ -n "$qp" ] && [ -r "/proc/$qp/environ" ]; then
    cur_raw=$(tr '\0' '\n' < "/proc/$qp/environ" 2>/dev/null | awk -F= '$1=="REIMS_VGPU_WINDOW_HIDPI"{print $2; exit}')
    if [ -n "$cur_raw" ]; then
      case "${cur_raw,,}" in 0|false|off|no) eff_hidpi=0;; *) eff_hidpi=1;; esac
    fi
  fi
  want_s=$([ "$eff_hidpi" = 0 ] && echo 1 || echo 2)

  local cur cur_w cur_h cur_s dw dh
  cur=$(Gs 'osascript -l JavaScript -e "ObjC.import(\"AppKit\");var s=\$.NSScreen.mainScreen;Math.round(s.frame.size.width)+\"x\"+Math.round(s.frame.size.height)+\"@\"+Math.round(s.backingScaleFactor)"' 2>/dev/null | tail -n 1)
  case "$cur" in
    *x*@*) ;;
    *) return 0 ;;
  esac
  cur_w=${cur%%x*}
  cur_h=${cur#*x}; cur_h=${cur_h%%@*}
  cur_s=${cur##*@}
  case "$cur_w:$cur_h:$cur_s" in
    ''|*[!0-9:]*) return 0 ;;
  esac
  dw=$((cur_w - rw)); [ "$dw" -lt 0 ] && dw=$((-dw))
  dh=$((cur_h - rh)); [ "$dh" -lt 0 ] && dh=$((-dh))
  if [ "$dw" -le 16 ] && [ "$dh" -le 16 ] && [ "$cur_s" = "$want_s" ]; then
    return 0
  fi

  say "syncing guest display from ${cur_w}x${cur_h}@${cur_s} to ${rw}x${rh}@${want_s}"
  if ! ( ensure_helper ); then
    say "note: could not ensure guest helper; skipping desktop display sync"
    return 0
  fi
  local try
  for try in 1 2; do
    Gs ": > ~/$D/agent.log; printf 'set-display %sx%s@%s\n' '$rw' '$rh' '$want_s' > ~/$D/args; launchctl kickstart -k gui/\$(id -u)/corona.agent" >/dev/null 2>&1 || return 0
    for i in $(seq 24); do
      nap 0.25
      if ! Gs 'launchctl print gui/$(id -u)/corona.agent 2>/dev/null | grep -q "state = running"' 2>/dev/null; then
        break
      fi
    done
    if [ "$try" = 1 ] && ! Gs "grep -q '^display:' ~/$D/agent.log 2>/dev/null" 2>/dev/null && Gs 'launchctl print gui/$(id -u)/corona.agent 2>&1 | grep -q OS_REASON_CODESIGNING' 2>/dev/null; then
      nap 0.8
      continue
    fi
    break
  done
  Gs 'launchctl kill TERM gui/$(id -u)/corona.agent >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
  return 0
}
guest_single_window_prefs() {
  G ssh '
mkdir -p ~/.corona
if [ ! -f ~/.corona/dock-autohide.saved ]; then
  if cur=$(defaults read com.apple.dock autohide 2>/dev/null); then
    printf "%s\n" "$cur" > ~/.corona/dock-autohide.saved
  else
    printf "unset\n" > ~/.corona/dock-autohide.saved
  fi
fi
cur=$(defaults read com.apple.dock autohide 2>/dev/null || echo 0)
if [ "$cur" != "1" ]; then
  defaults write com.apple.dock autohide -bool true
  killall Dock >/dev/null 2>&1 || true
fi
if [ ! -f ~/.corona/dnd.saved ]; then
  if cur=$(defaults -currentHost read com.apple.notificationcenterui doNotDisturb 2>/dev/null); then
    printf "%s\n" "$cur" > ~/.corona/dnd.saved
  else
    printf "unset\n" > ~/.corona/dnd.saved
  fi
fi
if ! defaults -currentHost read com.apple.notificationcenterui doNotDisturb 2>/dev/null | grep -q "^1$"; then
  defaults -currentHost write com.apple.notificationcenterui doNotDisturb -boolean true
  defaults -currentHost write com.apple.notificationcenterui doNotDisturbDate -date "$(date -u +"%Y-%m-%d %H:%M:%S +0000")"
  killall NotificationCenter >/dev/null 2>&1 || true
fi
true
' >/dev/null 2>&1
}

guest_desktop_prefs() {
  G ssh '
if [ -f ~/.corona/dock-autohide.saved ]; then
  orig=$(cat ~/.corona/dock-autohide.saved)
  cur=$(defaults read com.apple.dock autohide 2>/dev/null || echo unset)
  changed=0
  case "$orig" in
    1|true|TRUE)
      if [ "$cur" != "1" ]; then defaults write com.apple.dock autohide -bool true; changed=1; fi ;;
    0|false|FALSE)
      if [ "$cur" != "0" ]; then defaults write com.apple.dock autohide -bool false; changed=1; fi ;;
    unset|"")
      if [ "$cur" != "unset" ]; then defaults delete com.apple.dock autohide >/dev/null 2>&1 || true; changed=1; fi ;;
  esac
  rm -f ~/.corona/dock-autohide.saved
  [ "$changed" = 1 ] && killall Dock >/dev/null 2>&1 || true
fi
if [ -f ~/.corona/dnd.saved ]; then
  orig=$(cat ~/.corona/dnd.saved)
  cur=$(defaults -currentHost read com.apple.notificationcenterui doNotDisturb 2>/dev/null || echo unset)
  changed=0
  case "$orig" in
    1|true|TRUE)
      if [ "$cur" != "1" ]; then defaults -currentHost write com.apple.notificationcenterui doNotDisturb -boolean true; changed=1; fi ;;
    0|false|FALSE)
      if [ "$cur" != "0" ]; then defaults -currentHost write com.apple.notificationcenterui doNotDisturb -boolean false; changed=1; fi ;;
    unset|"")
      if [ "$cur" != "unset" ]; then
        defaults -currentHost delete com.apple.notificationcenterui doNotDisturb >/dev/null 2>&1 || true
        defaults -currentHost delete com.apple.notificationcenterui doNotDisturbDate >/dev/null 2>&1 || true
        changed=1
      fi ;;
  esac
  rm -f ~/.corona/dnd.saved
  [ "$changed" = 1 ] && killall NotificationCenter >/dev/null 2>&1 || true
fi
true
' >/dev/null 2>&1
}

# ---- Session teardown (teardown order: corona.agent -> corona-win -> tunnel) ----
stop_guest_agent() {
  local cur_vm=$1 port
  [ -n "$cur_vm" ] || return 0
  port=$(vm_ssh_port "$cur_vm")
  CORONA_SSH_PORT=$port timeout -k 3 15 "$GS" ssh '
if launchctl print gui/$(id -u)/corona.agent 2>/dev/null | grep -q "state = running"; then
  launchctl kill TERM gui/$(id -u)/corona.agent >/dev/null 2>&1 || true
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    launchctl print gui/$(id -u)/corona.agent 2>/dev/null | grep -q "state = running" || break
    sleep 0.2
  done
fi
true
' </dev/null >/dev/null 2>&1 9>&-
}

pid_alive() {
  local p=$1 st
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 1
  st=$(awk '/^State:/{print $2; exit}' "/proc/$p/status" 2>/dev/null)
  [ -n "$st" ] && [ "$st" != "Z" ] && [ "$st" != "X" ]
}

pid_is_corona() {
  local p=$1
  pid_alive "$p" && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q "corona"
}

stop_local_client_and_tunnel() {
  local wp tp i
  wp=$(cat "$S/win.pid" 2>/dev/null)
  if pid_alive "$wp"; then
    kill -- -"$wp" 2>/dev/null || kill "$wp" 2>/dev/null || true
    for i in $(seq 20); do pid_alive "$wp" || break; nap 0.1; done
    pid_alive "$wp" && { kill -KILL -- -"$wp" 2>/dev/null || kill -KILL "$wp" 2>/dev/null || true; }
  fi
  rm -f "$S/win.pid"
  tp=$(cat "$S/tunnel.pid" 2>/dev/null)
  if pid_alive "$tp"; then
    kill -- -"$tp" 2>/dev/null || kill "$tp" 2>/dev/null || true
    for i in $(seq 20); do pid_alive "$tp" || break; nap 0.1; done
    pid_alive "$tp" && { kill -KILL -- -"$tp" 2>/dev/null || kill -KILL "$tp" 2>/dev/null || true; }
  fi
  rm -f "$S/tunnel.pid"
}

stop_session() {
  local clean_handoff=0 old_pid i cur_vm
  old_pid=$(cat "$S/open.pid" 2>/dev/null)
  [ -n "$old_pid" ] || old_pid=$(state_read owner_pid)
  if [ -n "$old_pid" ] && [ "$old_pid" != "$$" ] && pid_is_corona "$old_pid"; then
    say "stopping the running app session"
    kill -USR1 "$old_pid" 2>/dev/null || true
    for i in $(seq 80); do
      pid_alive "$old_pid" || { clean_handoff=1; break; }
      nap 0.1
    done
    if [ "$clean_handoff" = 0 ]; then
      kill -TERM "$old_pid" 2>/dev/null || true
      for i in $(seq 20); do pid_alive "$old_pid" || break; nap 0.1; done
      pid_alive "$old_pid" && kill -KILL "$old_pid" 2>/dev/null || true
    fi
  fi
  if [ -f "$S/open.pid" ] && [ "$(cat "$S/open.pid" 2>/dev/null)" = "$old_pid" ]; then
    rm -f "$S/open.pid"
  fi
  # If no clean handoff happened (or any piece is still around), enforce teardown order:
  # corona.agent -> corona-win -> tunnel.
  if [ "$clean_handoff" = 0 ] || [ -f "$S/win.pid" ] || [ -f "$S/tunnel.pid" ] || ss -ltn 2>/dev/null | grep -q ":$PORT "; then
    cur_vm=$(active_vm)
    [ "$clean_handoff" = 0 ] && [ -n "$cur_vm" ] && stop_guest_agent "$cur_vm"
    stop_local_client_and_tunnel
  fi
}

# ---- corona desktop ----
cmd_desktop() {
  local fs=0 nocopy=0 fast=0 nocopy_set=0 stats=0 cur_vm speed
  local scale="" maxpx="${CORONA_MAX_PX:-auto}" maxpx_explicit=0 scale_explicit=0
  case "${CORONA_STATS:-0}" in 1|true|on|yes) stats=1;; esac
  while [ $# -gt 0 ]; do
    case $1 in
      --fullscreen|fullscreen=on|fullscreen=1|fullscreen) fs=1;;
      fullscreen=off|fullscreen=0) fs=0;;
      --stats) stats=1;;
      maxpx=*) maxpx=${1#maxpx=}; maxpx_explicit=1;;
      --scale) shift; scale=$1; scale_explicit=1;;
      scale=*) scale=${1#scale=}; scale_explicit=1;;
      nocopy=on|nocopy=1) nocopy=1; fast=0; nocopy_set=1;;
      nocopy=fast) nocopy=1; fast=1; nocopy_set=1;;
      nocopy=off|nocopy=0) nocopy=0; fast=0; nocopy_set=1;;
      -h|--help) echo "usage: corona desktop [--fullscreen] [--stats] [maxpx=N|auto] [scale=1|2] [nocopy=fast|on|off]"; exit 0;;
      *) say "unknown option for desktop: $1"; echo "usage: corona desktop [--fullscreen] [--stats] [maxpx=N|auto] [scale=1|2] [nocopy=fast|on|off]" >&2; exit 2;;
    esac
    shift
  done
  validate_display_opts
  export CORONA_MAX_PX="$maxpx"
  [ "$stats" = 1 ] && export CORONA_STATS=1
  [ -n "$WAYLAND_DISPLAY" ] || { say "no WAYLAND_DISPLAY: run corona desktop inside your Wayland session"; exit 1; }
  if ! is_hyprland; then
    say "corona desktop needs Hyprland to move Reims' window between the hidden workspace and the current workspace (and to set full screen). This session is not Hyprland, so corona cannot switch to the desktop automatically."
    exit 1
  fi
  resolve_display_scaling
  lock_acquire
  trap 'lock_release' EXIT INT TERM
  cur_vm=$(active_vm)
  if [ "$nocopy_set" = 0 ]; then
    if [ "$cur_vm" = "$NCVM" ]; then
      nocopy=1; [ "$(detect_speed "$NCVM")" = fast ] && fast=1
    elif [ "$cur_vm" = macos ]; then
      nocopy=0; fast=0
    else
      # VM is stopped: prefer fast build if installed, then nocopy, then plain macos (with window).
      if [ -x "${CORONA_NOCOPY_QEMU:-$FAST_QEMU}" ]; then
        nocopy=1; fast=1
      elif [ -x "${CORONA_NOCOPY_QEMU:-$(cat "$NCDIR/built-qemu-path.txt" 2>/dev/null)}" ]; then
        nocopy=1; fast=0
      else
        nocopy=0; fast=0
      fi
    fi
  fi
  if [ "$nocopy" = 1 ]; then
    VM=$NCVM; export CORONA_SSH_PORT=$NCPORT
    QMP=${CORONA_QMP:-$HOME/.local/share/reims-ctl/vms/$NCVM/qmp.sock}
    speed=$([ "$fast" = 1 ] && echo fast || echo nocopy)
  else
    VM=macos; export CORONA_SSH_PORT=2222
    QMP=${CORONA_QMP:-$HOME/.local/share/reims-ctl/vms/macos/qmp.sock}
    speed=copy
  fi
  check_running_hidpi_mismatch
  stop_session
  started_vm=0; logged_in=0; desktop_window=1
  ensure_vm
  pin_vm_pcores "$VM"
  guest_desktop_prefs
  if ! show_reims "$fs" "$started_vm"; then
    say "cannot show the macOS desktop: VM $VM has no Reims window (it may have been started headless). Run 'corona stop' and then 'corona desktop', or use nocopy=fast."
    exit 1
  fi
  sync_desktop_display "$fs"
  state_write desktop "" "$VM" "$speed" "$fs" ""
  lock_release
  trap - EXIT INT TERM
  if [ "$fs" = 1 ]; then say "macOS desktop is on the screen (full screen)"
  else say "macOS desktop is on the screen"; fi
}

# ---- corona status [--json] ----
cmd_status() {
  local as_json=0
  while [ $# -gt 0 ]; do
    case $1 in
      --json) as_json=1;;
      -h|--help) echo "usage: corona status [--json]"; exit 0;;
      *) say "unknown option for status: $1"; echo "usage: corona status [--json]" >&2; exit 2;;
    esac
    shift
  done
  local vm vm_state mode app speed fs tunnel info ws rfs op wp
  vm=$(active_vm)
  fs=0
  if [ -f "$S/tunnel.pid" ] && pid_alive "$(cat "$S/tunnel.pid" 2>/dev/null)"; then tunnel=up; else tunnel=down; fi
  if [ -z "$vm" ]; then
    vm_state=stopped; mode=none; app=; speed=; tunnel=down
  else
    vm_state=running
    speed=$(detect_speed "$vm")
    info=$(reims_win_info)
    ws=; rfs=0
    if [ -n "$info" ]; then
      ws=$(printf '%s' "$info" | cut -f2)
      rfs=$(printf '%s' "$info" | cut -f6)
    fi
    if [ -n "$ws" ] && case "$ws" in special:*) false;; *) true;; esac; then
      mode=desktop; app=; [ "${rfs:-0}" != 0 ] && fs=1
    else
      op=$(cat "$S/open.pid" 2>/dev/null)
      [ -n "$op" ] || op=$(state_read owner_pid)
      wp=$(cat "$S/win.pid" 2>/dev/null)
      if { [ -n "$op" ] && pid_is_corona "$op"; } || pid_alive "$wp" || ss -ltn 2>/dev/null | grep -q ":$PORT "; then
        mode=app
        app=$(state_read app)
      else
        mode=none; app=
      fi
    fi
  fi
  if [ "$as_json" = 1 ]; then
    python3 -c '
import json, sys
vm_state, vm, mode, app, speed, fs, tunnel = sys.argv[1:8]
print(json.dumps({
    "vm_state": vm_state,
    "vm": vm or None,
    "mode": mode,
    "app": app or None,
    "speed": speed or None,
    "fullscreen": fs == "1",
    "tunnel": tunnel,
}))
' "$vm_state" "$vm" "$mode" "$app" "$speed" "$fs" "$tunnel"
  else
    if [ "$vm_state" = stopped ]; then
      echo "VM: stopped"
      echo "mode: none"
      echo "tunnel: down"
    else
      if [ "$vm" = "$NCVM" ]; then echo "VM: running ($NCVM, changed Reims)"
      else echo "VM: running (macos, installed Reims)"; fi
      if [ "$mode" = app ]; then echo "mode: app${app:+ ($app)}"
      elif [ "$mode" = desktop ]; then echo "mode: desktop$([ "$fs" = 1 ] && echo " (full screen)")"
      else echo "mode: none"; fi
      echo "speed: $speed"
      echo "tunnel: $tunnel"
    fi
  fi
}

# ---- corona stop (from any state: app, desktop, idle, or stopped) ----
cmd_stop() {
  lock_acquire
  trap 'lock_release' EXIT INT TERM
  stop_session
  if vm_running macos; then
    CORONA_SSH_PORT=2222 guest_desktop_prefs
    stop_vm macos 2222
  fi
  if vm_running "$NCVM"; then
    CORONA_SSH_PORT=$NCPORT guest_desktop_prefs
    stop_vm "$NCVM" "$NCPORT"
  fi
  vm_running "$NCVM" || rm -f "$NCSOCK"
  rm -f "$STATE_FILE" "$S/open.pid" "$S/win.pid" "$S/tunnel.pid"
  lock_release
  trap - EXIT INT TERM
}
