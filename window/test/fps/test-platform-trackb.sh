#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# test-platform-trackb.sh: Self-contained live VM smoke harness for Reims Track B Platform features:
#   (a) virtiofs share round-trip (host write -> guest mount_virtiofs read -> guest write + xattr -> host verify, SIP on)
#   (b) virtio-balloon-pci attachment in macOS 27 (ioreg check) + balloon QMP stats + host RSS measurement
#   (c) reims-ctl pause -> ~0% host CPU -> reims-ctl resume -> live frame recovery across 3 cycles with 0 Vulkan errors
#
# Safety guarantees:
#   - Uses ONLY the Track B platform-out binaries (~/.local/share/corona-reims-platform-out/{qemu-path.txt,reims-ctl-path.txt}).
#   - Refuses to run any binary under ~/.local/opt/reims or other track build trees.
#   - NEVER modifies ~/.local/opt/reims.
#   - Touches ONLY the hidden headless test screen (window/test/nocopy-hl.sh HEADLESS-1) and its own output directory.
#   - Backs up the VM's vm.toml before any `reims-ctl set` and always restores it on exit/interrupt.
#   - Never prints passwords or secrets.
#
# Usage:
#   test-platform-trackb.sh [OPTIONS] [OUTDIR]
#     --vm NAME            VM name to test (default: macos-nocopy)
#     --ssh-port PORT      Guest SSH forward port (default: 2223)
#     --cycles N           Pause/resume cycles to verify (default: 3)
#     --skip-virtiofs      Skip check (a) when host virtiofsd is not installed yet
#     --dry-run            Verify binaries, flags, and preflight checks without starting a VM or modifying vm.toml
#     --self-test          Run offline unit tests for all harness helpers in a temp dir (never starts a VM)
#     -h, --help           Show this help
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
PLATFORM_OUT=${PLATFORM_OUT:-$HOME/.local/share/corona-reims-platform-out}
QEMU_PATH_FILE=${QEMU_PATH_FILE:-$PLATFORM_OUT/qemu-path.txt}
REIMS_CTL_PATH_FILE=${REIMS_CTL_PATH_FILE:-$PLATFORM_OUT/reims-ctl-path.txt}

VM=${TRACKB_VM:-macos-nocopy}
SSH_PORT=${TRACKB_SSH_PORT:-2223}
CYCLES=${TRACKB_CYCLES:-3}
SKIP_VIRTIOFS=0
DRY_RUN=0
SELF_TEST=0
OUT=""
PAUSE_MAX_CPU_PCT=${PAUSE_MAX_CPU_PCT:-2.0}
CORONA_MIN_MB=${CORONA_MIN_MB:-9000}
HTTP_PORT=${TRACKB_HTTP_PORT:-8099}
SHARE_TAG=${TRACKB_SHARE_TAG:-trackb-test}
VIRTIOFSD_LOG=${TRACKB_VIRTIOFSD_LOG:-debug}
XATTR_KEY="com.aurora.corona.trackb"
XATTR_VAL="ok-sip-on"

usage() {
    sed -n '3,24p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --vm) shift; VM=${1:?missing --vm value} ;;
        --ssh-port) shift; SSH_PORT=${1:?missing --ssh-port value} ;;
        --cycles) shift; CYCLES=${1:?missing --cycles value} ;;
        --skip-virtiofs) SKIP_VIRTIOFS=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --self-test) SELF_TEST=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "test-platform-trackb: unknown option: $1" >&2; exit 2 ;;
        *)
            if [ -n "$OUT" ]; then
                echo "test-platform-trackb: unexpected extra argument: $1" >&2
                exit 2
            fi
            OUT=$1
            ;;
    esac
    shift
done

say() { echo "[$(date +%T)] $*"; }
die() { say "FAIL: $*"; exit 1; }

# ---------------------------------------------------------------------------
# Pure helper functions (also exercised by --self-test offline)
# ---------------------------------------------------------------------------

