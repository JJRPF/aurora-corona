#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# corona-e2e.sh cold|warm APP [second] OUTFILE
#   Runs `scripts/corona open APP` in a nested headless Hyprland and checks, with times:
#   the app appears as a TILED window (floating False) within the limit; optionally a second window (Cmd+N) gives a second tile;
#   SIGINT (what Ctrl-C sends) leaves nothing behind: no tiles, no host client on the port, no tunnel, no helper in the guest.
#   cold = the VM is shut down first (corona has to start it, log in, install the helper); warm = it is already running.
#   HL_MODE=3024x1964@120 HL_SCALE=2 in the environment runs it on the user's laptop screen (scale 2); the guest display must then be at scale 2 too.
#   Needs the guest password file and 10 GB free memory for a cold start. Appends one result line to OUTFILE; exit 0 = pass.
mode=$1; app=$2; second=$3; out=${4:-/dev/stdout}; [ "$second" = second ] || { out=${3:-$out}; second=; }
openargs=(); [ -n "$CORONA_E2E_FILE" ] && openargs=(--file "$CORONA_E2E_FILE")   # e.g. a PDF for Preview
here=$(cd "$(dirname "$0")" && pwd); root=$here/../..; HL=$here/hl.sh; INJ=$root/window/host/inject
REIMS=$(ls $HOME/.local/opt/reims/pkg/*/bin/reims-ctl | tail -1); G=$root/scripts/guest.sh
PORT=${CORONA_PORT:-7077}; LIMIT_TILE=$([ "$mode" = cold ] && echo 300 || echo 60); fail=; t0=
log() { echo "[$(date +%T)] $*" >&2; }
vm_up() { "$REIMS" list | grep -q "^macos .*running"; }
if [ "$mode" = cold ] && vm_up; then
  log "shutting the VM down for a cold start"; "$G" ssh 'sudo -S shutdown -h now' < $HOME/.local/opt/reims/secret/guest-password >/dev/null 2>&1; sleep 25
  XDG_RUNTIME_DIR=/run/user/$(id -u) "$REIMS" stop macos >/dev/null 2>&1
fi
if [ "$mode" = warm ] && ! vm_up; then log "warm run needs the VM running"; exit 2; fi
"$HL" stop >/dev/null 2>&1; PORT=7099 "$HL" start >/dev/null 2>&1; eval "$("$HL" env)"
tiles() { hyprctl clients -j | python3 -c "import json,sys;print(' '.join(('F' if w['floating'] else 'T')+w['class'] for w in json.load(sys.stdin)))"; }
if [ -n "$E2E_NOWINDOW" ]; then
  # the app is running with no window (all closed): corona must still get a window and show it (a user was stuck on "no window found" until they killed the app)
  QMP=$HOME/.local/share/reims-ctl/vms/macos/qmp.sock; "$G" ssh "open -a '$app'" >/dev/null 2>&1; sleep 7
  for k in 1 2 3; do python3 -I "$root/scripts/vmin.py" $QMP key meta_l+shift+w >/dev/null 2>&1; sleep 1.5; done
  log "$app is running with its windows closed"
fi
cl=$(mktemp); t0=$(date +%s.%N)
python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' "$root/scripts/corona" open "$app" "${openargs[@]}" >$cl 2>&1 &
cpid=$!
t_tile=; t_second=
for i in $(seq $((LIMIT_TILE * 2))); do
  t=$(tiles); case "$t" in *"T$app"*|*"T${app// /}"*) t_tile=$(echo "$(date +%s.%N) - $t0" | bc); break;; esac
  kill -0 $cpid 2>/dev/null || break; sleep 0.5
done
[ -n "$t_tile" ] || fail="no tiled window of $app within ${LIMIT_TILE}s (tiles: $(tiles)); corona said: $(tail -n 3 $cl | tr '\n' '|')"
if [ -z "$fail" ] && [ "$app" = Safari ]; then
  # helper windows must never become tiles: the address bar's suggestions and a tab's hover preview (found by the user on the real desktop)
  lw=1920; lh=1080; [ -n "$HL_SCALE" ] && { lw=$(( ${HL_MODE%%x*} / HL_SCALE )); }; export INJECT_W=$lw INJECT_H=$(( lh ))
  [ -n "$HL_SCALE" ] && { m=${HL_MODE%%@*}; export INJECT_H=$(( ${m##*x} / HL_SCALE )); }
  n0=$("$G" ssh 'grep -a -c "not a real window" ~/.corona/agent.log' 2>/dev/null | head -1); n0=${n0:-0}
  sleep 3; "$INJ" click $((INJECT_W / 2)) 38 >/dev/null 2>&1; sleep 1.5; "$INJ" key +125 30 -125 >/dev/null 2>&1; sleep 0.3; "$INJ" key 14 >/dev/null 2>&1; sleep 3.5
  [ "$(tiles | wc -w)" = 1 ] || fail="the address bar's suggestions became a window (tiles: $(tiles))"
  "$INJ" key 1 >/dev/null 2>&1; sleep 0.5; "$INJ" key +125 20 -125 >/dev/null 2>&1; sleep 2.5
  for x in 0.30 0.31 0.32 0.33; do "$INJ" move $(awk "BEGIN{print int($INJECT_W*$x)}") 79 >/dev/null 2>&1; sleep 0.4; done; sleep 4
  [ "$(tiles | wc -w)" = 1 ] || fail="$fail; a tab's hover preview became a window (tiles: $(tiles))"
  n1=$("$G" ssh 'grep -a -c "not a real window" ~/.corona/agent.log' 2>/dev/null | head -1); [ "${n1:-0}" -gt "$n0" ] || fail="$fail; the guest never saw a helper window (the check did not test anything)"
  "$INJ" key +125 17 -125 >/dev/null 2>&1; sleep 1
fi
if [ -z "$fail" ] && [ "$app" = TextEdit ]; then
  # a real floating panel (Fonts, Cmd+T) must become a tile of its own, and go away again with the key
  sleep 3; "$INJ" move 400 400 >/dev/null 2>&1; "$INJ" click 400 400 >/dev/null 2>&1; sleep 1; "$INJ" key +125 20 -125 >/dev/null 2>&1
  for i in $(seq 20); do [ "$(tiles | wc -w)" -ge 2 ] && break; sleep 0.5; done
  [ "$(tiles | wc -w)" -ge 2 ] || fail="the Fonts panel did not become a tile (tiles: $(tiles))"
  "$INJ" key +125 20 -125 >/dev/null 2>&1; sleep 2
fi
if [ -z "$fail" ] && [ "$app" = Safari ]; then
  # the auto-hiding bar: shows when the pointer rests at the top edge, and the guest's own picture does not change because of it
  b0=$(grep -a -c "bar of id=.* shown" ~/.cache/corona/win.log 2>/dev/null); "$INJ" move 600 300 >/dev/null 2>&1; sleep 1; "$INJ" move 600 14 >/dev/null 2>&1; sleep 0.3; "$INJ" move 601 13 >/dev/null 2>&1; sleep 1.5
  b1=$(grep -a -c "bar of id=.* shown" ~/.cache/corona/win.log 2>/dev/null); [ "${b1:-0}" -gt "${b0:-0}" ] || fail="$fail; the bar did not show when the pointer rested at the top edge"
  "$INJ" move 600 500 >/dev/null 2>&1; sleep 1
fi
if [ -z "$fail" ] && [ -n "$second" ]; then
  sleep 4; "$INJ" move 900 600 >/dev/null 2>&1; "$INJ" click 900 600 >/dev/null 2>&1; sleep 1; t1=$(date +%s.%N); "$INJ" key +125 49 -125 >/dev/null 2>&1
  for i in $(seq 40); do n=$(tiles | wc -w); [ "$n" -ge 2 ] && { t_second=$(echo "$(date +%s.%N) - $t1" | bc); break; }; sleep 0.5; done
  [ -n "$t_second" ] || fail="no second tile after Cmd+N (tiles: $(tiles))"
fi
sleep 3; t2=$(date +%s.%N); kill -INT $cpid 2>/dev/null
gone=
for i in $(seq 40); do
  left=
  kill -0 $cpid 2>/dev/null && left="$left corona"
  [ -n "$(tiles)" ] && left="$left tiles"
  ss -ltn | grep -q ":$PORT " && left="$left host-client-port"
  pgrep -f "guest.sh tunnel $PORT" >/dev/null && left="$left tunnel"
  [ -z "$left" ] && { gone=$(echo "$(date +%s.%N) - $t2" | bc); break; }; sleep 0.5
done
[ -n "$gone" ] || fail="$fail; left behind after Ctrl-C:$left"
[ -n "$fail" ] && { "$G" ssh 'grep -v "perf:\|dbg:" ~/.corona/agent.log | head -40' > "${out%/*}/corona-e2e-fail-$(date +%H%M%S).log" 2>&1; }
dsp=$("$G" ssh 'grep -a "^display: .*scale" ~/.corona/agent.log | tail -n 1' 2>/dev/null | sed 's/^display: //')
[ -n "$HL_SCALE" ] && case "$dsp" in *"scale $HL_SCALE") ;; *) fail="$fail; guest display is not at scale $HL_SCALE ($dsp)";; esac
helper=$("$G" ssh 'launchctl print gui/$(id -u)/corona.agent 2>/dev/null | grep -c "state = running"' 2>/dev/null)
[ "$helper" = 0 ] || fail="$fail; the guest helper is still running"
"$HL" stop >/dev/null 2>&1
"$G" ssh "osascript -e 'tell application \"$app\" to quit' >/dev/null 2>&1; true" >/dev/null 2>&1   # leave no windows behind for the next run
res=PASS; [ -n "$fail" ] && res="FAIL $fail"
printf '%s %s %s [host %s scale %s, guest %s]: tile %ss, second tile %ss, all gone %ss after Ctrl-C: %s\n' "$(date +%F\ %T)" "$mode" "$app" "${HL_MODE:-1920x1080}" "${HL_SCALE:-1}" "${dsp:--}" "${t_tile:--}" "${t_second:--}" "${gone:--}" "$res" | tee -a "$out"
rm -f $cl; [ -z "$fail" ]
