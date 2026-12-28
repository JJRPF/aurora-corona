#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline (no-VM) end-to-end test of GH-15: corona desktop, switching apps without
# restarting the VM, Dock/DND save & restore, status --json, stop from every state,
# and non-Hyprland refusal. Runs in its own isolated headless Hyprland with real
# corona-win, real fake-guest, and real scripts/corona (never touches the real screen,
# ~/.cache/corona, or any VM).
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
CORONA="$root/scripts/corona"
FAKE_GUEST="$root/window/host/fake-guest"
CWIN="$root/window/host/corona-win"
[ -x "$FAKE_GUEST" ] && [ -x "$CWIN" ] || make -C "$root/window/host" >/dev/null || exit 1

tmp=$(mktemp -d /tmp/corona-gh15-test.XXXXXX)
rt=$(mktemp -d /tmp/cgh15-hl.XXXXXX)
chmod 700 "$rt"
fails=0
pass=0
hpid=
open_pids=()

cleanup() {
  for p in "${open_pids[@]:-}"; do [ -n "$p" ] && kill -KILL "$p" 2>/dev/null || true; done
  [ -f "$tmp/state/open.pid" ] && kill -KILL "$(cat "$tmp/state/open.pid")" 2>/dev/null || true
  [ -f "$tmp/vm/qemu.pid" ] && kill -KILL "$(cat "$tmp/vm/qemu.pid")" 2>/dev/null || true
  [ -f "$tmp/reims-win.pid" ] && kill -KILL "$(cat "$tmp/reims-win.pid")" 2>/dev/null || true
  [ -f "$tmp/guest/agent.pid" ] && kill -KILL "$(cat "$tmp/guest/agent.pid")" 2>/dev/null || true
  [ -f "$tmp/state/win.pid" ] && kill -KILL "$(cat "$tmp/state/win.pid")" 2>/dev/null || true
  [ -f "$tmp/state/tunnel.pid" ] && kill -KILL "$(cat "$tmp/state/tunnel.pid")" 2>/dev/null || true
  [ -n "$hpid" ] && kill -KILL "$hpid" 2>/dev/null || true
  rm -rf "$tmp" "$rt"
}
trap cleanup EXIT

# ---- Start isolated headless Hyprland ----
export XDG_RUNTIME_DIR="$rt" AQ_BACKENDS=headless LIBSEAT_BACKEND=noop
unset WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
Hyprland --config "$here/hyprland-test.lua" >"$tmp/hyprland.log" 2>&1 </dev/null &
hpid=$!
for i in $(seq 50); do ls "$rt" | grep -q '^wayland-[0-9]*$' && break; sleep 0.2; done
export WAYLAND_DISPLAY=$(ls "$rt" | grep '^wayland-[0-9]*$' | head -1)
export HYPRLAND_INSTANCE_SIGNATURE=$(ls "$rt/hypr" | head -1)
for i in $(seq 100); do [ -S "$rt/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock" ] && break; sleep 0.2; done
hyprctl output create headless >/dev/null 2>&1; sleep 1

# ---- Build mock environment (isolated state dir, mock reims-ctl, mock guest.sh, mock taskset) ----
mkdir -p "$tmp/state" "$tmp/guest/.corona" "$tmp/bin" "$tmp/vm" "$tmp/cpu-asym" "$tmp/cpu-sym"
for i in 0 1 2 3; do mkdir -p "$tmp/cpu-asym/cpu$i"; echo 522 > "$tmp/cpu-asym/cpu$i/cpu_capacity"; done
for i in 4 5 6 7 8 9; do mkdir -p "$tmp/cpu-asym/cpu$i"; echo 1024 > "$tmp/cpu-asym/cpu$i/cpu_capacity"; done
mkdir -p "$tmp/cpu-asym/cpufreq"
for i in 0 1 2 3 4 5 6 7; do mkdir -p "$tmp/cpu-sym/cpu$i"; echo 1024 > "$tmp/cpu-sym/cpu$i/cpu_capacity"; done
cat > "$tmp/bin/taskset" <<'MOCKTS'
#!/bin/bash
echo "taskset:$*" >> "$MOCK_TMP/events.log"
exit 0
MOCKTS
chmod +x "$tmp/bin/taskset"
echo "dummy" > "$tmp/pw"
printf '#!/bin/sh\nexit 0\n' > "$tmp/mock-qemu"
chmod +x "$tmp/mock-qemu"
printf '#!/bin/sh\nexit 0\n' > "$tmp/mock-winstream"
chmod +x "$tmp/mock-winstream"
md5sum < "$tmp/mock-winstream" | cut -d' ' -f1 > "$tmp/guest/.corona/build.md5"
cp "$tmp/mock-winstream" "$tmp/guest/.corona/winstream.signed"
cp "$tmp/mock-winstream" "$tmp/guest/tmp-winstream"
echo 0 > "$tmp/start_count"
echo 0 > "$tmp/guest/dock_autohide"
echo 0 > "$tmp/guest/dnd"
: > "$tmp/events.log"

