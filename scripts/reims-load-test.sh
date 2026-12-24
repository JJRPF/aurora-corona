#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# reims-load-test.sh N clean|kill [SECONDS]: one boot of the VM `macos` under real GPU load.
# Logs in at the login window (QMP typing from the password file), runs tests/reims/guest/mps-load.js (3 x 151 MB of
# matrices, result checked) and Safari on tests/reims/web/gl.html (6 x 64 MB render targets, pixels checked) together
# for SECONDS (default 180), samples host memory, then shuts down from inside (clean) or SIGKILLs QEMU (kill) under load.
# Records host kernel warnings/errors since the start. Needs REIMS_CTL and the password file (see reims-boot-test.sh).
set -u
N=${1:?N}; MODE=${2:-clean}; SECS=${3:-180}; here=$(cd "$(dirname "$0")" && pwd); out=$here/../tests/reims; ev=$out/evidence
CTL=${REIMS_CTL:-reims-ctl}; PW=${REIMS_PW_FILE:-$HOME/.local/opt/reims/secret/guest-password}; VM=macos
D=$HOME/.local/share/reims-ctl/vms/$VM; QMP=$D/qmp.sock; USERNAME=testtesttest
log() { "$here/reims-mem.sh" "$@" | tee -a "$out/mem-load.log"; }
g() { local d; d=$(mktemp -d); printf '#!/bin/sh\ncat %s\n' "$PW" > $d/ap; chmod 700 $d/ap
  SSH_ASKPASS=$d/ap SSH_ASKPASS_REQUIRE=force ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -p 2222 $USERNAME@127.0.0.1 "$@"; local r=$?; rm -rf $d; return $r; }
ps -eo args | grep -E "(^|/)(fio|sysbench) " | grep -v grep >/dev/null && { echo "a benchmark runs: stop"; exit 2; }
avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo); [ "$avail" -ge 10 ] || { echo "only $avail GB available: stop"; exit 2; }
echo "== load boot $N ($MODE, ${SECS}s); host load: $(cut -d' ' -f1-3 /proc/loadavg); kernel $(uname -r)" | tee -a "$out/mem-load.log"
sudo -n dmesg --level=err,warn,crit,alert,emerg | grep -v UFW > /tmp/dmesg-before-$$.txt
pkill -f reims-report-server.py; rep=$out/evidence/web-report-load$N.log; : > $rep
(nohup python3 -I "$here/reims-report-server.py" $rep "$out/web" >/dev/null 2>&1 &)
log "load$N-before"; "$CTL" start $VM --headless 2>&1 | tail -1
for i in $(seq 1 60); do g true 2>/dev/null && break; sleep 3; done
sleep 20
for i in 1 2 3 4 5 6; do
  [ "$(g 'stat -f %Su /dev/console')" = "$USERNAME" ] && break
  python3 -I "$here/vmin.py" $QMP click 960 940; python3 -I "$here/vmin.py" $QMP type "@$PW"; python3 -I "$here/vmin.py" $QMP key ret; sleep 20
done
echo "console user: $(g 'stat -f %Su /dev/console')"; sleep 10
g 'cat > /tmp/mps-load.js' < "$out/guest/mps-load.js"
g "nohup osascript -l JavaScript /tmp/mps-load.js $SECS 6144 > /tmp/mps.out 2>&1 &" ; # Safari restores the tabs it had at its last quit and a background tab gets no animation frames: close them first
g 'open -a Safari'; sleep 10; for i in 1 2 3 4 5 6; do python3 -I "$here/vmin.py" $QMP key meta_l+w; sleep 1; done
g 'open -a Safari "http://10.0.2.2:8099/gl.html"'
sleep 30; log "load$N-load+30s"; python3 -I "$here/vmin.py" $QMP shot $ev/load$N-30s.png
sleep $((SECS / 2 - 30)); log "load$N-load-mid"
if [ "$MODE" = kill ]; then
  pid=$(cat $D/qemu.pid); kill -9 $pid; echo "load$N: QEMU $pid SIGKILLed under load at $(date +%T)"; sleep 5; log "load$N-killed+5s"; sleep 25; log "load$N-killed+30s"
  "$CTL" list | tail -2
else
  sleep $((SECS - SECS / 2 + 10)); echo "-- guest GPU compute result:"; g 'cat /tmp/mps.out'
  python3 -I "$here/vmin.py" $QMP shot $ev/load$N-end.png
  g 'osascript -e "tell application \"Safari\" to quit"' ; sleep 3; log "load$N-load-stopped"
  g "sudo -S shutdown -h now" < "$PW" >/dev/null 2>&1
  for i in $(seq 1 45); do [ -s $D/qemu.pid ] && kill -0 "$(cat $D/qemu.pid)" 2>/dev/null || break; sleep 2; done
  "$CTL" stop $VM 2>&1 | tail -1; sleep 10; log "load$N-after-stop+10s"; sleep 20; log "load$N-after-stop+30s"
fi
echo "-- web page reports (first, last):"; head -2 $rep | cut -c1-260; tail -2 $rep | cut -c1-200; grep -c context $rep | sed 's/^/context-lost lines: /'
sudo -n dmesg --level=err,warn,crit,alert,emerg | grep -v UFW > /tmp/dmesg-after-$$.txt; echo "-- new host kernel warnings/errors:"; diff /tmp/dmesg-before-$$.txt /tmp/dmesg-after-$$.txt | grep '^>' | cut -c1-200 | head -20; echo "(end)"
grep -a -c -i "fatal" $D/logs/qemu.log | sed 's/^/qemu.log fatal lines: /'; rm -f /tmp/dmesg-*-$$.txt
pkill -f reims-report-server.py
