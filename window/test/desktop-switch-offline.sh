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

# ---- Build mock environment (isolated state dir, mock reims-ctl, mock guest.sh) ----
mkdir -p "$tmp/state" "$tmp/guest/.corona" "$tmp/bin"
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
    if [ "$headless" = 0 ]; then
      WAYLAND_DISPLAY="$WAYLAND_DISPLAY" XDG_RUNTIME_DIR="$MOCK_RT" \
        foot --app-id=reims-vgpu sleep 300 >/dev/null 2>&1 &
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
  *shutdown*) rm -f "$MOCK_TMP/vm.running" ;;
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
echo "1920x1110@1"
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
    echo "agent_start:$(cat "$G/.corona/args" 2>/dev/null)" >> "$MOCK_TMP/events.log"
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
export REIMS_CTL="$tmp/bin/mock-reims-ctl"
export CORONA_GUEST_SH="$tmp/bin/mock-guest.sh"
export CORONA_STATE_DIR="$tmp/state"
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

echo "=== 1. Status when stopped ==="
st=$("$CORONA" status --json)
echo "  status --json: $st"
check "stopped vm_state" '[ "$(echo "$st" | jget vm_state)" = "stopped" ]'
check "stopped mode" '[ "$(echo "$st" | jget mode)" = "none" ]'
check "stopped app is null" '[ "$(echo "$st" | jget app)" = "null" ]'
check "stopped speed is null" '[ "$(echo "$st" | jget speed)" = "null" ]'

echo "=== 2. Open Safari nocopy=fast ==="
"$CORONA" open Safari nocopy=fast >"$tmp/open1.log" 2>&1 &
p1=$!; open_pids+=("$p1")
wait_for_log "$tmp/open1.log" "Safari is on the screen"
sleep 0.5
st=$("$CORONA" status --json)
echo "  status --json: $st"
check "Safari open logged 'Safari is on the screen' on stderr" 'grep -q "corona: Safari is on the screen" "$tmp/open1.log"'
check "Safari tile shown in Hyprland" '[ "$(fake_tiles)" = "1" ]'
check "Reims window hidden on special:corona" '[ "$(reims_ws)" = "special:corona" ]'
check "Reims window floating when hidden" '[ "$(reims_flt)" = "1" ]'
check "Dock autohide saved (0) and enabled (1)" '[ "$(cat "$tmp/guest/.corona/dock-autohide.saved")" = "0" ] && [ "$(cat "$tmp/guest/dock_autohide")" = "1" ]'
check "status reports app=Safari speed=fast" '[ "$(echo "$st" | jget mode)" = "app" ] && [ "$(echo "$st" | jget app)" = "Safari" ] && [ "$(echo "$st" | jget speed)" = "fast" ]'

echo "=== 3. Switch to Notes without restarting VM (and without repeating nocopy=fast) ==="
ev_before=$(wc -l < "$tmp/events.log")
"$CORONA" open Notes >"$tmp/open2.log" 2>&1 &
p2=$!; open_pids+=("$p2")
wait_for_log "$tmp/open2.log" "Notes is on the screen"
sleep 0.5
rc1=99; wait "$p1" 2>/dev/null; rc1=$?
st=$("$CORONA" status --json)
echo "  status --json: $st (old Safari exit=$rc1)"
check "old Safari session exited cleanly (0)" '[ "$rc1" = "0" ]'
check "VM was NOT restarted (start_count still 1)" '[ "$(cat "$tmp/start_count")" = "1" ]'
check "Notes tile shown in Hyprland" '[ "$(fake_tiles)" = "1" ]'
check "display settle skipped on app-to-app switch" '! tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "guest_settle_sample"'
check "agent stopped before tunnel stopped" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -n "agent_stop\|tunnel_stop" | awk -F: "NR==1{a=\$2} NR==2{b=\$2} END{exit !(a==\"agent_stop\" && b==\"tunnel_stop\")}"'
check "Dock saved value still 0 (not overwritten with 1)" '[ "$(cat "$tmp/guest/.corona/dock-autohide.saved")" = "0" ]'
check "status reports app=Notes speed=fast" '[ "$(echo "$st" | jget mode)" = "app" ] && [ "$(echo "$st" | jget app)" = "Notes" ] && [ "$(echo "$st" | jget speed)" = "fast" ]'

