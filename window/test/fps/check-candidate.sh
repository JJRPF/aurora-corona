#!/usr/bin/env bash
# Full Test Version Candidate verification for `scripts/corona open Safari nocopy=fast`
# Checks all 8 items in desk-6.md in order at 3024x1964@120 scale 2.
set -u
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$ROOT"
OUT="${1:-$HOME/.local/share/corona-reims-fps-out/cand-noloop-stop}"
rm -rf "$OUT"
mkdir -p "$OUT/tear"
SP="$OUT/pids"
mkdir -p "$SP"
exec > >(tee -a "$OUT/run.log") 2>&1

export CORONA_SSH_OPTS="-F /dev/null"
INJ="$ROOT/window/host/inject"
GS="$ROOT/scripts/guest.sh"
WL="$HOME/.cache/corona/win.log"
OFF="$HOME/.cache/corona/nocopy.off"
REIMS=$(ls "$HOME/.local/opt/reims/pkg/"*/bin/reims-ctl 2>/dev/null | tail -1)

say() { echo "[$(date +%T)] $*"; }
gssh() { CORONA_SSH_PORT=2223 "$GS" ssh "$@" 2>/dev/null; }
tiles_json() { hyprctl clients -j 2>/dev/null; }
tile_count() { tiles_json | python3 -c "import json,sys; print(sum(1 for c in json.load(sys.stdin) if c['mapped'] and c['workspace'].get('id',-1)>0 and c['size'][0]>200))" 2>/dev/null || echo 0; }
tile_list() { tiles_json | python3 -c "import json,sys; print([(c['class'],c['at'],c['size'],c['floating'],c['fullscreen'],c['workspace'].get('id')) for c in json.load(sys.stdin) if c['mapped']])" 2>/dev/null; }
probes_since() {
    local off=$1
    tail -c +"$((off + 1))" "$WL" 2>/dev/null | python3 -c '
import sys, re
txt = sys.stdin.read().splitlines()
s = sorted(float(m.group(1)) for l in txt for m in [re.search(r"probe-sample .* ([0-9.]+) ms", l)] if m)
raw = [float(m.group(1)) for l in txt for m in [re.search(r"probe-sample .* ([0-9.]+) ms", l)] if m]
sh = [l for l in txt if "ring shows" in l]
st = [l for l in txt if "stats id=" in l and "received" in l]
if s:
    print(f"probes: n={len(s)} first={raw[0]:.1f}ms p50={s[len(s)//2]:.1f}ms p95={s[min(len(s)-1,int(len(s)*0.95))]:.1f}ms max={s[-1]:.1f}ms all={[round(x,1) for x in raw[:10]]}")
else:
    print("probes: NONE")
if sh: print("last ring:", sh[-1].strip())
if st: print("last frames:", st[-1].strip())
'
}
close_extra_windows() {
    for _ in 1 2 3 4; do
        victim=$(tiles_json | python3 -c "
import json,sys
w=[c for c in json.load(sys.stdin) if c['mapped'] and c['workspace'].get('id',-1)>0 and c['size'][0]>200]
w.sort(key=lambda c:c['at'][0])
print('%d %d'%(w[-1]['at'][0]+w[-1]['size'][0]//2, w[-1]['at'][1]+60) if len(w)>1 else '')")
        [ -n "$victim" ] || break
        say "closing extra Safari window at $victim"
        "$INJ" click $victim >/dev/null 2>&1; sleep 0.7; "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 2
    done
}

cleanup() {
    say "cleanup"
    rm -f "$OFF"
    for f in corona hold http; do
        [ -f "$SP/$f.pid" ] && kill -INT "$(cat "$SP/$f.pid")" 2>/dev/null || true
    done
    sleep 3
    for f in corona hold http; do
        [ -f "$SP/$f.pid" ] && kill "$(cat "$SP/$f.pid")" 2>/dev/null || true
    done
    (cd "$ROOT" && ./scripts/corona stop >/dev/null 2>&1; window/test/nocopy-hl.sh stop >/dev/null 2>&1) || true
    sleep 2
    say "cleanup done"
}
trap 'cleanup; exit 130' INT TERM

start_corona_fast() {
    local tag=$1
    rm -f "$OFF"
    : > "$OUT/open-${tag}.log"
    say "starting: CORONA_PROBE=1 ./scripts/corona open Safari nocopy=fast ($tag)"
    # IMPORTANT: NO M2V_*, NO CORONA_AGENT_ARGS, NO CORONA_NOCOPY_QEMU — exact user command!
    (env -u M2V_NO_FEEDBACK_LOOP -u M2V_LOCAL_READ -u CORONA_AGENT_ARGS -u CORONA_NOCOPY_QEMU \
        CORONA_SSH_OPTS="-F /dev/null" CORONA_PROBE=1 \
        setsid ./scripts/corona open Safari nocopy=fast > "$OUT/open-${tag}.log" 2>&1 < /dev/null & echo $! > "$SP/corona.pid")
    local ok=0
    for _ in $(seq 240); do
        if grep -q "is on the screen" "$OUT/open-${tag}.log" 2>/dev/null; then ok=1; break; fi
        if grep -q "not starting\|ERROR:" "$OUT/open-${tag}.log" 2>/dev/null; then break; fi
        sleep 1
    done
    if [ "$ok" != 1 ]; then
        say "FAIL: corona open ($tag) failed: $(tail -n 5 "$OUT/open-${tag}.log")"
        return 1
    fi
    say "Safari is on the screen ($tag)"
    sleep 2
    # Verify exact fixed QEMU binary, M2V_NO_FEEDBACK_LOOP=1, and sckidle=stop
    QP=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -1)
    say "QEMU pid=$QP cmdline=$(tr '\0' ' ' < /proc/$QP/cmdline 2>/dev/null | cut -c1-180)"
    say "QEMU M2V env: $(tr '\0' '\n' < /proc/$QP/environ 2>/dev/null | grep -E '^(M2V_|REIMS_VGPU_)' | tr '\n' ' ')"
    say "guest args: $(gssh 'cat ~/.corona/args')"
    say "tiles: $(tile_list)"
    return 0
}

# Start nested Hyprland at 3024x1964@120 scale 2 and local HTTP server
HL_MODE=3024x1964@120 HL_SCALE=2 window/test/nocopy-hl.sh start || exit 1
. ~/.cache/corona-nocopy/env
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
export INJECT_W=1512 INJECT_H=982
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null
(setsid python3 window/test/fps/repserver.py 8099 "$OUT/rep.log" >/dev/null 2>&1 & echo $! > "$SP/http.pid")

# Launch via exact user command
start_corona_fast "start1" || { cleanup; exit 1; }
"$INJ" pointer hold 0 0 >/dev/null 2>&1 & echo $! > "$SP/hold.pid"
sleep 1
"$INJ" move 3 3 >/dev/null 2>&1; sleep 0.3; "$INJ" move 756 500 >/dev/null 2>&1; sleep 0.5
close_extra_windows

# Wait for no-copy + sckidle=stop to settle
sleep 3
say "agent.log startup lines:"
gssh 'grep -E "display:|no-copy|sck:" ~/.corona/agent.log | tail -n 12'

# ============================================================
# CHECK 1: Pictures on scroll.html and full.html
# ============================================================
say "=== CHECK 1: pictures on scroll.html and full.html ==="
gssh "open -a Safari http://10.0.2.2:8099/scroll.html"
sleep 6
off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
"$INJ" scroll 756 500 -12 100 16 >/dev/null 2>&1
sleep 1
grim -s 0.5 -o HEADLESS-1 "$OUT/01-scroll.png"
say "scroll.html metrics:"
probes_since "$off0"
say "dpr so far: $(grep -o 'dpr=[0-9.]*' "$OUT/rep.log" 2>/dev/null | sort | uniq -c | tr '\n' ' ')"

gssh "open -a Safari http://10.0.2.2:8099/full.html"
sleep 6
off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
sleep 6
grim -s 0.5 -o HEADLESS-1 "$OUT/02-full.png"
say "full.html metrics:"
probes_since "$off0"

# ============================================================
# CHECK 2: Tear / stale-frame check
# ============================================================
say "=== CHECK 2: tear / stale-frame check ==="
gssh "open -a Safari http://10.0.2.2:8099/tear.html"
sleep 5
off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
for i in $(seq -w 1 40); do
    grim -s 0.2 -t ppm -o HEADLESS-1 "$OUT/tear/s${i}.ppm"
    sleep 0.22
done
python3 window/test/fps/tear-check.py "$OUT"/tear/s*.ppm | tee "$OUT/tear.txt"
python3 - "$OUT"/tear/s*.ppm <<'PY' | tee -a "$OUT/tear.txt"
import sys
PURE={(255,0,0):"R",(0,255,0):"G",(0,0,255):"B",(255,255,0):"Y",(0,255,255):"C",(255,0,255):"M"}
seq=[]
for p in sorted(sys.argv[1:]):
    d=open(p,'rb').read(); parts=d.split(b'\n',3); w,h=map(int,parts[1].split()); px=parts[3]
    cnt={}; tot=0
    for y in range(0,h,2):
        for x in range(0,w,2):
            o=(y*w+x)*3; c=(px[o],px[o+1],px[o+2]); tot+=1
            if c in PURE: cnt[PURE[c]]=cnt.get(PURE[c],0)+1
    dom=max(cnt.items(), key=lambda kv: kv[1])[0] if cnt else "-"
    seq.append(dom)
changes=sum(1 for a,b in zip(seq,seq[1:]) if a!=b)
print(f"colors seen: {sorted(set(seq)-{'-'})}, transitions: {changes}/{len(seq)-1}, seq={''.join(seq)}")
PY
say "tear.html ring metrics:"
probes_since "$off0"

# ============================================================
# CHECK 3: Drop-down menu, sheet/save dialog, 2nd Safari window, tab preview
# ============================================================
say "=== CHECK 3a: HTML <select> drop-down + macOS app menu (F10 & auto-bar) ==="
gssh "open -a Safari http://10.0.2.2:8099/select.html"
sleep 4
# Click <select> box (margin 60 + heading -> roughly x=160, y=240 in Safari window)
off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
"$INJ" click 160 235 >/dev/null 2>&1
sleep 1.5
grim -s 0.5 -o HEADLESS-1 "$OUT/03a-select.png"
"$INJ" key 1 >/dev/null 2>&1; sleep 0.8
# macOS app menu via F10
al0=$(gssh 'wc -l < ~/.corona/agent.log')
off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
"$INJ" key 68 >/dev/null 2>&1   # F10 -> opens Safari app menu
sleep 2.0
grim -s 0.5 -o HEADLESS-1 "$OUT/03b-app-menu.png"
say "after F10 menu — probes & agent lines:"
probes_since "$off0"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -E 'menu:|popup|sck:' | head -n 15"
"$INJ" key 1 >/dev/null 2>&1; sleep 1.0
# Auto-hiding bar hover check
b0=$(grep -a -c "bar of id=.* shown" "$WL" 2>/dev/null || echo 0)
"$INJ" move 600 300 >/dev/null 2>&1; sleep 0.5; "$INJ" move 600 10 >/dev/null 2>&1; sleep 0.3; "$INJ" move 601 10 >/dev/null 2>&1; sleep 1.5
b1=$(grep -a -c "bar of id=.* shown" "$WL" 2>/dev/null || echo 0)
say "auto-bar shown count: $b0 -> $b1"
"$INJ" move 756 500 >/dev/null 2>&1; sleep 1.0

say "=== CHECK 3b: Sheet / Save dialog (Cmd+S) ==="
al0=$(gssh 'wc -l < ~/.corona/agent.log')
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
"$INJ" key +125 31 -125 >/dev/null 2>&1   # Cmd+S
sleep 2.5
grim -s 0.5 -o HEADLESS-1 "$OUT/03c-sheet.png"
say "sheet tiles=$(tile_count) agent lines:"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -E 'sheet|popup|sck:|window' | head -n 15"
"$INJ" key 1 >/dev/null 2>&1; sleep 1.5
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -E 'sheet' | tail -n 5"

say "=== CHECK 3c: Second Safari window (Cmd+N) ==="
al0=$(gssh 'wc -l < ~/.corona/agent.log')
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
"$INJ" key +125 49 -125 >/dev/null 2>&1   # Cmd+N
sleep 4.0
tc2=$(tile_count)
grim -s 0.5 -o HEADLESS-1 "$OUT/03d-second-window.png"
say "second window tiles=$tc2 list=$(tile_list)"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -E 'window|no-copy|sck:' | head -n 15"
# Close second window (Cmd+W)
"$INJ" key +125 17 -125 >/dev/null 2>&1
sleep 2.5
close_extra_windows
say "after closing 2nd window tiles=$(tile_count)"

say "=== CHECK 3d: Tab preview (Cmd+T + hover tab bar) ==="
al0=$(gssh 'wc -l < ~/.corona/agent.log')
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
"$INJ" key +125 20 -125 >/dev/null 2>&1   # Cmd+T
sleep 2.0
for x in 450 470 490 510; do "$INJ" move $x 79 >/dev/null 2>&1; sleep 0.4; done
sleep 2.5
tc_tab=$(tile_count)
grim -s 0.5 -o HEADLESS-1 "$OUT/03e-tab-preview.png"
say "tab preview tiles=$tc_tab (expected 1) agent lines:"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -E 'not a real window|popup|window' | head -n 15"
"$INJ" key +125 17 -125 >/dev/null 2>&1   # Cmd+W close extra tab
sleep 1.5

# ============================================================
# CHECK 4: Fallback to frames and return (+ first-input stuck latency)
# ============================================================
say "=== CHECK 4: Fallback to frames and return ==="
gssh "open -a Safari http://10.0.2.2:8099/scroll.html"
sleep 5
say "waiting for sckidle=stop before fallback..."
sleep 2
gssh 'grep -E "sck:|no-copy|back to frames" ~/.corona/agent.log | tail -n 6'
al0=$(gssh 'wc -l < ~/.corona/agent.log')
off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
t_fall=$(date +%s.%N)
touch "$OFF"
# Send first input immediately (200 ms after fallback trigger) to measure stuck time!
sleep 0.2
"$INJ" click 756 500 >/dev/null 2>&1
"$INJ" scroll 756 500 -12 5 16 >/dev/null 2>&1
sleep 2.5
say "IMMEDIATE first input after fallback:"
probes_since "$off0"
say "agent.log during fallback:"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -E 'frames|sck:|no-copy|CW_NC' | head -n 15"
# Steady frames route inputs
off1=$(stat -c %s "$WL" 2>/dev/null || echo 0)
for _ in 1 2 3 4 5; do
    "$INJ" scroll 756 500 -12 8 16 >/dev/null 2>&1
    sleep 0.5
done
sleep 1.0
grim -s 0.5 -o HEADLESS-1 "$OUT/04a-fallback-frames.png"
say "steady frames route metrics:"
probes_since "$off1"

# Return to no-copy!
al1=$(gssh 'wc -l < ~/.corona/agent.log')
off2=$(stat -c %s "$WL" 2>/dev/null || echo 0)
rm -f "$OFF"
sleep 4.5
"$INJ" scroll 756 500 12 40 16 >/dev/null 2>&1
sleep 1.5
grim -s 0.5 -o HEADLESS-1 "$OUT/04b-returned-nocopy.png"
say "after returning to no-copy:"
probes_since "$off2"
gssh "tail -n +$((al1+1)) ~/.corona/agent.log | grep -E 'frames|sck:|no-copy' | head -n 15"

# ============================================================
# CHECK 5: Full screen on and off
# ============================================================
say "=== CHECK 5: Full screen on and off ==="
al0=$(gssh 'wc -l < ~/.corona/agent.log')
"$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
# macOS fullscreen shortcut Ctrl+Cmd+F
"$INJ" key +29 +125 33 -125 -29 >/dev/null 2>&1
sleep 3.5
grim -s 0.5 -o HEADLESS-1 "$OUT/05a-fullscreen-macos-on.png"
say "after Ctrl+Cmd+F: tiles=$(tile_list)"
gssh "tail -n +$((al0+1)) ~/.corona/agent.log | grep -iE 'full|space|window|no-copy|sck:' | head -n 15"
# Toggle off
"$INJ" key +29 +125 33 -125 -29 >/dev/null 2>&1
sleep 3.5
grim -s 0.5 -o HEADLESS-1 "$OUT/05b-fullscreen-macos-off.png"
say "after Ctrl+Cmd+F off: tiles=$(tile_list)"
# Also test Hyprland compositor fullscreen toggle on & off
hyprctl dispatch fullscreen 0 >/dev/null 2>&1; sleep 1.5
grim -s 0.5 -o HEADLESS-1 "$OUT/05c-fullscreen-hl-on.png"
say "after Hyprland fullscreen on: tiles=$(tile_list)"
hyprctl dispatch fullscreen 0 >/dev/null 2>&1; sleep 1.5
grim -s 0.5 -o HEADLESS-1 "$OUT/05d-fullscreen-hl-off.png"
say "after Hyprland fullscreen off: tiles=$(tile_list)"

# ============================================================
# CHECK 6: Typing
# ============================================================
say "=== CHECK 6: Typing ==="
"$INJ" click 756 38 >/dev/null 2>&1; sleep 0.5
"$INJ" key +125 38 -125 >/dev/null 2>&1; sleep 0.4
off0=$(stat -c %s "$WL" 2>/dev/null || echo 0)
# Type "hello corona fast 12345" (evdev keycodes)
for k in 35 18 38 38 24 57 46 24 19 24 49 30 57 33 30 31 20 57 2 3 4 5 6; do
    "$INJ" key "$k" >/dev/null 2>&1
    sleep 0.25
done
sleep 0.8
grim -s 0.5 -o HEADLESS-1 "$OUT/06-typing.png"
say "typing metrics:"
probes_since "$off0"
"$INJ" key 1 >/dev/null 2>&1; sleep 0.5

# Save win.log and agent.log from session 1
cp "$WL" "$OUT/win-session1.log" 2>/dev/null || true
gssh 'cat ~/.corona/agent.log' > "$OUT/agent-session1.log"

# ============================================================
# CHECK 7: scripts/corona stop and clean start again
# ============================================================
say "=== CHECK 7: scripts/corona stop and clean start again ==="
t_sig=$(date +%s.%N)
[ -f "$SP/corona.pid" ] && kill -INT "$(cat "$SP/corona.pid")" 2>/dev/null || true
for _ in $(seq 30); do
    kill -0 "$(cat "$SP/corona.pid" 2>/dev/null)" 2>/dev/null || break
    sleep 0.5
done
say "corona open exited in $(echo "$(date +%s.%N) - $t_sig" | bc) s; tiles=$(tile_count)"
t_stop=$(date +%s.%N)
./scripts/corona stop
say "scripts/corona stop finished in $(echo "$(date +%s.%N) - $t_stop" | bc) s"
say "reims-ctl list: $("$REIMS" list 2>/dev/null | tr '\n' '|')"
say "leftover qemu: $(pgrep -af 'qemu-system-aarch64' || echo NONE)"
say "export.sock exists: $([ -e "$HOME/.cache/corona/export.sock" ] && echo YES || echo NO)"

# Clean cold start again!
t_re=$(date +%s.%N)
start_corona_fast "start2" || { cleanup; exit 1; }
say "clean cold restart took $(echo "$(date +%s.%N) - $t_re" | bc) s"
close_extra_windows
sleep 2
grim -s 0.5 -o HEADLESS-1 "$OUT/07-clean-restart.png"

# ============================================================
# CHECK 8: 5 minutes of mixed use with memory watched
# ============================================================
say "=== CHECK 8: 5 minutes (300 s) of mixed use with memory watched ==="
printf 'elapsed_s\tqemu_rss_kb\tqemu_vsz_kb\tcwin_rss_kb\thost_avail_mb\tguest_ws_rss_kb\tring_line\n' > "$OUT/mem.tsv"
sample_mem() {
    local el=$1
    local qp cw qrss qvsz crss hav wrss rline
    qp=$(pgrep -f "qemu-system-aarch64.*macos-nocopy" | head -1)
    cw=$(pgrep -x corona-win | head -1)
    qrss=$(awk '/^VmRSS:/{print $2}' "/proc/${qp:-0}/status" 2>/dev/null || echo 0)
    qvsz=$(awk '/^VmSize:/{print $2}' "/proc/${qp:-0}/status" 2>/dev/null || echo 0)
    crss=$(awk '/^VmRSS:/{print $2}' "/proc/${cw:-0}/status" 2>/dev/null || echo 0)
    hav=$(free -m | awk '/^Mem:/{print $7}')
    wrss=$(gssh 'ps -o rss= -p $(pgrep winstream | head -1) 2>/dev/null | tr -d " "' || echo 0)
    rline=$(grep -a 'ring shows' "$WL" 2>/dev/null | tail -1 | cut -c26-115)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$el" "${qrss:-0}" "${qvsz:-0}" "${crss:-0}" "${hav:-0}" "${wrss:-0}" "$rline" >> "$OUT/mem.tsv"
    say "mem t=${el}s: qemu_rss=$((qrss/1024))MB cwin_rss=$((crss/1024))MB guest_ws=$((wrss/1024))MB host_avail=${hav}MB | $rline"
}

t_mix0=$(date +%s)
sample_mem 0
cycle=0
while true; do
    now=$(date +%s)
    el=$((now - t_mix0))
    [ "$el" -ge 300 ] && break
    cycle=$((cycle + 1))
    say "mixed cycle $cycle (t=${el}s)"
    # 1. full.html (25 s)
    gssh "open -a Safari http://10.0.2.2:8099/full.html"
    sleep 12; sample_mem $(( $(date +%s) - t_mix0 ))
    sleep 13; sample_mem $(( $(date +%s) - t_mix0 ))
    [ $(( $(date +%s) - t_mix0 )) -ge 300 ] && break

    # 2. scroll.html continuous scrolling (25 s)
    gssh "open -a Safari http://10.0.2.2:8099/scroll.html"
    sleep 3
    "$INJ" click 756 500 >/dev/null 2>&1
    "$INJ" scroll 756 500 -12 120 16 >/dev/null 2>&1
    sample_mem $(( $(date +%s) - t_mix0 ))
    "$INJ" scroll 756 500 12 120 16 >/dev/null 2>&1
    sample_mem $(( $(date +%s) - t_mix0 ))
    [ $(( $(date +%s) - t_mix0 )) -ge 300 ] && break

    # 3. small.html + typing (20 s)
    gssh "open -a Safari http://10.0.2.2:8099/small.html"
    sleep 4
    "$INJ" click 756 38 >/dev/null 2>&1; sleep 0.3; "$INJ" key +125 38 -125 >/dev/null 2>&1; sleep 0.2
    for k in 20 18 31 20 57 38 24 24 25; do "$INJ" key "$k" >/dev/null 2>&1; sleep 0.2; done
    "$INJ" key 1 >/dev/null 2>&1
    sleep 10; sample_mem $(( $(date +%s) - t_mix0 ))
    [ $(( $(date +%s) - t_mix0 )) -ge 300 ] && break

    # 4. 2nd window open+close + fallback to frames and return (25 s)
    "$INJ" click 756 500 >/dev/null 2>&1; sleep 0.3
    "$INJ" key +125 49 -125 >/dev/null 2>&1; sleep 3
    "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 2; close_extra_windows
    touch "$OFF"; sleep 5
    "$INJ" scroll 756 500 -12 20 16 >/dev/null 2>&1
    rm -f "$OFF"; sleep 6
    sample_mem $(( $(date +%s) - t_mix0 ))
done
sample_mem $(( $(date +%s) - t_mix0 ))
grim -s 0.5 -o HEADLESS-1 "$OUT/08-after-5min.png"
cp "$WL" "$OUT/win-session2.log" 2>/dev/null || true
gssh 'cat ~/.corona/agent.log' > "$OUT/agent-session2.log"
grep -a "degradation counts:" "$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log" | tail -n 1 > "$OUT/m2v-counts.txt" 2>/dev/null || true
grep -a "fatal" "$HOME/.local/share/reims-ctl/vms/macos-nocopy/logs/qemu.log" | tail -n 10 > "$OUT/qemu-fatals.txt" 2>/dev/null || true

# Leave Safari on one clean normal page before shutting down
gssh "open -a Safari about:blank"
sleep 2
close_extra_windows
cleanup
say "=== ALL 8 CHECKS COMPLETE: $OUT ==="
