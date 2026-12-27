#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline verification suite for Reims Platform helpers (Tracks 1 & 3):
#   (a) guest/virtiofs LaunchAgent plist + corona-mount-virtiofs.sh
#   (b) scripts/corona-apfs-disk.sh (sparse raw creation, overwrite guard, info)
#   (c) scripts/corona-idle.sh (disabled, active reset, countdown, stop/pause, config.json)
#   (d) corona apfs-disk --help and corona idle --help fast-path dispatch
# Never starts any VM, never runs sudo, and never modifies ~/.config/corona or ~/.local/opt/reims.
set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
CORONA="$root/scripts/corona"
APFS_DISK="$root/scripts/corona-apfs-disk.sh"
IDLE_SH="$root/scripts/corona-idle.sh"
VFS_PLIST="$root/guest/virtiofs/org.aurora.corona.virtiofs.plist"
VFS_SCRIPT="$root/guest/virtiofs/corona-mount-virtiofs.sh"
VFS_README="$root/guest/virtiofs/README.md"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/corona-reims-platform-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0

check() {
  local name=$1; shift
  if eval "$@"; then
    echo "PASS: $name"
    pass=$((pass + 1))
  else
    echo "FAIL: $name" >&2
    fail=$((fail + 1))
  fi
}

echo "=== 0. Syntax, permissions, SPDX headers, and zero hardcoded user paths ==="
check "bash -n guest/virtiofs/corona-mount-virtiofs.sh" 'bash -n "$VFS_SCRIPT"'
check "bash -n scripts/corona-apfs-disk.sh" 'bash -n "$APFS_DISK"'
check "bash -n scripts/corona-idle.sh" 'bash -n "$IDLE_SH"'
check "bash -n scripts/corona" 'bash -n "$CORONA"'
check "bash -n reims-platform-offline.sh" 'bash -n "$0"'
check "executable bits set on helper scripts" '[ -x "$VFS_SCRIPT" ] && [ -x "$APFS_DISK" ] && [ -x "$IDLE_SH" ]'
check "SPDX headers present on all new files" '
  for f in "$VFS_PLIST" "$VFS_SCRIPT" "$VFS_README" "$APFS_DISK" "$IDLE_SH" "$0"; do
    grep -q "SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later" "$f" || exit 1
  done
'
check "no hardcoded user paths in new files" '
  ! grep -Eq "(/home/[a-zA-Z0-9_-]+|/Users/[a-zA-Z0-9_-]+)" "$VFS_PLIST" "$VFS_SCRIPT" "$VFS_README" "$APFS_DISK" "$IDLE_SH"
'

echo "=== 1. (a) guest/virtiofs LaunchAgent plist + corona-mount-virtiofs.sh ==="
if command -v xmllint >/dev/null 2>&1; then
  check "xmllint validates org.aurora.corona.virtiofs.plist" 'xmllint --noout "$VFS_PLIST"'
fi
check "plistlib validates org.aurora.corona.virtiofs.plist keys" '
python3 - "$VFS_PLIST" <<'\''PY'\''
import plistlib, sys, xml.etree.ElementTree as ET
p = sys.argv[1]
ET.parse(p)
with open(p, "rb") as f:
    d = plistlib.load(f)
assert d.get("Label") == "org.aurora.corona.virtiofs", d
assert d.get("RunAtLoad") is True, d
argv = d.get("ProgramArguments")
assert isinstance(argv, list) and len(argv) >= 1, argv
assert any("corona-mount-virtiofs.sh" in a for a in argv), argv
PY
'
check "guest/virtiofs/README.md documents SIP-on mounting, translate-uid, and sparse APFS fallback" '
  grep -qi "SIP" "$VFS_README" &&
  grep -q "translate-uid" "$VFS_README" &&
  grep -q "apfs-disk" "$VFS_README"
'

