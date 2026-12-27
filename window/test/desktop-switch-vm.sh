#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Real-VM end-to-end verification for GH-15 (full macOS desktop + app switching):
#   Safari (nocopy=fast) -> Notes -> full desktop (tiled, input, resize, fullscreen) -> Safari -> stop
# Runs inside its own headless Hyprland at 3024x1964@120 scale 2 (never touches the user's screen).
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"
OUT="${1:-$HOME/.local/share/corona-reims-fps-out/gh15-desktop-switch}"
rm -rf "$OUT"
mkdir -p "$OUT/pids"
SP="$OUT/pids"
exec > >(tee -a "$OUT/run.log") 2>&1

export CORONA_SSH_OPTS="-F /dev/null"
INJ="$ROOT/window/host/inject"
GS="$ROOT/scripts/guest.sh"
CORONA="$ROOT/scripts/corona"
WL="$HOME/.cache/corona/win.log"

[ -x "$INJ" ] && [ -x "$ROOT/window/host/corona-win" ] || make -C "$ROOT/window/host" >/dev/null || exit 1

say() { echo "[$(date +%T)] $*"; }
now_s() { python3 -c 'import time; print(f"{time.monotonic():.3f}")'; }
dt_s() { python3 -c "print(f'{float($2)-float($1):.2f}s')"; }
gssh() { CORONA_SSH_PORT=2223 "$GS" ssh "$@" 2>/dev/null; }
gdisp() { gssh "osascript -l JavaScript -e 'ObjC.import(\"AppKit\");var s=\$.NSScreen.mainScreen;s.frame.size.width+\"x\"+s.frame.size.height+\"@\"+s.backingScaleFactor' | tail -n 1"; }
gdock() { gssh "defaults read com.apple.dock autohide 2>/dev/null || echo unset"; }
qemu_pid() { pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -1; }
tiles_summary() {
    hyprctl clients -j 2>/dev/null | python3 -c '
import json, sys
cs = json.load(sys.stdin)
print([(c.get("class"), c.get("at"), c.get("size"), c.get("floating"), c.get("fullscreen"), (c.get("workspace") or {}).get("name")) for c in cs if c.get("mapped")])
' 2>/dev/null
}
reims_summary() {
    hyprctl clients -j 2>/dev/null | python3 -c '
import json, re, sys
for c in json.load(sys.stdin):
    if re.match(r"^reims", c.get("class") or ""):
        print("class=%s ws=%s at=%s size=%s float=%s fs=%s" % (
            c.get("class"), (c.get("workspace") or {}).get("name"),
            c.get("at"), c.get("size"), c.get("floating"), c.get("fullscreen")))
        break
' 2>/dev/null
}
proc_audit() {
    local tag=$1
    local cw tun wt ag
    cw=$(pgrep -fc "corona-win" 2>/dev/null || echo 0)
    tun=$(pgrep -fc "guest\.sh tunnel" 2>/dev/null || echo 0)
    wt=$(pgrep -fc "corona _watch" 2>/dev/null || echo 0)
    ag=$(gssh 'pgrep -fc "/private/tmp/winstream" 2>/dev/null || echo 0')
    say "procs [$tag]: corona-win=$cw tunnel=$tun watcher=$wt guest_winstream=${ag:-?}"
}

fails=0
pid_alive() {
    local p=$1 st
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null || return 1
    st=$(awk '/^State:/{print $2; exit}' "/proc/$p/status" 2>/dev/null)
    [ -n "$st" ] && [ "$st" != "Z" ] && [ "$st" != "X" ]
}

check() {
    local name=$1; shift
    if eval "$@"; then
        say "PASS: $name"
    else
        say "FAIL: $name"
        fails=$((fails + 1))
    fi
}

jget() {
    python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); v=d.get(sys.argv[1]); print("null" if v is None else ("true" if v is True else ("false" if v is False else v)))' "$1"
}

