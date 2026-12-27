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

echo "==> [1/9] Building and running packer unit tests (0 warnings with -Wall -Wextra -Werror)"
"$CC" $CFLAGS -I"$appdir" -c "$appdir/packer.c" -o "$tmpdir/packer.o"
"$CC" $CFLAGS -I"$appdir" "$appdir/test_packer.c" "$tmpdir/packer.o" -o "$tmpdir/test_packer"
"$tmpdir/test_packer"

echo "==> [2/9] Verifying winstream relayout() -> corona_pack_windows wrapper (C11)"
cat > "$tmpdir/test_relayout_pack.c" <<'EOF'
#include "relayout_pack.h"
#include <stdio.h>
#include <stdlib.h>

static void fail(const char *msg)
{
	fprintf(stderr, "FAIL relayout_pack: %s\n", msg);
	exit(1);
}

static int overlaps(const struct relayout_item *a, const struct relayout_item *b)
{
	return a->lx < b->lx + b->w && b->lx < a->lx + a->w &&
	       a->ly < b->ly + b->h && b->ly < a->ly + a->h;
}

static void assert_valid_layout(int32_t disp_w, int32_t disp_h, int32_t menu_y,
                                const struct relayout_item *items, size_t n,
                                int expect_placed)
{
	int placed = 0;
	for (size_t i = 0; i < n; i++) {
		if (items[i].no_space) {
			if (items[i].lx != 0 || items[i].ly != menu_y)
				fail("overflow item not parked at (0, menu_y)");
			continue;
		}
		placed++;
		if (items[i].lx < 0 || items[i].ly < menu_y ||
		    items[i].lx + items[i].w > disp_w ||
		    items[i].ly + items[i].h > disp_h)
			fail("placed item out of usable canvas bounds");
		for (size_t j = i + 1; j < n; j++) {
			if (!items[j].no_space && overlaps(&items[i], &items[j]))
				fail("placed items overlap");
		}
	}
	if (placed != expect_placed)
		fail("unexpected placed count");
}

int main(void)
{
	/* 0. Empty list */
	if (relayout_pack_toplevels(1920, 1080, 30, NULL, 0) != 0)
		fail("empty list should return 0");

	/* 1. Single window at (0, menu_y) with default and adopted menu_y */
	struct relayout_item one[1] = {
		{ .id = 101, .pid = 10, .w = 1200, .h = 800 }
	};
	if (relayout_pack_toplevels(1920, 1080, 30, one, 1) != 1)
		fail("single window pack count != 1");
	if (one[0].lx != 0 || one[0].ly != 30 || one[0].no_space != 0)
		fail("single window not placed at (0, 30)");
	if (relayout_pack_toplevels(1920, 1080, 38, one, 1) != 1)
		fail("single window adopted menu_y pack count != 1");
	if (one[0].lx != 0 || one[0].ly != 38 || one[0].no_space != 0)
		fail("single window not placed at (0, 38)");

	/* 2. Two windows side by side */
	struct relayout_item two[2] = {
		{ .id = 201, .pid = 20, .w = 960, .h = 1050 },
		{ .id = 202, .pid = 21, .w = 960, .h = 1050 }
	};
	if (relayout_pack_toplevels(1920, 1080, 30, two, 2) != 2)
		fail("2-window pack count != 2");
	assert_valid_layout(1920, 1080, 30, two, 2, 2);

	/* 3. Three windows dwindle split (tall left + 2 stacked right) */
	struct relayout_item three[3] = {
		{ .id = 301, .pid = 30, .w = 960, .h = 525 },
		{ .id = 302, .pid = 31, .w = 960, .h = 1050 },
		{ .id = 303, .pid = 32, .w = 960, .h = 525 }
	};
	if (relayout_pack_toplevels(1920, 1080, 30, three, 3) != 3)
		fail("3-window dwindle pack count != 3");
	assert_valid_layout(1920, 1080, 30, three, 3, 3);

	/* 4. Four windows 2x2 grid */
	struct relayout_item four[4] = {
		{ .id = 401, .pid = 40, .w = 960, .h = 525 },
		{ .id = 402, .pid = 41, .w = 960, .h = 525 },
		{ .id = 403, .pid = 42, .w = 960, .h = 525 },
		{ .id = 404, .pid = 43, .w = 960, .h = 525 }
	};
	if (relayout_pack_toplevels(1920, 1080, 30, four, 4) != 4)
		fail("4-window grid pack count != 4");
	assert_valid_layout(1920, 1080, 30, four, 4, 4);

	/* 5. Overflow: 2 fill the screen, 3rd gets no_space=1 at (0, menu_y) */
	struct relayout_item over[3] = {
		{ .id = 501, .pid = 50, .w = 1200, .h = 1050 },
		{ .id = 502, .pid = 51, .w = 720,  .h = 1050 },
		{ .id = 503, .pid = 52, .w = 600,  .h = 600  }
	};
	if (relayout_pack_toplevels(1920, 1080, 30, over, 3) != 2)
		fail("overflow pack count != 2");
	assert_valid_layout(1920, 1080, 30, over, 3, 2);
	if (over[2].no_space != 1 || over[2].lx != 0 || over[2].ly != 30)
		fail("overflow 3rd window did not report no_space=1 at (0, 30)");

	/* 6. Single oversized window gets no_space=1 (no silent clamp) */
	struct relayout_item big[1] = {
		{ .id = 601, .pid = 60, .w = 1920, .h = 1060 }
	};
	if (relayout_pack_toplevels(1920, 1080, 30, big, 1) != 0)
		fail("oversized single window should not fit");
	assert_valid_layout(1920, 1080, 30, big, 1, 0);

	printf("PASS relayout_pack wrapper tests (single, 2/3/4-window MaxRects, overflow, oversized)\n");
	return 0;
}
EOF
"$CC" $CFLAGS -I"$root/window/agent" -I"$appdir" "$tmpdir/test_relayout_pack.c" "$tmpdir/packer.o" -o "$tmpdir/test_relayout_pack"
"$tmpdir/test_relayout_pack"