# Mock mount and /sbin/mount_virtiofs for offline guest script testing
mkdir -p "$tmp/vfs/bin" "$tmp/vfs/home" "$tmp/vfs/mnt"
cat > "$tmp/vfs/bin/mock-mount" <<'MOCKMNT'
#!/bin/bash
printf 'already-tag on %s/already-tag (virtiofs, local, nodev, nosuid)\n' "$VFS_MNT_ROOT"
MOCKMNT
cat > "$tmp/vfs/bin/mock-mount-virtiofs" <<'MOCKVFS'
#!/bin/bash
tag=$1; mp=$2
echo "mount_virtiofs:$tag:$mp" >> "$VFS_LOG"
if [ "$tag" = "missing-tag" ]; then
  echo "mount_virtiofs: no such virtiofs tag '$tag'" >&2
  exit 71
fi
exit 0
MOCKVFS
chmod +x "$tmp/vfs/bin/mock-mount" "$tmp/vfs/bin/mock-mount-virtiofs"

# Default tag (host-home) when tags file is absent
: > "$tmp/vfs/calls.log"
vfs_def_out=$(
  HOME="$tmp/vfs/home" \
  VFS_MNT_ROOT="$tmp/vfs/mnt" \
  VFS_LOG="$tmp/vfs/calls.log" \
  CORONA_VIRTIOFS_TAGS_FILE="$tmp/vfs/no-such-tags" \
  CORONA_MOUNT_ROOT="$tmp/vfs/mnt" \
  CORONA_MOUNT_CMD="$tmp/vfs/bin/mock-mount" \
  CORONA_MOUNT_VIRTIOFS="$tmp/vfs/bin/mock-mount-virtiofs" \
  "$VFS_SCRIPT" 2>&1
); rc_vfs_def=$?
check "virtiofs script defaults to host-home when tags file missing" '
  [ "$rc_vfs_def" = "0" ] &&
  [ -d "$tmp/vfs/mnt/host-home" ] &&
  grep -qx "mount_virtiofs:host-home:$tmp/vfs/mnt/host-home" "$tmp/vfs/calls.log"
'

# Custom tags: valid tag, already-mounted tag, missing/unattached tag, and invalid tag
cat > "$tmp/vfs/tags" <<'EOF'
# comment line
already-tag
host-projects   # inline comment
../escape-attempt
bad/slash
missing-tag
EOF
: > "$tmp/vfs/calls.log"
vfs_mix_out=$(
  HOME="$tmp/vfs/home" \
  VFS_MNT_ROOT="$tmp/vfs/mnt" \
  VFS_LOG="$tmp/vfs/calls.log" \
  CORONA_VIRTIOFS_TAGS_FILE="$tmp/vfs/tags" \
  CORONA_MOUNT_ROOT="$tmp/vfs/mnt" \
  CORONA_MOUNT_CMD="$tmp/vfs/bin/mock-mount" \
  CORONA_MOUNT_VIRTIOFS="$tmp/vfs/bin/mock-mount-virtiofs" \
  "$VFS_SCRIPT" 2>&1
); rc_vfs_mix=$?
check "virtiofs script exits 0 even when a tag is unattached (non-fatal)" '[ "$rc_vfs_mix" = "0" ]'
check "virtiofs script skips already-mounted tag without calling mount_virtiofs" '
  echo "$vfs_mix_out" | grep -q "already mounted: already-tag" &&
  ! grep -q "mount_virtiofs:already-tag:" "$tmp/vfs/calls.log"
'
check "virtiofs script mounts valid tag host-projects" '
  [ -d "$tmp/vfs/mnt/host-projects" ] &&
  grep -qx "mount_virtiofs:host-projects:$tmp/vfs/mnt/host-projects" "$tmp/vfs/calls.log"
'
check "virtiofs script rejects invalid tags (../escape-attempt, bad/slash)" '
  echo "$vfs_mix_out" | grep -q "skipping invalid tag" &&
  ! grep -q "escape-attempt\|bad/slash" "$tmp/vfs/calls.log"