cat > "$tmp/bin/mock-reims-ctl" <<'MOCKREIMS'
#!/bin/bash
TMP="$MOCK_TMP"
cmd=$1; shift
case $cmd in
  list)
    if [ -f "$TMP/vm.running" ]; then
      echo "$(cat "$TMP/vm.running")   running   pid=12345"
    fi
    ;;
  start)
    vm=$1; shift
    headless=0
    for a in "$@"; do [ "$a" = "--headless" ] && headless=1; done
    echo "$vm" > "$TMP/vm.running"
    n=$(cat "$TMP/start_count"); echo $((n + 1)) > "$TMP/start_count"
    echo "vm_start:$vm:headless=$headless:m2v=${M2V_NO_FEEDBACK_LOOP:-0}" >> "$TMP/events.log"
    env | grep -E '^(M2V_|REIMS_)' | sort > "$TMP/vm_start.env"
    sleep 300 </dev/null >/dev/null 2>&1 9>&- &
    echo $! > "$TMP/vm/qemu.pid"
    if [ "$headless" = 0 ]; then
      WAYLAND_DISPLAY="$WAYLAND_DISPLAY" XDG_RUNTIME_DIR="$MOCK_RT" \
        foot --app-id=reims-vgpu sleep 300 </dev/null >/dev/null 2>&1 9>&- &
      echo $! > "$TMP/reims-win.pid"
      sleep 0.8
    fi
    ;;
  stop)
    vm=$1
    if [ -f "$TMP/reims-win.pid" ]; then
      kill "$(cat "$TMP/reims-win.pid")" 2>/dev/null || true
      rm -f "$TMP/reims-win.pid"
    fi
    if [ -f "$TMP/vm/qemu.pid" ]; then
      kill "$(cat "$TMP/vm/qemu.pid")" 2>/dev/null || true
      rm -f "$TMP/vm/qemu.pid"
    fi
    rm -f "$TMP/vm.running"
    echo "vm_stop:$vm" >> "$TMP/events.log"
    ;;
esac
MOCKREIMS
chmod +x "$tmp/bin/mock-reims-ctl"

cat > "$tmp/bin/mock-guest.sh" <<'MOCKGUEST'
#!/bin/bash
TMP="$MOCK_TMP"
GDIR="$TMP/guest"
m=$1; shift
if [ "$m" = tunnel ]; then
  echo "tunnel_start:$1" >> "$TMP/events.log"
  trap 'echo "tunnel_stop" >> "$TMP/events.log"; exit 0' TERM INT
  while true; do sleep 1; done
elif [ "$m" = ssh ]; then
  cmd="$*"
  # Create a tiny mock environment with fake macOS commands (defaults, launchctl, open, osascript, killall, codesign, netstat, who, pgrep, sudo)
  PATH="$TMP/guestbin:$PATH" HOME="$GDIR" MOCK_TMP="$TMP" bash -c "$cmd"
else
  exit 0
fi
MOCKGUEST
chmod +x "$tmp/bin/mock-guest.sh"

mkdir -p "$tmp/guestbin"
cat > "$tmp/guestbin/who" <<'EOF'
#!/bin/sh
echo "testtesttest console Dec 25 12:00"
EOF
cat > "$tmp/guestbin/pgrep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/guestbin/codesign" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$tmp/guestbin/killall" <<'EOF'
#!/bin/sh
echo "killall:$*" >> "$MOCK_TMP/events.log"
exit 0
EOF
cat > "$tmp/guestbin/sudo" <<'EOF'
#!/bin/sh
echo "guest_sudo:$*" >> "$MOCK_TMP/events.log"
case "$*" in
  *shutdown*)
    if [ -f "$MOCK_TMP/vm/qemu.pid" ]; then
      kill "$(cat "$MOCK_TMP/vm/qemu.pid")" 2>/dev/null || true
      rm -f "$MOCK_TMP/vm/qemu.pid"
    fi
    rm -f "$MOCK_TMP/vm.running" ;;
esac
exit 0
EOF
cat > "$tmp/guestbin/open" <<'EOF'
#!/bin/sh
echo "guest_open:$*" >> "$MOCK_TMP/events.log"
exit 0
EOF
cat > "$tmp/guestbin/osascript" <<'EOF'
#!/bin/sh
echo "guest_settle_sample" >> "$MOCK_TMP/events.log"
if [ -f "$MOCK_TMP/guest/mock_display" ]; then
  cat "$MOCK_TMP/guest/mock_display"
else
  echo "1920x1110@1"
fi
EOF
cat > "$tmp/guestbin/netstat" <<'EOF'
#!/bin/sh
echo "tcp4 0 0 127.0.0.1.${CORONA_PORT:-7091} *.* LISTEN"
EOF
cat > "$tmp/guestbin/cmp" <<'EOF'
#!/bin/sh
# Treat /private/tmp/winstream as matching our mock copy
exit 0
EOF
cat > "$tmp/guestbin/defaults" <<'EOF'
#!/bin/bash
G="$MOCK_TMP/guest"
curhost=0
[ "$1" = "-currentHost" ] && { curhost=1; shift; }
op=$1; dom=$2; key=$3; shift 3 || true
file=
if [ "$dom" = "com.apple.dock" ] && [ "$key" = "autohide" ]; then file="$G/dock_autohide"; fi
if [ "$dom" = "com.apple.notificationcenterui" ] && [ "$key" = "doNotDisturb" ]; then file="$G/dnd"; fi
[ -n "$file" ] || exit 0
case $op in
  read)
    [ -f "$file" ] || exit 1
    cat "$file"
    ;;
  write)
    val=$2
    case "$val" in true|1) echo 1 > "$file";; false|0) echo 0 > "$file";; esac
    echo "defaults_write:$dom:$key=$(cat "$file")" >> "$MOCK_TMP/events.log"
    ;;
  delete)
    rm -f "$file"
    echo "defaults_delete:$dom:$key" >> "$MOCK_TMP/events.log"
    ;;