echo "==> [3/9] Verifying window/agent/build.sh winstream freestanding arm64 Mach-O build"
grep -q 'relayout_pack_toplevels' "$root/window/agent/winstream.c" || {
	echo "FAIL: winstream.c does not call relayout_pack_toplevels" >&2
	exit 1
}
! grep -q 'struct fr f\[40\]' "$root/window/agent/winstream.c" || {
	echo "FAIL: legacy guillotine struct fr f[40] still present in winstream.c" >&2
	exit 1
}
build_log="$tmpdir/winstream-build.log"
(cd "$root/window/agent" && ./build.sh winstream) >"$build_log" 2>&1
cat "$build_log"
if grep -qi 'warning:' "$build_log"; then
	echo "FAIL: compiler warnings during winstream build" >&2
	exit 1
fi
test -x "$root/window/agent/out/winstream"
llvm-otool -hv "$root/window/agent/out/winstream" | grep -q 'ARM64' || {
	echo "FAIL: winstream is not an ARM64 Mach-O binary" >&2
	exit 1
}
llvm-otool -l "$root/window/agent/out/winstream" | grep -q 'LC_CODE_SIGNATURE' || {
	echo "FAIL: winstream missing LC_CODE_SIGNATURE" >&2
	exit 1
}
echo "PASS winstream arm64 Mach-O build (0 warnings, ad-hoc signed)"

echo "==> [4/9] Building and running handoff-proto unit tests (wire sizes, URL allowlist, virtiofs path, rich clipboard)"
"$CC" $CFLAGS -I"$appdir" "$appdir/test_handoff_proto.c" -o "$tmpdir/test_handoff_proto"
"$tmpdir/test_handoff_proto"

echo "==> [5/9] Validating Info.plist.in and LaunchAgent plist template"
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
assert cfg.get("SharedFilesMountPath") == "/Volumes/CoronaHost", "default shared mount should be /Volumes/CoronaHost"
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

echo "==> [6/9] Verifying handoff-proto.h strict C11 compilation & message constants"
cat > "$tmpdir/check_proto.c" <<'EOF'
#include "handoff-proto.h"
#include <stdio.h>

int main(void)
{
	struct cw_handoff_caps caps = { CW_HANDOFF_PROTO_VERSION, CW_CAP_RICH_CLIP };
	struct cw_open_url u = { 1, 0, 19, 0 };
	struct cw_open_file f = { 2, CW_OPEN_FILE_VIRTIOFS_REL, 12, 0, 0, 0 };
	struct cw_app_catalog c = { 3, 1, 0, CW_CAT_FLAG_FULL };
	struct cw_app_entry e = { 0, 16, 6, 24, 0 };
	struct cw_launch_app l = { 4, CW_LAUNCH_ACTIVATE, 16, 0, 0, 0 };

	if (CW_OPEN_URL != 32 || CW_OPEN_FILE != 33 ||
	    CW_APP_CATALOG != 34 || CW_CLIP_SYNC != 36 ||
	    CW_LAUNCH_APP != 132 || CW_HANDOFF_CAPS != 135)
		return 1;

	size_t ws = cw_app_entry_wire_size(&e);
	if ((ws % 4u) != 0 || ws < sizeof(e) + 16u + 6u + 24u)
		return 2;

	printf("PASS handoff-proto.h C11 check (caps=%zu u=%zu f=%zu c=%zu e=%zu l=%zu wire=%zu)\n",
	       sizeof(caps), sizeof(u), sizeof(f), sizeof(c), sizeof(e), sizeof(l), ws);
	return 0;
}
EOF
"$CC" $CFLAGS -I"$appdir" "$tmpdir/check_proto.c" -o "$tmpdir/check_proto"
"$tmpdir/check_proto"

echo "==> [7/9] Verifying LaunchAgent Makefile render/install/uninstall into temp staging dir"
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

echo "==> [8/9] Verifying handoff_apple.m Linux build guard (0 warnings)"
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

echo "==> [9/9] Verifying architecture documentation and SPDX headers"
test -s "$root/docs/corona-architecture.md"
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
	"$root/window/agent/relayout_pack.h" \
	"$root/docs/corona-architecture.md" \
	"$here/agent-app-offline.sh"
do
	grep -q "SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later" "$f" || {
		echo "FAIL: missing SPDX header in $f" >&2
		exit 1
	}
done
echo "PASS SPDX headers verified"

echo "ALL OFFLINE CHECKS PASSED"