'
check "virtiofs script logs missing-tag failure cleanly and continues" '
  grep -qx "mount_virtiofs:missing-tag:$tmp/vfs/mnt/missing-tag" "$tmp/vfs/calls.log" &&
  echo "$vfs_mix_out" | grep -q "missing-tag.*continuing"
'

# Dry run creates no mount point and makes no mount calls
: > "$tmp/vfs/calls.log"
vfs_dry_out=$(
  HOME="$tmp/vfs/home" \
  VFS_MNT_ROOT="$tmp/vfs/mnt2" \
  VFS_LOG="$tmp/vfs/calls.log" \
  CORONA_VIRTIOFS_TAGS_FILE="$tmp/vfs/no-such-tags" \
  CORONA_MOUNT_ROOT="$tmp/vfs/mnt2" \
  CORONA_MOUNT_CMD="$tmp/vfs/bin/mock-mount" \
  CORONA_MOUNT_VIRTIOFS="$tmp/vfs/bin/mock-mount-virtiofs" \
  "$VFS_SCRIPT" --dry-run 2>&1
); rc_vfs_dry=$?
check "virtiofs --dry-run creates no dirs and calls no mount binary" '
  [ "$rc_vfs_dry" = "0" ] &&
  [ ! -e "$tmp/vfs/mnt2/host-home" ] &&
  [ ! -s "$tmp/vfs/calls.log" ] &&
  echo "$vfs_dry_out" | grep -q "would mount host-home"
'

echo "=== 2. (b) scripts/corona-apfs-disk.sh ==="
DISK_PATH="$tmp/disks/apps-apfs.raw"
apfs_out=$("$APFS_DISK" create "$DISK_PATH" --size 16M --format raw 2>&1); rc_apfs=$?
check "apfs-disk create sparse raw exits 0" '[ "$rc_apfs" = "0" ] && [ -f "$DISK_PATH" ]'
check "apfs-disk sparse raw has exact virtual size 16 MiB and 0 allocated bytes" '
python3 - "$DISK_PATH" <<'\''PY'\''
import os, sys
st = os.stat(sys.argv[1])
assert st.st_size == 16 * 1024 * 1024, st.st_size
assert st.st_blocks == 0, st.st_blocks
PY
'
check "apfs-disk create prints discard=unmap and diskutil guidance" '
  echo "$apfs_out" | grep -q "discard=unmap" &&
  echo "$apfs_out" | grep -q "diskutil"
'

# Overwrite refusal without --force
printf 'preserve-me' > "$tmp/disks/existing.raw"
refuse_out=$("$APFS_DISK" create "$tmp/disks/existing.raw" --size 8M 2>&1); rc_refuse=$?
check "apfs-disk refuses overwrite without --force and preserves content" '
  [ "$rc_refuse" != "0" ] &&
  echo "$refuse_out" | grep -qi "refusing to overwrite" &&
  [ "$(cat "$tmp/disks/existing.raw")" = "preserve-me" ]
'

# Overwrite succeeds with --force
force_out=$("$APFS_DISK" create "$tmp/disks/existing.raw" --size 8M --force 2>&1); rc_force=$?
check "apfs-disk --force overwrites cleanly with 8 MiB sparse file" '
  [ "$rc_force" = "0" ] &&
  python3 -c "import os,sys; st=os.stat(sys.argv[1]); assert st.st_size == 8*1024*1024 and st.st_blocks == 0" "$tmp/disks/existing.raw"
'

# Validation rejects bad sizes and directories
bad_sz_out=$("$APFS_DISK" create "$tmp/disks/bad.raw" --size 0 2>&1); rc_bad_sz=$?
check "apfs-disk rejects invalid size 0" '[ "$rc_bad_sz" != "0" ] && [ ! -e "$tmp/disks/bad.raw" ]'
bad_dir_out=$("$APFS_DISK" create "$tmp/disks" --size 8M 2>&1); rc_bad_dir=$?
check "apfs-disk rejects existing directory path" '[ "$rc_bad_dir" != "0" ]'