dump_diag() {
    local tag=${1:-fail}
    say "saving diagnostics ($tag) before cleanup"
    # Dump host process tree of the stalled corona command first (before anything is killed)
    ps -eo pid,ppid,pgid,stat,etime,wchan:24,args 2>/dev/null | grep -E "PID|corona|guest\.sh|ssh|reims" | grep -v grep > "$OUT/diag-${tag}-host-ps.txt" 2>&1 || true
    if [ -f "$SP/${tag}.pid" ]; then
        local rpid; rpid=$(cat "$SP/${tag}.pid" 2>/dev/null)
        python3 - "$rpid" > "$OUT/diag-${tag}-host-tree.txt" 2>&1 <<'PY' || true
import os, subprocess, sys
root = sys.argv[1]
out = subprocess.check_output(["ps", "-eo", "pid=,ppid=,stat=,etime=,wchan:24=,args="], text=True)
rows = []
children = {}
by_pid = {}
for line in out.splitlines():
    parts = line.split(None, 5)
    if len(parts) < 6:
        continue
    pid, ppid = parts[0], parts[1]
    by_pid[pid] = line.strip()
    children.setdefault(ppid, []).append(pid)
def walk(p, depth=0):
    if p in by_pid:
        print("  " * depth + by_pid[p])
    for c in children.get(p, []):
        walk(c, depth + 1)
walk(root)
PY
        say "  host process tree ($tag pid=$rpid):"
        sed 's/^/    /' "$OUT/diag-${tag}-host-tree.txt" 2>/dev/null || true
    fi
    gssh 'cat ~/.corona/agent.log 2>/dev/null || true' > "$OUT/diag-${tag}-agent.log" 2>&1 || true
    gssh 'launchctl print gui/$(id -u)/corona.agent 2>&1 || true' > "$OUT/diag-${tag}-launchctl.txt" 2>&1 || true
    gssh 'ps aux | grep -E "winstream|Safari|Notes" | grep -v grep || true' > "$OUT/diag-${tag}-guest-ps.txt" 2>&1 || true
    [ -f "$HOME/.cache/corona/open.log" ] && cp "$HOME/.cache/corona/open.log" "$OUT/diag-${tag}-open.log" 2>/dev/null || true
    [ -f "$HOME/.cache/corona/win.log" ] && cp "$HOME/.cache/corona/win.log" "$OUT/diag-${tag}-win.log" 2>/dev/null || true
    [ -f "$HOME/.cache/corona/tunnel.log" ] && cp "$HOME/.cache/corona/tunnel.log" "$OUT/diag-${tag}-tunnel.log" 2>/dev/null || true
    say "  launchctl summary: $(grep -E 'state = (running|not running|waiting|spawn)|last exit|last terminating|reason =' "$OUT/diag-${tag}-launchctl.txt" 2>/dev/null | head -4 | tr '\n' '; ')"
    say "  agent.log tail: $(tail -n 5 "$OUT/diag-${tag}-agent.log" 2>/dev/null | tr '\n' '|')"
    say "  win.log tail: $(tail -n 5 "$OUT/diag-${tag}-win.log" 2>/dev/null | tr '\n' '|')"
    say "  tunnel.log tail: $(tail -n 5 "$OUT/diag-${tag}-tunnel.log" 2>/dev/null | tr '\n' '|')"
}

diag_dumped=0
cleanup() {
    local rc=$?
    if [ "$diag_dumped" = 0 ] && { [ "$rc" != 0 ] || [ "$fails" != 0 ]; }; then
        diag_dumped=1
        dump_diag "exit"
    fi
    say "cleanup"
    for f in foot phold khold http open1 open2 open3; do
        if [ -f "$SP/$f.pid" ]; then
            kill -INT "$(cat "$SP/$f.pid")" 2>/dev/null || true
            kill "$(cat "$SP/$f.pid")" 2>/dev/null || true
        fi
    done
    "$CORONA" stop >/dev/null 2>&1 || true
    "$ROOT/window/test/nocopy-hl.sh" stop >/dev/null 2>&1 || true
    say "cleanup done"
}
trap cleanup EXIT

# Tiny host HTTP server for Safari unsaved-state + desktop mouse/keyboard/scroll verification
cat > "$OUT/srv.py" <<'PY'
import http.server, sys, time, urllib.parse