esac
EOF
cat > "$tmp/guestbin/launchctl" <<'EOF'
#!/bin/bash
G="$MOCK_TMP/guest"
op=$1; shift
case $op in
  print)
    if [ -f "$G/agent.pid" ] && kill -0 "$(cat "$G/agent.pid")" 2>/dev/null; then
      echo "state = running"
    else
      echo "state = not running"
      if [ -f "$G/last_exit_reason" ]; then
        cat "$G/last_exit_reason"
      fi
    fi
    exit 0
    ;;
  kill)
    if [ -f "$G/agent.pid" ]; then
      p=$(cat "$G/agent.pid")
      kill "$p" 2>/dev/null || true
      rm -f "$G/agent.pid"
      echo "agent_stop" >> "$MOCK_TMP/events.log"
    fi
    exit 0
    ;;
  kickstart)
    if [ -f "$G/agent.pid" ]; then kill "$(cat "$G/agent.pid")" 2>/dev/null || true; rm -f "$G/agent.pid"; fi
    if [ -f "$G/refuse_left" ]; then
      left=$(cat "$G/refuse_left")
      if [ "${left:-0}" -gt 0 ]; then
        echo $((left - 1)) > "$G/refuse_left"
        printf 'last exit code = 0\nlast terminating signal = Killed: 9\nreason = OS_REASON_CODESIGNING\n' > "$G/last_exit_reason"
        echo "agent_refused:left=$((left - 1))" >> "$MOCK_TMP/events.log"
        exit 0
      fi
    fi
    rm -f "$G/last_exit_reason"
    args=$(cat "$G/.corona/args" 2>/dev/null)
    echo "agent_start:$args" >> "$MOCK_TMP/events.log"
    case "$args" in
      "set-display "*)
        spec=${args#set-display }
        printf '%s\n' "$spec" > "$G/mock_display"
        echo "display: $spec (set-display)" >> "$G/.corona/agent.log"
        exit 0
        ;;
    esac
    "$MOCK_FAKE_GUEST" port="${CORONA_PORT:-7091}" secs=120 n=1 fps=15 >"$G/fg.log" 2>&1 &
    echo $! > "$G/agent.pid"
    echo "display: 1920x1080 points, 1920x1080 pixels, scale 1, refresh 60.0 Hz" >> "$G/.corona/agent.log"
    echo "window 1 (slot 0): fake" >> "$G/.corona/agent.log"
    exit 0
    ;;
esac
EOF
chmod +x "$tmp/guestbin/"*

export MOCK_TMP="$tmp"
export MOCK_RT="$rt"
export MOCK_FAKE_GUEST="$FAKE_GUEST"
export PATH="$tmp/bin:$PATH"
export REIMS_CTL="$tmp/bin/mock-reims-ctl"
export CORONA_GUEST_SH="$tmp/bin/mock-guest.sh"
export CORONA_STATE_DIR="$tmp/state"
export CORONA_CONFIG_FILE="$tmp/config.json"
export CORONA_QMP="$tmp/vm/qmp.sock"
export CORONA_CPU_SYSFS="$tmp/cpu-asym"
export CORONA_PORT=7091
export CORONA_NOCOPY_QEMU="$tmp/mock-qemu"
export CORONA_AGENT_BIN="$tmp/mock-winstream"
export CORONA_WIN_BIN="$CWIN"
export CORONA_MIN_MB=1
export REIMS_PW_FILE="$tmp/pw"

check() {
  local name=$1; shift
  if eval "$@"; then
    echo "PASS: $name"
    pass=$((pass + 1))
  else
    echo "FAIL: $name"
    fails=$((fails + 1))
  fi
}

jget() {
  python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); v=d.get(sys.argv[1]); print("null" if v is None else ("true" if v is True else ("false" if v is False else v)))' "$1"
}

wait_for_log() {
  local f=$1 pat=$2
  for i in $(seq 80); do grep -q "$pat" "$f" 2>/dev/null && return 0; sleep 0.2; done
  return 1
}

reims_ws() {
  hyprctl clients -j | python3 -c 'import json,re,sys; cs=[c for c in json.load(sys.stdin) if re.match(r"^reims", c.get("class",""))]; print(cs[0]["workspace"]["name"] if cs else "")'
}
reims_fs() {
  hyprctl clients -j | python3 -c 'import json,re,sys; cs=[c for c in json.load(sys.stdin) if re.match(r"^reims", c.get("class",""))]; print(cs[0]["fullscreen"] if cs else -1)'
}
reims_flt() {
  hyprctl clients -j | python3 -c 'import json,re,sys; cs=[c for c in json.load(sys.stdin) if re.match(r"^reims", c.get("class",""))]; print("1" if cs and cs[0]["floating"] else "0")'
}
fake_tiles() {
  hyprctl clients -j | python3 -c 'import json,sys; print(sum(1 for c in json.load(sys.stdin) if c.get("class")=="corona.fake"))'
}

state_get() {
  [ -f "$tmp/state/state.json" ] || { echo "missing"; return; }
  jget "$1" < "$tmp/state/state.json"
}

pid_alive() {
  local p=$1 st
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 1
  st=$(awk '/^State:/{print $2; exit}' "/proc/$p/status" 2>/dev/null)
  [ -n "$st" ] && [ "$st" != "Z" ] && [ "$st" != "X" ]
}

wait_pid_dead() {
  local p=$1
  for i in $(seq 80); do pid_alive "$p" || return 0; sleep 0.1; done
  return 1
}

echo "=== 1. Status when stopped ==="
st=$("$CORONA" status --json)
echo "  status --json: $st"
check "stopped vm_state" '[ "$(echo "$st" | jget vm_state)" = "stopped" ]'
check "stopped mode" '[ "$(echo "$st" | jget mode)" = "none" ]'
check "stopped app is null" '[ "$(echo "$st" | jget app)" = "null" ]'
check "stopped speed is null" '[ "$(echo "$st" | jget speed)" = "null" ]'

