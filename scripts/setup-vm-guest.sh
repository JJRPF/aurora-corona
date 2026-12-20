#!/bin/bash
# aurora-corona: run xnulinux unchanged in a 4 KiB-page arm64 Linux VM on an Apple Silicon Mac running Aurora Silicon
# Linux (16 KiB host pages), up to the point where the macOS system disk is needed.
#
#   curl -fsSL https://jjrpf.com/d/setup.sh -o setup.sh && bash setup.sh [--yes] [--check] [--ram MB] [--cpus N] [--dir DIR] [stage ...]
#
# Stages (default: all, in order):
#   host     read-only host check (KVM, PAC, memory); writes nothing
#   deps     install the host packages that are missing (pacman, sudo)
#   image    download Ubuntu 24.04 arm64 cloud image + SHA256SUMS, verify, build the cloud-init seed
#   guest    start the guest under QEMU/KVM (4 KiB pages), check page size, VA bits, PAC
#   build    in the guest: xnulinux step 1 (toolchain, XNU, kexts)
#   kc       in the guest: read the kernelcache member of Apple's IPSW (ranges, ~23 MB), xnulinux step 2 (link)
#   fki      in the guest: xnulinux step 4's service (mem= and the carve-out), reboot, build xnu.ko and fki.ko
#   stop     power the guest off
#
# Every download, install or sudo step asks first (--yes answers yes). --check lists what each stage would do.
# Nothing of Apple's is stored anywhere but the guest's disk: the SDK, Kernel Debug Kit, Command Line Tools and the
# kernelcache are fetched by xnulinux's own scripts, from their pinned sources, into the guest. Nothing here changes the
# host's kernel, boot, firmware or modules, and nothing reboots the host. Your own Mac and your own macOS only.
set -euo pipefail

XNULINUX_REV=e5dd545f0ff7456d614d237709841d855dbf0a63
IMG_URL=https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img
SUMS_URL=https://cloud-images.ubuntu.com/noble/current/SHA256SUMS
IMG=noble-server-cloudimg-arm64.img
CARVE_MB=8156
PKGS=(qemu-system-aarch64 qemu-img qemu-hw-display-virtio-gpu qemu-hw-display-virtio-gpu-gl edk2-aarch64 mtools)

DIR=${DIR:-$HOME/vm/aurora-corona}; CPUS=4; RAM_MB=; YES=0; CHECK=0; STAGES=()
while [ $# -gt 0 ]; do
  case $1 in
    --yes|-y) YES=1;; --check) CHECK=1;; --ram) RAM_MB=$2; shift;; --cpus) CPUS=$2; shift;; --dir) DIR=$2; shift;;
    -h|--help) sed -n 2,22p "$0"; exit 0;;
    host|deps|image|guest|build|kc|fki|stop) STAGES+=("$1");;
    *) echo "unknown argument: $1" >&2; exit 2;;
  esac; shift
