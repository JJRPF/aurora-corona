#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# reims-boot-test.sh N: one boot of the VM `macos` headless: checks, memory before/during/after,
# time to SSH (guest port forwarded to 127.0.0.1:2222), a screenshot, a clean stop.
# Needs: reims-ctl on PATH or $REIMS_CTL, the guest password in $REIMS_PW_FILE (mode 600, outside the repo).
set -u
N=${1:-1}; here=$(cd "$(dirname "$0")" && pwd); out=${OUT:-$here/../tests/reims}
CTL=${REIMS_CTL:-reims-ctl}; PW=${REIMS_PW_FILE:-$HOME/.local/opt/reims/secret/guest-password}
VM=${VM:-macos}; USERNAME=${GUEST_USER:-testtesttest}; QMP=$HOME/.local/share/reims-ctl/vms/$VM/qmp.sock
mkdir -p "$out/evidence"; log() { "$here/reims-mem.sh" "$@" | tee -a "$out/mem.log"; }
if ps -eo args | grep -E "(^|/)(fio|sysbench) " | grep -v grep >/dev/null; then echo "a benchmark runs: stop"; exit 2; fi
avail=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo); [ "$avail" -ge 10 ] || { echo "only $avail GB available: stop"; exit 2; }
cat > "${TMPDIR:-/tmp}/askpass-$$" <<EOP
#!/bin/sh
cat "$PW"
EOP
chmod 700 "${TMPDIR:-/tmp}/askpass-$$"
log "boot$N-before"; t0=$(date +%s.%N); "$CTL" start "$VM" --headless 2>&1 | tail -2; t1=$(date +%s.%N)
echo "boot$N start command returned after $(echo "$t1 - $t0" | bc) s"
ssh_t=
for i in $(seq 1 120); do
  if SSH_ASKPASS=${TMPDIR:-/tmp}/askpass-$$ SSH_ASKPASS_REQUIRE=force ssh -o ConnectTimeout=3 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -p 2222 "$USERNAME@127.0.0.1" 'sw_vers -productVersion; uname -m' > "$out/ssh-boot$N.txt" 2>&1; then
    ssh_t=$(echo "$(date +%s.%N) - $t0" | bc); break; fi; sleep 3; done
echo "boot$N time to SSH from the start command: ${ssh_t:-never} s"; cat "$out/ssh-boot$N.txt"
log "boot$N-running"; sleep 20; log "boot$N-running+20s"
python3 -I "$here/qmp.py" "$QMP" screendump "{\"filename\":\"/tmp/reims-boot$N.ppm\"}" >/dev/null && magick /tmp/reims-boot$N.ppm -resize 50% "$out/evidence/boot$N.png"
# a guest at its login window ignores the stop request (boot 2: powered off after 90 s): halt it from inside first
SSH_ASKPASS=${TMPDIR:-/tmp}/askpass-$$ SSH_ASKPASS_REQUIRE=force ssh -o ConnectTimeout=3 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -p 2222 "$USERNAME@127.0.0.1" "sudo -S shutdown -h now" < "$PW" > /dev/null 2>&1
for i in $(seq 1 30); do [ -s ~/.local/share/reims-ctl/vms/$VM/qemu.pid ] && kill -0 "$(cat ~/.local/share/reims-ctl/vms/$VM/qemu.pid)" 2>/dev/null || break; sleep 2; done
"$CTL" stop "$VM" 2>&1 | tail -1; sleep 10; log "boot$N-after-stop"; rm -f "${TMPDIR:-/tmp}/askpass-$$"
