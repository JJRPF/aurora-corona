#!/bin/bash
# Build the vmapple QEMU of omacom/omarchy-pkgs#5442 (qemu-vmapple 11.1.50.r1b41f5f5-7), which enables both KVM
# capabilities, in the home folder. Same sources and patches as the package; differences: the system's Rust instead of
# the pinned 1.98.1, QEMU's bundled meson, no Python tooling group, and no "Apple Services" variant. Sources: see tests/kvm-m2/NOTES.md.
#   build-qemu.sh [JOBS]     (default 2)
set -euo pipefail
top=${GH5_QEMU:-$HOME/.local/share/gh5-qemu}; jobs=${1:-2}
low() { nice -n 19 ionice -c 3 "$@"; }
cd "$top/reims"
CARGO_BUILD_JOBS=$jobs CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 RUSTFLAGS="-C target-cpu=apple-m1" \
  low cargo xtask dist --out "$top/reims-dist"
# configure's "tooling" group (qemu.qmp, setuptools, wheel) serves only QEMU's own tests and helper scripts: skip it.
sed -i 's|pythondeps.toml tooling .. exit 1$|pythondeps.toml tooling \|\| echo "tooling group skipped"|' "$top/qemu/configure"
grep -q 'tooling group skipped' "$top/qemu/configure"
mkdir -p "$top/qemu/build"; cd "$top/qemu/build"
PKG_CONFIG_PATH="$top/reims-dist/lib/pkgconfig" low ../configure \
  --target-list=aarch64-softmmu --enable-kvm --enable-pvg --enable-gnutls --enable-vnc \
  --disable-vte --disable-virglrenderer --disable-smartcard --disable-usb-redir --disable-sndio \
  --disable-docs --disable-werror --disable-download --with-pkgversion="gh5 qemu-vmapple r1b41f5f5-7" \
  --extra-ldflags="-Wl,-rpath,$top/reims-dist/lib"
low ninja -j"$jobs"
./qemu-system-aarch64 --version
./qemu-system-aarch64 -M help | grep vmapple