done
[ ${#STAGES[@]} -gt 0 ] || STAGES=(host deps image guest build kc fki)

say() { printf '\n== %s\n' "$*"; }
ask() { # ask "what": true when the step may run
  if [ $CHECK = 1 ]; then echo "[check] would: $1"; return 1; fi
  [ $YES = 1 ] && return 0
  [ -r /dev/tty ] || { echo "no terminal to ask on: $1 (use --yes)" >&2; return 1; }
  printf '%s [y/N] ' "$1"; read -r a </dev/tty; [ "$a" = y ] || [ "$a" = Y ]
}
SSH() { ssh -i "$DIR/guest_key" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        -o ConnectTimeout=5 dev@127.0.0.1 "$@"; }
avail_mb() { awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo; }
guest_up() { [ -f "$DIR/guest_key" ] && SSH true 2>/dev/null; }
wait_guest() { for _ in $(seq 1 60); do guest_up && return 0; sleep 5; done; echo "guest did not come up (see $DIR/console.log)" >&2; return 1; }

do_host() {
  say "host check (read-only)"
  [ "$(uname -m)" = aarch64 ] || { echo "not an arm64 host" >&2; exit 1; }
  echo "kernel: $(uname -sr), page size $(getconf PAGESIZE)"
  [ -r /dev/kvm ] && [ -w /dev/kvm ] || { echo "/dev/kvm missing or not accessible to $USER" >&2; exit 1; }
  if grep -m1 -w paca /proc/cpuinfo >/dev/null && grep -m1 -w pacg /proc/cpuinfo >/dev/null; then echo "PAC: paca pacg present"
  else echo "no PAC (paca/pacg) on the host: xnulinux needs FEAT_PAuth" >&2; exit 1; fi
  if grep -m1 -w -E 'pie|s1pie' /proc/cpuinfo >/dev/null; then echo "warning: the CPU reports stage 1 PIE; xnulinux wants it off"; else echo "PIE: absent"; fi
  echo "memory: $(avail_mb) MiB available of $(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
}

do_deps() {
  say "host packages"
  command -v pacman >/dev/null || { echo "pacman not found: install these by hand: ${PKGS[*]}" >&2; exit 1; }
  local missing=() p
  for p in "${PKGS[@]}" curl openssh; do pacman -Qq "$p" >/dev/null 2>&1 || missing+=("$p"); done
  if [ ${#missing[@]} -eq 0 ]; then echo "all present"; return 0; fi
  if ask "sudo pacman -S --needed ${missing[*]}"; then sudo pacman -S --needed "${missing[@]}"; fi
}

do_image() {
  say "guest image"
  mkdir -p "$DIR"; cd "$DIR"
  if [ ! -f base.img ]; then
    ask "download $IMG (about 0.6 GB) and SHA256SUMS from cloud-images.ubuntu.com" || return 0
    curl -fsSL -o SHA256SUMS "$SUMS_URL"; curl -fsSL -C - -o "$IMG" "$IMG_URL"
    grep " \*\?$IMG\$" SHA256SUMS | sha256sum -c -
    cp "$IMG" base.img
  else echo "base.img present"; fi
  [ $CHECK = 1 ] && return 0
  [ -f guest_key ] || ssh-keygen -q -t ed25519 -N '' -C guest-throwaway -f guest_key
  cat > user-data <<EOT
#cloud-config
hostname: xnuhost
users:
  - name: dev
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat guest_key.pub)
ssh_pwauth: false
EOT
  printf 'instance-id: aurora-corona\nlocal-hostname: xnuhost\n' > meta-data
  rm -f seed.img; truncate -s 4M seed.img; mkfs.vfat -n CIDATA seed.img >/dev/null
  mcopy -i seed.img user-data meta-data ::
  echo "seed.img and guest_key (throwaway, in $DIR) ready"
}

# Guest RAM starts at 0x40000000: Linux keeps LG GiB at the bottom, the carve-out follows, and about 1 GB stays free
# below the top of RAM for the firmware. (16 GB gives xnulinux's own 7G / 0x200000000.)
plan_mem() {
  if [ -z "$RAM_MB" ]; then
    RAM_MB=$(( $(avail_mb) - 1024 )); [ "$RAM_MB" -gt 14336 ] && RAM_MB=14336; RAM_MB=$(( RAM_MB / 1024 * 1024 ))
  fi
  if [ "$RAM_MB" -lt $(( CARVE_MB + 1024 + 3072 )) ]; then
    echo "guest RAM $RAM_MB MiB is too small: the ${CARVE_MB} MiB carve-out plus 3 GiB for Linux and 1 GiB spare need $(( CARVE_MB + 4096 )) MiB. Free memory or pass --ram." >&2
    return 1
  fi
  LG=$(( (RAM_MB - CARVE_MB - 1024) / 1024 )); CARVE_BASE=$(printf '0x%x' $(( 0x40000000 + LG * 1073741824 )))
  echo "guest RAM $RAM_MB MiB, $CPUS vCPUs; Linux ${LG}G, carve-out ${CARVE_MB} MiB at $CARVE_BASE"
}

do_guest() {
  say "guest under QEMU/KVM"
  cd "$DIR" 2>/dev/null || { echo "run the image stage first" >&2; return 1; }
  [ -f seed.img ] || { echo "run the image stage first" >&2; return 1; }
  if guest_up; then echo "guest already running"; else
    plan_mem || return 1
    ask "start the guest ($RAM_MB MiB, $CPUS vCPUs) with $DIR/disk.qcow2 as its disk" || return 0
    [ -f disk.qcow2 ] || qemu-img create -q -f qcow2 -b base.img -F qcow2 disk.qcow2 80G
    [ -f vars.fd ] || cp /usr/share/edk2/aarch64/QEMU_VARS.fd vars.fd
    qemu-system-aarch64 -M virt,gic-version=host -accel kvm -cpu host -smp "$CPUS" -m "$RAM_MB" \
      -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/aarch64/QEMU_EFI.fd \
      -drive if=pflash,format=raw,file=vars.fd \
      -drive if=virtio,format=qcow2,file=disk.qcow2 -drive if=virtio,format=raw,file=seed.img \
      -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-net-pci,netdev=n0 \
      -display none -serial file:console.log -daemonize -pidfile qemu.pid
    wait_guest
  fi
  SSH 'echo "guest kernel $(uname -r); page size $(getconf PAGESIZE) (want 4096)"
       grep -m1 -o -w paca /proc/cpuinfo; grep -m1 -o -w pacg /proc/cpuinfo
       grep -E "ARM64_4K_PAGES=y|ARM64_VA_BITS=" /boot/config-$(uname -r)'
}

do_build() {
  say "xnulinux step 1 in the guest"
  guest_up || { echo "guest is not running (stage guest)" >&2; return 1; }
  ask "in the guest: apt-get install build tools and LLVM 21 (apt.llvm.org); fetch at pinned revisions the macOS SDK 26.1 (88 MB), Kernel Debug Kit 26.5.2 (1.2 GB), Command Line Tools package, ipsw tool and Darling debs, into the guest's disk only" || return 0
  SSH "mkdir -p ~/w && cd ~/w && { [ -d xnulinux ] || git clone -q https://github.com/AFK-surf/xnulinux; } && cd xnulinux && git checkout -q $XNULINUX_REV && { nohup scripts/vm-xnu-build.sh > ~/build-step1.log 2>&1 < /dev/null & }"
  sleep 5
  echo "building; log in the guest: ~/build-step1.log"
  while SSH 'pgrep -f vm-xnu-build.sh >/dev/null'; do sleep 60; done
  SSH 'tail -3 ~/build-step1.log; ls -l ~/w/dvm/out/k27/kernel-k27.macho'
}

do_kc() {
  say "xnulinux step 2 in the guest"
  guest_up || { echo "guest is not running (stage guest)" >&2; return 1; }
  ask "in the guest: apt-get install lzfse; read kernelcache.release.vma2 (about 23 MB) out of Apple's macOS 27.3 IPSW by HTTP range requests (sha256 checked against xnulinux's macos.json); link the kernel collection" || return 0
  SSH 'sudo apt-get install -y -qq lzfse >/dev/null; cd ~/w/xnulinux && mkdir -p ~/w/dvm/out/kc
       J=scripts/apple-kc/macos.json
       if [ ! -f ~/w/dvm/out/kc/kc27.bin ]; then python3 scripts/apple-kc/im4p.py "$(python3 -c "import json;print(json.load(open(\"$J\"))[\"ipsw\"])")" ~/w/dvm/out/kc/kc27.bin; fi
       echo "$(python3 -c "import json;print(json.load(open(\"$J\"))[\"kernelcache_sha256\"])")  $HOME/w/dvm/out/kc/kc27.bin" | sha256sum -c -
       XNU_ASSERTIONS=0 scripts/vm-xnu-rebuild.sh > ~/build-step2.log 2>&1; tail -3 ~/build-step2.log; ls -l /lib/firmware/xnu/'
}

do_fki() {
  say "xnulinux step 4 in the guest"
  guest_up || { echo "guest is not running (stage guest)" >&2; return 1; }
  if [ -z "$RAM_MB" ]; then # the guest sees a little less than it was given: round up to a whole GiB
    RAM_MB=$(SSH 'awk "/MemTotal/ {print int(\$2/1024)}" /proc/meminfo'); RAM_MB=$(( (RAM_MB + 1023) / 1024 * 1024 ))
    [ -f "$DIR/qemu.pid" ] && RAM_MB=$(ps -o args= -p "$(cat "$DIR/qemu.pid")" 2>/dev/null | sed -n 's/.* -m \([0-9]*\) .*/\1/p' || echo "$RAM_MB")
  fi
  plan_mem || return 1
  ask "in the guest: sudo scripts/vm-install-fki-service.sh (mem=${LG}G nokaslr on the guest's kernel command line, fki.ko at boot); reboot the guest; build xnu.ko" || return 0
  SSH "cd ~/w/xnulinux && LINUX_MEM=${LG}G CARVE_BASE=$CARVE_BASE scripts/vm-install-fki-service.sh"
  SSH 'sudo reboot' || true; sleep 30; wait_guest
  SSH 'cd ~/w/xnulinux && make -s -C /lib/modules/$(uname -r)/build M=$PWD/xnu-ko KBUILD_EXTRA_SYMBOLS=$PWD/fki-ko/Module.symvers modules 2>&1 | grep -v -i "compiler\|kernel was built\|You are using"
       systemctl is-active xnulinux-fki; sudo dmesg | grep -a "fki:"; ls -l xnu-ko/xnu.ko fki-ko/fki.ko'
  cat <<EOM

== Stopped here: the hosted macOS needs a system disk made on a Mac booted into macOS (xnulinux step 3)
 1. Boot this Mac into macOS 27 and clone https://github.com/AFK-surf/xnulinux (revision $XNULINUX_REV).
 2. Install a macOS VM with Apple's installer (tart create xnumac --from-ipsw latest), then run
      OUT_DIR=\$HOME/xnumac-out bash scripts/mk-macvm-disk.sh
    (it leaves mac.img, mac.conf and trustcache.bin there).
 3. Boot back into Aurora, put the three files in $DIR (never in a repository), copy them into the guest's /var/tmp/
    and run ~/w/xnulinux/scripts/xnulinux-boot.sh there.
EOM
}

do_stop() {
  say "stop the guest"
  if guest_up; then SSH 'sudo poweroff' || true; else echo "guest not running"; fi
}

for s in "${STAGES[@]}"; do "do_$s"; done