echo "=== 2. Detached corona open Safari nocopy=fast (returns 0, window stays open, no pipe hang) ==="
out1=$("$CORONA" open Safari nocopy=fast 2>&1)
rc1=$?
printf '%s\n' "$out1" > "$tmp/open1.log"
sleep 0.5
owner1=$(state_get owner_pid)
qpid=$(cat "$tmp/vm/qemu.pid" 2>/dev/null)
st=$("$CORONA" status --json)
echo "  rc=$rc1 owner_pid=$owner1 status --json: $st"
check "detached Safari open exited 0 without hanging subshell pipe" '[ "$rc1" = "0" ]'
check "Safari open logged 'Safari is on the screen' on stderr" 'grep -q "corona: Safari is on the screen" "$tmp/open1.log"'
check "state.json records live detached owner_pid matching open.pid" '[ -n "$owner1" ] && [ "$owner1" != "null" ] && pid_alive "$owner1" && [ "$(cat "$tmp/state/open.pid" 2>/dev/null)" = "$owner1" ]'
check "detached watcher runs in its own session (setsid)" '[ "$(ps -o sid= -p "$owner1" 2>/dev/null | tr -d " ")" = "$owner1" ]'
check "pin_vm_pcores invoked taskset -apc 4,5,6,7,8,9 on QEMU pid" 'grep -q "taskset:-apc 4,5,6,7,8,9 $qpid" "$tmp/events.log"'
check "nocopy=fast sets proven M2V/REIMS env defaults" '
  grep -qx "M2V_NO_FEEDBACK_LOOP=1" "$tmp/vm_start.env" &&
  grep -qx "M2V_MULTIMIP_FEEDBACK_LOOP=1" "$tmp/vm_start.env" &&
  grep -qx "M2V_SUBMIT_DEEP=1" "$tmp/vm_start.env" &&
  grep -qx "M2V_LOCAL_READ=1" "$tmp/vm_start.env" &&
  grep -qx "M2V_HALF_HOLD_EXT=1" "$tmp/vm_start.env" &&
  grep -qx "REIMS_PASS_HOIST=1" "$tmp/vm_start.env" &&
  grep -qx "M2V_SMALL_PASS_MRT=1" "$tmp/vm_start.env" &&
  grep -qx "REIMS_SMALL_PASS_MRT=1" "$tmp/vm_start.env" &&
  grep -qx "REIMS_VGPU_WINDOW_BAR=1" "$tmp/vm_start.env" &&
  grep -qx "REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never" "$tmp/vm_start.env" &&
  grep -qx "REIMS_RING_ASYNC_FENCE=1" "$tmp/vm_start.env" &&
  grep -qx "REIMS_RING_TILED_MOD=1" "$tmp/vm_start.env" &&
  grep -qx "REIMS_ANSWER_EARLY=late" "$tmp/vm_start.env" &&
  grep -qx "REIMS_RING_SLOTS=8" "$tmp/vm_start.env" &&
  grep -qx "REIMS_VGPU_WINDOW_HIDPI=0" "$tmp/vm_start.env"
'
check "nocopy=fast omits regressive/unproven M2V/REIMS flags" '
  ! grep -qE "^(M2V_INLINE_RENDER_AREA|M2V_SCOPED_RENDER_AREA|M2V_NO_IMPLICIT_SRGB_MUTABLE|M2V_LOCAL_READ_TRUST_CLEAR|REIMS_NO_SPLIT|M2V_DEFER_OWN_INPUTS)=" "$tmp/vm_start.env"
'
check "Safari tile shown in Hyprland" '[ "$(fake_tiles)" = "1" ]'
check "Reims window hidden on special:corona" '[ "$(reims_ws)" = "special:corona" ]'
check "Reims window floating when hidden" '[ "$(reims_flt)" = "1" ]'
check "Dock autohide saved (0) and enabled (1)" '[ "$(cat "$tmp/guest/.corona/dock-autohide.saved")" = "0" ] && [ "$(cat "$tmp/guest/dock_autohide")" = "1" ]'
check "status reports app=Safari speed=fast" '[ "$(echo "$st" | jget mode)" = "app" ] && [ "$(echo "$st" | jget app)" = "Safari" ] && [ "$(echo "$st" | jget speed)" = "fast" ]'

echo "=== 3. Warm switch from same shell: detached corona open Notes (replaces detached owner_pid) ==="
ev_before=$(wc -l < "$tmp/events.log")
out2=$("$CORONA" open Notes 2>&1)
rc2=$?
printf '%s\n' "$out2" > "$tmp/open2.log"
sleep 0.5
owner2=$(state_get owner_pid)
st=$("$CORONA" status --json)
echo "  rc=$rc2 owner_pid=$owner2 (prev=$owner1) status --json: $st"
check "detached Notes open exited 0" '[ "$rc2" = "0" ]'
check "previous detached Safari watcher exited cleanly" 'wait_pid_dead "$owner1"'
check "new detached Notes watcher is live and distinct" '[ -n "$owner2" ] && [ "$owner2" != "null" ] && [ "$owner2" != "$owner1" ] && pid_alive "$owner2"'
check "VM was NOT restarted (start_count still 1)" '[ "$(cat "$tmp/start_count")" = "1" ]'
check "Notes tile shown in Hyprland" '[ "$(fake_tiles)" = "1" ]'
check "display settle skipped on app-to-app switch" '! tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "guest_settle_sample"'
check "agent stopped before tunnel stopped" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -n "agent_stop\|tunnel_stop" | awk -F: "NR==1{a=\$2} NR==2{b=\$2} END{exit !(a==\"agent_stop\" && b==\"tunnel_stop\")}"'
check "Dock saved value still 0 (not overwritten with 1)" '[ "$(cat "$tmp/guest/.corona/dock-autohide.saved")" = "0" ]'
check "status reports app=Notes speed=fast" '[ "$(echo "$st" | jget mode)" = "app" ] && [ "$(echo "$st" | jget app)" = "Notes" ] && [ "$(echo "$st" | jget speed)" = "fast" ]'

