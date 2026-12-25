#!/usr/bin/env bash
# Builds the changed Reims (branch nocopy-plane) beside the installed release. Own dirs only; never touches reims-ctl's.
set -euo pipefail; mkdir -p $HOME/.local/share/corona-reims-fps-out
ROOT=$HOME/.local/share/corona-reims-fps; OUT=$HOME/.local/share/corona-reims-fps-out; C=$HOME/.cache/corona-reims-fps
export RUSTUP_HOME=$HOME/.local/share/corona-rust/rustup CARGO_HOME=$HOME/.local/share/corona-rust/cargo
export PATH=$CARGO_HOME/bin:$PATH RUSTUP_TOOLCHAIN=nightly-2026-11-03 CARGO_BUILD_JOBS=6 CARGO_TARGET_DIR=$C/target MAKEFLAGS=-j6
TARGET=$CARGO_TARGET_DIR; DIST=$TARGET/dist-vulkan; PC=$DIST/lib/pkgconfig; BUILD=$C/qemu-build; STAGE=$C/qemu-stage; PREFIX=/reims-ctl-qemu
echo "== dist $(date +%T)"; (cd $ROOT && cargo xtask dist --platform vulkan -j6 2>&1 || cargo xtask dist --platform vulkan)
[[ -f $PC/reims-vgpu.pc ]]
echo "== configure $(date +%T)"; mkdir -p $BUILD; cd $BUILD
PKG_CONFIG_PATH=$PC $ROOT/vendor/qemu/configure --prefix=$PREFIX --target-list=aarch64-softmmu --enable-kvm --disable-sdl --disable-gtk --enable-slirp --enable-libusb --enable-gnutls --enable-zstd --disable-vnc-jpeg --enable-reims-vgpu --disable-docs --disable-tests --disable-werror --disable-containers --container-command=no
echo "== ninja $(date +%T)"; ninja -C $BUILD -j6
rm -rf $STAGE; DESTDIR=$STAGE ninja -C $BUILD install >/dev/null; cp $DIST/bin/reims-vgpu-compile $STAGE$PREFIX/bin/
$STAGE$PREFIX/bin/qemu-system-aarch64 -device help 2>/dev/null | grep -q '"reims-graphics-pci"'
ID=$(date +%Y%m%d-%H%M%S)-fps-$(git -C $ROOT rev-parse --short HEAD); mkdir -p $OUT/qemu; mv $STAGE$PREFIX $OUT/qemu/$ID; echo "== done $ID $(date +%T)"; echo "$OUT/qemu/$ID/bin/qemu-system-aarch64" > $OUT/qemu-path.txt
