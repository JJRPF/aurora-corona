#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# corona-mount-virtiofs.sh: macOS guest helper that mounts configured VirtIOFS
# shares under $HOME/Linux/<tag> using Apple's built-in /sbin/mount_virtiofs
# (SIP stays enabled; zero third-party kexts required).
set -u

TAGS_FILE="${CORONA_VIRTIOFS_TAGS_FILE:-$HOME/.corona/virtiofs-tags}"
MOUNT_ROOT="${CORONA_MOUNT_ROOT:-$HOME/Linux}"
MOUNT_VIRTIOFS="${CORONA_MOUNT_VIRTIOFS:-/sbin/mount_virtiofs}"
MOUNT_CMD="${CORONA_MOUNT_CMD:-mount}"
DRY_RUN=0

say() {
  printf 'corona-virtiofs: %s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
usage: corona-mount-virtiofs.sh [--tags-file PATH] [--mount-root DIR] [--dry-run] [-h|--help]

Reads VirtIOFS share tags from ~/.corona/virtiofs-tags (one per line, defaults to
'host-home'), creates $HOME/Linux/<tag>, skips tags already mounted, and mounts
each tag with /sbin/mount_virtiofs. Unattached tags are logged and skipped without
failing the LaunchAgent.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --tags-file)
      shift
      [ $# -gt 0 ] || { say "missing argument for --tags-file"; exit 2; }
      TAGS_FILE=$1
      ;;
    --mount-root)
      shift
      [ $# -gt 0 ] || { say "missing argument for --mount-root"; exit 2; }
      MOUNT_ROOT=$1
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      say "unknown option: $1"
      usage >&2
      exit 2
      ;;
  esac
  shift
done

valid_tag() {
  local t=$1
  [ -n "$t" ] || return 1
  [ "${#t}" -le 36 ] || return 1
  case "$t" in
    .|..|*/*|*' '*) return 1 ;;
  esac
  case "$t" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

is_mounted() {
  local mp=$1 line
  while IFS= read -r line; do
    case "$line" in
      *" on ${mp} ("*|*" on ${mp} "*|*" on ${mp}")
        return 0
        ;;
    esac
  done < <("$MOUNT_CMD" 2>/dev/null || true)
  return 1
}

tags=()
if [ -f "$TAGS_FILE" ] && [ -r "$TAGS_FILE" ]; then
  while IFS= read -r raw || [ -n "$raw" ]; do
    # Strip comments and leading/trailing whitespace
    raw=${raw%%#*}
    raw=$(printf '%s' "$raw" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    [ -n "$raw" ] || continue
    if valid_tag "$raw"; then
      tags+=("$raw")
    else
      say "skipping invalid tag: '$raw'"
    fi
  done < "$TAGS_FILE"
fi

if [ "${#tags[@]}" -eq 0 ]; then
  tags=(host-home)
fi

if [ "$DRY_RUN" = 0 ] && [ ! -x "$MOUNT_VIRTIOFS" ]; then
  say "$MOUNT_VIRTIOFS not found or not executable; skipping virtiofs mounts"
  exit 0
fi

for tag in "${tags[@]}"; do
  mp="$MOUNT_ROOT/$tag"
  if is_mounted "$mp"; then
    say "already mounted: $tag at $mp"
    continue
  fi
  if [ "$DRY_RUN" = 1 ]; then
    printf 'would mount %s at %s via %s\n' "$tag" "$mp" "$MOUNT_VIRTIOFS"
    continue
  fi
  if ! mkdir -p "$mp" 2>/dev/null; then
    say "warning: could not create mount point $mp for tag '$tag'; skipping"
    continue
  fi
  err=$("$MOUNT_VIRTIOFS" "$tag" "$mp" 2>&1)
  rc=$?
  if [ "$rc" = 0 ]; then
    say "mounted: $tag at $mp"
  else
    err_one=$(printf '%s' "$err" | tr '\n' ' ' | sed 's/  */ /g; s/^ *//; s/ *$//')
    say "note: tag '$tag' not attached or mount failed (exit $rc${err_one:+: $err_one}); continuing"
  fi
done

exit 0