# info subcommand
info_out=$("$APFS_DISK" info "$DISK_PATH" 2>&1); rc_info=$?
check "apfs-disk info reports format, virtual_bytes, allocated_bytes, and sparse_usage" '
  [ "$rc_info" = "0" ] &&
  echo "$info_out" | grep -q "^format: raw$" &&
  echo "$info_out" | grep -q "^virtual_bytes: 16777216" &&
  echo "$info_out" | grep -q "^allocated_bytes: 0" &&
  echo "$info_out" | grep -q "^sparse_usage: 0.00%"
'
miss_info_out=$("$APFS_DISK" info "$tmp/disks/missing.raw" 2>&1); rc_miss_info=$?
check "apfs-disk info fails cleanly on missing file" '[ "$rc_miss_info" != "0" ]'

echo "=== 3. (c) scripts/corona-idle.sh ==="
mkdir -p "$tmp/idle/bin" "$tmp/idle/state"

cat > "$tmp/idle/bin/mock-corona" <<'MOCKCOR'
#!/bin/bash
echo "corona:$*" >> "$IDLE_EVENTS"
if [ "$1" = "status" ] && [ "$2" = "--json" ]; then
  cat "$IDLE_STATUS_FILE"
  exit 0
fi
if [ "$1" = "stop" ]; then
  echo "stopped" >> "$IDLE_ACTIONS"
  exit 0
fi
exit 0
MOCKCOR
cat > "$tmp/idle/bin/mock-reims-with-pause" <<'MOCKRP'
#!/bin/bash
if [ "$1" = "--help" ] || [ "$1" = "help" ]; then
  echo "Commands: start stop pause resume list"
  exit 0
fi
echo "reims:$*" >> "$IDLE_EVENTS"
if [ "$1" = "pause" ]; then
  echo "paused:$2" >> "$IDLE_ACTIONS"
  exit 0
fi
exit 0
MOCKRP
cat > "$tmp/idle/bin/mock-reims-no-pause" <<'MOCKRNP'
#!/bin/bash
if [ "$1" = "--help" ] || [ "$1" = "help" ]; then
  echo "Commands: start stop list"
  exit 0
fi
echo "reims:$*" >> "$IDLE_EVENTS"
exit 2
MOCKRNP
chmod +x "$tmp/idle/bin/mock-corona" "$tmp/idle/bin/mock-reims-with-pause" "$tmp/idle/bin/mock-reims-no-pause"

run_idle() {
  IDLE_EVENTS="$tmp/idle/events.log" \
  IDLE_ACTIONS="$tmp/idle/actions.log" \
  IDLE_STATUS_FILE="$tmp/idle/status.json" \
  CORONA_BIN="$tmp/idle/bin/mock-corona" \
  "$IDLE_SH" --state-dir "$tmp/idle/state" "$@"
}

# (c1) Disabled via --minutes 0 (no status call)
: > "$tmp/idle/events.log"; : > "$tmp/idle/actions.log"
out_dis=$(CORONA_CONFIG_FILE="$tmp/idle/none.json" run_idle --once --minutes 0 2>&1); rc_dis=$?
check "idle --minutes 0 exits 0 and makes zero corona status calls" '[ "$rc_dis" = "0" ] && [ ! -s "$tmp/idle/events.log" ] && echo "$out_dis" | grep -qi "disabled"'

# (c2) Disabled via config.json idle_stop_min=0
printf '{"idle_stop_min": 0}\n' > "$tmp/idle/cfg0.json"
: > "$tmp/idle/events.log"
out_cfg0=$(CORONA_CONFIG_FILE="$tmp/idle/cfg0.json" run_idle --once 2>&1); rc_cfg0=$?
check "idle respects config.json idle_stop_min=0 (disabled)" '[ "$rc_cfg0" = "0" ] && [ ! -s "$tmp/idle/events.log" ]'