# Ensure a binary path is executable and NOT inside ~/.local/opt/reims or other track dirs.
guard_platform_binary() {
    local label=$1 path=$2
    [ -n "$path" ] || { echo "$label path is empty" >&2; return 1; }
    [ -x "$path" ] || { echo "$label is not executable: $path" >&2; return 1; }
    local real
    real=$(readlink -f "$path" 2>/dev/null || printf '%s' "$path")
    case "$real" in
        "$HOME/.local/opt/reims"/*|"$HOME/.local/share/corona-reims-fps"*|"$HOME/.local/share/corona-m2v-fps"*)
            echo "refusing non-platform $label binary: $real" >&2
            return 1
            ;;
    esac
    return 0
}

find_virtiofsd() {
    if [ -n "${REIMS_VIRTIOFSD:-}" ]; then
        [ -x "$REIMS_VIRTIOFSD" ] && { printf '%s\n' "$REIMS_VIRTIOFSD"; return 0; }
        return 1
    fi
    local cand
    for cand in /usr/lib/virtiofsd /usr/libexec/virtiofsd; do
        [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
    done
    command -v virtiofsd 2>/dev/null || return 1
}

# Compute process CPU percentage from two /proc/<pid>/stat snapshots and elapsed wall seconds.
# Args: stat1 stat2 elapsed_secs clk_tck
compute_cpu_pct() {
    python3 - "$1" "$2" "$3" "${4:-100}" <<'PY'
import sys
def ticks(line: str) -> int:
    # Handle comm field containing spaces or ')' by splitting after the last ')'
    after = line.rsplit(")", 1)[1].split()
    # after[0] is field 3 (state); utime is field 14 (index 11), stime is field 15 (index 12)
    return int(after[11]) + int(after[12])
t1 = ticks(sys.argv[1])
t2 = ticks(sys.argv[2])
elapsed = float(sys.argv[3])
hz = float(sys.argv[4])
if elapsed <= 0 or hz <= 0:
    print("999.00")
else:
    pct = max(0.0, (t2 - t1) / hz / elapsed * 100.0)
    print(f"{pct:.2f}")
PY
}

# Parse /proc/<pid>/status (and optional smaps_rollup) into key=value kB metrics.
parse_proc_mem_kb() {
    python3 - "$1" "${2:-}" <<'PY'
import sys, pathlib
def read_kv(path):
    out = {}
    p = pathlib.Path(path)
    if not p.is_file():
        return out
    for line in p.read_text(errors="replace").splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        parts = v.strip().split()
        if parts and parts[0].isdigit():
            out[k.strip()] = int(parts[0])
    return out
st = read_kv(sys.argv[1])
sm = read_kv(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] else {}
rss = st.get("VmRSS", 0)
anon = st.get("RssAnon", 0)
file_kb = st.get("RssFile", 0)
shmem = st.get("RssShmem", 0)
pss = sm.get("Pss", 0)
swap_pss = sm.get("SwapPss", 0)
print(f"rss_kb={rss} pss_kb={pss} anon_kb={anon} file_kb={file_kb} shmem_kb={shmem} swap_pss_kb={swap_pss}")
PY
}

# Scan a QEMU / reims-vgpu log slice for Vulkan or fatal vGPU errors.
# Prints matching lines and exits 0 iff zero errors found, 1 otherwise.
scan_vulkan_log_errors() {
    local logfile=$1 offset=${2:-0}
    python3 - "$logfile" "$offset" <<'PY'
import re, sys
path, off = sys.argv[1], int(sys.argv[2])
with open(path, "rb") as f:
    f.seek(off)
    data = f.read().decode("utf-8", errors="replace")
pat = re.compile(
    r"(VK_ERROR_[A-Z0-9_]+|validation error|VUID-[A-Za-z0-9_-]+|pause quiesce failed|"
    r"device lost|panicked at|SIGSEGV|SIGABRT|\bfatal\b)",
    re.IGNORECASE,
)
hits = [line for line in data.splitlines() if pat.search(line)]
for h in hits[:20]:
    print(h)
sys.exit(1 if hits else 0)
PY
}

# Verify two P6 PPM frames are non-black and differ from each other (live frame recovery).
verify_live_ppm_pair() {
    python3 - "$1" "$2" <<'PY'
import sys
def load_ppm(path):
    raw = open(path, "rb").read()
    if not raw.startswith(b"P6"):
        raise ValueError(f"{path}: not a P6 PPM")
    # Parse header tokens skipping comments
    i = 2
    tokens = []
    n = len(raw)
    while len(tokens) < 3 and i < n:
        while i < n and raw[i] in b" \t\r\n":
            i += 1
        if i < n and raw[i:i+1] == b"#":
            while i < n and raw[i:i+1] != b"\n":
                i += 1
            continue
        j = i
        while j < n and raw[j] not in b" \t\r\n":
            j += 1
        tokens.append(raw[i:j])
        i = j
    while i < n and raw[i] in b" \t\r\n":
        i += 1
    w, h, maxv = int(tokens[0]), int(tokens[1]), int(tokens[2])
    px = raw[i:i + w * h * 3]
    if len(px) < w * h * 3:
        raise ValueError(f"{path}: truncated pixel data")
    return w, h, px

w1, h1, p1 = load_ppm(sys.argv[1])
w2, h2, p2 = load_ppm(sys.argv[2])
if (w1, h1) != (w2, h2):
    print(f"size changed: {w1}x{h1} -> {w2}x{h2}")
    sys.exit(0)
stride = max(1, (w1 * h1) // 4000)
non_black1 = non_black2 = diff = sampled = 0
for idx in range(0, w1 * h1, stride):
    o = idx * 3
    c1 = p1[o:o+3]
    c2 = p2[o:o+3]
    sampled += 1
    if c1[0] > 8 or c1[1] > 8 or c1[2] > 8:
        non_black1 += 1
    if c2[0] > 8 or c2[1] > 8 or c2[2] > 8:
        non_black2 += 1
    if c1 != c2:
        diff += 1
nb1 = non_black1 / max(1, sampled)
nb2 = non_black2 / max(1, sampled)
df = diff / max(1, sampled)
print(f"sampled={sampled} non_black=({nb1:.2%},{nb2:.2%}) diff={df:.2%}")
if nb1 < 0.05 or nb2 < 0.05:
    print("frame appears black")
    sys.exit(2)
if diff == 0:
    print("frames are identical (no motion detected)")
    sys.exit(1)
sys.exit(0)
PY
}

# Verify a host file's content and xattr written by macOS guest over virtiofs.
verify_host_xattr() {
    python3 - "$1" "$2" "$3" <<'PY'
import os, sys
path, key, want = sys.argv[1], sys.argv[2], sys.argv[3].encode()
attrs = os.listxattr(path)
candidates = [f"user.virtiofs.{key}", f"user.{key}", key]
found = None
for c in candidates:
    if c in attrs:
        val = os.getxattr(path, c)
        found = (c, val)
        break
if not found:
    # Also check suffix match in case virtiofsd mapped a prefix
    for a in attrs:
        if a.endswith(key):
            found = (a, os.getxattr(path, a))
            break
if not found:
    print(f"missing xattr {key} (present: {attrs})")
    sys.exit(1)
name, val = found
if val != want:
    print(f"xattr {name} mismatch: got {val!r}, want {want!r}")
    sys.exit(1)
print(f"xattr_ok {name}={val.decode(errors='replace')}")
PY
}

# Atomic backup and restore of a VM's vm.toml.
backup_vm_toml() {
    local vm_toml=$1 backup=$2
    [ -f "$vm_toml" ] || return 1
    cp -p "$vm_toml" "$backup"
    [ -s "$backup" ] || return 1
}

restore_vm_toml() {
    local backup=$1 vm_toml=$2
    [ -s "$backup" ] || return 0
    cp -p "$backup" "${vm_toml}.trackb-restore"
    mv -f "${vm_toml}.trackb-restore" "$vm_toml"
}

# Emit the POSIX /bin/sh guest probe script executed inside macOS launchd's
# Aqua session (gui/<uid>) so mount_virtiofs, read, write, xattr, and umount
# run outside sshd-keygen-wrapper's TCC boundary.
emit_guest_vfs_probe_script() {
    local share_tag=$1 guest_payload=$2 xattr_key=$3 xattr_val=$4
    cat <<'PROBE_HEAD'
#!/bin/sh
set +e
MNT=/tmp/trackb-vfs-mnt
PROBE_RC=/tmp/trackb-vfs-probe.rc
MOUNTED=0
FINAL_RC=1
PROBE_HEAD
    printf "SHARE_TAG='%s'\n" "${share_tag//\'/\'\\\'\'}"
    printf "GUEST_PAYLOAD='%s'\n" "${guest_payload//\'/\'\\\'\'}"
    printf "XATTR_KEY='%s'\n" "${xattr_key//\'/\'\\\'\'}"
    printf "XATTR_VAL='%s'\n" "${xattr_val//\'/\'\\\'\'}"
    cat <<'PROBE_BODY'

finish() {
    if [ "$MOUNTED" = 1 ]; then
        /sbin/umount "$MNT" >/dev/null 2>&1 || true
    fi
    printf '%s\n' "$FINAL_RC" > "${PROBE_RC}.tmp"
    /bin/mv -f "${PROBE_RC}.tmp" "$PROBE_RC"
}
trap finish EXIT

/bin/mkdir -p "$MNT"
if /sbin/mount | /usr/bin/grep -q "$MNT"; then
    /sbin/umount "$MNT" >/dev/null 2>&1 || true
fi

/sbin/mount_virtiofs "$SHARE_TAG" "$MNT"
mrc=$?
if [ "$mrc" -ne 0 ]; then
    echo "MOUNT_VIRTIOFS_RC=$mrc"
    /usr/bin/log show --last 2m --style compact --predicate 'subsystem == "com.apple.TCC" OR eventMessage CONTAINS[c] "virtiofs" OR eventMessage CONTAINS[c] "trackb-vfs"' 2>&1 | /usr/bin/tail -n 60 || true
    FINAL_RC=$mrc
    exit "$FINAL_RC"
fi
MOUNTED=1

echo "--- guest virtiofs diagnostics (Aqua launchd) ---"
/usr/bin/id
/sbin/mount -v | /usr/bin/grep -i virtiofs || /sbin/mount | /usr/bin/grep -i virtiofs || true
/usr/bin/stat "$MNT" || true
/bin/ls -la "$MNT" || true
/usr/bin/stat "$MNT/host-to-guest.txt" || true
echo "--- end diagnostics ---"

probe_fail=0
GOT_SHA=$(/usr/bin/shasum -a 256 "$MNT/host-to-guest.txt" | /usr/bin/awk '{print $1}')
echo "GUEST_READ_SHA=$GOT_SHA"
if [ -z "$GOT_SHA" ]; then
    probe_fail=1
fi

if printf '%s\n' "$GUEST_PAYLOAD" > "$MNT/guest-to-host.txt"; then
    if /usr/bin/xattr -w "$XATTR_KEY" "$XATTR_VAL" "$MNT/guest-to-host.txt"; then
        GOT_XATTR=$(/usr/bin/xattr -p "$XATTR_KEY" "$MNT/guest-to-host.txt")
        echo "GUEST_XATTR=$GOT_XATTR"
    else
        probe_fail=1
    fi
else
    probe_fail=1
fi

if [ "$probe_fail" -ne 0 ]; then
    echo "--- guest failure diagnostics (before unmount) ---"
    echo "xattr -l root and host-to-guest.txt:"
    /usr/bin/xattr -l "$MNT" "$MNT/host-to-guest.txt" 2>&1 || true
    echo "head probe:"
    /usr/bin/head -c 32 "$MNT/host-to-guest.txt" 2>&1 || true
    echo ""
    echo "unified log (TCC / virtiofs / trackb-vfs, last 2m):"
    /usr/bin/log show --last 2m --style compact --predicate 'subsystem == "com.apple.TCC" OR eventMessage CONTAINS[c] "virtiofs" OR eventMessage CONTAINS[c] "trackb-vfs"' 2>&1 | /usr/bin/tail -n 60 || true
    echo "--- end failure diagnostics ---"
fi

/sbin/umount "$MNT"
urc=$?
if [ "$urc" -eq 0 ]; then
    MOUNTED=0
else
    echo "UMOUNT_RC=$urc"
    probe_fail=1
fi

FINAL_RC=$probe_fail
exit "$FINAL_RC"
PROBE_BODY
}

# Emit the one-shot LaunchAgent plist for macOS Aqua domain (gui/<uid>).
emit_guest_vfs_probe_plist() {
    local label=$1 script_path=$2 out_path=$3
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/sh</string>
    <string>${script_path}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>StandardOutPath</key>
  <string>${out_path}</string>
  <key>StandardErrorPath</key>
  <string>${out_path}</string>
</dict>
</plist>
PLIST
}

# ---------------------------------------------------------------------------
# Offline self-test suite (NEVER starts a VM or touches real VMs)
# ---------------------------------------------------------------------------
run_self_test() {
    _SELFTEST_TMP=$(mktemp -d /tmp/trackb-selftest.XXXXXX)
    local tmp="$_SELFTEST_TMP"
    trap 'rm -rf "${_SELFTEST_TMP:-}"' EXIT
    local pass=0 fail=0

    check() {
        local name=$1; shift
        if "$@"; then
            echo "  [PASS] $name"
            pass=$((pass + 1))
        else
            echo "  [FAIL] $name"
            fail=$((fail + 1))
        fi
    }

    echo "== test-platform-trackb.sh --self-test (offline, no VM) =="

    # 1. guard_platform_binary accepts platform-out paths and rejects ~/.local/opt/reims & fps trees
    local ok_bin="$tmp/ok-bin"
    printf '#!/bin/sh\nexit 0\n' > "$ok_bin"; chmod +x "$ok_bin"
    check "guard accepts standalone executable" guard_platform_binary "test" "$ok_bin"
    if ! guard_platform_binary "missing" "$tmp/does-not-exist" 2>/dev/null; then
        echo "  [PASS] guard rejects missing file"; pass=$((pass + 1))
    else
        echo "  [FAIL] guard allowed missing file"; fail=$((fail + 1))
    fi
    if ! guard_platform_binary "reims-ctl" "$HOME/.local/opt/reims/pkg/x/bin/reims-ctl" 2>/dev/null; then
        echo "  [PASS] guard rejects ~/.local/opt/reims"; pass=$((pass + 1))
    else
        echo "  [FAIL] guard allowed ~/.local/opt/reims"; fail=$((fail + 1))
    fi
    if ! guard_platform_binary "qemu" "$HOME/.local/share/corona-reims-fps-out/qemu/x/bin/qemu-system-aarch64" 2>/dev/null; then
        echo "  [PASS] guard rejects corona-reims-fps-out"; pass=$((pass + 1))
    else
        echo "  [FAIL] guard allowed corona-reims-fps-out"; fail=$((fail + 1))
    fi

    # 2. compute_cpu_pct (handles spaces/parens in comm name, near-0% paused vs busy)
    local s1="1234 (qemu-system-aa (1)) S 1 2 3 0 -1 4194304 0 0 0 0 100 50 0 0 20 0 4 0 1000"
    local s2="1234 (qemu-system-aa (1)) S 1 2 3 0 -1 4194304 0 0 0 0 101 50 0 0 20 0 4 0 1000"
    local s3="1234 (qemu-system-aa (1)) S 1 2 3 0 -1 4194304 0 0 0 0 250 100 0 0 20 0 4 0 1000"
    local cpu_idle cpu_busy
    cpu_idle=$(compute_cpu_pct "$s1" "$s2" 3.0 100)
    cpu_busy=$(compute_cpu_pct "$s1" "$s3" 2.0 100)
    if [ "$cpu_idle" = "0.33" ] && [ "$cpu_busy" = "100.00" ]; then
        echo "  [PASS] compute_cpu_pct idle=${cpu_idle}% busy=${cpu_busy}%"; pass=$((pass + 1))
    else
        echo "  [FAIL] compute_cpu_pct got idle=$cpu_idle busy=$cpu_busy"; fail=$((fail + 1))
    fi

    # 3. parse_proc_mem_kb
    cat > "$tmp/status" <<'EOF'
Name:	qemu-system-aar
VmRSS:	  2048000 kB
RssAnon:	  100000 kB
RssFile:	   48000 kB
RssShmem:	 1900000 kB
EOF
    cat > "$tmp/smaps_rollup" <<'EOF'
Rss:             2048000 kB
Pss:             2010000 kB
SwapPss:          512000 kB
EOF
    local mem_out
    mem_out=$(parse_proc_mem_kb "$tmp/status" "$tmp/smaps_rollup")
    if [ "$mem_out" = "rss_kb=2048000 pss_kb=2010000 anon_kb=100000 file_kb=48000 shmem_kb=1900000 swap_pss_kb=512000" ]; then
        echo "  [PASS] parse_proc_mem_kb"; pass=$((pass + 1))
    else
        echo "  [FAIL] parse_proc_mem_kb got: $mem_out"; fail=$((fail + 1))
    fi

    # 4. scan_vulkan_log_errors (clean slice vs error slice vs offset skipping old errors)
    printf 'VK_ERROR_DEVICE_LOST old line\ninfo: paused cleanly\ninfo: resumed cleanly\n' > "$tmp/qemu.log"
    local off_after_old
    off_after_old=$(printf 'VK_ERROR_DEVICE_LOST old line\n' | wc -c)
    if ! scan_vulkan_log_errors "$tmp/qemu.log" 0 >/dev/null && scan_vulkan_log_errors "$tmp/qemu.log" "$off_after_old" >/dev/null; then
        echo "  [PASS] scan_vulkan_log_errors detects errors and respects byte offset"; pass=$((pass + 1))
    else
        echo "  [FAIL] scan_vulkan_log_errors"; fail=$((fail + 1))
    fi
    printf 'warn: reims-graphics-pci: pause quiesce failed: busy\n' >> "$tmp/qemu.log"
    if ! scan_vulkan_log_errors "$tmp/qemu.log" "$off_after_old" >/dev/null; then
        echo "  [PASS] scan_vulkan_log_errors catches pause quiesce failed"; pass=$((pass + 1))
    else
        echo "  [FAIL] scan_vulkan_log_errors missed pause quiesce failed"; fail=$((fail + 1))
    fi

    # 5. verify_live_ppm_pair (distinct colors PASS, identical FAIL, all-black FAIL)
    python3 - "$tmp" <<'PY'
import pathlib, sys
d = pathlib.Path(sys.argv[1])
def write_ppm(p, rgb):
    p.write_bytes(b"P6\n16 16\n255\n" + bytes(rgb) * (16 * 16))
write_ppm(d / "red.ppm", (255, 0, 0))
write_ppm(d / "green.ppm", (0, 255, 0))
write_ppm(d / "black.ppm", (0, 0, 0))
PY
    if verify_live_ppm_pair "$tmp/red.ppm" "$tmp/green.ppm" >/dev/null \
        && ! verify_live_ppm_pair "$tmp/red.ppm" "$tmp/red.ppm" >/dev/null \
        && ! verify_live_ppm_pair "$tmp/black.ppm" "$tmp/green.ppm" >/dev/null; then
        echo "  [PASS] verify_live_ppm_pair (motion, frozen, black)"; pass=$((pass + 1))
    else
        echo "  [FAIL] verify_live_ppm_pair"; fail=$((fail + 1))
    fi

    # 6. verify_host_xattr (if filesystem supports user xattrs)
    printf 'hello\n' > "$tmp/xfile"
    if python3 -c "import os,sys; os.setxattr(sys.argv[1], 'user.virtiofs.$XATTR_KEY', b'$XATTR_VAL')" "$tmp/xfile" 2>/dev/null; then
        if verify_host_xattr "$tmp/xfile" "$XATTR_KEY" "$XATTR_VAL" >/dev/null \
            && ! verify_host_xattr "$tmp/xfile" "$XATTR_KEY" "wrong-val" >/dev/null; then
            echo "  [PASS] verify_host_xattr (user.virtiofs. prefix)"; pass=$((pass + 1))
        else
            echo "  [FAIL] verify_host_xattr"; fail=$((fail + 1))
        fi
    else
        echo "  [SKIP] verify_host_xattr (/tmp filesystem does not support user xattrs)"
    fi

    # 7. backup_vm_toml / restore_vm_toml
    printf 'name = "test"\nmemory_mib = 6144\n' > "$tmp/vm.toml"
    backup_vm_toml "$tmp/vm.toml" "$tmp/vm.toml.orig"
    printf 'name = "mutated"\n' > "$tmp/vm.toml"
    restore_vm_toml "$tmp/vm.toml.orig" "$tmp/vm.toml"
    if grep -q 'memory_mib = 6144' "$tmp/vm.toml" && ! grep -q 'mutated' "$tmp/vm.toml"; then
        echo "  [PASS] backup_vm_toml / restore_vm_toml"; pass=$((pass + 1))
    else
        echo "  [FAIL] backup_vm_toml / restore_vm_toml"; fail=$((fail + 1))
    fi

    # 8. find_virtiofsd honors REIMS_VIRTIOFSD
    if [ "$(REIMS_VIRTIOFSD="$ok_bin" find_virtiofsd)" = "$ok_bin" ]; then
        echo "  [PASS] find_virtiofsd honors REIMS_VIRTIOFSD"; pass=$((pass + 1))
    else
        echo "  [FAIL] find_virtiofsd"; fail=$((fail + 1))
    fi

    # 9. Aqua LaunchAgent probe script & plist emitters
    emit_guest_vfs_probe_script "$SHARE_TAG" "payload-1" "$XATTR_KEY" "$XATTR_VAL" > "$tmp/probe.sh"
    emit_guest_vfs_probe_plist "com.corona.trackb-vfs-probe" "/tmp/trackb-vfs-probe.sh" "/tmp/trackb-vfs-probe.out" > "$tmp/probe.plist"
    if sh -n "$tmp/probe.sh" \
        && grep -q '/usr/bin/log show' "$tmp/probe.sh" \
        && ! grep -Eq '(^|[[:space:]])log show' "$tmp/probe.sh" \
        && python3 - "$tmp/probe.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    d = plistlib.load(f)
assert d["Label"] == "com.corona.trackb-vfs-probe"
assert d["RunAtLoad"] is True
assert d["LimitLoadToSessionType"] == "Aqua"
assert d["ProgramArguments"] == ["/bin/sh", "/tmp/trackb-vfs-probe.sh"]
assert d["StandardOutPath"] == "/tmp/trackb-vfs-probe.out"
assert d["StandardErrorPath"] == "/tmp/trackb-vfs-probe.out"
PY
    then
        echo "  [PASS] Aqua LaunchAgent probe script & plist emitters"; pass=$((pass + 1))
    else
        echo "  [FAIL] Aqua LaunchAgent probe script & plist emitters"; fail=$((fail + 1))
    fi

    echo "== self-test result: $pass passed, $fail failed =="
    [ "$fail" -eq 0 ]
}

if [ "$SELF_TEST" = 1 ]; then
    run_self_test
    exit $?
fi

# ---------------------------------------------------------------------------
# Resolve & verify Track B platform-out binaries (shared by --dry-run and live)
# ---------------------------------------------------------------------------
[ -f "$QEMU_PATH_FILE" ] || die "missing $QEMU_PATH_FILE"
[ -f "$REIMS_CTL_PATH_FILE" ] || die "missing $REIMS_CTL_PATH_FILE"

QEMU=${PLATFORM_QEMU:-$(tr -d '\r\n' < "$QEMU_PATH_FILE")}
REIMS_CTL=${PLATFORM_REIMS_CTL:-$(tr -d '\r\n' < "$REIMS_CTL_PATH_FILE")}

guard_platform_binary "qemu-system-aarch64" "$QEMU" || exit 1
guard_platform_binary "reims-ctl" "$REIMS_CTL" || exit 1

VM_DIR=${TRACKB_VM_DIR:-$HOME/.local/share/reims-ctl/vms/$VM}
VM_TOML="$VM_DIR/vm.toml"
[ -f "$VM_TOML" ] || die "VM config not found: $VM_TOML"

# Check required QEMU devices and properties in platform-out QEMU
dev_help=$("$QEMU" -device help 2>&1)
for dev in vhost-user-fs-pci virtio-balloon-pci reims-graphics-pci; do
    printf '%s\n' "$dev_help" | grep -q "\"$dev\"" || die "platform QEMU missing device: $dev"
done
"$QEMU" -device vhost-user-fs-pci,help 2>&1 | grep -q "x-ascending-capabilities" \
    || die "platform QEMU vhost-user-fs-pci missing x-ascending-capabilities"
"$QEMU" -device virtio-balloon-pci,help 2>&1 | grep -q "x-ascending-capabilities" \
    || die "platform QEMU virtio-balloon-pci missing x-ascending-capabilities"
"$QEMU" -device reims-graphics-pci,help 2>&1 | grep -q "x-balloon-safe" \
    || die "platform QEMU reims-graphics-pci missing x-balloon-safe"

# Check required Track B subcommands & flags in platform-out reims-ctl
"$REIMS_CTL" pause --help >/dev/null 2>&1 || die "platform reims-ctl missing pause subcommand"
"$REIMS_CTL" resume --help >/dev/null 2>&1 || die "platform reims-ctl missing resume subcommand"
set_help=$("$REIMS_CTL" set --help 2>&1)
for flag in --add-share --remove-share --balloon --memory-high --memory-max; do
    printf '%s\n' "$set_help" | grep -q -- "$flag" || die "platform reims-ctl set missing $flag"
done

VIRTIOFSD_BIN=$(find_virtiofsd || true)

if [ "$DRY_RUN" = 1 ]; then
    avail_mb=$(free -m | awk '/^Mem:/{print $7}')
    echo "== test-platform-trackb.sh --dry-run (no VM started, vm.toml untouched) =="
    echo "  qemu:      $QEMU"
    echo "  reims-ctl: $REIMS_CTL"
    echo "  vm:        $VM ($VM_TOML, ssh port $SSH_PORT)"
    echo "  cycles:    $CYCLES (pause max CPU <= ${PAUSE_MAX_CPU_PCT}%)"
    echo "  host ram:  ${avail_mb:-0} MiB available (min required: ${CORONA_MIN_MB} MiB)"
    if [ -n "$VIRTIOFSD_BIN" ]; then
        echo "  virtiofsd: $VIRTIOFSD_BIN (log=$VIRTIOFSD_LOG)"
    elif [ "$SKIP_VIRTIOFS" = 1 ]; then
        echo "  virtiofsd: MISSING (--skip-virtiofs enabled; check (a) will be skipped)"
    else
        echo "  virtiofsd: MISSING (install with: sudo pacman -S virtiofsd, or pass --skip-virtiofs)"
    fi
    echo "  devices:   vhost-user-fs-pci, virtio-balloon-pci, reims-graphics-pci (x-balloon-safe, x-ascending-capabilities) OK"
    echo "  cli:       pause, resume, set --add-share/--remove-share/--balloon/--memory-high/--memory-max OK"
    echo "DRY-RUN OK"
    exit 0
fi

# ---------------------------------------------------------------------------
# Live VM preflight checks
# ---------------------------------------------------------------------------
if [ "$SKIP_VIRTIOFS" = 0 ] && [ -z "$VIRTIOFSD_BIN" ]; then
    die "virtiofsd not found (install with: sudo pacman -S virtiofsd, set REIMS_VIRTIOFSD, or pass --skip-virtiofs)"
fi

avail_mb=$(free -m | awk '/^Mem:/{print $7}')
[ "${avail_mb:-0}" -ge "$CORONA_MIN_MB" ] \
    || die "only ${avail_mb:-0} MiB available, need >= ${CORONA_MIN_MB} MiB (override with CORONA_MIN_MB)"

if pgrep -f "[s]cripts/corona (open|start)|[c]orona-win|[q]emu-system-aarch64" >/dev/null 2>&1; then
    die "another QEMU or corona session is already running; stop it before running Track B smoke test"
fi

for tool in grim hyprctl python3 sha256sum; do
    command -v "$tool" >/dev/null 2>&1 || die "missing host tool: $tool"
done

PWF=${REIMS_PW_FILE:-$HOME/.local/opt/reims/secret/guest-password}
[ -r "$PWF" ] || die "guest password file not readable (set REIMS_PW_FILE)"

OUT=${OUT:-$PLATFORM_OUT/vm-smoke-$(date +%Y%m%d-%H%M%S)}
mkdir -p "$OUT/pids" "$OUT/frames" "$OUT/share-host"
exec > >(tee -a "$OUT/run.log") 2>&1

SP="$OUT/pids"
SHARE_DIR="$OUT/share-host"
VM_TOML_ORIG="$OUT/vm.toml.orig"
QMP_SOCK="$VM_DIR/qmp.sock"
BALLOON_QMP_SOCK="$VM_DIR/run/balloon-qmp.sock"
QEMU_LOG="$VM_DIR/logs/qemu.log"
GS="$ROOT/scripts/guest.sh"
QMP_PY="$ROOT/scripts/qmp.py"
VMIN_PY="$ROOT/scripts/vmin.py"
export CORONA_SSH_OPTS="-F /dev/null"

reims_env() {
    XDG_RUNTIME_DIR="/run/user/$(id -u)" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus" \
    "$REIMS_CTL" "$@"
}

gssh() {
    CORONA_SSH_PORT="$SSH_PORT" "$GS" ssh "$@"
}

qmp_cmd() {
    local sock=$1 cmd=$2 args=${3:-}
    if [ -n "$args" ]; then
        python3 -I "$QMP_PY" "$sock" "$cmd" "$args"
    else
        python3 -I "$QMP_PY" "$sock" "$cmd"
    fi
}

vm_running() {
    reims_env list 2>/dev/null | grep -q "^${VM} .*running"
}

HL_STARTED=0
VM_STARTED=0
TOML_BACKED_UP=0
CLEANED=0

cleanup() {
    [ "$CLEANED" = 1 ] && return
    CLEANED=1
    set +e
    say "cleanup starting"
    if [ "$VM_STARTED" = 1 ] || vm_running; then
        # If paused, resume first so clean guest shutdown can proceed
        if [ -S "$QMP_SOCK" ]; then
            st=$(qmp_cmd "$QMP_SOCK" query-status 2>/dev/null || true)
            if printf '%s' "$st" | grep -q '"running": false'; then
                say "resuming paused VM before shutdown"
                reims_env resume "$VM" >/dev/null 2>&1 || true
                sleep 1
            fi
        fi
        # Unmount guest share if still mounted
        gssh 'mount | grep -q "/tmp/trackb-vfs-mnt" && /sbin/umount /tmp/trackb-vfs-mnt || true' >/dev/null 2>&1
        say "shutting down guest cleanly"
        gssh 'sudo -S shutdown -h now' < "$PWF" >/dev/null 2>&1 || true
        for _ in $(seq 30); do
            vm_running || break
            sleep 1
        done
        reims_env stop "$VM" >/dev/null 2>&1 || true
    fi
    if [ "$TOML_BACKED_UP" = 1 ] && [ -s "$VM_TOML_ORIG" ]; then
        restore_vm_toml "$VM_TOML_ORIG" "$VM_TOML"
        say "restored original $VM_TOML"
    fi
    for f in http; do
        [ -f "$SP/$f.pid" ] && kill "$(cat "$SP/$f.pid")" 2>/dev/null || true
    done
    if [ "$HL_STARTED" = 1 ]; then
        "$ROOT/window/test/nocopy-hl.sh" stop >/dev/null 2>&1 || true
    fi
    say "cleanup complete (artifacts in $OUT)"
}
trap 'cleanup; exit 130' INT TERM
trap cleanup EXIT

say "=== Track B Platform VM Smoke Harness ==="
say "QEMU:      $QEMU"
say "reims-ctl: $REIMS_CTL"
say "VM:        $VM (ssh port $SSH_PORT)"
say "OUT:       $OUT"
say "virtiofsd: ${VIRTIOFSD_BIN:-SKIPPED}"

# ---------------------------------------------------------------------------
# Backup vm.toml and apply temporary Track B settings (balloon + optional share)
# ---------------------------------------------------------------------------
backup_vm_toml "$VM_TOML" "$VM_TOML_ORIG" || die "failed to back up $VM_TOML"
TOML_BACKED_UP=1

if [ "$SKIP_VIRTIOFS" = 0 ]; then
    HOST_PROBE_CONTENT="trackb-host-to-guest-$(date +%s)-ok"
    printf '%s\n' "$HOST_PROBE_CONTENT" > "$SHARE_DIR/host-to-guest.txt"
    HOST_PROBE_SHA=$(sha256sum "$SHARE_DIR/host-to-guest.txt" | awk '{print $1}')
    reims_env set "$VM" --add-share "${SHARE_TAG}:${SHARE_DIR}" --balloon true \
        || die "failed to configure share + balloon on $VM"
else
    reims_env set "$VM" --balloon true \
        || die "failed to configure balloon on $VM"
fi

say "configured VM summary:"
reims_env show "$VM"

# ---------------------------------------------------------------------------
# Start hidden headless test screen (HEADLESS-1) & local HTTP test server
# ---------------------------------------------------------------------------
say "starting nested headless Hyprland (HEADLESS-1 1920x1080@60 scale 1)"
HL_MODE=${TRACKB_HL_MODE:-1920x1080@60} HL_SCALE=${TRACKB_HL_SCALE:-1} \
    "$ROOT/window/test/nocopy-hl.sh" start || die "failed to start headless Hyprland"
HL_STARTED=1
# shellcheck disable=SC1090
. "$HOME/.cache/corona-nocopy/env"
HL_RT="$XDG_RUNTIME_DIR"
HL_WD="$WAYLAND_DISPLAY"
export XDG_RUNTIME_DIR WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
hyprctl dispatch "hl.dsp.focus({ monitor = 'HEADLESS-1' })" >/dev/null 2>&1 || true

(setsid python3 "$ROOT/window/test/fps/repserver.py" "$HTTP_PORT" "$OUT/rep.log" >/dev/null 2>&1 & echo $! > "$SP/http.pid")

# ---------------------------------------------------------------------------
# Boot VM using ONLY platform-out reims-ctl and platform-out QEMU
# ---------------------------------------------------------------------------
say "starting $VM with platform-out reims-ctl + QEMU on hidden HEADLESS-1 (virtiofsd log=$VIRTIOFSD_LOG)"
WAYLAND_DISPLAY="${HL_RT}/${HL_WD}" \
REIMS_VGPU_LOG=info \
REIMS_CTL_QEMU="$QEMU" \
REIMS_VIRTIOFSD="${VIRTIOFSD_BIN:-}" \
REIMS_VIRTIOFSD_LOG="$VIRTIOFSD_LOG" \
    reims_env start "$VM" || die "reims-ctl start $VM failed"
VM_STARTED=1

QEMU_PID=$(cat "$VM_DIR/qemu.pid" 2>/dev/null || pgrep -f "qemu-system-aarch64.*${VM}" | head -1)
[ -n "${QEMU_PID:-}" ] && kill -0 "$QEMU_PID" 2>/dev/null || die "could not find running QEMU PID"
say "QEMU started: pid=$QEMU_PID"
tr '\0' ' ' < "/proc/$QEMU_PID/cmdline" > "$OUT/qemu-cmdline.txt" 2>/dev/null || true

# Wait for guest SSH
say "waiting for macOS guest SSH on 127.0.0.1:$SSH_PORT"
ssh_ok=0
for _ in $(seq 60); do
    if gssh true >/dev/null 2>&1; then ssh_ok=1; break; fi
    sleep 3
done
[ "$ssh_ok" = 1 ] || die "guest did not answer on SSH"

# Log in to console session if at login window (same pattern as scripts/corona; never prints password)
if ! gssh 'who | grep -q console' >/dev/null 2>&1; then
    say "logging in at guest login window"
    sleep 3
    python3 -I "$VMIN_PY" "$QMP_SOCK" click 960 980 >/dev/null 2>&1 || true
    sleep 1
    python3 -I "$VMIN_PY" "$QMP_SOCK" type "@$PWF" >/dev/null 2>&1 || true
    python3 -I "$VMIN_PY" "$QMP_SOCK" key ret >/dev/null 2>&1 || true
    for _ in $(seq 40); do
        gssh 'who | grep -q console' >/dev/null 2>&1 && break
        sleep 3
    done
fi
gssh 'pgrep -q caffeinate || (nohup caffeinate -d -i -u -t 3600 >/dev/null 2>&1 &); true' >/dev/null 2>&1 || true

RES_VFS="SKIP"
RES_BALLOON="FAIL"
RES_PAUSE="FAIL"
OVERALL_FAIL=0

# ===========================================================================
# CHECK (a): virtiofs share round-trip (SIP on)
# ===========================================================================
if [ "$SKIP_VIRTIOFS" = 0 ]; then
    say "=== CHECK (a): virtiofs share round-trip (SIP on) ==="
    vfs_ok=1

    # Verify SIP is enabled in macOS guest
    sip_out=$(gssh 'csrutil status' 2>&1 || true)
    say "guest csrutil: $sip_out"
    printf '%s\n' "$sip_out" > "$OUT/sip-status.txt"
    if ! printf '%s' "$sip_out" | grep -qi "enabled"; then
        say "FAIL (a): SIP does not appear enabled: $sip_out"
        vfs_ok=0
    fi

    # Verify QEMU cmdline has vhost-user-fs-pci for our share tag
    if ! grep -q "vhost-user-fs-pci.*tag=${SHARE_TAG}" "$OUT/qemu-cmdline.txt"; then
        say "FAIL (a): QEMU cmdline missing vhost-user-fs-pci tag=${SHARE_TAG}"
        vfs_ok=0
    fi

    # Record guest ioreg for virtiofs
    gssh 'ioreg -l | grep -iE "AppleVirtIOFS|virtio.*fs|PCI1AF4,105A|1af4.*105a" | head -n 40' \
        > "$OUT/virtiofs-ioreg.txt" 2>&1 || true
    say "guest virtiofs ioreg matches: $(wc -l < "$OUT/virtiofs-ioreg.txt")"

    # Mount share and verify host->guest read, guest->host write + xattr, and unmount
    # from a one-shot LaunchAgent in the logged-in Aqua session (gui/<uid>) so the
    # operations run outside sshd-keygen-wrapper's macOS TCC removable-volume boundary.
    GUEST_PAYLOAD="trackb-guest-to-host-$(date +%s)-sip-on"
    PROBE_LABEL="com.corona.trackb-vfs-probe"
    probe_sh_b64=$(emit_guest_vfs_probe_script "$SHARE_TAG" "$GUEST_PAYLOAD" "$XATTR_KEY" "$XATTR_VAL" \
        | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())')
    probe_plist_b64=$(emit_guest_vfs_probe_plist "$PROBE_LABEL" "/tmp/trackb-vfs-probe.sh" "/tmp/trackb-vfs-probe.out" \
        | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())')

    guest_vfs_out=$(gssh /bin/sh -s -- "$PROBE_LABEL" "$probe_sh_b64" "$probe_plist_b64" <<'GUEST_LAUNCHER' 2>&1
set +e
LABEL="$1"
PROBE_SH_B64="$2"
PROBE_PLIST_B64="$3"
UID_NUM=$(/usr/bin/id -u)
DOMAIN="gui/$UID_NUM"
PROBE_SH="/tmp/trackb-vfs-probe.sh"
PROBE_PLIST="/tmp/com.corona.trackb-vfs-probe.plist"
PROBE_OUT="/tmp/trackb-vfs-probe.out"
PROBE_RC="/tmp/trackb-vfs-probe.rc"

cleanup_probe() {
    /bin/launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
    /bin/rm -f "$PROBE_SH" "$PROBE_PLIST" "$PROBE_OUT" "$PROBE_RC" "${PROBE_RC}.tmp"
}
trap cleanup_probe EXIT

/bin/launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
/bin/rm -f "$PROBE_SH" "$PROBE_PLIST" "$PROBE_OUT" "$PROBE_RC" "${PROBE_RC}.tmp"

printf '%s' "$PROBE_SH_B64" | /usr/bin/base64 -D > "$PROBE_SH"
/bin/chmod 755 "$PROBE_SH"
printf '%s' "$PROBE_PLIST_B64" | /usr/bin/base64 -D > "$PROBE_PLIST"
/bin/chmod 644 "$PROBE_PLIST"

echo "--- bootstrapping Aqua LaunchAgent $DOMAIN/$LABEL ---"
/bin/launchctl bootstrap "$DOMAIN" "$PROBE_PLIST" 2>&1
brc=$?
if [ "$brc" -ne 0 ]; then
    echo "LAUNCHCTL_BOOTSTRAP_RC=$brc"
    /bin/launchctl print "$DOMAIN" 2>&1 | /usr/bin/head -n 30 || true
    exit "$brc"
fi

waited=0
while [ ! -f "$PROBE_RC" ] && [ "$waited" -lt 40 ]; do
    /bin/sleep 0.5
    waited=$((waited + 1))
done

if [ -f "$PROBE_OUT" ]; then
    /bin/cat "$PROBE_OUT"
else
    echo "PROBE_OUT_MISSING=1"
fi

if [ ! -f "$PROBE_RC" ]; then
    echo "PROBE_TIMEOUT=1"
    /bin/launchctl print "$DOMAIN/$LABEL" 2>&1 | /usr/bin/head -n 40 || true
    /usr/bin/log show --last 2m --style compact --predicate 'subsystem == "com.apple.TCC" OR eventMessage CONTAINS[c] "virtiofs" OR eventMessage CONTAINS[c] "trackb-vfs"' 2>&1 | /usr/bin/tail -n 60 || true
    exit 1
fi

rc=$(/bin/cat "$PROBE_RC")
echo "PROBE_RC=$rc"
exit "${rc:-1}"
GUEST_LAUNCHER
    ) || vfs_ok=0
    printf '%s\n' "$guest_vfs_out" | tee "$OUT/virtiofs-guest.log"

    # Extract virtiofsd debug log lines from qemu.log right after Check (a)
    if [ -f "$QEMU_LOG" ]; then
        grep -iE 'virtiofsd|vhost_user|fuse' "$QEMU_LOG" > "$OUT/virtiofsd-debug.log" 2>/dev/null || true
        vfs_log_lines=$(wc -l < "$OUT/virtiofsd-debug.log" 2>/dev/null || echo 0)
        say "virtiofsd log lines captured: $vfs_log_lines ($OUT/virtiofsd-debug.log)"
    fi

    if ! printf '%s\n' "$guest_vfs_out" | grep -q "GUEST_READ_SHA=${HOST_PROBE_SHA}"; then
        say "FAIL (a): guest read SHA mismatch (expected $HOST_PROBE_SHA)"
        vfs_ok=0
    fi
    if ! printf '%s\n' "$guest_vfs_out" | grep -q "GUEST_XATTR=${XATTR_VAL}"; then
        say "FAIL (a): guest xattr readback mismatch (expected $XATTR_VAL)"
        vfs_ok=0
    fi

    # Verify guest->host file content & xattr on host
    if [ ! -f "$SHARE_DIR/guest-to-host.txt" ]; then
        say "FAIL (a): host file $SHARE_DIR/guest-to-host.txt not found"
        vfs_ok=0
    else
        host_got=$(cat "$SHARE_DIR/guest-to-host.txt")
        if [ "$host_got" != "$GUEST_PAYLOAD" ]; then
            say "FAIL (a): host content mismatch: got '$host_got', want '$GUEST_PAYLOAD'"
            vfs_ok=0
        fi
        if xattr_msg=$(verify_host_xattr "$SHARE_DIR/guest-to-host.txt" "$XATTR_KEY" "$XATTR_VAL" 2>&1); then
            say "host xattr verified: $xattr_msg"
        else
            say "FAIL (a): host xattr verification failed: $xattr_msg"
            vfs_ok=0
        fi
    fi

    if [ "$vfs_ok" = 1 ]; then
        RES_VFS="PASS"
        say "CHECK (a) virtiofs: PASS"
    else
        RES_VFS="FAIL"
        OVERALL_FAIL=1
        if [ -s "$OUT/virtiofsd-debug.log" ]; then
            say "last 40 virtiofsd lines from $OUT/virtiofsd-debug.log:"
            tail -n 40 "$OUT/virtiofsd-debug.log"
        fi
        say "CHECK (a) virtiofs: FAIL"
    fi
else
    say "=== CHECK (a): virtiofs SKIPPED (--skip-virtiofs) ==="
fi

# ===========================================================================
# CHECK (b): virtio-balloon-pci attachment in macOS 27 + host RSS measurement
# ===========================================================================
say "=== CHECK (b): virtio-balloon-pci attachment & host RSS ==="
bal_ok=1

if ! grep -q "virtio-balloon-pci" "$OUT/qemu-cmdline.txt"; then
    say "FAIL (b): QEMU cmdline missing virtio-balloon-pci"
    bal_ok=0
fi
if ! grep -q "x-balloon-safe=on" "$OUT/qemu-cmdline.txt"; then
    say "FAIL (b): QEMU cmdline missing x-balloon-safe=on on reims-graphics-pci"
    bal_ok=0
fi

# Verify macOS 27 ioreg attachment
gssh 'ioreg -l | grep -iE "AppleVirtIOMemoryBalloon|virtio.*balloon|PCI1AF4,1045|1af4.*1045" | head -n 50' \
    > "$OUT/balloon-ioreg.txt" 2>&1 || true
say "guest balloon ioreg matches: $(wc -l < "$OUT/balloon-ioreg.txt")"
head -n 10 "$OUT/balloon-ioreg.txt" || true
if ! grep -qiE "AppleVirtIOMemoryBalloon|virtio.*balloon|1045" "$OUT/balloon-ioreg.txt"; then
    say "FAIL (b): virtio-balloon-pci not found in guest ioreg"
    bal_ok=0
fi

# Verify dedicated balloon QMP socket responds to query-balloon + guest-stats
if [ -S "$BALLOON_QMP_SOCK" ]; then
    {
        echo "# query-balloon"
        qmp_cmd "$BALLOON_QMP_SOCK" query-balloon 2>&1 || true
        echo "# guest-stats"
        qmp_cmd "$BALLOON_QMP_SOCK" qom-get '{"path":"/machine/peripheral/balloon0","property":"guest-stats"}' 2>&1 || true
    } > "$OUT/balloon-qmp.json"
    cat "$OUT/balloon-qmp.json"
    if ! grep -q '"actual"' "$OUT/balloon-qmp.json"; then
        say "FAIL (b): balloon-qmp.sock query-balloon did not return actual bytes"
        bal_ok=0
    fi
else
    say "FAIL (b): dedicated balloon QMP socket missing: $BALLOON_QMP_SOCK"
    bal_ok=0
fi

# Measure host QEMU RSS before and after a guest allocate+free pulse (free-page-reporting check)
rss_before=$(parse_proc_mem_kb "/proc/$QEMU_PID/status" "/proc/$QEMU_PID/smaps_rollup")
avail_before=$(free -m | awk '/^Mem:/{print $7}')
say "host RSS before alloc pulse: $rss_before host_avail_mb=$avail_before"
gssh 'python3 -c "b = bytearray(512 * 1024 * 1024); b[::4096] = b\"\x5a\" * (len(b) // 4096); del b"' >/dev/null 2>&1 || true
sleep 2
rss_peak=$(parse_proc_mem_kb "/proc/$QEMU_PID/status" "/proc/$QEMU_PID/smaps_rollup")
sleep 10
rss_after=$(parse_proc_mem_kb "/proc/$QEMU_PID/status" "/proc/$QEMU_PID/smaps_rollup")
avail_after=$(free -m | awk '/^Mem:/{print $7}')
say "host RSS peak:               $rss_peak"
say "host RSS after 10s settle:   $rss_after host_avail_mb=$avail_after"
{
    printf 'phase\tmetrics\thost_avail_mb\n'
    printf 'before\t%s\t%s\n' "$rss_before" "$avail_before"
    printf 'peak\t%s\t%s\n' "$rss_peak" "$avail_before"
    printf 'after_10s\t%s\t%s\n' "$rss_after" "$avail_after"
} > "$OUT/balloon-rss.tsv"

if [ "$bal_ok" = 1 ]; then
    RES_BALLOON="PASS"
    say "CHECK (b) virtio-balloon-pci: PASS"
else
    RES_BALLOON="FAIL"
    OVERALL_FAIL=1
    say "CHECK (b) virtio-balloon-pci: FAIL"
fi

# ===========================================================================
# CHECK (c): reims-ctl pause -> ~0% CPU -> reims-ctl resume -> live frames (3 cycles, 0 Vulkan errors)
# ===========================================================================
say "=== CHECK (c): pause/resume + CPU + live frame recovery ($CYCLES cycles, 0 Vulkan errors) ==="
pause_ok=1

# Open animated color-cycling page in Safari on macOS so HEADLESS-1 continuously updates
gssh "open -a Safari http://10.0.2.2:${HTTP_PORT}/tear.html" >/dev/null 2>&1 || true
sleep 5

clk_tck=$(getconf CLK_TCK 2>/dev/null || echo 100)
printf 'cycle\tcpu_pct\trss_pre_kb\trss_paused_kb\tresume_frames\tvulkan_errors\n' > "$OUT/pause-cycles.tsv"

for cycle in $(seq 1 "$CYCLES"); do
    say "--- pause/resume cycle $cycle/$CYCLES ---"
    log_off=$(stat -c %s "$QEMU_LOG" 2>/dev/null || echo 0)
    rss_pre=$(awk '/^VmRSS:/{print $2}' "/proc/$QEMU_PID/status" 2>/dev/null || echo 0)

    # 1. Pause VM
    pause_msg=$(reims_env pause "$VM" 2>&1) || { say "FAIL (c.$cycle): reims-ctl pause failed: $pause_msg"; pause_ok=0; break; }
    say "pause output: $pause_msg"

    qst_p=$(qmp_cmd "$QMP_SOCK" query-status 2>&1 || true)
    if ! printf '%s' "$qst_p" | grep -q '"running": false'; then
        say "FAIL (c.$cycle): QMP query-status not paused: $qst_p"
        pause_ok=0
    fi

    # 2. Measure host QEMU CPU% over 3 s while paused (after 1 s quiesce settle)
    sleep 1
    stat1=$(cat "/proc/$QEMU_PID/stat")
    t1=$(date +%s.%N)
    sleep 3
    stat2=$(cat "/proc/$QEMU_PID/stat")
    t2=$(date +%s.%N)
    elapsed=$(python3 -c "print(f'{float(\"$t2\") - float(\"$t1\"):.4f}')")
    cpu_pct=$(compute_cpu_pct "$stat1" "$stat2" "$elapsed" "$clk_tck")
    rss_paused=$(awk '/^VmRSS:/{print $2}' "/proc/$QEMU_PID/status" 2>/dev/null || echo 0)
    say "paused host QEMU CPU=${cpu_pct}% (limit <= ${PAUSE_MAX_CPU_PCT}%), VmRSS=${rss_pre}kB -> ${rss_paused}kB"

    cpu_ok=$(python3 -c "print(1 if float('$cpu_pct') <= float('$PAUSE_MAX_CPU_PCT') else 0)")
    if [ "$cpu_ok" != 1 ]; then
        say "FAIL (c.$cycle): paused CPU ${cpu_pct}% exceeds ${PAUSE_MAX_CPU_PCT}%"
        pause_ok=0
    fi

    # 3. Resume VM
    resume_msg=$(reims_env resume "$VM" 2>&1) || { say "FAIL (c.$cycle): reims-ctl resume failed: $resume_msg"; pause_ok=0; break; }
    say "resume output: $resume_msg"

    qst_r=$(qmp_cmd "$QMP_SOCK" query-status 2>&1 || true)
    if ! printf '%s' "$qst_r" | grep -q '"running": true'; then
        say "FAIL (c.$cycle): QMP query-status not running after resume: $qst_r"
        pause_ok=0
    fi

    # 4. Wake guest display and verify live frame recovery on HEADLESS-1
    gssh 'caffeinate -u -t 5' >/dev/null 2>&1 || true
    sleep 1.5
    frame_ok=0
    frame_info="none"
    for attempt in 1 2 3; do
        f1="$OUT/frames/cycle-${cycle}-try${attempt}-a.ppm"
        f2="$OUT/frames/cycle-${cycle}-try${attempt}-b.ppm"
        grim -s 0.25 -t ppm -o HEADLESS-1 "$f1" 2>/dev/null || true
        sleep 0.45
        grim -s 0.25 -t ppm -o HEADLESS-1 "$f2" 2>/dev/null || true
        if [ -s "$f1" ] && [ -s "$f2" ]; then
            if frame_info=$(verify_live_ppm_pair "$f1" "$f2" 2>&1); then
                frame_ok=1
                break
            fi
        fi
        sleep 0.5
    done
    say "cycle $cycle live frame check: ok=$frame_ok ($frame_info)"
    if [ "$frame_ok" != 1 ]; then
        say "FAIL (c.$cycle): live frame recovery check failed ($frame_info)"
        pause_ok=0
    fi

    # 5. Scan qemu.log slice for Vulkan / vGPU errors
    vk_errs=0
    if [ -f "$QEMU_LOG" ]; then
        if ! vk_out=$(scan_vulkan_log_errors "$QEMU_LOG" "$log_off" 2>&1); then
            vk_errs=$(printf '%s\n' "$vk_out" | grep -c . || echo 1)
            say "FAIL (c.$cycle): Vulkan/vGPU errors in qemu.log:"
            printf '%s\n' "$vk_out"
            pause_ok=0
        fi
    fi
    say "cycle $cycle Vulkan/vGPU errors: $vk_errs"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$cycle" "$cpu_pct" "$rss_pre" "$rss_paused" "$frame_ok" "$vk_errs" >> "$OUT/pause-cycles.tsv"
done

if [ "$pause_ok" = 1 ]; then
    RES_PAUSE="PASS"
    say "CHECK (c) pause/resume: PASS"
else
    RES_PAUSE="FAIL"
    OVERALL_FAIL=1
    say "CHECK (c) pause/resume: FAIL"
fi

# Archive final qemu.log snapshot
[ -f "$QEMU_LOG" ] && cp "$QEMU_LOG" "$OUT/qemu.log" 2>/dev/null || true

say "================================================================"
say "Track B Platform Summary:"
say "  (a) virtiofs round-trip (SIP on): $RES_VFS"
say "  (b) virtio-balloon-pci + RSS:     $RES_BALLOON"
say "  (c) pause/resume (${CYCLES} cycles):      $RES_PAUSE"
say "  artifacts: $OUT"
say "================================================================"

exit "$OVERALL_FAIL"
