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

# Emit Contents/Info.plist for TrackBVFSProbe.app so macOS TCC evaluates a
# signed user application bundle (type 0, CFBundleIdentifier) rather than an
# Apple platform binary (/bin/sh or sshd-keygen-wrapper).
emit_vfsprobe_app_info_plist() {
    local bundle_id=${1:-com.corona.trackb-vfs-probe}
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>${bundle_id}</string>
  <key>CFBundleName</key>
  <string>TrackBVFSProbe</string>
  <key>CFBundleDisplayName</key>
  <string>TrackBVFSProbe</string>
  <key>CFBundleExecutable</key>
  <string>TrackBVFSProbe</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSNetworkVolumesUsageDescription</key>
  <string>Verify virtiofs shared folder access on macOS.</string>
</dict>
</plist>
PLIST
}

# Emit key=value config consumed by TrackBVFSProbe.app (zero /usr/bin/log show
# or slow diagnostic commands run inside the timed guest probe).
emit_guest_vfs_probe_cfg() {
    local mnt=$1 guest_payload=$2 xattr_key=$3 xattr_val=$4 out_path=$5 rc_path=$6
    printf 'MNT=%s\nGUEST_PAYLOAD=%s\nXATTR_KEY=%s\nXATTR_VAL=%s\nOUT=%s\nRC=%s\n' \
        "$mnt" "$guest_payload" "$xattr_key" "$xattr_val" "$out_path" "$rc_path"
}

# Emit a one-shot LaunchAgent plist for macOS Aqua domain (gui/<uid>).
# Args: label out_path prog [arg ...]
emit_guest_vfs_probe_plist() {
    local label=$1 out_path=$2
    shift 2
    python3 - "$label" "$out_path" "$@" <<'PY'
import plistlib, sys
label, out_path, argv = sys.argv[1], sys.argv[2], sys.argv[3:]
if not argv:
    raise SystemExit("emit_guest_vfs_probe_plist requires ProgramArguments")
doc = {
    "Label": label,
    "ProgramArguments": argv,
    "RunAtLoad": True,
    "LimitLoadToSessionType": "Aqua",
    "StandardOutPath": out_path,
    "StandardErrorPath": out_path,
}
sys.stdout.buffer.write(plistlib.dumps(doc))
PY
}

# Parse `vfsprobe --windows` output on stdin and return the topmost macOS TCC
# consent alert window as: "pt_w pt_h x y w h owner".
parse_tcc_prompt_window() {
    python3 -c '
import sys

pt_w, pt_h = 1920.0, 1080.0
owners = {
    "UserNotificationCenter": 0,
    "CoreServicesUIAgent": 1,
    "SecurityAgent": 2,
    "tccd": 3,
}
candidates = []

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    if line.startswith("SCREEN "):
        parts = line.split()
        if len(parts) >= 3:
            try:
                sw, sh = float(parts[1]), float(parts[2])
                if sw > 0 and sh > 0:
                    pt_w, pt_h = sw, sh
            except ValueError:
                pass
        continue
    if line.startswith("WIN "):
        parts = line.split(None, 6)
        if len(parts) < 7:
            continue
        try:
            layer = int(parts[1])
            x, y, w, h = map(float, parts[2:6])
        except ValueError:
            continue
        owner = parts[6].strip()
        if owner in owners and 180.0 <= w <= 700.0 and 80.0 <= h <= 600.0:
            candidates.append((owners[owner], -layer, x, y, w, h, owner))

if not candidates:
    sys.exit(1)

candidates.sort()
_, _, x, y, w, h, owner = candidates[0]
print(f"{pt_w:g} {pt_h:g} {x:g} {y:g} {w:g} {h:g} {owner}")
'
}

# Filter unified-log lines to TrackBVFSProbe / NetworkVolumes / virtiofs
# events (plus surrounding context lines so paired AUTHREQ_RESULT / REPLY lines
# are preserved while unrelated Calendar/AddressBook TCC chatter is dropped).
filter_vfs_failure_logs() {
    python3 -c '
import re, sys

lines = sys.stdin.read().splitlines()
pat = re.compile(
    r"TrackBVFSProbe|trackb-vfs|com\.corona\.trackb|SystemPolicyNetworkVolumes|AppleVirtIOFS|virtiofs",
    re.IGNORECASE,
)
keep = [False] * len(lines)
for idx, ln in enumerate(lines):
    if pat.search(ln):
        lo = max(0, idx - 4)
        hi = min(len(lines), idx + 7)
        for j in range(lo, hi):
            keep[j] = True

matched = [ln for ln, k in zip(lines, keep) if k]
if matched:
    out = matched[-80:]
else:
    out = lines[-40:]
if out:
    print("\n".join(out))
'
}

