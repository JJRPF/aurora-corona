#!/bin/bash
# Choose what the NEXT boot, and only that one, starts. Run as root, right before the reboot.
#   arm-once.sh rehearse         the current kernel, with gh5.rehearsal=1 on its command line as the marker
#   arm-once.sh check-rehearsal  after that reboot: the request was used, and U-Boot and Limine deleted it
#   arm-once.sh arm              the test kernel (refused until the rehearsal has passed and its modules are complete)
#   arm-once.sh clear | show
set -euo pipefail
tool=/usr/lib/aurora/aurora-ubootvar; conf=/boot/efi/limine.conf; STATE=/var/lib/gh5-kvm-test
[[ $EUID == 0 ]] || { echo 'run as root' >&2; exit 1; }
request() { grep -q "^/$1\$" $conf; $tool oneshot set "$1"; }
case ${1:-} in
  rehearse)
    request GH5-rehearsal; rm -f $STATE/rehearsal.ok; cat /proc/sys/kernel/random/boot_id > $STATE/rehearsal.armed-in ;;
  check-rehearsal)
    ok=1; t() { if eval "$2"; then echo "pass  $1"; else echo "FAIL  $1"; ok=0; fi; }
    sel=$(tail -c +5 /sys/firmware/efi/efivars/LoaderEntrySelected-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | tr -d '\0')
    t 'the Mac has restarted since the request' '[[ $(cat /proc/sys/kernel/random/boot_id) != "$(cat $STATE/rehearsal.armed-in)" ]]'
    t "the request was used: Limine selected '$sel'" '[[ $sel == GH5-rehearsal ]]'
    t 'the request was used: the marker is on the command line' 'grep -qw gh5.rehearsal=1 /proc/cmdline'
    t "it started the current kernel ($(uname -r))" '[[ $(uname -r) == 7.3.0-1-92-ARCH ]]'
    t 'the request is deleted from ubootefi.var' '[[ -z $($tool oneshot get) ]]'
    (( ok )) && touch $STATE/rehearsal.ok || exit 1 ;;
  arm)
    [[ -e $STATE/rehearsal.ok ]] || { echo 'run the rehearsal first' >&2; exit 1; }
    here=$(dirname "$(readlink -f "$0")")
    "$here/modules.sh" restore    # the last boot of the normal kernel removed them; refuses unless they are complete
    "$here/install.sh" check
    request GH5-test-kernel ;;
  clear) $tool oneshot clear ;;
  show) ;;
  *) sed -n '2,7p' "$0"; exit 2 ;;
esac
sync -f /boot/efi
echo "one-shot entry: '$($tool oneshot get)'"
