#!/bin/bash
# Build the test kernel: aurora-silicon/linux at the source of the installed 7.3.0-1-92, plus the ten commits of
# omacom/linux-aurora#649 (which contains #647), with the installed kernel's own configuration.
# The release ends in -gh5, not -ARCH: the Stage 2 updater looks for device trees in /usr/lib/modules/*-ARCH only.
#   build-kernel.sh [JOBS]     (default 6)
set -euo pipefail
top=${GH5_KERNEL:-$HOME/.local/share/gh5-kernel}; jobs=${1:-6}
base=${GH5_BASE_CONFIG:-/usr/lib/modules/7.3.0-1-92-ARCH/config}
cd "$top/linux"; out=$top/build; mkdir -p "$out"
export ARCH=arm64 KBUILD_BUILD_HOST=gh5 KBUILD_BUILD_USER=gh5 AURORA_BINDGEN_REAL=/usr/bin/bindgen
mk() { nice -n 19 ionice -c 3 make LLVM=1 LIBCLANG_PATH=/usr/lib RUSTFMT=/usr/bin/rustfmt \
       BINDGEN="$top/recipe/bindgen-kernel.py" LOCALVERSION= O="$out" "$@"; }
printf '%s\n' '-1-92' > localversion.10-pkgrel
cp "$base" "$out/.config"
scripts/config --file "$out/.config" --set-str LOCALVERSION -gh5 --disable LOCALVERSION_AUTO
mk olddefconfig
echo "== configuration changes against $base"; diff "$base" "$out/.config" || true
mk rustavailable
mk -j"$jobs" prepare
mk -s kernelrelease | tee "$out/version"
[[ $(<"$out/version") == 7.3.0-1-92-gh5 ]]
mk -j"$jobs" Image modules
mk headers
echo "== done: $(<"$out/version") at $(git rev-parse HEAD)"