# (c3) Stopped VM resets idle-since
echo "1000" > "$tmp/idle/state/idle-since"
printf '{"vm_state":"stopped","vm":null,"mode":"none"}\n' > "$tmp/idle/status.json"
: > "$tmp/idle/actions.log"
CORONA_CONFIG_FILE="$tmp/idle/none.json" CORONA_NOW=5000 run_idle --once --minutes 10 >/dev/null 2>&1
check "idle resets idle-since when VM is stopped" '[ ! -f "$tmp/idle/state/idle-since" ] && [ ! -s "$tmp/idle/actions.log" ]'

# (c4) Active app mode resets idle-since
echo "1000" > "$tmp/idle/state/idle-since"
printf '{"vm_state":"running","vm":"macos-nocopy","mode":"app","app":"Safari"}\n' > "$tmp/idle/status.json"
CORONA_CONFIG_FILE="$tmp/idle/none.json" CORONA_NOW=5000 run_idle --once --minutes 10 >/dev/null 2>&1
check "idle resets idle-since when mode=app" '[ ! -f "$tmp/idle/state/idle-since" ] && [ ! -s "$tmp/idle/actions.log" ]'

# (c5) Active desktop mode resets idle-since
echo "1000" > "$tmp/idle/state/idle-since"
printf '{"vm_state":"running","vm":"macos-nocopy","mode":"desktop","app":null}\n' > "$tmp/idle/status.json"
CORONA_CONFIG_FILE="$tmp/idle/none.json" CORONA_NOW=5000 run_idle --once --minutes 10 >/dev/null 2>&1
check "idle resets idle-since when mode=desktop" '[ ! -f "$tmp/idle/state/idle-since" ] && [ ! -s "$tmp/idle/actions.log" ]'

# (c6) Idle countdown with config.json idle_stop_min=15: start -> mid -> expired triggers corona stop
printf '{"idle_stop_min": 15}\n' > "$tmp/idle/cfg15.json"
printf '{"vm_state":"running","vm":"macos-nocopy","mode":"none","app":null}\n' > "$tmp/idle/status.json"
: > "$tmp/idle/actions.log"
CORONA_CONFIG_FILE="$tmp/idle/cfg15.json" CORONA_NOW=10000 run_idle --once >/dev/null 2>&1
check "idle first tick records idle-since=10000 without stopping" '[ "$(cat "$tmp/idle/state/idle-since" 2>/dev/null)" = "10000" ] && [ ! -s "$tmp/idle/actions.log" ]'

# 899s elapsed (< 15*60 = 900s): must NOT trigger yet
CORONA_CONFIG_FILE="$tmp/idle/cfg15.json" CORONA_NOW=10899 run_idle --once >/dev/null 2>&1
check "idle at 899s/900s does not stop yet" '[ "$(cat "$tmp/idle/state/idle-since" 2>/dev/null)" = "10000" ] && [ ! -s "$tmp/idle/actions.log" ]'

# 900s elapsed (>= 900s): triggers corona stop and clears idle-since
out_stop=$(CORONA_CONFIG_FILE="$tmp/idle/cfg15.json" CORONA_NOW=10900 run_idle --once 2>&1)
check "idle at 900s/900s triggers corona stop and clears idle-since" '
  grep -qx "stopped" "$tmp/idle/actions.log" &&
  [ ! -f "$tmp/idle/state/idle-since" ] &&
  echo "$out_stop" | grep -q "stopping via corona stop"
'

# (c7) --minutes overrides config.json (config=15, --minutes 5 -> expires at 300s)
echo "20000" > "$tmp/idle/state/idle-since"
: > "$tmp/idle/actions.log"
CORONA_CONFIG_FILE="$tmp/idle/cfg15.json" CORONA_NOW=20300 run_idle --once --minutes 5 >/dev/null 2>&1
check "--minutes 5 overrides config.json idle_stop_min=15" 'grep -qx "stopped" "$tmp/idle/actions.log" && [ ! -f "$tmp/idle/state/idle-since" ]'

