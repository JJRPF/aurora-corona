#!/bin/bash
# aurora-corona, macOS side: make the hosted macOS system disk for xnulinux (its step 3) on an Apple Silicon Mac booted
# into macOS 27. NOT TESTED on a Mac yet: read it, run it with --check first.
#
#   curl -fsSL https://jjrpf.com/d/macos.sh -o macos.sh && bash macos.sh --check
#   bash macos.sh [--yes] [--check] [--out DIR] [--vm NAME]
#
# What it does, in order (each download, install or sudo step asks first; --yes answers yes; --check only lists them):
#   1. checks this is an arm64 Mac on macOS with enough free disk (about 100 GB: the IPSW, the VM disk and a clone)
#   2. needs git, python3 and tart (https://github.com/cirruslabs/tart); installs tart with Homebrew if missing
#   3. clones xnulinux at the revision the Linux side built (e5dd545...) into ~/xnulinux-src
#   4. installs the macOS VM with Apple's installer, from the IPSW URL pinned in xnulinux's scripts/apple-kc/macos.json
#      (macOS 27.3, 26C62: the kernelcache the Linux side linked is from that build, so not "latest"). tart downloads the
#      IPSW (several GB) and installs it; the VM is never booted
#   5. runs xnulinux's scripts/mk-macvm-disk.sh with OUT_DIR=<out>: mac.img, mac.conf and trustcache.bin, from your own
#      macOS install. It uses sudo (needs your password once) and cp -c (APFS clone)
#   6. prints the three files with their sha256
# Then copy <out>/mac.img, mac.conf and trustcache.bin to the Aurora machine's guest directory. Keep them out of every
# repository: they are Apple's. Your own Mac and your own macOS only.
set -euo pipefail

XNULINUX_REV=e5dd545f0ff7456d614d237709841d855dbf0a63
SRC=$HOME/xnulinux-src; OUT=$HOME/xnumac-out; VM=xnumac; YES=0; CHECK=0
while [ $# -gt 0 ]; do
  case $1 in
    --yes|-y) YES=1;; --check) CHECK=1;; --out) OUT=$2; shift;; --vm) VM=$2; shift;;
    -h|--help) sed -n 2,22p "$0"; exit 0;;
    *) echo "unknown argument: $1" >&2; exit 2;;
  esac; shift
done

say() { printf '\n== %s\n' "$*"; }
ask() { # true when the step may run
  if [ $CHECK = 1 ]; then echo "[check] would: $1"; return 1; fi
  [ $YES = 1 ] && return 0
  printf '%s [y/N] ' "$1"; read -r a </dev/tty; [ "$a" = y ] || [ "$a" = Y ]
}

say "check"
[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || { echo "needs an Apple Silicon Mac running macOS" >&2; exit 1; }
echo "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
FREE_GB=$(df -g "$HOME" | awk 'NR==2 {print $4}')
echo "free disk under \$HOME: ${FREE_GB} GB"
[ "$FREE_GB" -ge 100 ] || echo "warning: under 100 GB free; the IPSW, the VM disk and its clone may not fit"
[ ! -e "$OUT" ] || { echo "$OUT already exists: mk-macvm-disk.sh refuses an existing output directory; pass --out or remove it" >&2; exit 1; }
for t in git python3; do command -v $t >/dev/null || { echo "$t is missing: run 'xcode-select --install', then try again" >&2; exit 1; }; done

say "tart"
if ! command -v tart >/dev/null; then
  command -v brew >/dev/null || { echo "tart is missing and Homebrew is not installed: install tart yourself (https://github.com/cirruslabs/tart)" >&2; exit 1; }
  if ask "brew install cirruslabs/cli/tart"; then brew install cirruslabs/cli/tart; fi
else echo "tart $(tart --version)"; fi

say "xnulinux source at the pinned revision"
if [ ! -d "$SRC/.git" ]; then
  if ask "git clone https://github.com/AFK-surf/xnulinux into $SRC"; then git clone -q https://github.com/AFK-surf/xnulinux "$SRC"; fi
fi
if [ -d "$SRC/.git" ]; then git -C "$SRC" checkout -q "$XNULINUX_REV"; echo "xnulinux at $(git -C "$SRC" rev-parse --short HEAD)"; fi
[ -f "$SRC/scripts/apple-kc/macos.json" ] || { [ $CHECK = 1 ] && { echo "[check] (rest needs the clone)"; exit 0; }; echo "no clone at $SRC" >&2; exit 1; }
IPSW=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["ipsw"])' "$SRC/scripts/apple-kc/macos.json")
BUILD=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["version"],d["build"])' "$SRC/scripts/apple-kc/macos.json")
echo "macOS to install in the VM: $BUILD from $IPSW"

say "macOS VM ($VM)"
if tart list 2>/dev/null | awk '{print $2}' | grep -qx "$VM"; then echo "VM $VM exists (kept; delete it with 'tart delete $VM' to reinstall)"
else
  ask "tart create $VM --from-ipsw <that URL>: downloads Apple's IPSW (several GB) and installs macOS $BUILD into a VM (it is not booted)" \
    && tart create "$VM" --from-ipsw "$IPSW"
fi

say "system disk (mk-macvm-disk.sh)"
if ask "sudo (password once) then: OUT_DIR=$OUT bash scripts/mk-macvm-disk.sh with SRC=\$HOME/.tart/vms/$VM/disk.img"; then
  sudo -v
  ( while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &
  KEEP=$!; trap 'kill $KEEP 2>/dev/null || true' EXIT
  ( cd "$SRC" && SRC="$HOME/.tart/vms/$VM/disk.img" OUT_DIR="$OUT" bash scripts/mk-macvm-disk.sh )
  say "done"
  ( cd "$OUT" && ls -l mac.img mac.conf trustcache.bin && shasum -a 256 mac.img mac.conf trustcache.bin )
  cat <<EOM

Copy those three files to the Aurora machine, into the guest's work directory (for example ~/vm/gh2), keep them out of
every repository, boot back into Aurora, and tell the agent. They hold Apple's code and your install's identifiers.
EOM
fi