echo "=== 4. Switch from Notes to full macOS desktop ==="
"$CORONA" desktop >"$tmp/desk1.log" 2>&1
rc_d=$?
rc2=99; wait "$p2" 2>/dev/null; rc2=$?
sleep 0.5
st=$("$CORONA" status --json)
echo "  status --json: $st (desktop rc=$rc_d, old Notes rc=$rc2)"
check "corona desktop returned 0" '[ "$rc_d" = "0" ]'
check "desktop logged 'macOS desktop is on the screen' on stderr" 'grep -q "corona: macOS desktop is on the screen" "$tmp/desk1.log"'
check "old Notes session exited cleanly (0)" '[ "$rc2" = "0" ]'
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

echo "=== 6. Back from desktop to Safari (same VM, still 1 start) ==="
ev_before=$(wc -l < "$tmp/events.log")
"$CORONA" open Safari >"$tmp/open3.log" 2>&1 &
p3=$!; open_pids+=("$p3")
wait_for_log "$tmp/open3.log" "Safari is on the screen"
sleep 0.5
st=$("$CORONA" status --json)
echo "  status --json: $st"
check "VM still started only once" '[ "$(cat "$tmp/start_count")" = "1" ]'
check "Reims window hidden back on special:corona, floating, unfullscreened" '[ "$(reims_ws)" = "special:corona" ] && [ "$(reims_flt)" = "1" ] && [ "$(reims_fs)" = "0" ]'
check "display settle ran after Reims window resized back" 'tail -n +$((ev_before + 1)) "$tmp/events.log" | grep -q "guest_settle_sample"'
check "Dock autohide set to 1 again (saved=0)" '[ "$(cat "$tmp/guest/dock_autohide")" = "1" ] && [ "$(cat "$tmp/guest/.corona/dock-autohide.saved")" = "0" ]'
check "Safari tile back on screen" '[ "$(fake_tiles)" = "1" ]'
check "status reports app=Safari" '[ "$(echo "$st" | jget mode)" = "app" ] && [ "$(echo "$st" | jget app)" = "Safari" ]'

echo "=== 7. Stop from app state ==="
"$CORONA" stop >"$tmp/stop1.log" 2>&1
wait "$p3" 2>/dev/null || true
st=$("$CORONA" status --json)
echo "  status --json: $st"
check "stop from app shuts VM down" '[ "$(echo "$st" | jget vm_state)" = "stopped" ]'
check "stop from app restores Dock autohide to 0" '[ "$(cat "$tmp/guest/dock_autohide")" = "0" ]'
check "no tiles or listening port left" '[ "$(fake_tiles)" = "0" ] && ! ss -ltn | grep -q ":$CORONA_PORT "'

echo "=== 8. Dock autohide preservation: earlier value = 1 (must NOT force 0) and unset ==="
echo 1 > "$tmp/guest/dock_autohide"
"$CORONA" open Safari nocopy=fast >"$tmp/open4.log" 2>&1 &
p4=$!; open_pids+=("$p4")
wait_for_log "$tmp/open4.log" "Safari is on the screen"
"$CORONA" desktop >"$tmp/desk3.log" 2>&1
wait "$p4" 2>/dev/null || true
check "Dock autohide=1 preserved in desktop mode" '[ "$(cat "$tmp/guest/dock_autohide")" = "1" ]'

rm -f "$tmp/guest/dock_autohide"
"$CORONA" open Safari >"$tmp/open5.log" 2>&1 &
p5=$!; open_pids+=("$p5")
wait_for_log "$tmp/open5.log" "Safari is on the screen"
check "unset Dock autohide saved as unset and enabled during app" '[ "$(cat "$tmp/guest/.corona/dock-autohide.saved")" = "unset" ] && [ "$(cat "$tmp/guest/dock_autohide")" = "1" ]'
"$CORONA" desktop >"$tmp/desk4.log" 2>&1
wait "$p5" 2>/dev/null || true
check "unset Dock autohide deleted back to unset in desktop mode" '[ ! -f "$tmp/guest/dock_autohide" ]'