HTML = """<!doctype html><html><head><meta charset="utf-8"><title>GH15-INIT</title>
<style>
  body { margin: 0; padding: 24px; font: 22px sans-serif; background: #f5f7fa; }
  textarea { width: 92%; height: 220px; font: 32px monospace; padding: 12px;
             background: #fffbe6; border: 4px solid #2266cc; display: block;
             position: sticky; top: 12px; }
  .pad { margin-top: 24px; height: 3200px;
         background: repeating-linear-gradient(180deg, #e8eef7 0, #e8eef7 80px, #d2dff2 80px, #d2dff2 160px);
         padding: 20px; font-size: 28px; }
</style></head><body>
<textarea id="box" autocomplete="off" autofocus placeholder="type here"></textarea>
<div class="pad">Scrollable area for GH-15 verification</div>
<script>
  const box = document.getElementById('box');
  const run = new URLSearchParams(location.search).get('run') || '';
  let clicks = 0;
  let dirty = false;
  function focusEnd() {
    box.focus();
    const n = box.value.length;
    box.setSelectionRange(n, n);
  }
  function resetIfFresh() {
    if (!dirty) box.value = '';
    focusEnd();
  }
  function report(ev) {
    const y = Math.round(window.scrollY);
    document.title = 'GH15:' + box.value + '|Y=' + y + '|C=' + clicks;
    fetch('/report?' + new URLSearchParams({
      ev, run, val: box.value, y: String(y), clicks: String(clicks),
      w: String(window.innerWidth), h: String(window.innerHeight), dpr: String(window.devicePixelRatio)
    })).catch(() => {});
  }
  box.addEventListener('input', () => { dirty = true; report('input'); });
  window.addEventListener('click', () => { clicks++; focusEnd(); report('click'); });
  window.addEventListener('scroll', () => report('scroll'));
  window.addEventListener('pageshow', () => { resetIfFresh(); report('pageshow'); });
  window.addEventListener('load', () => { resetIfFresh(); report('load'); });
</script></body></html>"""

logf = open(sys.argv[2], "a", buffering=1)

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        if u.path in ("/", "/gh15.html"):
            b = HTML.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)
        elif u.path == "/report":
            logf.write(f"{time.strftime('%H:%M:%S')} {u.query}\n")
            self.send_response(204)
            self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()
    def log_message(self, *a):
        pass

http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY

launch_open() {
    local tag=$1 app=$2; shift 2
    local log="$OUT/open-${tag}.log"
    : > "$log"
    local t0; t0=$(now_s)
    timeout 200 env -u M2V_NO_FEEDBACK_LOOP -u M2V_LOCAL_READ -u CORONA_AGENT_ARGS -u CORONA_NOCOPY_QEMU \
        CORONA_SSH_OPTS="-F /dev/null" \
        "$CORONA" open "$app" "$@" >"$log" 2>&1 </dev/null
    local rc=$?
    local t1; t1=$(now_s)
    SWITCH_DT=$(dt_s "$t0" "$t1")
    local owner_pid=""
    if [ -f "$HOME/.cache/corona/state.json" ]; then
        owner_pid=$(jget owner_pid < "$HOME/.cache/corona/state.json" 2>/dev/null || true)
    fi
    if [ "$rc" != 0 ] || ! grep -q "is on the screen" "$log" 2>/dev/null || [ -z "$owner_pid" ] || [ "$owner_pid" = "null" ] || ! pid_alive "$owner_pid"; then
        say "ERROR: corona open $app ($tag) failed (rc=$rc, owner_pid=${owner_pid:-none}) in $SWITCH_DT:"
        tail -n 20 "$log" | sed 's/^/  /'
        diag_dumped=1
        dump_diag "$tag"
        return 1
    fi
    echo "$owner_pid" > "$SP/${tag}.pid"
    return 0
}

# Start headless Hyprland at 3024x1964@120 scale 2
HL_MODE=3024x1964@120 HL_SCALE=2 "$ROOT/window/test/nocopy-hl.sh" start || exit 1
. "$HOME/.cache/corona-nocopy/env"
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export INJECT_W=1512 INJECT_H=982
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null
python3 "$OUT/srv.py" 18915 "$OUT/page-events.log" >/dev/null 2>&1 &
echo $! > "$SP/http.pid"
"$INJ" pointer hold 0 0 >/dev/null 2>&1 & echo $! > "$SP/phold.pid"
"$INJ" key hold >/dev/null 2>&1 & echo $! > "$SP/khold.pid"
sleep 1

