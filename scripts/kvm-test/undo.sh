#!/bin/bash
# Remove everything install.sh and install-boot-test.sh added. Run as root, from the current (not the test) kernel.
set -euo pipefail
STATE=/var/lib/gh5-kvm-test; ESP=/boot/efi; conf=$ESP/limine.conf
[[ $EUID == 0 ]] || { echo 'run as root' >&2; exit 1; }
[[ $(uname -r) != *-gh5 ]] || { echo 'the test kernel is running: reboot first' >&2; exit 1; }
mountpoint -q $ESP
[[ -z $(/usr/lib/aurora/aurora-ubootvar oneshot get) ]] || /usr/lib/aurora/aurora-ubootvar oneshot clear
# Cut only our entries (each up to the next top-level entry), so later changes by other tools stay. limine.conf.old gets
# the same: limine-snapper-sync copies limine.conf there every hour.
clean() {
  awk '/^\/GH5-(test-kernel|rehearsal)$/ {skip=1; next} skip && /^\// {skip=0} !skip' "$1" > $conf.gh5
  if cmp -s <(printf '%s\n' "$(cat $STATE/backup/limine.conf)") <(printf '%s\n' "$(cat $conf.gh5)"); then
    cp $STATE/backup/limine.conf $conf.gh5; fi
  sync $conf.gh5; mv $conf.gh5 "$1"
}
for f in $conf $conf.old; do if [[ -f $f ]] && grep -q '^/GH5-' $f; then clean $f; fi; done
rm -f $ESP/EFI/gh5/linux.efi $ESP/EFI/gh5/linux.efi.new; [[ ! -d $ESP/EFI/gh5 ]] || rmdir $ESP/EFI/gh5
sync -f $ESP
systemctl disable gh5-boot-test.service gh5-deadman.timer 2>/dev/null || true
rm -f /etc/systemd/system/gh5-boot-test.service /etc/systemd/system/gh5-deadman.{service,timer}
systemctl daemon-reload
# The installed tree is usually gone already: linux-modules-cleanup.service moves it to .old at every normal boot.
for d in /usr/lib/modules/7.3.0-1-92-gh5 /usr/lib/modules/.old/7.3.0-1-92-gh5 /var/lib/gh5-kvm-test/modules/7.3.0-1-92-gh5; do
  if [[ -d $d ]]; then rm -r "$d"; echo "undo: removed $d"; else echo "undo: $d was already gone"; fi
done
if cmp -s $STATE/backup/limine.conf $conf; then echo 'undo: limine.conf is byte-identical to the backup'
else echo 'undo: limine.conf has other later changes; only our entry was removed'; diff $STATE/backup/limine.conf $conf || true; fi
old_ok() { (cd / && grep ' boot/efi/limine\.conf\.old$' $STATE/before.sha256 | sha256sum --status -c) ||
  cmp -s $conf.old $conf || cmp -s $conf.old $STATE/backup/limine.conf; }
if (cd / && grep -vE ' boot/efi/(limine\.conf|limine\.conf\.old|ubootefi\.var|loader/random-seed)$' $STATE/before.sha256 | sha256sum --quiet -c) && old_ok
then echo 'undo: every other earlier boot file is unchanged'
else echo 'undo: a boot file changed since the install (listed above, or limine.conf.old)'; fi
echo "undo: backups stay in $STATE/backup"