echo "=== 4. Switch from detached Notes to full macOS desktop ==="
ev_before=$(wc -l < "$tmp/events.log")
"$CORONA" desktop >"$tmp/desk1.log" 2>&1
rc_d=$?
sleep 0.5
st=$("$CORONA" status --json)
echo "  status --json: $st (desktop rc=$rc_d)"
check "corona desktop returned 0" '[ "$rc_d" = "0" ]'
check "desktop logged 'macOS desktop is on the screen' on stderr" 'grep -q "corona: macOS desktop is on the screen" "$tmp/desk1.log"'
check "detached Notes watcher exited cleanly" 'wait_pid_dead "$owner2"'
check "state.json owner_pid cleared in desktop mode" '[ "$(state_get owner_pid)" = "null" ]'
check "desktop pinned QEMU to P-cores" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "taskset:-apc 4,5,6,7,8,9 $qpid"'
check "no fake-guest tiles remain" '[ "$(fake_tiles)" = "0" ]'
check "no corona-win listening on port" '! ss -ltn | grep -q ":$CORONA_PORT "'
check "Reims window moved to visible workspace" '[ -n "$(reims_ws)" ] && case "$(reims_ws)" in special:*) false;; *) true;; esac'
check "Reims window tiled (not floating)" '[ "$(reims_flt)" = "0" ]'
check "Reims window not fullscreen" '[ "$(reims_fs)" = "0" ]'
check "Dock autohide restored to 0 and saved marker cleared" '[ "$(cat "$tmp/guest/dock_autohide")" = "0" ] && [ ! -f "$tmp/guest/.corona/dock-autohide.saved" ]'
check "status reports mode=desktop fullscreen=false" '[ "$(echo "$st" | jget mode)" = "desktop" ] && [ "$(echo "$st" | jget app)" = "null" ] && [ "$(echo "$st" | jget fullscreen)" = "false" ]'

echo "=== 5. Desktop fullscreen and back to tiled ==="
"$CORONA" desktop --fullscreen >"$tmp/desk2.log" 2>&1
sleep 0.4
st=$("$CORONA" status --json)
st_txt=$("$CORONA" status)
echo "  status --json: $st"
check "Reims window is fullscreen" '[ "$(reims_fs)" != "0" ]'
check "desktop --fullscreen logged '(full screen)' on stderr" 'grep -q "corona: macOS desktop is on the screen (full screen)" "$tmp/desk2.log"'
check "status reports fullscreen=true" '[ "$(echo "$st" | jget mode)" = "desktop" ] && [ "$(echo "$st" | jget fullscreen)" = "true" ]'
check "plain status mentions desktop (full screen)" 'echo "$st_txt" | grep -q "mode: desktop (full screen)"'
"$CORONA" desktop >"$tmp/desk2b.log" 2>&1
sleep 0.3
check "desktop without --fullscreen unsets fullscreen" '[ "$(reims_fs)" = "0" ]'
"$CORONA" desktop --fullscreen >"$tmp/desk2c.log" 2>&1
sleep 0.3

echo "=== 6. Back from desktop to detached Safari (same VM, still 1 start) ==="
ev_before=$(wc -l < "$tmp/events.log")
"$CORONA" open Safari >"$tmp/open3.log" 2>&1
rc3=$?
sleep 0.5
owner3=$(state_get owner_pid)
st=$("$CORONA" status --json)
echo "  rc=$rc3 owner_pid=$owner3 status --json: $st"
check "detached Safari open from desktop exited 0" '[ "$rc3" = "0" ]'
check "VM still started only once" '[ "$(cat "$tmp/start_count")" = "1" ]'
check "Reims window hidden back on special:corona, floating, unfullscreened" '[ "$(reims_ws)" = "special:corona" ] && [ "$(reims_flt)" = "1" ] && [ "$(reims_fs)" = "0" ]'
check "display settle ran after Reims window resized back" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "guest_settle_sample"'
check "Dock autohide set to 1 again (saved=0)" '[ "$(cat "$tmp/guest/dock_autohide")" = "1" ] && [ "$(cat "$tmp/guest/.corona/dock-autohide.saved")" = "0" ]'
check "Safari tile back on screen" '[ "$(fake_tiles)" = "1" ]'
check "status reports app=Safari" '[ "$(echo "$st" | jget mode)" = "app" ] && [ "$(echo "$st" | jget app)" = "Safari" ]'

echo "=== 6b. Closing last window lets detached watcher clean up corona-win/tunnel/state ==="
echo "every streamed window is gone" >> "$tmp/guest/.corona/agent.log"
if [ -f "$tmp/guest/agent.pid" ]; then
  kill "$(cat "$tmp/guest/agent.pid")" 2>/dev/null || true
  rm -f "$tmp/guest/agent.pid"