# (c8) --action pause when reims-ctl supports pause -> calls reims-ctl pause <vm>
echo "30000" > "$tmp/idle/state/idle-since"
: > "$tmp/idle/actions.log"
out_pause=$(CORONA_CONFIG_FILE="$tmp/idle/none.json" REIMS_CTL="$tmp/idle/bin/mock-reims-with-pause" CORONA_NOW=31200 run_idle --once --action pause --minutes 20 2>&1)
check "--action pause uses reims-ctl pause <vm> when supported and clears idle-since" '
  grep -qx "paused:macos-nocopy" "$tmp/idle/actions.log" &&
  ! grep -qx "stopped" "$tmp/idle/actions.log" &&
  [ ! -f "$tmp/idle/state/idle-since" ] &&
  echo "$out_pause" | grep -q "pausing via reims-ctl"
'

# (c9) --action pause when reims-ctl does NOT support pause -> falls back cleanly to corona stop
echo "40000" > "$tmp/idle/state/idle-since"
: > "$tmp/idle/actions.log"
out_fb=$(CORONA_CONFIG_FILE="$tmp/idle/none.json" REIMS_CTL="$tmp/idle/bin/mock-reims-no-pause" CORONA_NOW=41200 run_idle --once --action pause --minutes 20 2>&1)
check "--action pause falls back cleanly to corona stop when reims-ctl pause unsupported" '
  grep -qx "stopped" "$tmp/idle/actions.log" &&
  [ ! -f "$tmp/idle/state/idle-since" ] &&
  echo "$out_fb" | grep -qi "falling back to corona stop"
'

# (c10) --daemon exits cleanly on SIGTERM
: > "$tmp/idle/actions.log"
printf '{"vm_state":"stopped","vm":null,"mode":"none"}\n' > "$tmp/idle/status.json"
IDLE_EVENTS="$tmp/idle/events.log" \
IDLE_ACTIONS="$tmp/idle/actions.log" \
IDLE_STATUS_FILE="$tmp/idle/status.json" \
CORONA_BIN="$tmp/idle/bin/mock-corona" \
CORONA_CONFIG_FILE="$tmp/idle/none.json" \
"$IDLE_SH" --state-dir "$tmp/idle/state" --daemon --interval 5 --minutes 5 >/dev/null 2>&1 &
dpid=$!
sleep 0.3
kill -TERM "$dpid" 2>/dev/null || true
wait "$dpid" 2>/dev/null; rc_daemon=$?
check "--daemon stops cleanly on SIGTERM (rc=0)" '[ "$rc_daemon" = "0" ]'

echo "=== 4. (d) Fast-path dispatch in scripts/corona (apfs-disk, idle) ==="
out_apfs_help=$("$CORONA" apfs-disk --help 2>&1); rc_apfs_help=$?
check "corona apfs-disk --help exits 0 and prints usage" '[ "$rc_apfs_help" = "0" ] && echo "$out_apfs_help" | grep -q "corona apfs-disk create"'

out_idle_help=$("$CORONA" idle --help 2>&1); rc_idle_help=$?
check "corona idle --help exits 0 and prints usage" '[ "$rc_idle_help" = "0" ] && echo "$out_idle_help" | grep -q -- "--action stop|pause"'

out_main_help=$("$CORONA" --help 2>&1)
check "corona --help advertises apfs-disk and idle" 'echo "$out_main_help" | grep -q "apfs-disk" && echo "$out_main_help" | grep -q "idle"'

mkdir -p "$tmp/symbin"
ln -s "$CORONA" "$tmp/symbin/corona"
out_sym_apfs=$("$tmp/symbin/corona" apfs-disk --help 2>&1); rc_sym_apfs=$?
out_sym_idle=$("$tmp/symbin/corona" idle --help 2>&1); rc_sym_idle=$?
check "symlinked corona apfs-disk --help and corona idle --help work" '[ "$rc_sym_apfs" = "0" ] && [ "$rc_sym_idle" = "0" ]'

echo ""
echo "SUMMARY: $pass passed, $fail failed"
[ "$fail" = 0 ]