say "=== 0. Status when stopped ==="
st0=$("$CORONA" status --json)
say "status --json: $st0"
check "stopped status" '[ "$(echo "$st0" | jget vm_state)" = "stopped" ] && [ "$(echo "$st0" | jget mode)" = "none" ]'

say "=== 1. Start Safari (nocopy=fast) — the ONLY VM start ==="
launch_open open1 Safari nocopy=fast || exit 1
say "TIMING cold Safari open: $SWITCH_DT"
sleep 2
QPID1=$(qemu_pid)
say "QEMU pid=$QPID1 (affinity: $(taskset -cp "$QPID1" 2>/dev/null || echo unavailable))"
want_pcores=$(bash -c 'S="$1"; . "$2/scripts/corona-mode.sh"; detect_pcores' _ "$HOME/.cache/corona" "$ROOT")
if [ -n "$want_pcores" ] && command -v taskset >/dev/null 2>&1; then
    actual_aff=$(python3 -c '
import subprocess, sys
out = subprocess.check_output(["taskset", "-cp", sys.argv[1]], text=True).strip().split(":")[-1].strip()
cpus = []
for part in out.split(","):
    if "-" in part:
        a, b = map(int, part.split("-"))
        cpus.extend(range(a, b + 1))
    elif part.isdigit():
        cpus.append(int(part))
print(",".join(str(c) for c in sorted(cpus)))
' "$QPID1" 2>/dev/null)
    check "QEMU pinned to host P-cores ($want_pcores)" '[ "$actual_aff" = "$want_pcores" ]'
fi
say "reims: $(reims_summary)"
say "tiles: $(tiles_summary)"
say "guest display: $(gdisp)"
dock_saved=$(gssh 'cat ~/.corona/dock-autohide.saved 2>/dev/null || echo missing')
dock_now=$(gdock)
say "Dock autohide: saved=$dock_saved current=$dock_now"
# If the disk image had autohide=1 left over from pre-GH-15 runs, reset the saved baseline to 0 so
# we also prove Dock restoration + visible Dock in desktop mode.
if [ "$dock_saved" = "1" ]; then
    say "NOTE: VM disk started with dock autohide=1 (left over from pre-GH-15 runs); setting saved baseline to 0 for desktop Dock visibility verification"
    gssh 'echo 0 > ~/.corona/dock-autohide.saved'
fi
st1=$("$CORONA" status --json)
say "status --json: $st1"
check "Safari status app=Safari speed=fast" '[ "$(echo "$st1" | jget mode)" = "app" ] && [ "$(echo "$st1" | jget app)" = "Safari" ] && [ "$(echo "$st1" | jget speed)" = "fast" ]'
check "Dock autohide enabled in single-window mode" '[ "$dock_now" = "1" ]'
proc_audit "safari-1"

# Open our test page in Safari with a unique query string so Safari never restores stale form state
RUN_ID="$$-$(date +%s)"
gssh "open -a Safari 'http://10.0.2.2:18915/gh15.html?run=$RUN_ID'"
for _ in $(seq 30); do grep -q "ev=load.*run=$RUN_ID" "$OUT/page-events.log" 2>/dev/null && break; sleep 0.3; done
sleep 1
"$INJ" click 756 260 >/dev/null 2>&1; sleep 0.4
# Type "gh15" (evdev: 34=g, 35=h, 2=1, 6=5)
"$INJ" key 34 35 2 6 >/dev/null 2>&1; sleep 0.6
grim -s 0.5 -o HEADLESS-1 "$OUT/01-safari-start.png"
val1=$(grep "ev=input" "$OUT/page-events.log" 2>/dev/null | tail -n 1)
say "Safari step-1 page event: ${val1:-NONE}"
check "Safari unsaved text entered (gh15)" 'echo "$val1" | grep -q "val=gh15"'

say "=== 2. Switch directly to Notes (no VM restart, no nocopy= arg) ==="
launch_open open2 Notes || exit 1
say "TIMING Safari -> Notes: $SWITCH_DT"
sleep 1.5
QPID2=$(qemu_pid)
st2=$("$CORONA" status --json)
say "status --json: $st2 (QEMU pid=$QPID2)"
say "tiles: $(tiles_summary)"
grim -s 0.5 -o HEADLESS-1 "$OUT/02-notes.png"
check "VM NOT restarted for Notes (same QEMU pid)" '[ -n "$QPID1" ] && [ "$QPID1" = "$QPID2" ]'
check "Notes status app=Notes speed=fast" '[ "$(echo "$st2" | jget mode)" = "app" ] && [ "$(echo "$st2" | jget app)" = "Notes" ] && [ "$(echo "$st2" | jget speed)" = "fast" ]'
check "old Safari open1 exited cleanly" '! pid_alive "$(cat "$SP/open1.pid")"'
proc_audit "notes"

say "=== 3. Switch from Notes to full macOS desktop ==="
t0=$(now_s)
"$CORONA" desktop >"$OUT/desktop1.log" 2>&1
rc_d=$?
t1=$(now_s)
say "TIMING Notes -> desktop: $(dt_s "$t0" "$t1") (rc=$rc_d)"
cat "$OUT/desktop1.log" | sed 's/^/  /'
sleep 2
QPID3=$(qemu_pid)
st3=$("$CORONA" status --json)
dock_desk=$(gdock)
disp_desk=$(gdisp)
say "status --json: $st3 (QEMU pid=$QPID3)"
say "reims: $(reims_summary)"
say "guest display (desktop tiled): $disp_desk"
say "Dock autohide (desktop): $dock_desk"
grim -s 0.5 -o HEADLESS-1 "$OUT/03-desktop-tiled.png"
check "corona desktop exited 0" '[ "$rc_d" = "0" ]'
check "VM NOT restarted for desktop" '[ "$QPID1" = "$QPID3" ]'
check "old Notes open2 exited cleanly" '! pid_alive "$(cat "$SP/open2.pid")"'
check "desktop status mode=desktop fullscreen=false" '[ "$(echo "$st3" | jget mode)" = "desktop" ] && [ "$(echo "$st3" | jget fullscreen)" = "false" ]'
check "Dock autohide restored to 0 in desktop mode" '[ "$dock_desk" = "0" ]'
proc_audit "desktop-tiled"

say "=== 3b. Desktop input check: mouse, keyboard, scrolling ==="
# Bring Safari front in macOS so we can click, type, and scroll inside the Reims desktop window
gssh "open -a Safari"
sleep 1
ev_off=$(wc -l < "$OUT/page-events.log" 2>/dev/null || echo 0)
"$INJ" click 756 260 >/dev/null 2>&1; sleep 0.5
# Type "desk" (evdev: 32=d, 18=e, 31=s, 37=k)
"$INJ" key 32 18 31 37 >/dev/null 2>&1; sleep 0.6
# Scroll down on the page below the textarea
"$INJ" scroll 756 620 20 15 20 >/dev/null 2>&1; sleep 0.6
if ! tail -n +$((ev_off + 1)) "$OUT/page-events.log" | grep -qE "y=[1-9]"; then
    "$INJ" scroll 756 620 -20 15 20 >/dev/null 2>&1; sleep 0.6
fi
desk_evs=$(tail -n +$((ev_off + 1)) "$OUT/page-events.log")
say "desktop input page events:"
echo "$desk_evs" | tail -n 8 | sed 's/^/  /'
check "desktop mouse click reached Safari" 'echo "$desk_evs" | grep -q "ev=click"'
check "desktop keyboard typed into Safari (gh15desk)" 'echo "$desk_evs" | grep -q "val=gh15desk"'
check "desktop scroll scrolled Safari (y>0)" 'echo "$desk_evs" | grep -qE "ev=scroll.*y=[1-9]"'

say "=== 3c. Desktop resize check (tile a second window beside Reims) ==="
foot sleep 15 >/dev/null 2>&1 &
echo $! > "$SP/foot.pid"
sleep 2.5
say "reims (half-width tiled): $(reims_summary)"
disp_half=$(gdisp)
say "guest display (half-width tiled): $disp_half"
grim -s 0.5 -o HEADLESS-1 "$OUT/04-desktop-resized.png"
kill "$(cat "$SP/foot.pid")" 2>/dev/null || true
rm -f "$SP/foot.pid"
sleep 2
say "reims (restored full tiled): $(reims_summary)"
disp_full=$(gdisp)
say "guest display (restored full tiled): $disp_full"
check "desktop guest display resized when Reims window resized" '[ -n "$disp_half" ] && [ "$disp_half" != "$disp_desk" ]'

say "=== 3d. Desktop --fullscreen ==="
t0=$(now_s)
"$CORONA" desktop --fullscreen >"$OUT/desktop-fs.log" 2>&1
rc_fs=$?
t1=$(now_s)
say "TIMING desktop -> fullscreen: $(dt_s "$t0" "$t1") (rc=$rc_fs)"
sleep 1.5
st_fs=$("$CORONA" status --json)
say "status --json: $st_fs"
say "reims (fullscreen): $(reims_summary)"
grim -s 0.5 -o HEADLESS-1 "$OUT/05-desktop-fullscreen.png"
check "desktop --fullscreen status fullscreen=true" '[ "$rc_fs" = "0" ] && [ "$(echo "$st_fs" | jget fullscreen)" = "true" ]'

say "=== 4. Switch from desktop back to Safari ==="
launch_open open3 Safari || exit 1
say "TIMING desktop -> Safari: $SWITCH_DT"
sleep 2
QPID4=$(qemu_pid)
st4=$("$CORONA" status --json)
dock_back=$(gdock)
say "status --json: $st4 (QEMU pid=$QPID4)"
say "reims (hidden again): $(reims_summary)"
say "tiles: $(tiles_summary)"
say "guest display (back to Safari): $(gdisp)"
say "Dock autohide (back to Safari): $dock_back"
say "last win.log ring line: $(grep 'ring shows' "$WL" 2>/dev/null | tail -n 1)"
ev_off2=$(wc -l < "$OUT/page-events.log" 2>/dev/null || echo 0)
"$INJ" click 756 260 >/dev/null 2>&1; sleep 0.4
# Type "1" (evdev: 2=1) so the page emits its full unsaved textarea value
"$INJ" key 2 >/dev/null 2>&1; sleep 0.6
grim -s 0.5 -o HEADLESS-1 "$OUT/06-safari-back.png"
back_ev=$(tail -n +$((ev_off2 + 1)) "$OUT/page-events.log" | grep "ev=input" | tail -n 1)
say "Safari back page event: ${back_ev:-NONE}"
check "VM STILL started only once (same QEMU pid)" '[ "$QPID1" = "$QPID4" ]'
check "Reims hidden back on special:corona" 'reims_summary | grep -q "ws=special:corona"'
check "Dock autohide enabled again (1)" '[ "$dock_back" = "1" ]'
check "Safari unsaved state survived all switches (gh15desk1)" 'echo "$back_ev" | grep -q "val=gh15desk1"'
check "status back to app=Safari speed=fast" '[ "$(echo "$st4" | jget mode)" = "app" ] && [ "$(echo "$st4" | jget app)" = "Safari" ] && [ "$(echo "$st4" | jget speed)" = "fast" ]'
proc_audit "safari-back"

say "=== 5. corona stop from app state ==="
t0=$(now_s)
"$CORONA" stop >"$OUT/stop.log" 2>&1
rc_stop=$?
t1=$(now_s)
say "TIMING corona stop: $(dt_s "$t0" "$t1") (rc=$rc_stop)"
st5=$("$CORONA" status --json)
say "status --json after stop: $st5"
check "corona stop succeeded and status is stopped" '[ "$rc_stop" = "0" ] && [ "$(echo "$st5" | jget vm_state)" = "stopped" ] && [ "$(echo "$st5" | jget mode)" = "none" ]'
check "no corona-win, tunnel, or watcher processes left" '! pgrep -f "corona-win|guest\.sh tunnel|corona _watch" >/dev/null 2>&1'
check "no QEMU macos-nocopy left" '[ -z "$(qemu_pid)" ]'

say "=== SUMMARY: $fails failures (artifacts in $OUT) ==="
[ "$fails" = 0 ]
