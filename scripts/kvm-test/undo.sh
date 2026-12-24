#!/bin/bash
# Remove everything install.sh and install-boot-test.sh added. Run as root, from the current (not the test) kernel.
set -euo pipefail
STATE=/var/lib/gh5-kvm-test; ESP=/boot/efi; conf=$ESP/limine.conf
[[ $EUID == 0 ]] || { echo 'run as root' >&2; exit 1; }
[[ $(uname -r) != *-gh5 ]] || { echo 'the test kernel is running: reboot first' >&2; exit 1; }
mountpoint -q $ESP
[[ -z $(/usr/lib/aurora/aurora-ubootvar oneshot get) ]] || /usr/lib/aurora/aurora-ubootvar oneshot clear
# Cut only our entry (up to the next top-level entry), so later changes by other tools stay.
awk '/^\/GH5-(test-kernel|rehearsal)$/ {skip=1; next} skip && /^\// {skip=0} !skip' $conf > $conf.gh5
printf '%s\n' "$(cat $conf.gh5)" > $conf.gh5.2; mv $conf.gh5.2 $conf.gh5
if cmp -s <(printf '%s\n' "$(cat $STATE/backup/limine.conf)") $conf.gh5; then cp $STATE/backup/limine.conf $conf.gh5; fi
sync $conf.gh5; mv $conf.gh5 $conf
rm -f $ESP/EFI/gh5/linux.efi $ESP/EFI/gh5/linux.efi.new; [[ ! -d $ESP/EFI/gh5 ]] || rmdir $ESP/EFI/gh5
sync -f $ESP
systemctl disable gh5-boot-test.service gh5-deadman.timer 2>/dev/null || true
rm -f /etc/systemd/system/gh5-boot-test.service /etc/systemd/system/gh5-deadman.{service,timer}
systemctl daemon-reload
[[ ! -d /usr/lib/modules/7.3.0-1-92-gh5 ]] || rm -r /usr/lib/modules/7.3.0-1-92-gh5
if cmp -s $STATE/backup/limine.conf $conf; then echo 'undo: limine.conf is byte-identical to the backup'
else echo 'undo: limine.conf has other later changes; only our entry was removed'; diff $STATE/backup/limine.conf $conf || true; fi
(cd / && grep -v ' boot/efi/ubootefi\.var$' $STATE/before.sha256 | sha256sum --quiet -c) && echo 'undo: every earlier boot file is unchanged' ||
  echo 'undo: the files listed above changed since the install'
echo "undo: backups stay in $STATE/backup"