fi
check "detached watcher exited after last window closed" 'wait_pid_dead "$owner3"'
sleep 0.3
st_closed=$("$CORONA" status --json)
echo "  status after last window closed: $st_closed"
check "watcher logged last window closed to open.log" 'grep -q "the last window of Safari is closed" "$tmp/state/open.log"'
check "no tiles, listening port, or pid files left after last window close" '[ "$(fake_tiles)" = "0" ] && ! ss -ltn | grep -q ":$CORONA_PORT " && [ ! -f "$tmp/state/open.pid" ] && [ ! -f "$tmp/state/win.pid" ] && [ ! -f "$tmp/state/tunnel.pid" ]'
check "status after last window close is vm=running mode=none tunnel=down" '[ "$(echo "$st_closed" | jget vm_state)" = "running" ] && [ "$(echo "$st_closed" | jget mode)" = "none" ] && [ "$(echo "$st_closed" | jget tunnel)" = "down" ]'
check "state.json cleared owner_pid after last window close" '[ "$(state_get mode)" = "none" ] && [ "$(state_get owner_pid)" = "null" ]'

echo "=== 7. Stop from detached app state ==="
"$CORONA" open Safari >"$tmp/open3b.log" 2>&1
owner3b=$(state_get owner_pid)
"$CORONA" stop >"$tmp/stop1.log" 2>&1
st=$("$CORONA" status --json)
echo "  status --json: $st"
check "stop cleaned up detached watcher" 'wait_pid_dead "$owner3b"'
check "stop from app shuts VM down" '[ "$(echo "$st" | jget vm_state)" = "stopped" ]'
check "stop from app restores Dock autohide to 0" '[ "$(cat "$tmp/guest/dock_autohide")" = "0" ]'
check "no tiles or listening port left" '[ "$(fake_tiles)" = "0" ] && ! ss -ltn | grep -q ":$CORONA_PORT "'

echo "=== 8. Dock autohide preservation: earlier value = 1 (must NOT force 0) and unset ==="
echo 1 > "$tmp/guest/dock_autohide"
"$CORONA" open Safari nocopy=fast >"$tmp/open4.log" 2>&1
"$CORONA" desktop >"$tmp/desk3.log" 2>&1
check "Dock autohide=1 preserved in desktop mode" '[ "$(cat "$tmp/guest/dock_autohide")" = "1" ]'

rm -f "$tmp/guest/dock_autohide"
"$CORONA" open Safari >"$tmp/open5.log" 2>&1
check "unset Dock autohide saved as unset and enabled during app" '[ "$(cat "$tmp/guest/.corona/dock-autohide.saved")" = "unset" ] && [ "$(cat "$tmp/guest/dock_autohide")" = "1" ]'
"$CORONA" desktop >"$tmp/desk4.log" 2>&1
check "unset Dock autohide deleted back to unset in desktop mode" '[ ! -f "$tmp/guest/dock_autohide" ]'

echo "=== 9. Stop from desktop state, then desktop from stopped VM ==="
"$CORONA" stop >"$tmp/stop2.log" 2>&1
check "stop from desktop shuts VM down" '[ "$("$CORONA" status --json | jget vm_state)" = "stopped" ]'
echo 0 > "$tmp/guest/dock_autohide"
"$CORONA" desktop >"$tmp/desk5.log" 2>&1
sleep 0.5
st=$("$CORONA" status --json)
check "desktop from stopped VM works and shows Reims window" '[ "$(echo "$st" | jget mode)" = "desktop" ] && [ -n "$(reims_ws)" ]'
check "desktop from stopped VM passes REIMS_VGPU_WINDOW_HIDPI=0 on 1x headless monitor" 'grep -qx "REIMS_VGPU_WINDOW_HIDPI=0" "$tmp/vm_start.env"'
check "desktop from stopped VM leaves Dock autohide untouched (0)" '[ "$(cat "$tmp/guest/dock_autohide")" = "0" ]'
"$CORONA" stop >"$tmp/stop3.log" 2>&1
"$CORONA" desktop scale=2 maxpx=0 >"$tmp/desk5b.log" 2>&1
sleep 0.5
check "desktop scale=2 maxpx=0 from stopped VM passes REIMS_VGPU_WINDOW_HIDPI=1" 'grep -qx "REIMS_VGPU_WINDOW_HIDPI=1" "$tmp/vm_start.env"'
"$CORONA" stop >"$tmp/stop3b.log" 2>&1

echo "=== 10. Foreground --fg mode: stays attached, warm switch from --fg, and Ctrl-C ==="
python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
  "$CORONA" open "System Settings" --fg nocopy=fast >"$tmp/open6.log" 2>&1 &
p6=$!; open_pids+=("$p6")
wait_for_log "$tmp/open6.log" "System Settings is on the screen"
sleep 0.4
st_sp=$("$CORONA" status --json)
check "--fg stays attached in foreground after window is on screen" 'pid_alive "$p6"'
check "--fg records its own pid as owner_pid" '[ "$(state_get owner_pid)" = "$p6" ]'
check "app name with space reported accurately" '[ "$(echo "$st_sp" | jget app)" = "System Settings" ]'
"$CORONA" open Notes >"$tmp/open6_sw.log" 2>&1
rc_sw=$?
rc6_sw=99; wait "$p6" 2>/dev/null; rc6_sw=$?
check "warm switch from --fg to detached Notes succeeded and --fg exited 0" '[ "$rc_sw" = "0" ] && [ "$rc6_sw" = "0" ]'

python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
  "$CORONA" open "System Settings" --fg >"$tmp/open6b.log" 2>&1 &
