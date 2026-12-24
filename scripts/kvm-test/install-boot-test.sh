#!/bin/bash
# Install the boot test: the selftests and boot-test.sh in /var/lib/gh5-kvm-test/bin, and two units that act only on a
# -gh5 kernel. Run as root. Removed by undo.sh.
#   gh5-boot-test.service  runs boot-test.sh once the system is up
#   gh5-deadman.timer      15 minutes after boot, restarts the Mac (to the current kernel) unless the test finished
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'run as root' >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd); user=${SUDO_USER:?run with sudo}; home=$(getent passwd "$user" | cut -d: -f6)
bin=/var/lib/gh5-kvm-test/bin; out=$home/.local/share/gh5-results; st=$home/.local/share/gh5-kernel/selftests
install -d -m 0755 $bin; install -d -o "$user" -g "$(id -gn "$user")" "$out"
install -m 0755 "$here/boot-test.sh" "$st/mmio_nisv_wb" "$st/apple_pauth_regs" $bin/
cat > /etc/systemd/system/gh5-boot-test.service <<U
[Unit]
Description=GH-5: test the macOS VM kernel changes
ConditionKernelVersion=*-gh5
RequiresMountsFor=$out
[Service]
Type=exec
ExecStart=$bin/boot-test.sh run $out
[Install]
WantedBy=multi-user.target
U
cat > /etc/systemd/system/gh5-deadman.service <<U
[Unit]
Description=GH-5: restart to the default kernel when the boot test did not finish
ConditionKernelVersion=*-gh5
ConditionPathExists=!/run/gh5/boot-ok
[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl reboot
U
cat > /etc/systemd/system/gh5-deadman.timer <<U
[Unit]
Description=GH-5: dead-man for the test kernel
ConditionKernelVersion=*-gh5
[Timer]
OnBootSec=15min
AccuracySec=10s
[Install]
WantedBy=timers.target
U
systemd-analyze verify /etc/systemd/system/gh5-boot-test.service /etc/systemd/system/gh5-deadman.{service,timer}
systemctl daemon-reload
systemctl enable gh5-boot-test.service gh5-deadman.timer
