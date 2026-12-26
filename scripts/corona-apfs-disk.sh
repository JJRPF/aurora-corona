#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# corona-apfs-disk.sh: create or inspect a thin sparse secondary disk image on Linux
# for case-insensitive / xattr-heavy macOS apps (Xcode DerivedData, Photos, etc.).
# Never runs sudo and never touches any running VM.
set -u

say() {
  printf 'corona-apfs-disk: %s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
usage:
  corona apfs-disk create <path> [--size 64G] [--format raw|qcow2] [--force]
  corona apfs-disk info <path>
  corona apfs-disk --help

Creates or inspects a thin sparse disk image for attaching to a macOS VM as a
secondary APFS volume (case-insensitive, full xattr/clonefile/F_FULLFSYNC support).
EOF
}

validate_size() {
  local raw=$1
  if [[ ! "$raw" =~ ^[1-9][0-9]*[KkMmGgTtPp]?$ ]]; then
    say "invalid size '$raw' (expected positive integer with optional K/M/G/T/P suffix, e.g. 64G)"
    return 1
  fi
  return 0
}

validate_path() {
  local p=$1
  if [ -z "$p" ]; then
    say "path must not be empty"
    return 1
  fi
  case "$p" in
    */) say "path must be a file path, not a directory: '$p'"; return 1 ;;
    *$'\n'*|*$'\r'*) say "path contains invalid control characters"; return 1 ;;
  esac
  if [ -d "$p" ]; then
    say "path is an existing directory: '$p'"
    return 1
  fi
  if [ -b "$p" ] || [ -c "$p" ]; then
    say "refusing to operate on device node: '$p'"
    return 1
  fi
  return 0
}

print_disk_info() {
  local p=$1
  python3 - "$p" <<'PY'
import os, shutil, subprocess, sys

path = sys.argv[1]
st = os.stat(path)
virtual_bytes = st.st_size
alloc_bytes = st.st_blocks * 512

with open(path, "rb") as f:
    magic = f.read(4)

fmt = "qcow2" if magic == b"QFI\xfb" else "raw"

def human(n: int) -> str:
    units = ("B", "KiB", "MiB", "GiB", "TiB")
    val = float(n)
    for u in units:
        if val < 1024.0 or u == units[-1]:
            return f"{int(val)} {u}" if u == "B" else f"{val:.2f} {u}"
        val /= 1024.0
    return f"{n} B"

if fmt == "qcow2" and shutil.which("qemu-img"):
    try:
        import json
        out = subprocess.check_output(
            ["qemu-img", "info", "--output=json", path],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        info = json.loads(out)
        if isinstance(info.get("virtual-size"), int):
            virtual_bytes = info["virtual-size"]
        if isinstance(info.get("actual-size"), int):
            alloc_bytes = info["actual-size"]
    except Exception:
        pass

print(f"path: {path}")
print(f"format: {fmt}")
print(f"virtual_bytes: {virtual_bytes} ({human(virtual_bytes)})")
print(f"allocated_bytes: {alloc_bytes} ({human(alloc_bytes)})")
if virtual_bytes > 0:
    pct = (alloc_bytes * 100.0) / virtual_bytes
    print(f"sparse_usage: {pct:.2f}%")
PY
}

cmd_create() {
  local target="" size="64G" fmt="raw" force=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --size)
        shift
        [ $# -gt 0 ] || { say "missing argument for --size"; exit 2; }
        size=$1
        ;;
      --size=*)
        size=${1#--size=}
        ;;
      --format)
        shift
        [ $# -gt 0 ] || { say "missing argument for --format"; exit 2; }
        fmt=$1
        ;;
      --format=*)
        fmt=${1#--format=}
        ;;
      --force)
        force=1
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      -*)
        say "unknown option for create: $1"
        exit 2
        ;;
      *)
        if [ -n "$target" ]; then
          say "unexpected extra argument: $1"
          exit 2
        fi
        target=$1
        ;;
    esac
    shift
  done

  [ -n "$target" ] || { say "missing required <path> argument"; usage >&2; exit 2; }
  validate_path "$target" || exit 2
  validate_size "$size" || exit 2
  size=${size^^}

  case "$fmt" in
    raw|qcow2) ;;
    *) say "invalid format '$fmt' (must be raw or qcow2)"; exit 2 ;;
  esac

  if [ -e "$target" ] || [ -L "$target" ]; then
    if [ "$force" != 1 ]; then
      say "refusing to overwrite existing file '$target' (pass --force to overwrite)"
      exit 1
    fi
    rm -f "$target" || { say "could not remove existing file '$target'"; exit 1; }
  fi

  local parent
  parent=$(dirname "$target")
  mkdir -p "$parent" || { say "could not create parent directory '$parent'"; exit 1; }

  if [ "$fmt" = "raw" ]; then
    command -v truncate >/dev/null 2>&1 || { say "truncate command not found"; exit 1; }
    truncate -s "$size" "$target" || { say "truncate failed for '$target'"; exit 1; }
  else
    command -v qemu-img >/dev/null 2>&1 || { say "qemu-img not found (install qemu-img or use --format raw)"; exit 1; }
    qemu-img create -f qcow2 "$target" "$size" >/dev/null || { say "qemu-img create failed for '$target'"; exit 1; }
  fi

  print_disk_info "$target"
  cat <<EOF

Next steps (no VM was modified):
  1. Attach the sparse disk to QEMU / Reims with TRIM enabled (discard=unmap,detect-zeroes=unmap):
     -drive id=apfs0,file=$target,format=$fmt,if=none,discard=unmap,detect-zeroes=unmap
     -device vmapple-virtio-blk-pci,drive=apfs0

  2. Inside macOS, identify the new unformatted disk and initialize a case-insensitive APFS volume:
     diskutil list
     diskutil eraseDisk APFS CoronaApps /dev/diskX
     # Or into an existing GPT partition: diskutil apfs create /dev/diskXs2 CoronaApps
EOF
}

cmd_info() {
  local target=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      -*) say "unknown option for info: $1"; exit 2 ;;
      *)
        if [ -n "$target" ]; then
          say "unexpected extra argument: $1"
          exit 2
        fi
        target=$1
        ;;
    esac
    shift
  done

  [ -n "$target" ] || { say "missing required <path> argument"; usage >&2; exit 2; }
  validate_path "$target" || exit 2
  [ -f "$target" ] || { say "file not found: '$target'"; exit 1; }
  print_disk_info "$target"
}

case "${1:-}" in
  create) shift; cmd_create "$@" ;;
  info) shift; cmd_info "$@" ;;
  -h|--help|help) usage; exit 0 ;;
  "") usage >&2; exit 2 ;;
  *) say "unknown subcommand: $1"; usage >&2; exit 2 ;;
esac