p6b=$!; open_pids+=("$p6b")
wait_for_log "$tmp/open6b.log" "System Settings is on the screen"
kill -INT "$p6b" 2>/dev/null || true
wait "$p6b" 2>/dev/null || true
st=$("$CORONA" status --json)
echo "  status after --fg Ctrl-C: $st"
check "after --fg Ctrl-C VM running and mode=none" '[ "$(echo "$st" | jget vm_state)" = "running" ] && [ "$(echo "$st" | jget mode)" = "none" ]'
"$CORONA" stop >"$tmp/stop4.log" 2>&1
check "stop from idle shuts VM down and restores Dock" '[ "$("$CORONA" status --json | jget vm_state)" = "stopped" ] && [ "$(cat "$tmp/guest/dock_autohide")" = "0" ]'

echo "=== 11. Non-Hyprland compositor message ==="
out_nonhl=$(HYPRLAND_INSTANCE_SIGNATURE= "$CORONA" desktop 2>&1); rc_nonhl=$?
echo "  non-Hyprland output (rc=$rc_nonhl): $out_nonhl"
check "non-Hyprland desktop exits non-zero with plain message" '[ "$rc_nonhl" != "0" ] && echo "$out_nonhl" | grep -qi "Hyprland"'
check "non-Hyprland desktop started no VM" '[ "$("$CORONA" status --json | jget vm_state)" = "stopped" ]'

echo "=== 12. Headless macos VM refuses desktop cleanly without killing VM ==="
"$CORONA" open Safari nocopy=off >"$tmp/open7.log" 2>&1
owner7=$(state_get owner_pid)
out_hl=$( "$CORONA" desktop 2>&1 ); rc_hl=$?
echo "  headless macos desktop output (rc=$rc_hl): $out_hl"
check "headless macos desktop exits non-zero with plain message" '[ "$rc_hl" != "0" ] && echo "$out_hl" | grep -qi "headless\|no Reims window"'
check "headless macos detached watcher stopped cleanly" 'wait_pid_dead "$owner7"'
check "headless macos VM was NOT killed" '[ "$("$CORONA" status --json | jget vm_state)" = "running" ]'
"$CORONA" stop >/dev/null 2>&1

echo "=== 13. First launchd start refused (OS_REASON_CODESIGNING) retries and recovers ==="
echo 1 > "$tmp/guest/refuse_left"
"$CORONA" open Safari nocopy=fast >"$tmp/open8.log" 2>&1
rc8=$?
sleep 0.3
owner8=$(state_get owner_pid)
check "refused first start retried and exited 0 (detached)" '[ "$rc8" = "0" ] && pid_alive "$owner8"'
check "refused first start logged actual launchctl reason and retried" 'grep -q "OS_REASON_CODESIGNING" "$tmp/open8.log" && grep -q "retrying" "$tmp/open8.log"'
check "second start recovered and showed Safari tile" '[ "$(fake_tiles)" = "1" ]'
"$CORONA" stop >/dev/null 2>&1
wait_pid_dead "$owner8" || true

echo "=== 14. Persistent launchd refusal fails promptly with diagnostics ==="
echo 10 > "$tmp/guest/refuse_left"
t0_ref=$(date +%s)
"$CORONA" open Safari nocopy=fast >"$tmp/open9.log" 2>&1
rc_ref=$?
t1_ref=$(date +%s)
dt_ref=$((t1_ref - t0_ref))
rm -f "$tmp/guest/refuse_left" "$tmp/guest/last_exit_reason"
echo "  persistent refusal rc=$rc_ref in ${dt_ref}s:"
tail -n 6 "$tmp/open9.log" | sed 's/^/    /'
check "persistent refusal exited non-zero promptly (<25s)" '[ "$rc_ref" != "0" ] && [ "$dt_ref" -lt 25 ]'
check "persistent refusal printed ERROR and OS_REASON_CODESIGNING" 'grep -q "ERROR: the helper never showed a window" "$tmp/open9.log" && grep -q "OS_REASON_CODESIGNING" "$tmp/open9.log"'
check "persistent refusal left no orphan win/tunnel/watcher" '! ss -ltn | grep -q ":$CORONA_PORT " && [ ! -f "$tmp/state/open.pid" ] && [ ! -f "$tmp/state/win.pid" ] && [ ! -f "$tmp/state/tunnel.pid" ]'
"$CORONA" stop >/dev/null 2>&1

echo "=== 15. Portable P-core tier parser & pin_vm_pcores (synthetic capacity tables) ==="
mkdir -p "$tmp/cpu-numsort" "$tmp/cpu-3tier" "$tmp/cpu-offline" "$tmp/cpu-empty"
for i in 0 1; do mkdir -p "$tmp/cpu-numsort/cpu$i"; echo 400 > "$tmp/cpu-numsort/cpu$i/cpu_capacity"; done
for i in 2 3 10 11; do mkdir -p "$tmp/cpu-numsort/cpu$i"; echo 1024 > "$tmp/cpu-numsort/cpu$i/cpu_capacity"; done
for i in 0 1 2 3; do mkdir -p "$tmp/cpu-3tier/cpu$i"; echo 384 > "$tmp/cpu-3tier/cpu$i/cpu_capacity"; done
for i in 4 5; do mkdir -p "$tmp/cpu-3tier/cpu$i"; echo 768 > "$tmp/cpu-3tier/cpu$i/cpu_capacity"; done
for i in 6 7; do mkdir -p "$tmp/cpu-3tier/cpu$i"; echo 1024 > "$tmp/cpu-3tier/cpu$i/cpu_capacity"; done
cp -a "$tmp/cpu-asym/." "$tmp/cpu-offline/"
echo 0 > "$tmp/cpu-offline/cpu9/online"

