#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Builds a guest binary on Linux with no Apple SDK, no Xcode and no Command Line Tools:
#   clang (arm64-apple-macos, freestanding, our own declarations) + ld64.lld + our own stub of libSystem.
# usage: build.sh NAME   (agent/NAME.c -> agent/out/NAME); the binary carries lld's ad-hoc code signature.
set -eu; here=$(cd "$(dirname "$0")" && pwd); n=${1:-hello}; mkdir -p "$here/out"
cflags="--target=arm64-apple-macos14 -nostdlibinc -ffreestanding -fno-stack-protector -O2 -Wall"
clang $cflags -c "$here/$n.c" -o "$here/out/$n.o"
objs="$here/out/$n.o"
if [ "$n" = "winstream" ]; then
	clang $cflags -Wextra -Werror -I"$here/../agent-app" -c "$here/../agent-app/packer.c" -o "$here/out/packer.o"
	objs="$objs $here/out/packer.o"
fi
ld64.lld -arch arm64 -platform_version macos 14.0 14.0 -o "$here/out/$n" $objs "$here/libSystem.tbd" -lSystem -L"$here"
llvm-otool -l "$here/out/$n" | grep -q LC_CODE_SIGNATURE && echo "built $here/out/$n (ad-hoc signed by the linker)"
