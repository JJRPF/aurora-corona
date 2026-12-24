#!/bin/bash
# Make the NEXT boot, and only that one, start the test kernel. Run as root, right before the reboot.
#   arm-once.sh          arm      arm-once.sh clear    disarm      arm-once.sh rehearse   arm the CURRENT kernel's entry:
#   a harmless reboot that shows U-Boot and Limine really delete the request (arm-once.sh show must print '' afterwards)
set -euo pipefail
tool=/usr/lib/aurora/aurora-ubootvar; conf=/boot/efi/limine.conf; dir=$(cd "$(dirname "$0")" && pwd)
[[ $EUID == 0 ]] || { echo 'run as root' >&2; exit 1; }
case ${1:-arm} in
  arm)
    SUDO_USER=${SUDO_USER:-root} "$dir/install.sh" check
    grep -q '^/GH5-test-kernel$' $conf
    $tool oneshot set GH5-test-kernel ;;
  rehearse) $tool oneshot set Omarchy.linux-aurora ;;
  clear) $tool oneshot clear ;;
  show) ;;
  *) exit 2 ;;
esac
sync -f /boot/efi
echo "one-shot entry: '$($tool oneshot get)'"
