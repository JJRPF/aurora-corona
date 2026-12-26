#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline verification suite for CoronaAgent.app (packer, handoff-proto,
# LaunchAgent & Info.plist templates, and Linux build guard).
# Starts NO VM and modifies NO live host state.
#
# Recommended serialized invocation:
#   flock -w 600 ~/.cache/corona-test.lock timeout 300 bash window/test/agent-app-offline.sh

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
appdir="$root/window/agent-app"
tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/corona-agent-app-test.XXXXXX")"
trap 'rm -rf "$tmpdir"' EXIT

CC="${CC:-cc}"
CFLAGS="-O2 -Wall -Wextra -Werror -Wpedantic -std=c11"

echo "==> [1/6] Building and running packer unit tests (0 warnings with -Wall -Wextra -Werror)"
"$CC" $CFLAGS -I"$appdir" -c "$appdir/packer.c" -o "$tmpdir/packer.o"
"$CC" $CFLAGS -I"$appdir" "$appdir/test_packer.c" "$tmpdir/packer.o" -o "$tmpdir/test_packer"
"$tmpdir/test_packer"

echo "==> [2/6] Building and running handoff-proto unit tests (wire sizes, URL allowlist, virtiofs path, rich clipboard)"
"$CC" $CFLAGS -I"$appdir" "$appdir/test_handoff_proto.c" -o "$tmpdir/test_handoff_proto"
"$tmpdir/test_handoff_proto"

echo "==> [3/6] Validating Info.plist.in and LaunchAgent plist template"
if command -v xmllint >/dev/null 2>&1; then
	xmllint --noout "$appdir/Info.plist.in"
	xmllint --noout "$appdir/org.aurora-silicon.corona.agent.plist.in"
	echo "PASS xmllint --noout Info.plist.in & org.aurora-silicon.corona.agent.plist.in"
fi

python3 - "$appdir/Info.plist.in" "$appdir/org.aurora-silicon.corona.agent.plist.in" <<'PY'
import plistlib
import sys
import xml.etree.ElementTree as ET

info_path, la_path = sys.argv[1], sys.argv[2]
for p in (info_path, la_path):
    ET.parse(p)

with open(info_path, "rb") as f:
    info = plistlib.load(f)

assert info.get("CFBundleIdentifier") == "org.aurora-silicon.corona.agent", "unexpected bundle ID"
assert info.get("LSUIElement") is True, "LSUIElement must be true"
assert info.get("CFBundlePackageType") == "APPL", "CFBundlePackageType must be APPL"
cfg = info.get("CoronaHandoffConfig", {})
assert cfg.get("SharedFilesMountPath") == "/Volumes/LinuxHome", "default shared mount should be /Volumes/LinuxHome"
assert cfg.get("EnableRichClipboard") is True, "EnableRichClipboard must be true"

schemes = set()
for entry in info.get("CFBundleURLTypes", []):
    for s in entry.get("CFBundleURLSchemes", []):
        schemes.add(s)
for req in ("http", "https", "mailto"):
    assert req in schemes, f"missing URL scheme: {req}"

doc_types = info.get("CFBundleDocumentTypes", [])
assert len(doc_types) >= 1, "missing CFBundleDocumentTypes"

with open(la_path, "rb") as f:
    la = plistlib.load(f)

assert la.get("Label") == "org.aurora-silicon.corona.agent", "LaunchAgent Label mismatch"
assert la.get("RunAtLoad") is True, "LaunchAgent RunAtLoad must be true"
assert la.get("LimitLoadToSessionType") == "Aqua", "LaunchAgent must target Aqua GUI session"
args = la.get("ProgramArguments", [])
assert "@CORONA_AGENT_EXEC@" in args and "@CORONA_SHARED_MOUNT@" in args, "missing placeholders"
assert all("/Users/" not in str(a) and "/home/" not in str(a) for a in args), "no hardcoded user paths"

print(f"PASS plistlib validation (schemes={sorted(schemes)}, doc_types={len(doc_types)}, LaunchAgent=OK)")
PY

echo "==> [4/6] Verifying LaunchAgent Makefile render/install/uninstall into temp staging dir"
make -C "$appdir" --no-print-directory install-launchagent \
	LAUNCH_AGENTS_DIR="$tmpdir/LaunchAgents" \
	CORONA_LOG_PATH="$tmpdir/Logs/CoronaAgent.log" >/dev/null
test -f "$tmpdir/LaunchAgents/org.aurora-silicon.corona.agent.plist"
if command -v xmllint >/dev/null 2>&1; then
	xmllint --noout "$tmpdir/LaunchAgents/org.aurora-silicon.corona.agent.plist"
fi
make -C "$appdir" --no-print-directory uninstall-launchagent \
	LAUNCH_AGENTS_DIR="$tmpdir/LaunchAgents" >/dev/null
test ! -e "$tmpdir/LaunchAgents/org.aurora-silicon.corona.agent.plist"
echo "PASS LaunchAgent render/install/uninstall lifecycle verified"

echo "==> [5/6] Verifying handoff_apple.m Linux build guard (0 warnings)"
"$CC" $CFLAGS -I"$appdir" -x c "$appdir/handoff_apple.m" -o "$tmpdir/check_handoff_linux"
set +e
"$tmpdir/check_handoff_linux" >/dev/null 2>&1
rc=$?
set -e
if [ "$rc" -ne 78 ]; then
	echo "FAIL: expected Linux stub exit code 78, got $rc" >&2
	exit 1
fi
echo "PASS handoff_apple.m Linux guard compiled and returned EX_CONFIG (78)"

echo "==> [6/6] Verifying SPDX headers across agent-app and test files"
for f in \
	"$appdir/Info.plist.in" \
	"$appdir/org.aurora-silicon.corona.agent.plist.in" \
	"$appdir/packer.h" \
	"$appdir/packer.c" \
	"$appdir/handoff-proto.h" \
	"$appdir/handoff_apple.m" \
	"$appdir/Makefile" \
	"$appdir/test_packer.c" \
	"$appdir/test_handoff_proto.c" \
	"$here/agent-app-offline.sh"
do
	grep -q "SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later" "$f" || {
		echo "FAIL: missing SPDX header in $f" >&2
		exit 1
	}
done
echo "PASS SPDX headers verified"

echo "ALL OFFLINE CHECKS PASSED"
