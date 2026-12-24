#!/bin/bash
# Install the test kernel beside the current one. Run as root: install.sh all | stage | esp | check
#   stage  modules in STATE and /usr/lib/modules (see modules.sh) and the unified image in STATE (nothing on the ESP)
#   esp    back up the boot files, add EFI/gh5/linux.efi and two Limine entries (test, rehearsal) at the END of limine.conf
#   check  every boot file that existed before is byte-identical; limine.conf is the old file plus our entries
# It does not use pacman: a kernel package would run the hooks that rebuild the current kernel's boot files.
# It does not arm anything: a reboot still starts the current kernel until arm-once.sh is run. Undo: undo.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
rel=7.3.0-1-92-gh5; entry=GH5-test-kernel; rehearsal=GH5-rehearsal
STATE=/var/lib/gh5-kvm-test; ESP=/boot/efi; conf=$ESP/limine.conf
user=${SUDO_USER:?run with sudo}; home=$(getent passwd "$user" | cut -d: -f6)
top=${GH5_KERNEL:-$home/.local/share/gh5-kernel}
# The default entry's command line, plus what resets a hang: PID 1 feeds the Apple watchdog, and a panic restarts.
extra='systemd.watchdog_sec=60 panic=20'
die() { echo "install: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || die 'run as root'
mountpoint -q $ESP || die "$ESP is not mounted"
install -d -m 0700 $STATE

# Checksums of every file in /boot and the ESP.
sums() { (cd / && find boot -xdev -type f -print0; cd / && find boot/efi -xdev -type f -print0) | (cd / && sort -zu | xargs -0 sha256sum); }

stage() {
  [[ $(<"$top/build/version") == "$rel" ]] || die 'the build is not finished'
  [[ ! -e /usr/lib/modules/$rel && ! -e $STATE/modules ]] || die "/usr/lib/modules/$rel or $STATE/modules exists: run undo.sh first"
  make -s -C "$top/linux" ARCH=arm64 LLVM=1 LOCALVERSION= O="$top/build" INSTALL_MOD_PATH=$STATE/root/usr \
    INSTALL_MOD_STRIP=1 -j4 modules_install
  local m=$STATE/root/usr/lib/modules/$rel
  rm -f "$m/build" "$m/source"
  install -m644 "$top/build/.config" "$m/config"
  # No vmlinuz, pkgbase file or dtbs: the boot-file tools (update-aura among them) skip a kernel without them.
  chown -R root:root "$m"; mkdir $STATE/modules; mv "$m" $STATE/modules/; rm -r $STATE/root
  cp -a --reflink=auto $STATE/modules/$rel /usr/lib/modules/
  install -m644 "$top/build/certs/signing_key.x509" $STATE/; find "$top/build" -name '*.ko' | wc -l > $STATE/modules.count
  lsmod | awk 'NR>1 {print $1}' | sort > $STATE/modules.used
  local cmd; cmd=$(sed -n 's/^  cmdline: //p' $conf | head -1); [[ $cmd == root=UUID=* ]] || die 'no default command line'
  printf '%s %s\n' "$cmd" "$extra" > $STATE/cmdline
  /usr/bin/mkinitcpio --kernel $rel --kernelimage "$top/build/arch/arm64/boot/Image" --cmdline $STATE/cmdline --uki $STATE/linux.efi
}

esp() {
  [[ -s $STATE/linux.efi ]] || die 'run stage first'
  ! grep -q "^/$entry\$" $conf || die 'the entry is already there'
  local need free; need=$(stat -c %s $STATE/linux.efi); free=$(df -B1 --output=avail $ESP | tail -1)
  (( free > need + 33554432 )) || die "the ESP has $free bytes free, the image needs $need plus 32 MiB"
  install -d -m 0700 $STATE/backup
  cp -a $conf $ESP/ubootefi.var $ESP/EFI/BOOT/BOOTAA64.EFI $ESP/EFI/Linux/omarchy_linux-aurora.efi $STATE/backup/
  sums > $STATE/before.sha256; sync
  install -d $ESP/EFI/gh5
  cp $STATE/linux.efi $ESP/EFI/gh5/linux.efi.new; sync $ESP/EFI/gh5/linux.efi.new
  mv $ESP/EFI/gh5/linux.efi.new $ESP/EFI/gh5/linux.efi
  cmp $STATE/linux.efi $ESP/EFI/gh5/linux.efi
  { cat $STATE/backup/limine.conf
    printf '\n/%s\n  protocol: efi\n  path: boot():/EFI/gh5/linux.efi#%s\n  cmdline: %s\n' \
      $entry "$(b2sum < $STATE/linux.efi | cut -d' ' -f1)" "$(<$STATE/cmdline)"
    # The rehearsal starts the CURRENT kernel's image; only the marker on its command line is different.
    printf '\n/%s\n  protocol: efi\n%s\n%s gh5.rehearsal=1\n' $rehearsal \
      "$(grep -m1 '^  path: ' $STATE/backup/limine.conf)" "$(grep -m1 '^  cmdline: ' $STATE/backup/limine.conf)"; } > $conf.gh5
  sync $conf.gh5; mv $conf.gh5 $conf; sync -f $ESP
  sums > $STATE/after.sha256
}

# ubootefi.var is left out of the comparison: U-Boot and Limine rewrite it at every boot.
check() {
  local old=$STATE/backup/limine.conf size; size=$(stat -c %s "$old")
  # Exempt: limine.conf and .old (checked below), and the two files every boot rewrites: U-Boot's store, systemd's random-seed.
  local exempt=' boot/efi/(limine\.conf|limine\.conf\.old|ubootefi\.var|loader/random-seed)$'
  (cd / && grep -vE "$exempt" $STATE/before.sha256 | sha256sum --quiet -c) || die 'a boot file from before the install has changed'
  echo "check: all $(grep -cvE "$exempt" $STATE/before.sha256) other earlier files in /boot and the ESP are byte-identical"
  # limine-snapper-sync rewrites limine.conf.old hourly as a copy of limine.conf: only such a copy, or the old file, is fine.
  (cd / && grep ' boot/efi/limine\.conf\.old$' $STATE/before.sha256 | sha256sum --status -c) ||
    cmp -s $conf.old $conf || cmp -s $conf.old "$old" || die 'limine.conf.old is neither the old file nor a copy of limine.conf'
  cmp <(head -c "$size" $conf) "$old" || die 'limine.conf no longer starts with the old file'
  echo "check: limine.conf starts with the old file, byte for byte ($(grep -m1 '^default_entry' $conf))"
  tail -c +"$((size + 1))" $conf
  local got; got=$(tail -c +"$((size + 1))" $conf | sed -n 's/.*gh5\/linux\.efi#//p')
  [[ $got == "$(b2sum < $ESP/EFI/gh5/linux.efi | cut -d' ' -f1)" ]] || die 'the test image does not match its hash'
  echo 'check: the test image matches its hash'
  "$here/modules.sh" verify $STATE/modules/$rel
  if [[ -e /usr/lib/modules/$rel ]]; then "$here/modules.sh" verify
  else echo "check: /usr/lib/modules/$rel is missing, as after every boot of the normal kernel; arm-once.sh arm puts it back"; fi
  echo "check: one-shot entry: '$(/usr/lib/aurora/aurora-ubootvar oneshot get)' (empty = a reboot starts the current kernel)"
}
case ${1:-} in stage) stage ;; esp) esp; check ;; check) check ;; all) stage; esp; check ;; *) die 'usage: install.sh all|stage|esp|check' ;; esac