run_detect() {
  bash -c 'S="$1"; . "$2/scripts/corona-mode.sh"; detect_pcores "$3"' _ "$tmp/state" "$root" "$1"
}
check "asymmetric 2-tier (4x522 + 6x1024) -> 4,5,6,7,8,9" '[ "$(run_detect "$tmp/cpu-asym")" = "4,5,6,7,8,9" ]'
check "asymmetric numeric sort (>10 CPUs) -> 2,3,10,11" '[ "$(run_detect "$tmp/cpu-numsort")" = "2,3,10,11" ]'
check "asymmetric 3-tier selects highest tier -> 6,7" '[ "$(run_detect "$tmp/cpu-3tier")" = "6,7" ]'
check "offline P-core excluded -> 4,5,6,7,8" '[ "$(run_detect "$tmp/cpu-offline")" = "4,5,6,7,8" ]'
check "symmetric table (8x1024) -> empty (no-op)" '[ -z "$(run_detect "$tmp/cpu-sym")" ]'
check "missing cpu_capacity dir -> empty (no-op)" '[ -z "$(run_detect "$tmp/cpu-empty")" ]'

ev_before=$(wc -l < "$tmp/events.log")
CORONA_CPU_SYSFS="$tmp/cpu-sym" "$CORONA" open Safari nocopy=fast >"$tmp/open_sym.log" 2>&1
rc_sym=$?
check "symmetric host corona open succeeds and skips taskset" '[ "$rc_sym" = "0" ] && ! tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "^taskset:"'
"$CORONA" stop >/dev/null 2>&1

check "missing taskset in PATH safely no-ops" 'bash -c '\''S="$1"; say() { :; }; . "$2/scripts/corona-mode.sh"; PATH=/nonexistent CORONA_CPU_SYSFS="$3" pin_vm_pcores macos-nocopy'\'' _ "$tmp/state" "$root" "$tmp/cpu-asym"'

echo "=== 16. sync_desktop_display: no-op when matching, set-display when stuck at 1920x1080@1 ==="
hyprctl eval 'hl.monitor({ output = "HEADLESS-1", mode = "2560x1440@60", position = "0x0", scale = 1 })' >/dev/null 2>&1
sleep 0.4
echo "2560x1440@1" > "$tmp/guest/mock_display"
ev_before=$(wc -l < "$tmp/events.log")
"$CORONA" desktop --fullscreen >"$tmp/desk16a.log" 2>&1
rc16a=$?
check "sync_desktop_display no-op when guest display already matches 2560x1440@1" '
  [ "$rc16a" = "0" ] &&
  ! tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "^agent_start:" &&
  [ "$(cat "$tmp/guest/mock_display")" = "2560x1440@1" ]
'
echo "1920x1080@1" > "$tmp/guest/mock_display"
ev_before=$(wc -l < "$tmp/events.log")
"$CORONA" desktop --fullscreen >"$tmp/desk16b.log" 2>&1
rc16b=$?
check "sync_desktop_display invokes set-display 2560x1440@1 when stuck at 1920x1080@1" '
  [ "$rc16b" = "0" ] &&
  tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -qx "agent_start:set-display 2560x1440@1" &&
  [ "$(cat "$tmp/guest/mock_display")" = "2560x1440@1" ] &&
  grep -q "syncing guest display from 1920x1080@1 to 2560x1440@1" "$tmp/desk16b.log" &&
  [ ! -f "$tmp/guest/agent.pid" ] &&
  [ "$(fake_tiles)" = "0" ]
'
"$CORONA" stop >/dev/null 2>&1

echo "=== 17. nocopy=fast Track 5 explicit =0 env overrides & FAST_QEMU default ==="
check "scripts/corona FAST_QEMU points to desktop-reims-fix-7a01d2171-4b8c293c3 build" '
  grep -q "^FAST_QEMU=\$HOME/.local/share/corona-reims-fps-out/qemu/20261227-235655-desktop-reims-fix-7a01d2171-4b8c293c3/bin/qemu-system-aarch64$" "$CORONA"
'
M2V_MULTIMIP_FEEDBACK_LOOP=0 REIMS_PASS_HOIST=0 M2V_HALF_HOLD_EXT=0 M2V_SMALL_PASS_MRT=0 REIMS_SMALL_PASS_MRT=0 "$CORONA" open Safari nocopy=fast >"$tmp/open17.log" 2>&1
rc17=$?
check "nocopy=fast respects explicit =0 env overrides (MULTIMIP, PASS_HOIST, HALF_HOLD_EXT, SMALL_PASS_MRT)" '
  [ "$rc17" = "0" ] &&
  grep -qx "M2V_MULTIMIP_FEEDBACK_LOOP=0" "$tmp/vm_start.env" &&
  grep -qx "REIMS_PASS_HOIST=0" "$tmp/vm_start.env" &&
  grep -qx "M2V_HALF_HOLD_EXT=0" "$tmp/vm_start.env" &&
  grep -qx "M2V_SMALL_PASS_MRT=0" "$tmp/vm_start.env" &&
  grep -qx "REIMS_SMALL_PASS_MRT=0" "$tmp/vm_start.env" &&
  grep -qx "M2V_NO_FEEDBACK_LOOP=1" "$tmp/vm_start.env" &&
  grep -qx "REIMS_VGPU_WINDOW_BAR=1" "$tmp/vm_start.env" &&
  grep -qx "REIMS_VGPU_WINDOW_GRAB_KEYBOARD=never" "$tmp/vm_start.env" &&
  ! grep -qE "^M2V_INLINE_RENDER_AREA=" "$tmp/vm_start.env"
'
"$CORONA" stop >/dev/null 2>&1

echo ""
echo "SUMMARY: $pass passed, $fails failed"
[ "$fails" = 0 ]