# Locate the "Allow" button inside a macOS TCC alert window from a QMP P6 PPM
# screendump and logical window bounds, returning "X Y mode" in vmin.py's
# 1920x1080 coordinate space (matching vmin.py's 1919x1079 abs scaling).
# Args: ppm_path screen_w screen_h win_x win_y win_w win_h
find_tcc_allow_button() {
    python3 - "$1" "$2" "$3" "$4" "$5" "$6" "$7" <<'PY'
import sys

ppm_path = sys.argv[1]
sw, sh = float(sys.argv[2]), float(sys.argv[3])
wx, wy, ww, wh = map(float, sys.argv[4:8])

def read_ppm(path):
    with open(path, "rb") as f:
        data = f.read()
    if not data.startswith(b"P6"):
        raise ValueError(f"{path} is not binary P6 PPM")
    i = 2
    tokens = []
    n = len(data)
    while len(tokens) < 3 and i < n:
        while i < n and data[i] in b" \t\r\n":
            i += 1
        if i < n and data[i] == ord("#"):
            while i < n and data[i] != ord("\n"):
                i += 1
            continue
        start = i
        while i < n and data[i] not in b" \t\r\n#":
            i += 1
        tokens.append(int(data[start:i]))
    while i < n and data[i] in b" \t\r\n":
        i += 1
    return tokens[0], tokens[1], memoryview(data)[i:]

pw, ph, pixels = read_ppm(ppm_path)
if sw <= 0 or sh <= 0 or pw <= 0 or ph <= 0:
    raise SystemExit("invalid screen or ppm dimensions")

sx = pw / sw
sy = ph / sh

x0 = max(0, int(wx * sx))
x1 = min(pw, int((wx + ww) * sx))
# Scan only the lower 38% button band of the alert to ignore any top icon.
y0 = max(0, int((wy + wh * 0.62) * sy))
y1 = min(ph, int((wy + wh) * sy))

def to_vmin(cx_ppm, cy_ppm):
    vx = int(round(cx_ppm * 1919.0 / max(1, pw - 1)))
    vy = int(round(cy_ppm * 1079.0 / max(1, ph - 1)))
    return vx, vy

# 1. Accent-blue Allow button (macOS Sequoia/classic accent styling).
bxs, bys = [], []
for y in range(y0, y1):
    row_off = y * pw * 3
    for x in range(x0, x1):
        off = row_off + x * 3
        r, g, b = pixels[off], pixels[off + 1], pixels[off + 2]
        if b >= 150 and (b - r) >= 50 and (b - g) >= 15:
            bxs.append(x)
            bys.append(y)

if len(bxs) >= 100:
    bxs.sort()
    bys.sort()
    vx, vy = to_vmin(bxs[len(bxs) // 2], bys[len(bys) // 2])
    print(f"{vx} {vy} blue")
    raise SystemExit(0)

# 2. macOS 27 Liquid Glass right-hand Allow pill (light-gray pill on white card
#    in right half of the lower 28% button row).
gx0 = max(0, int((wx + ww * 0.50) * sx))
gx1 = min(pw, int((wx + ww * 0.96) * sx))
gy0 = max(0, int((wy + wh * 0.72) * sy))
gy1 = min(ph, int((wy + wh * 0.97) * sy))
gxs, gys = [], []
for y in range(gy0, gy1):
    row_off = y * pw * 3
    for x in range(gx0, gx1):
        off = row_off + x * 3
        r, g, b = pixels[off], pixels[off + 1], pixels[off + 2]
        if 175 <= r <= 225 and 175 <= g <= 225 and 175 <= b <= 225 and (max(r, g, b) - min(r, g, b)) <= 14:
            gxs.append(x)
            gys.append(y)

if len(gxs) >= 200:
    gxs.sort()
    gys.sort()
    vx, vy = to_vmin(gxs[len(gxs) // 2], gys[len(gys) // 2])
    print(f"{vx} {vy} glass")
    raise SystemExit(0)

# 3. Geometric fallback: macOS TCC binary alert places "Allow" on the bottom-right.
fx = wx + ww * 0.72
fy = wy + max(wh * 0.80, wh - 30.0)
vx, vy = to_vmin(fx * sx, fy * sy)
print(f"{vx} {vy} fallback")
PY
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

    # 9. TrackBVFSProbe.app plist, config, and LaunchAgent emitters (no log show inside probe)
    emit_vfsprobe_app_info_plist "com.corona.trackb-vfs-probe" > "$tmp/Info.plist"
    emit_guest_vfs_probe_cfg "/tmp/trackb-vfs-mnt" "payload-1" "$XATTR_KEY" "$XATTR_VAL" \
        "/tmp/trackb-vfs-probe.out" "/tmp/trackb-vfs-probe.rc" > "$tmp/probe.cfg"
    emit_guest_vfs_probe_plist "com.corona.trackb-vfs-probe" "/tmp/trackb-vfs-probe.launch.log" \
        "/usr/bin/open" "-n" "-a" "/Users/testtesttest/.corona/TrackBVFSProbe.app" > "$tmp/probe-open.plist"
    emit_guest_vfs_probe_plist "com.corona.trackb-vfs-probe" "/tmp/trackb-vfs-probe.launch.log" \
        "/Users/testtesttest/.corona/TrackBVFSProbe.app/Contents/MacOS/TrackBVFSProbe" \
        "/tmp/trackb-vfs-probe.cfg" > "$tmp/probe-direct.plist"
    if ! grep -q 'log show' "$tmp/probe.cfg" "$tmp/probe-open.plist" "$tmp/probe-direct.plist" \
        && python3 - "$tmp/Info.plist" "$tmp/probe-open.plist" "$tmp/probe-direct.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    info = plistlib.load(f)
assert info["CFBundleIdentifier"] == "com.corona.trackb-vfs-probe"
assert info["CFBundleExecutable"] == "TrackBVFSProbe"
assert info["CFBundlePackageType"] == "APPL"
assert info["LSUIElement"] is True
assert "virtiofs" in info["NSNetworkVolumesUsageDescription"]

with open(sys.argv[2], "rb") as f:
    po = plistlib.load(f)
assert po["Label"] == "com.corona.trackb-vfs-probe"
assert po["RunAtLoad"] is True
assert po["LimitLoadToSessionType"] == "Aqua"
assert po["ProgramArguments"] == [
    "/usr/bin/open", "-n", "-a", "/Users/testtesttest/.corona/TrackBVFSProbe.app"
]

with open(sys.argv[3], "rb") as f:
    pd = plistlib.load(f)
assert pd["ProgramArguments"] == [
    "/Users/testtesttest/.corona/TrackBVFSProbe.app/Contents/MacOS/TrackBVFSProbe",
    "/tmp/trackb-vfs-probe.cfg",
]
PY
    then
        echo "  [PASS] TrackBVFSProbe.app Info.plist, cfg, and Aqua LaunchAgent emitters"; pass=$((pass + 1))
    else
        echo "  [FAIL] TrackBVFSProbe.app emitters"; fail=$((fail + 1))
    fi

    # 10. parse_tcc_prompt_window + find_tcc_allow_button (blue 2x, macOS 27 Liquid Glass 1888x1056, fallback)
    local parsed_win
    parsed_win=$(parse_tcc_prompt_window <<'EOF'
SCREEN 1888 1056 1888 1056
WIN 25 0.0 0.0 1888.0 25.0 Window Server
WIN 0 120.0 190.0 1000.0 840.0 Gemini
WIN 8 814.0 193.0 260.0 262.0 UserNotificationCenter
EOF
    )
    if [ "$parsed_win" = "1888 1056 814 193 260 262 UserNotificationCenter" ] \
        && ! printf 'SCREEN 1888 1056 1888 1056\nWIN 0 0 0 1888 1056 Finder\n' | parse_tcc_prompt_window >/dev/null 2>&1; then
        echo "  [PASS] parse_tcc_prompt_window ($parsed_win)"; pass=$((pass + 1))
    else
        echo "  [FAIL] parse_tcc_prompt_window got: $parsed_win"; fail=$((fail + 1))
    fi

    # 10b. filter_vfs_failure_logs drops unrelated Calendar/AddressBook TCC chatter and keeps probe/NetworkVolumes context
    local filtered_logs
    filtered_logs=$(filter_vfs_failure_logs <<'EOF'
2026-12-27 06:15:48.100 Df tccd[443] AUTHREQ_CTX: msgID=164.10, service=kTCCServiceSystemPolicyNetworkVolumes
2026-12-27 06:15:48.101 Df tccd[443] AUTHREQ_ATTRIBUTION: responsible=com.corona.trackb-vfs-probe TrackBVFSProbe
2026-12-27 06:15:48.105 Df tccd[443] AUTHREQ_RESULT: msgID=164.10, authValue=0, authReason=2
2026-12-27 06:15:48.106 E  kernel[0] System Policy: TrackBVFSProbe(823) deny(1) file-read-data /private/tmp/trackb-vfs-mnt
2026-12-27 06:15:51.000 Df tccd[168] CalendarWidgetExtension kTCCServiceListenEvent
2026-12-27 06:15:51.100 Df tccd[443] CallHistorySyncHelper kTCCServiceAddressBook
2026-12-27 06:15:51.200 Df tccd[443] remindd kTCCServiceAddressBook
2026-12-27 06:15:51.300 Df tccd[443] imagent kTCCServiceAddressBook
2026-12-27 06:15:51.400 Df tccd[443] callservicesd kTCCServiceAddressBook
2026-12-27 06:15:51.500 Df tccd[443] dasd kTCCServiceSystemPolicyAllFiles
2026-12-27 06:15:51.600 Df tccd[443] CalendarWidgetExtension NOISE_TAIL_LINE
EOF
    )
    if printf '%s\n' "$filtered_logs" | grep -q 'AUTHREQ_RESULT: msgID=164.10' \
        && printf '%s\n' "$filtered_logs" | grep -q 'SystemPolicyNetworkVolumes' \
        && ! printf '%s\n' "$filtered_logs" | grep -q 'NOISE_TAIL_LINE'; then
        echo "  [PASS] filter_vfs_failure_logs isolates probe TCC context"; pass=$((pass + 1))
    else
        echo "  [FAIL] filter_vfs_failure_logs"; printf '%s\n' "$filtered_logs"; fail=$((fail + 1))
    fi

    python3 - "$tmp" <<'PY'
import pathlib, sys
d = pathlib.Path(sys.argv[1])
def make_alert_ppm(path, pw, ph, rects=()):
    buf = bytearray([248, 248, 248] * (pw * ph))
    for x0, y0, x1, y1, rgb in rects:
        for y in range(y0, y1):
            for x in range(x0, x1):
                o = (y * pw + x) * 3
                buf[o:o+3] = bytes(rgb)
    path.write_bytes(f"P6\n{pw} {ph}\n255\n".encode() + bytes(buf))
# 2x Retina (3840x2160) for logical 1920x1080, blue Allow pill at logical (965..1075, 585..615)
make_alert_ppm(d / "tcc-blue.ppm", 3840, 2160, [(1930, 1170, 2150, 1230, (10, 125, 255))])
# macOS 27 Liquid Glass (1888x1056) twin light-gray pills matching platform-trackb-11 tcc-timeout.ppm:
# card (814, 193, 260, 262), Don't Allow (830..938, 413..437), Allow (948..1057, 413..437)
make_alert_ppm(d / "tcc-glass.ppm", 1888, 1056, [
    (830, 413, 938, 437, (206, 206, 206)),
    (948, 413, 1057, 437, (206, 206, 206)),
])
make_alert_ppm(d / "tcc-blank.ppm", 1888, 1056, [])
PY
    local btn_blue btn_glass btn_fb
    btn_blue=$(find_tcc_allow_button "$tmp/tcc-blue.ppm" 1920 1080 830 420 260 220)
    btn_glass=$(find_tcc_allow_button "$tmp/tcc-glass.ppm" 1888 1056 814 193 260 262)
    btn_fb=$(find_tcc_allow_button "$tmp/tcc-blank.ppm" 1888 1056 814 193 260 262)
    if python3 - "$btn_blue" "$btn_glass" "$btn_fb" <<'PY'
import sys
bx, by, bm = sys.argv[1].split()
gx, gy, gm = sys.argv[2].split()
fx, fy, fm = sys.argv[3].split()
assert bm == "blue", sys.argv[1]
assert abs(int(bx) - 1020) <= 2 and abs(int(by) - 600) <= 2, sys.argv[1]
assert gm == "glass", sys.argv[2]
# (1002, 425) on 1888x1056 -> (1019, 435) in 1920x1080 vmin.py coordinates
assert abs(int(gx) - 1019) <= 2 and abs(int(gy) - 435) <= 2, sys.argv[2]
assert fm == "fallback", sys.argv[3]
assert abs(int(fx) - 1018) <= 4 and abs(int(fy) - 435) <= 4, sys.argv[3]
PY
    then
        echo "  [PASS] find_tcc_allow_button (blue=$btn_blue, glass=$btn_glass, fb=$btn_fb)"; pass=$((pass + 1))
    else
        echo "  [FAIL] find_tcc_allow_button (blue=$btn_blue, glass=$btn_glass, fb=$btn_fb)"; fail=$((fail + 1))
    fi

    # 11. Build arm64 Mach-O vfsprobe + run host-compiled vfsprobe end-to-end
    if "$ROOT/window/agent/build.sh" vfsprobe >/dev/null 2>&1 \
        && llvm-otool -l "$ROOT/window/agent/out/vfsprobe" 2>/dev/null | grep -q LC_CODE_SIGNATURE; then
        echo "  [PASS] build.sh vfsprobe produces signed arm64 Mach-O"; pass=$((pass + 1))
    else
        echo "  [FAIL] build.sh vfsprobe"; fail=$((fail + 1))
    fi

    if clang -DHOST_SELFTEST -O2 -Wall -Werror "$ROOT/window/agent/vfsprobe.c" -o "$tmp/vfsprobe-host" 2>/dev/null; then
        mkdir -p "$tmp/mnt"
        printf 'host-selftest-payload\n' > "$tmp/mnt/host-to-guest.txt"
        local want_sha
        want_sha=$(sha256sum "$tmp/mnt/host-to-guest.txt" | awk '{print $1}')
        local xkey_test=""
        if python3 -c "import os,sys; os.setxattr(sys.argv[1], 'user.virtiofs.$XATTR_KEY', b'$XATTR_VAL')" "$tmp/mnt/host-to-guest.txt" 2>/dev/null; then
            xkey_test="$XATTR_KEY"
        fi
        emit_guest_vfs_probe_cfg "$tmp/mnt" "guest-selftest-payload" "$xkey_test" "$XATTR_VAL" \
            "$tmp/vfs.out" "$tmp/vfs.rc" > "$tmp/vfs.cfg"
        if "$tmp/vfsprobe-host" --nop >/dev/null \
            && "$tmp/vfsprobe-host" --windows | grep -q '^SCREEN ' \
            && "$tmp/vfsprobe-host" "$tmp/vfs.cfg" \
            && [ "$(cat "$tmp/vfs.rc")" = "0" ] \
            && grep -q "^PROBE_STARTED " "$tmp/vfs.out" \
            && grep -q "^GUEST_READ_SHA=${want_sha}$" "$tmp/vfs.out" \
            && [ "$(cat "$tmp/mnt/guest-to-host.txt")" = "guest-selftest-payload" ] \
            && { [ -z "$xkey_test" ] || grep -q "^GUEST_XATTR=${XATTR_VAL}$" "$tmp/vfs.out"; }; then
            echo "  [PASS] vfsprobe host end-to-end (--nop, --windows, sha256, read/write, xattr, atomic rc)"; pass=$((pass + 1))
        else
            echo "  [FAIL] vfsprobe host end-to-end"; cat "$tmp/vfs.out" 2>/dev/null || true; fail=$((fail + 1))
        fi
    else
        echo "  [FAIL] host clang compile of vfsprobe.c"; fail=$((fail + 1))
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
    if [ "$SKIP_VIRTIOFS" = 0 ]; then
        if [ -f "$ROOT/window/agent/vfsprobe.c" ] && [ -x "$ROOT/window/agent/build.sh" ] \
            && command -v clang >/dev/null 2>&1 && command -v ld64.lld >/dev/null 2>&1; then
            echo "  vfsprobe:  window/agent/vfsprobe.c + build.sh (clang + ld64.lld) OK"
        else
            die "vfsprobe build prerequisites missing (need window/agent/vfsprobe.c, build.sh, clang, ld64.lld)"
        fi
    fi
    echo "  devices:   vhost-user-fs-pci, virtio-balloon-pci, reims-graphics-pci (x-balloon-safe, x-ascending-capabilities) OK"
    echo "  cli:       pause, resume, set --add-share/--remove-share/--balloon/--memory-high/--memory-max OK"
    echo "DRY-RUN OK"
    exit 0
fi

# ---------------------------------------------------------------------------
# Live VM preflight checks
# ---------------------------------------------------------------------------
if [ "$SKIP_VIRTIOFS" = 0 ]; then
    [ -n "$VIRTIOFSD_BIN" ] \
        || die "virtiofsd not found (install with: sudo pacman -S virtiofsd, set REIMS_VIRTIOFSD, or pass --skip-virtiofs)"
    for tool in clang ld64.lld; do
        command -v "$tool" >/dev/null 2>&1 || die "missing host tool for vfsprobe: $tool"
    done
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

    # Mount share on guest and run read/write/xattr round-trip inside a signed
    # Mach-O .app bundle (TrackBVFSProbe.app) in the logged-in Aqua session so
    # macOS TCC evaluates a user app bundle (type 0) rather than an Apple
    # platform binary (/bin/sh or sshd-keygen-wrapper). On first run, if macOS
    # shows the one-time Network Volumes consent alert, click "Allow" via QMP.
    VFSPROBE_BIN="$ROOT/window/agent/out/vfsprobe"
    if [ ! -x "$VFSPROBE_BIN" ] || [ "$ROOT/window/agent/vfsprobe.c" -nt "$VFSPROBE_BIN" ]; then
        say "building guest arm64 Mach-O helper window/agent/out/vfsprobe"
        "$ROOT/window/agent/build.sh" vfsprobe || { say "FAIL (a): build.sh vfsprobe failed"; vfs_ok=0; }
    fi

    GUEST_PAYLOAD="trackb-guest-to-host-$(date +%s)-sip-on"
    PROBE_LABEL="com.corona.trackb-vfs-probe"
    PROBE_BUNDLE_ID="com.corona.trackb-vfs-probe"
    GUEST_MNT="/tmp/trackb-vfs-mnt"
    GUEST_CFG="/tmp/trackb-vfs-probe.cfg"
    GUEST_OUT="/tmp/trackb-vfs-probe.out"
    GUEST_RC="/tmp/trackb-vfs-probe.rc"
    GUEST_LAUNCH_LOG="/tmp/trackb-vfs-probe.launch.log"
    GUEST_PLIST="/tmp/com.corona.trackb-vfs-probe.plist"

    guest_vfs_log="$OUT/virtiofs-guest.log"
    : > "$guest_vfs_log"

    if [ "$vfs_ok" = 1 ]; then
        info_plist_raw=$(emit_vfsprobe_app_info_plist "$PROBE_BUNDLE_ID")
        vfsprobe_md5=$( (cat "$VFSPROBE_BIN"; printf '%s' "$info_plist_raw") | md5sum | awk '{print $1}' )
        info_plist_b64=$(printf '%s' "$info_plist_raw" \
            | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())')
        vfsprobe_b64=$(python3 -c 'import base64,sys; print(base64.b64encode(open(sys.argv[1],"rb").read()).decode())' "$VFSPROBE_BIN")
        probe_cfg_b64=$(emit_guest_vfs_probe_cfg "$GUEST_MNT" "$GUEST_PAYLOAD" "$XATTR_KEY" "$XATTR_VAL" "$GUEST_OUT" "$GUEST_RC" \
            | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())')

        # 1. Install/verify TrackBVFSProbe.app in guest ~/.corona/ (preserves TCC grant when unchanged)
        install_out=$(gssh /bin/sh -s -- "$vfsprobe_md5" "$PROBE_BUNDLE_ID" "$info_plist_b64" "$vfsprobe_b64" <<'GUEST_INSTALL' 2>&1
set -eu
WANT_MD5="$1"
BUNDLE_ID="$2"
INFO_B64="$3"
BIN_B64="$4"
APP="$HOME/.corona/TrackBVFSProbe.app"
BIN="$APP/Contents/MacOS/TrackBVFSProbe"
MD5_FILE="$HOME/.corona/vfsprobe.md5"

/bin/mkdir -p "$HOME/.corona"
HAVE_MD5=$(/bin/cat "$MD5_FILE" 2>/dev/null || true)
if [ "$HAVE_MD5" = "$WANT_MD5" ] && [ -x "$BIN" ] && /usr/bin/codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    echo "APP_INSTALL=cached ($APP)"
    exit 0
fi

TMP_APP="$HOME/.corona/.TrackBVFSProbe.app.new"
/bin/rm -rf "$TMP_APP"
/bin/mkdir -p "$TMP_APP/Contents/MacOS"
printf '%s' "$INFO_B64" | /usr/bin/base64 -D > "$TMP_APP/Contents/Info.plist"
printf '%s' "$BIN_B64" | /usr/bin/base64 -D > "$TMP_APP/Contents/MacOS/TrackBVFSProbe"
/bin/chmod 755 "$TMP_APP/Contents/MacOS/TrackBVFSProbe"
/usr/bin/xattr -dr com.apple.quarantine "$TMP_APP" >/dev/null 2>&1 || true

SIGN_MODE="adhoc"
KC="$HOME/Library/Keychains/corona-dev.keychain-db"
if [ -f "$KC" ] && /usr/bin/security unlock-keychain -p corona corona-dev.keychain >/dev/null 2>&1; then
    HASH=$(/usr/bin/security find-identity corona-dev.keychain 2>/dev/null | /usr/bin/awk '/corona-dev/{print $2; exit}')
    if [ -n "$HASH" ]; then
        /usr/bin/codesign --force --deep --sign "$HASH" --identifier "$BUNDLE_ID" --keychain "$KC" "$TMP_APP" 2>&1
        SIGN_MODE="corona-dev"
    fi
fi
if [ "$SIGN_MODE" = "adhoc" ]; then
    /usr/bin/codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$TMP_APP" 2>&1
fi
/usr/bin/codesign --verify --deep --strict "$TMP_APP" 2>&1
/bin/rm -rf "$APP"
/bin/mv "$TMP_APP" "$APP"
printf '%s\n' "$WANT_MD5" > "$MD5_FILE"

# Prime syspolicy/amfid on the freshly signed binary before Aqua launch
"$BIN" --nop >/dev/null 2>&1 || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
echo "APP_INSTALL=installed sign=$SIGN_MODE ($APP)"
GUEST_INSTALL
        ) || { vfs_ok=0; }
        printf '%s\n' "$install_out" >> "$guest_vfs_log"

        # Resolve guest home + uid for Aqua domain and app path
        guest_env=$(gssh '/bin/echo "$(/usr/bin/id -u) $HOME"' 2>/dev/null | tail -n 1 || true)
        GUEST_UID=${guest_env%% *}
        GUEST_HOME=${guest_env#* }
        GUEST_APP="$GUEST_HOME/.corona/TrackBVFSProbe.app"

        # 2. Mount virtiofs share once, then run TrackBVFSProbe.app in Aqua (gui/<uid>).
        #    If attempt 1 hits immediate EPERM without showing a TCC prompt (e.g. a
        #    stale denied entry persisted from an earlier cancelled prompt), reset
        #    SystemPolicyNetworkVolumes for com.corona.trackb-vfs-probe via built-in
        #    SIP-safe tccutil and retry once with the QMP Allow clicker loop.
        if [ "$vfs_ok" = 1 ] && [ -n "$GUEST_UID" ] && [ -n "$GUEST_HOME" ]; then
            direct_plist_b64=$(emit_guest_vfs_probe_plist "$PROBE_LABEL" "$GUEST_LAUNCH_LOG" \
                "$GUEST_APP/Contents/MacOS/TrackBVFSProbe" "$GUEST_CFG" \
                | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())')

            mount_out=$(gssh /bin/sh -s -- "$SHARE_TAG" "$GUEST_MNT" "$PROBE_LABEL" "$GUEST_UID" <<'GUEST_MOUNT' 2>&1
set +e
SHARE_TAG="$1"
MNT="$2"
LABEL="$3"
UID_NUM="$4"
DOMAIN="gui/$UID_NUM"

/bin/launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
/usr/bin/pkill -9 -f 'TrackBVFSProbe' >/dev/null 2>&1 || true
/bin/rm -f /tmp/trackb-vfs-probe.cfg /tmp/trackb-vfs-probe.out /tmp/trackb-vfs-probe.rc /tmp/trackb-vfs-probe.rc.tmp /tmp/trackb-vfs-probe.launch.log /tmp/com.corona.trackb-vfs-probe.plist

/bin/mkdir -p "$MNT"
if /sbin/mount | /usr/bin/grep -q "$MNT"; then
    /sbin/umount "$MNT" >/dev/null 2>&1 || /usr/sbin/diskutil unmount force "$MNT" >/dev/null 2>&1 || true
fi

/sbin/mount_virtiofs "$SHARE_TAG" "$MNT"
mrc=$?
if [ "$mrc" -ne 0 ]; then
    echo "MOUNT_VIRTIOFS_RC=$mrc"
    exit "$mrc"
fi

echo "--- guest virtiofs mount diagnostics ---"
/usr/bin/id
/sbin/mount -v | /usr/bin/grep -i virtiofs || /sbin/mount | /usr/bin/grep -i virtiofs || true
/usr/bin/stat "$MNT" || true
/usr/bin/stat "$MNT/host-to-guest.txt" || true
echo "--- end mount diagnostics ---"
exit 0
GUEST_MOUNT
            ) || vfs_ok=0
            printf '%s\n' "$mount_out" >> "$guest_vfs_log"

            run_vfs_probe_attempt() {
                local attempt=$1
                probe_done=0
                probe_rc=""
                tcc_clicks=0
                attempt_out=""

                local launch_out
                launch_out=$(gssh /bin/sh -s -- "$PROBE_LABEL" "$GUEST_UID" "$probe_cfg_b64" "$direct_plist_b64" "$attempt" <<'GUEST_LAUNCH' 2>&1
set +e
LABEL="$1"
UID_NUM="$2"
CFG_B64="$3"
PLIST_B64="$4"
ATTEMPT="$5"
DOMAIN="gui/$UID_NUM"

/bin/launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
/usr/bin/pkill -9 -f 'TrackBVFSProbe' >/dev/null 2>&1 || true
/bin/rm -f /tmp/trackb-vfs-probe.cfg /tmp/trackb-vfs-probe.out /tmp/trackb-vfs-probe.rc /tmp/trackb-vfs-probe.rc.tmp /tmp/trackb-vfs-probe.launch.log /tmp/com.corona.trackb-vfs-probe.plist

printf '%s' "$CFG_B64" | /usr/bin/base64 -D > /tmp/trackb-vfs-probe.cfg
/bin/chmod 644 /tmp/trackb-vfs-probe.cfg
printf '%s' "$PLIST_B64" | /usr/bin/base64 -D > /tmp/com.corona.trackb-vfs-probe.plist
/bin/chmod 644 /tmp/com.corona.trackb-vfs-probe.plist

echo "--- bootstrapping Aqua LaunchAgent $DOMAIN/$LABEL (TrackBVFSProbe.app, attempt $ATTEMPT) ---"
/bin/launchctl bootstrap "$DOMAIN" /tmp/com.corona.trackb-vfs-probe.plist 2>&1
brc=$?
if [ "$brc" -ne 0 ]; then
    echo "LAUNCHCTL_BOOTSTRAP_RC=$brc"
    exit "$brc"
fi
exit 0
GUEST_LAUNCH
                ) || { printf '%s\n' "$launch_out" >> "$guest_vfs_log"; return 1; }
                printf '%s\n' "$launch_out" >> "$guest_vfs_log"

                # Host-bounded poll loop (max 25s): waits for atomic PROBE_RC and
                # handles the one-time Network Volumes TCC dialog via QMP using
                # CoreGraphics window bounds from TrackBVFSProbe --windows.
                for step in $(seq 1 50); do
                    state=$(gssh 'if [ -f /tmp/trackb-vfs-probe.rc ]; then echo "DONE $(/bin/cat /tmp/trackb-vfs-probe.rc)"; elif [ -f /tmp/trackb-vfs-probe.out ]; then echo "RUNNING"; else echo "PENDING"; fi' 2>/dev/null | tail -n 1 || echo "PENDING")
                    case "$state" in
                        DONE*)
                            probe_done=1
                            probe_rc=${state#DONE }
                            break
                            ;;
                        RUNNING)
                            # Probe entered main() and is blocked on opendir()/open() -> check for TCC prompt
                            if [ "$step" -ge 3 ] && [ "$tcc_clicks" -lt 2 ]; then
                                win_list=$(gssh "\"$GUEST_APP/Contents/MacOS/TrackBVFSProbe\" --windows" 2>/dev/null || true)
                                win_info=$(printf '%s\n' "$win_list" | parse_tcc_prompt_window 2>/dev/null || true)
                                if [ -n "$win_info" ]; then
                                    tcc_clicks=$((tcc_clicks + 1))
                                    read -r sw sh wx wy ww wh owner <<< "$win_info"
                                    tcc_ppm="$OUT/tcc-prompt-a${attempt}-${tcc_clicks}.ppm"
                                    qmp_cmd "$QMP_SOCK" screendump "{\"filename\":\"$tcc_ppm\"}" >/dev/null 2>&1 || true
                                    sleep 0.3
                                    if [ -s "$tcc_ppm" ]; then
                                        btn=$(find_tcc_allow_button "$tcc_ppm" "$sw" "$sh" "$wx" "$wy" "$ww" "$wh" 2>/dev/null || true)
                                        if [ -n "$btn" ]; then
                                            read -r cx cy mode <<< "$btn"
                                            say "detected macOS TCC prompt (attempt $attempt, $owner ${ww}x${wh}+${wx}+${wy} on ${sw}x${sh}); clicking Allow at ${cx},${cy} (${mode})"
                                            printf 'TCC_PROMPT_CLICK=%d attempt=%d owner=%s bounds=%sx%s+%s+%s screen=%sx%s click=%s,%s mode=%s\n' \
                                                "$tcc_clicks" "$attempt" "$owner" "$ww" "$wh" "$wx" "$wy" "$sw" "$sh" "$cx" "$cy" "$mode" >> "$guest_vfs_log"
                                            python3 -I "$VMIN_PY" "$QMP_SOCK" click "$cx" "$cy" >/dev/null 2>&1 || true
                                            sleep 1.5
                                            continue
                                        fi
                                    fi
                                fi
                            fi
                            ;;
                    esac
                    sleep 0.5
                done

                attempt_out=$(gssh /bin/sh -s -- "$PROBE_LABEL" "$GUEST_UID" "$probe_done" <<'GUEST_COLLECT_ATTEMPT' 2>&1
set +e
LABEL="$1"
UID_NUM="$2"
PROBE_DONE="$3"
DOMAIN="gui/$UID_NUM"

if [ -f /tmp/trackb-vfs-probe.out ]; then
    /bin/cat /tmp/trackb-vfs-probe.out
else
    echo "PROBE_OUT_MISSING=1"
fi
if [ -f /tmp/trackb-vfs-probe.launch.log ] && [ -s /tmp/trackb-vfs-probe.launch.log ]; then
    echo "--- Aqua LaunchAgent log ---"
    /bin/cat /tmp/trackb-vfs-probe.launch.log
fi
if [ "$PROBE_DONE" != 1 ]; then
    echo "PROBE_TIMEOUT=1"
    /bin/launchctl print "$DOMAIN/$LABEL" 2>&1 | /usr/bin/head -n 30 || true
fi
/bin/launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
/usr/bin/pkill -9 -f 'TrackBVFSProbe' >/dev/null 2>&1 || true
GUEST_COLLECT_ATTEMPT
                )
                printf '%s\n' "$attempt_out" >> "$guest_vfs_log"
                return 0
            }

            probe_done=0
            probe_rc=""
            tcc_clicks=0
            attempt_out=""
            if [ "$vfs_ok" = 1 ]; then
                run_vfs_probe_attempt 1 || vfs_ok=0
                if [ "$vfs_ok" = 1 ] && [ "$probe_done" = 1 ] && [ "${probe_rc:-1}" != "0" ] && [ "$tcc_clicks" -eq 0 ] \
                    && printf '%s\n' "$attempt_out" | grep -q 'Operation not permitted'; then
                    say "Check (a) attempt 1 hit immediate EPERM without TCC prompt; resetting stale SystemPolicyNetworkVolumes entry via tccutil and retrying"
                    reset_out=$(gssh "/usr/bin/tccutil reset SystemPolicyNetworkVolumes '$PROBE_BUNDLE_ID'" 2>&1 || true)
                    printf 'TCCUTIL_RESET=%s\n' "$reset_out" >> "$guest_vfs_log"
                    sleep 1
                    run_vfs_probe_attempt 2 || vfs_ok=0
                fi
            fi

            # 4. Always unmount share (with retries + diskutil fallback) and clean temp files
            umount_out=$(gssh /bin/sh -s -- "$GUEST_MNT" "$PROBE_LABEL" "$GUEST_UID" <<'GUEST_UMOUNT_CLEANUP' 2>&1
set +e
MNT="$1"
LABEL="$2"
UID_NUM="$3"
DOMAIN="gui/$UID_NUM"

/bin/launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
/usr/bin/pkill -9 -f 'TrackBVFSProbe' >/dev/null 2>&1 || true
/bin/sleep 0.5

if /sbin/mount | /usr/bin/grep -q "$MNT"; then
    umount_ok=0
    last_err=""
    for _ in 1 2 3 4 5; do
        last_err=$(/sbin/umount "$MNT" 2>&1)
        if [ $? -eq 0 ] || ! /sbin/mount | /usr/bin/grep -q "$MNT"; then
            umount_ok=1
            break
        fi
        /bin/sleep 0.5
    done
    if [ "$umount_ok" != 1 ]; then
        du_out=$(/usr/sbin/diskutil unmount force "$MNT" 2>&1)
        if [ $? -eq 0 ] || ! /sbin/mount | /usr/bin/grep -q "$MNT"; then
            echo "UMOUNT_VIA_DISKUTIL=ok ($du_out)"
            umount_ok=1
        else
            echo "UMOUNT_RC=1 umount_err='$last_err' diskutil_err='$du_out'"
            /usr/sbin/lsof 2>/dev/null | /usr/bin/grep -F "$MNT" | /usr/bin/head -n 20 || true
        fi
    fi
fi
/bin/rm -f /tmp/trackb-vfs-probe.cfg /tmp/trackb-vfs-probe.out /tmp/trackb-vfs-probe.rc /tmp/trackb-vfs-probe.rc.tmp /tmp/trackb-vfs-probe.launch.log /tmp/com.corona.trackb-vfs-probe.plist
GUEST_UMOUNT_CLEANUP
            )
            [ -n "$umount_out" ] && printf '%s\n' "$umount_out" >> "$guest_vfs_log"

            if [ "$probe_done" != 1 ] || [ "${probe_rc:-1}" != "0" ]; then
                printf 'PROBE_RC=%s\n' "${probe_rc:-timeout}" >> "$guest_vfs_log"
                vfs_ok=0
                # Failure-only diagnostics AFTER probe exit & unmount: capture
                # window list via vfsprobe --windows and run /usr/bin/log show
                # under a pure POSIX /bin/sh 12s timeout (guest has no CLT python3),
                # filtered to probe/NetworkVolumes/virtiofs context lines.
                if [ "$probe_done" != 1 ]; then
                    qmp_cmd "$QMP_SOCK" screendump "{\"filename\":\"$OUT/tcc-timeout.ppm\"}" >/dev/null 2>&1 || true
                    win_dump=$(gssh "\"$GUEST_APP/Contents/MacOS/TrackBVFSProbe\" --windows" 2>&1 || true)
                    printf -- '--- on-screen windows at timeout ---\n%s\n' "$win_dump" >> "$guest_vfs_log"
                fi
                raw_fail_logs=$(gssh /bin/sh <<'GUEST_FAIL_LOGS' 2>&1 || true
set +e
TMP_LOG="/tmp/trackb-vfs-fail.log"
/bin/rm -f "$TMP_LOG"
/usr/bin/log show --last 60s --style compact --predicate 'subsystem == "com.apple.TCC" OR subsystem == "com.apple.sandbox.reporting" OR eventMessage CONTAINS[c] "virtiofs" OR eventMessage CONTAINS[c] "trackb-vfs" OR eventMessage CONTAINS[c] "TrackBVFSProbe"' > "$TMP_LOG" 2>&1 &
lpid=$!
waited=0
while /bin/kill -0 "$lpid" 2>/dev/null && [ "$waited" -lt 24 ]; do
    /bin/sleep 0.5
    waited=$((waited + 1))
done
if /bin/kill -0 "$lpid" 2>/dev/null; then
    /bin/kill "$lpid" 2>/dev/null || true
    /bin/sleep 0.5
    /bin/kill -9 "$lpid" 2>/dev/null || true
    echo "UNIFIED_LOG_TIMEOUT=12s"
fi
wait "$lpid" 2>/dev/null || true
[ -f "$TMP_LOG" ] && /bin/cat "$TMP_LOG"
/bin/rm -f "$TMP_LOG"
GUEST_FAIL_LOGS
                )
                {
                    echo "--- bounded failure unified log (last 60s, timeout 12s, filtered to probe/NetworkVolumes/virtiofs) ---"
                    printf '%s\n' "$raw_fail_logs" | filter_vfs_failure_logs
                } >> "$guest_vfs_log"
            else
                printf 'PROBE_RC=0\n' >> "$guest_vfs_log"
            fi
        fi
    fi

    guest_vfs_out=$(cat "$guest_vfs_log")
    printf '%s\n' "$guest_vfs_out"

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
