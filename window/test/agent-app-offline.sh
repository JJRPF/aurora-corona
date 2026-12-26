#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline verification suite for Phase 1 CoronaAgent.app foundation.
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

echo "==> [1/5] Building and running packer unit tests (0 warnings with -Wall -Wextra -Werror)"
"$CC" $CFLAGS -I"$appdir" -c "$appdir/packer.c" -o "$tmpdir/packer.o"
"$CC" $CFLAGS -I"$appdir" "$appdir/test_packer.c" "$tmpdir/packer.o" -o "$tmpdir/test_packer"
"$tmpdir/test_packer"

echo "==> [2/5] Validating Info.plist.in XML and required CoronaAgent.app keys"
if command -v xmllint >/dev/null 2>&1; then
	xmllint --noout "$appdir/Info.plist.in"
	echo "PASS xmllint --noout Info.plist.in"
fi

python3 - "$appdir/Info.plist.in" <<'PY'
import plistlib
import sys
import xml.etree.ElementTree as ET

path = sys.argv[1]
ET.parse(path)
with open(path, "rb") as f:
    data = plistlib.load(f)

assert data.get("CFBundleIdentifier") == "org.aurora-silicon.corona.agent", "unexpected bundle ID"
assert data.get("LSUIElement") is True, "LSUIElement must be true"
assert data.get("CFBundlePackageType") == "APPL", "CFBundlePackageType must be APPL"

url_types = data.get("CFBundleURLTypes", [])
schemes = set()
for entry in url_types:
    for s in entry.get("CFBundleURLSchemes", []):
        schemes.add(s)
for req in ("http", "https", "mailto"):
    assert req in schemes, f"missing URL scheme: {req}"

doc_types = data.get("CFBundleDocumentTypes", [])
assert len(doc_types) >= 1, "missing CFBundleDocumentTypes"
utis = set()
for entry in doc_types:
    for u in entry.get("LSItemContentTypes", []):
        utis.add(u)
assert "public.item" in utis or "public.data" in utis, "missing generic document UTI"

print(f"PASS plistlib validation (schemes={sorted(schemes)}, doc_types={len(doc_types)})")
PY

echo "==> [3/5] Verifying handoff-proto.h strict C11 compilation & message constants"
cat > "$tmpdir/check_proto.c" <<'EOF'
#include "handoff-proto.h"
#include <stdio.h>

int main(void)
{
	struct cw_open_url u = { 1, 0, 19, 0 };
	struct cw_open_file f = { 2, CW_OPEN_FILE_VIRTIOFS_REL, 12, 0, 0, 0 };
	struct cw_app_catalog c = { 3, 1, 0, CW_CAT_FLAG_FULL };
	struct cw_app_entry e = { 0, 16, 6, 24, 0 };
	struct cw_launch_app l = { 4, CW_LAUNCH_ACTIVATE, 16, 0, 0, 0 };

	if (CW_OPEN_URL != 32 || CW_OPEN_FILE != 33 ||
	    CW_APP_CATALOG != 34 || CW_LAUNCH_APP != 132)
		return 1;

	size_t ws = cw_app_entry_wire_size(&e);
	if ((ws % 4u) != 0 || ws < sizeof(e) + 16u + 6u + 24u)
		return 2;

	printf("PASS handoff-proto.h C11 check (u=%zu f=%zu c=%zu e=%zu l=%zu wire=%zu)\n",
	       sizeof(u), sizeof(f), sizeof(c), sizeof(e), sizeof(l), ws);
	return 0;
}
EOF
"$CC" $CFLAGS -I"$appdir" "$tmpdir/check_proto.c" -o "$tmpdir/check_proto"
"$tmpdir/check_proto"

echo "==> [4/5] Verifying handoff_apple.m Linux build guard (0 warnings)"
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

echo "==> [5/5] Verifying architecture documentation and SPDX headers"
test -s "$root/docs/corona-architecture.md"
for f in \
	"$appdir/Info.plist.in" \
	"$appdir/packer.h" \
	"$appdir/packer.c" \
	"$appdir/handoff-proto.h" \
	"$appdir/handoff_apple.m" \
	"$appdir/Makefile" \
	"$appdir/test_packer.c" \
	"$root/docs/corona-architecture.md" \
	"$here/agent-app-offline.sh"
do
	grep -q "SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later" "$f" || {
		echo "FAIL: missing SPDX header in $f" >&2
		exit 1
	}
done
echo "PASS docs and SPDX headers verified"

echo "ALL OFFLINE CHECKS PASSED"
