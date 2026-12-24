#!/bin/bash
# The test itself; needs no agent. gh5-boot-test.service runs it as root on every boot of a -gh5 kernel.
#   boot-test.sh baseline OUT   record the current kernel's failed units and kernel messages, and run the selftests
#   boot-test.sh run OUT        the same on the test kernel, compared with OUT/baseline
# Every file is flushed to disk as it is written, and progress.log names the step that was running, so a hang leaves
# everything up to that step.
set -uo pipefail
mode=${1:?}; out=${2:?}; here=$(cd "$(dirname "$0")" && pwd)
base=$out/baseline
if [[ $mode == baseline ]]; then d=$base; else d=$out/run-$(date +%Y%m%d-%H%M%S)-$(cut -c1-8 /proc/sys/kernel/random/boot_id); fi
mkdir -p "$d"; owner=$(stat -c %u:%g "$out")
step() { echo "$(date +%T) up $(cut -d' ' -f1 /proc/uptime)s: $*" | tee -a "$d/progress.log"; sync -f "$d"; }
save() { cat > "$d/$1"; sync "$d/$1"; }
# Kernel messages at warning level or worse, without the numbers that change from boot to boot.
norm() { sed -E 's/0x[0-9a-fA-F]+/H/g; s/\b[0-9a-f]{8,}\b/H/g; s/[0-9]+/N/g' | sort -u; }
kmsg() { journalctl -k -b "$1" -p "$2" -o cat --no-pager; }

step "start: $mode"
uname -a | save uname.txt
save cmdline.txt < /proc/cmdline
if [[ $mode == run ]]; then
  # Follow the kernel log into a file, flushed every second, for whatever comes before a hang.
  dmesg --follow > "$d/dmesg-live.txt" & follow=$!
  (while kill -0 $follow 2>/dev/null; do sync "$d/dmesg-live.txt"; sleep 1; done) &
  trap 'kill $follow 2>/dev/null' EXIT
  step 'waiting for the boot to finish (at most 120 s)'
  timeout 120 systemctl is-system-running --wait | save system-state.txt
fi
step 'units and kernel messages'
systemctl --failed --no-legend --plain | save failed-units.txt
kmsg 0 err | save kernel-err.txt
kmsg 0 warning | save kernel-warn.txt
if [[ $mode == baseline ]]; then
  # Every message any earlier boot of this Mac logged is not new.
  for b in $(journalctl --list-boots -o json --no-pager | python3 -c 'import json,sys; [print(b["boot_id"]) for b in json.load(sys.stdin)]'); do
    kmsg "$b" warning; done | norm | save known-warn.txt
else
  norm < "$d/kernel-err.txt" | comm -23 - "$base/known-warn.txt" | save new-kernel-err.txt
  norm < "$d/kernel-warn.txt" | comm -23 - "$base/known-warn.txt" | save new-kernel-warn.txt
  comm -23 <(awk '{print $1}' "$d/failed-units.txt" | sort) <(awk '{print $1}' "$base/failed-units.txt" | sort) | save new-failed-units.txt
fi
journalctl -k -b -o cat --no-pager | grep -iE 'kvm|pauth|watchdog' | save kvm-boot.txt
for t in mmio_nisv_wb apple_pauth_regs; do
  step "selftest $t"
  timeout -k 5 60 "$here/$t" > "$d/$t.txt" 2>&1; echo "exit $?" >> "$d/$t.txt"; sync "$d/$t.txt"
done
if [[ $mode == run ]]; then
  step 'kernel messages after the selftests'
  kmsg 0 warning | norm | comm -23 - "$base/known-warn.txt" | save new-kernel-warn-after.txt
  systemctl --failed --no-legend --plain | save failed-units-after.txt
  mkdir -p /run/gh5 && touch /run/gh5/boot-ok      # stands the dead-man down
fi
chown -R "$owner" "$d"
step 'done'
for t in mmio_nisv_wb apple_pauth_regs; do echo "$t: $(grep -E '^# Totals' "$d/$t.txt") $(tail -1 "$d/$t.txt")"; done | tee "$d/summary.txt"
sync -f "$d"
