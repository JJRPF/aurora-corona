#!/bin/bash
# Phase 2: boot the macOS guest with the QEMU that enables both KVM capabilities, on a COPY of the VM.
#   boot-guest.sh copy            reflink copy of the VM's disk and state (the VM must be off); the original is only read
#   boot-guest.sh run VARIANT     one boot of a fresh reflink of that copy, at most GH5_LIMIT seconds (default 150)
# Variants:
#   control     the Reims release's QEMU, as the VM normally runs (uses neither capability)
#   new         the new QEMU, Ambrosia with its boot bundle, Apple's paravirtual GPU slot
#   new-plain   the new QEMU, Ambrosia without the bundle (no added guest drivers)
#   new-nogpu   the new QEMU, Ambrosia with the bundle, no GPU
# The VM's identity is read from its settings at run time and never printed; logs stay in ~/.local/share/gh5-results.
set -uo pipefail
umask 077
src=$HOME/.local/share/reims-ctl/vms/macos; share=$HOME/.local/share/reims-ctl
G=$HOME/.local/share/gh5-guest; here=$(cd "$(dirname "$0")" && pwd); port=2223
PW=${REIMS_PW_FILE:-$HOME/.local/opt/reims/secret/guest-password}; guest=${GUEST_USER:-testtesttest}
die() { echo "boot-guest: $*" >&2; exit 1; }
! pgrep -x 'qemu-system-aar' > /dev/null || die 'a VM is running'
case ${1:-} in
copy)
  [[ ! -e $G/base ]] || die "$G/base exists already"
  mkdir -p "$G/base"
  for f in disk.img aux.img.trimmed vm.toml; do cp --reflink=always --preserve=timestamps "$src/$f" "$G/base/" || die "no reflink of $f"; done
  chmod a-w "$G"/base/*; ls -s "$G/base" ;;
run)
  v=${2:?variant}; [[ -e $G/base/disk.img ]] || die 'run copy first'
  avail=$(awk '/^MemAvailable/ {print int($2 / 1024)}' /proc/meminfo); (( avail >= 11000 )) || die "only $avail MB available"
  out=$HOME/.local/share/gh5-results/guest-$v-$(uname -r)-$(date +%H%M%S); mkdir -p "$out"
  run=$G/run; mkdir -p "$run"; rm -f "$run"/{disk,aux}.img "$run/qmp.sock"
  cp --reflink=always "$G/base/disk.img" "$run/disk.img"; cp --reflink=always "$G/base/aux.img.trimmed" "$run/aux.img"; chmod u+w "$run"/*.img
  read -r id mac < <(python3 -I -c 'import sys, tomllib; d = tomllib.load(open(sys.argv[1], "rb")); print(d["vmapple"]["ecid"], d["network"]["mac"])' "$G/base/vm.toml")
  bundle=("$share"/prebuilt/Config-*.cpio); loader=(-device "loader,file=${bundle[0]},addr=0x120000000,force-raw=on")
  blk= snd= gfx=() machine="vmapple,uuid=$id,memory-backend=ram,dump-guest-core=off"
  if [[ $v == control ]]; then
    q=$(echo "$HOME"/.local/opt/reims/pkg/*/qemu/bin/qemu-system-aarch64); gfx=(-device reims-graphics-pci,id=gfx)
  else
    q=$HOME/.local/share/gh5-qemu/qemu/build/qemu-system-aarch64
    machine+=,aux-ram-share=on; blk=,ascending-capabilities=on; snd=,x-ascending-capabilities=on      # what a macOS 27 guest needs
  fi
  case $v in control|new) ;; new-plain) loader=() ;; new-nogpu) machine+=,gfx-device=none ;; *) die "unknown variant $v" ;; esac
  "$q" --version | head -1 > "$out/qemu-version.txt"
  export REIMS_VGPU_WINDOW=0
  dmesg_mark=$(date '+%F %T')
  "$q" -name gh5 -accel kvm -machine "$machine" -m 8192M -smp 4 \
    -object memory-backend-memfd,id=ram,size=8192M,share=on -bios "$(echo "$share"/ambrosia/ambrosia-*.bin)" \
    -drive "file=$run/aux.img,if=pflash,format=raw,file.locking=off" -drive "file=$run/disk.img,if=pflash,format=raw,file.locking=off" \
    -drive "file=$run/aux.img,if=none,id=aux,format=raw,file.locking=off" -drive "file=$run/disk.img,if=none,id=root,format=raw,file.locking=off" \
    -device "vmapple-virtio-blk-pci,variant=aux,drive=aux,share-rw=on$blk" -device "vmapple-virtio-blk-pci,variant=root,drive=root,share-rw=on$blk" \
    -netdev "user,id=net0,ipv6=off,hostfwd=tcp:127.0.0.1:$port-:22" -device "virtio-net-pci,netdev=net0,id=net0,mac=$mac,romfile=" \
    "${gfx[@]}" -audiodev none,id=snd0 -device "virtio-sound-pci,id=audio,audiodev=snd0,streams=1$snd" \
    "${loader[@]}" -display none -monitor none -serial "file:$out/serial.txt" -qmp "unix:$run/qmp.sock,server=on,wait=off" \
    > "$out/qemu.log" 2>&1 &
  pid=$!; t0=$SECONDS; limit=${GH5_LIMIT:-150}; ssh_t=never
  ask=$run/askpass; printf '#!/bin/sh\ncat "%s"\n' "$PW" > "$ask"; chmod 700 "$ask"
  gssh() { SSH_ASKPASS=$ask SSH_ASKPASS_REQUIRE=force ssh -o ConnectTimeout=3 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o NumberOfPasswordPrompts=1 -p $port "$guest@127.0.0.1" "$@"; }
  while kill -0 $pid 2>/dev/null && (( SECONDS - t0 < limit )); do
    if gssh 'sw_vers; uname -m; sysctl -n kern.bootargs hw.ncpu' > "$out/guest.txt" 2>&1; then ssh_t=$((SECONDS - t0)); break; fi; sleep 2; done
  if kill -0 $pid 2>/dev/null; then
    if [[ $ssh_t == never ]]; then      # where did it stop: CPU state three times, and what the guest did with its devices
      for i in 1 2 3; do for q in 'info registers -a' 'info blockstats' 'info usernet' 'info kvm'; do
        python3 -I "$here/qmp.py" "$run/qmp.sock" human-monitor-command "{\"command-line\":\"$q\"}" | sed 's/\\r\\n/\n/g'; done > "$out/state$i.txt" 2>&1; sleep 1; done
      timeout 20 python3 -I "$here/guest-stuck.py" "$run/qmp.sock" > "$out/stuck.txt" 2>&1
      python3 -I "$here/qmp.py" "$run/qmp.sock" human-monitor-command '{"command-line":"info qtree"}' | sed 's/\\r\\n/\n/g' > "$out/qtree.txt" 2>&1
    fi
    python3 -I "$here/qmp.py" "$run/qmp.sock" query-status > "$out/status.json" 2>&1
    python3 -I "$here/qmp.py" "$run/qmp.sock" screendump "{\"filename\":\"$run/screen.ppm\"}" > /dev/null 2>&1 && magick "$run/screen.ppm" "$out/screen.png" 2>/dev/null
    [[ $ssh_t == never ]] || gssh 'sudo -S shutdown -h now' < "$PW" > /dev/null 2>&1
    for _ in $(seq 20); do kill -0 $pid 2>/dev/null || break; [[ $ssh_t != never ]] || break; sleep 1; done
    ! kill -0 $pid 2>/dev/null || kill $pid
  fi
  wait $pid; code=$?
  journalctl -k -p warning -o cat --no-pager --since "$dmesg_mark" | grep -v '\[UFW ' > "$out/host-kernel-warn.txt"
  { echo "variant $v on $(uname -r): SSH after $ssh_t s, QEMU exit $code, $(wc -l < "$out/host-kernel-warn.txt") host kernel warnings"
    tail -3 "$out/qemu.log" | cut -c1-300; } | tee "$out/summary.txt"
  rm -f "$ask"; echo "logs: $out" ;;
*) sed -n '2,11p' "$0"; exit 2 ;;
esac