echo "=== 9. Stop from desktop state, then desktop from stopped VM ==="
"$CORONA" stop >"$tmp/stop2.log" 2>&1
check "stop from desktop shuts VM down" '[ "$("$CORONA" status --json | jget vm_state)" = "stopped" ]'
echo 0 > "$tmp/guest/dock_autohide"
"$CORONA" desktop >"$tmp/desk5.log" 2>&1
sleep 0.5
st=$("$CORONA" status --json)
check "desktop from stopped VM works and shows Reims window" '[ "$(echo "$st" | jget mode)" = "desktop" ] && [ -n "$(reims_ws)" ]'
check "desktop from stopped VM leaves Dock autohide untouched (0)" '[ "$(cat "$tmp/guest/dock_autohide")" = "0" ]'
"$CORONA" stop >"$tmp/stop3.log" 2>&1

echo "=== 10. Ctrl-C leaves VM idle, then stop from idle (and app name with spaces) ==="
python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
  "$CORONA" open "System Settings" nocopy=fast >"$tmp/open6.log" 2>&1 &
p6=$!; open_pids+=("$p6")
wait_for_log "$tmp/open6.log" "System Settings is on the screen"
st_sp=$("$CORONA" status --json)
check "app name with space reported accurately" '[ "$(echo "$st_sp" | jget app)" = "System Settings" ]'
kill -INT "$p6" 2>/dev/null || true
wait "$p6" 2>/dev/null || true
st=$("$CORONA" status --json)
echo "  status after Ctrl-C: $st"
check "after Ctrl-C VM running and mode=none" '[ "$(echo "$st" | jget vm_state)" = "running" ] && [ "$(echo "$st" | jget mode)" = "none" ]'
"$CORONA" stop >"$tmp/stop4.log" 2>&1
check "stop from idle shuts VM down and restores Dock" '[ "$("$CORONA" status --json | jget vm_state)" = "stopped" ] && [ "$(cat "$tmp/guest/dock_autohide")" = "0" ]'

echo "=== 11. Non-Hyprland compositor message ==="
out_nonhl=$(HYPRLAND_INSTANCE_SIGNATURE= "$CORONA" desktop 2>&1); rc_nonhl=$?
echo "  non-Hyprland output (rc=$rc_nonhl): $out_nonhl"
check "non-Hyprland desktop exits non-zero with plain message" '[ "$rc_nonhl" != "0" ] && echo "$out_nonhl" | grep -qi "Hyprland"'
check "non-Hyprland desktop started no VM" '[ "$("$CORONA" status --json | jget vm_state)" = "stopped" ]'

echo "=== 12. Headless macos VM refuses desktop cleanly without killing VM ==="
"$CORONA" open Safari nocopy=off >"$tmp/open7.log" 2>&1 &
p7=$!; open_pids+=("$p7")
wait_for_log "$tmp/open7.log" "Safari is on the screen"
out_hl=$( "$CORONA" desktop 2>&1 ); rc_hl=$?
wait "$p7" 2>/dev/null || true
echo "  headless macos desktop output (rc=$rc_hl): $out_hl"
check "headless macos desktop exits non-zero with plain message" '[ "$rc_hl" != "0" ] && echo "$out_hl" | grep -qi "headless\|no Reims window"'
check "headless macos VM was NOT killed" '[ "$("$CORONA" status --json | jget vm_state)" = "running" ]'
"$CORONA" stop >/dev/null 2>&1

echo "=== 13. First launchd start refused (OS_REASON_CODESIGNING) retries and recovers ==="
echo 1 > "$tmp/guest/refuse_left"
"$CORONA" open Safari nocopy=fast >"$tmp/open8.log" 2>&1 &
p8=$!; open_pids+=("$p8")
wait_for_log "$tmp/open8.log" "Safari is on the screen"
sleep 0.3
check "refused first start logged actual launchctl reason and retried" 'grep -q "OS_REASON_CODESIGNING" "$tmp/open8.log" && grep -q "retrying" "$tmp/open8.log"'
check "second start recovered and showed Safari tile" '[ "$(fake_tiles)" = "1" ]'
"$CORONA" stop >/dev/null 2>&1
wait "$p8" 2>/dev/null || true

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
"$CORONA" stop >/dev/null 2>&1

echo ""
echo "SUMMARY: $pass passed, $fails failed"
[ "$fails" = 0 ]
