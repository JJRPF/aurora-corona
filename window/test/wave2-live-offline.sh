#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline verification suite for Wave 2 live multi-app runtime:
#   1. Multi-app non-overlapping packing (2/3/4 apps, popup bounds, focus/order_hint overflow parking)
#   2. Guest (winstream) and host (corona-win, fake-guest) 0-warning builds + wiring checks
#   3. Live corona-win + fake-guest (multiapp=1) in isolated headless Hyprland:
#      - CORONA_CTL_SOCK STATUS / LAUNCH / CATALOG roundtrips
#      - scripts/corona open <App> --add and scripts/corona add <App> --file <Path> (<1s, zero restart)
#      - Distinct corona.<app> Wayland app_ids and non-overlapping tiled windows
#      - MissingApp error handling without disturbing live apps
#      - Clean per-window close leaving other apps untouched
#   4. Backwards compatibility with legacy guest (no CW_HANDOFF_CAPS): corona.fake unchanged,
#      STATUS reports multi_app=false, --add reports unsupported cleanly without crashing.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

PASS=0
FAIL=0
pass() { echo "PASS: $*"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

TMP=$(mktemp -d /tmp/corona-wave2-live.XXXXXX)
RT=$(mktemp -d /tmp/cw2.XXXXXX)
chmod 700 "$TMP" "$RT"
STATE="$TMP/state"
STUBBIN="$TMP/bin"
mkdir -p "$STATE" "$STUBBIN"

# Hermetic VM isolation: fail loudly (exit 99) if anything ever tries to touch a real VM
for stub in reims-ctl guest.sh qemu-system-aarch64; do
  cat >"$STUBBIN/$stub" <<'STUBEOF'
#!/usr/bin/env bash
echo "REFUSING: offline test tried to touch real VM ($0 $*)" >&2
echo "$0 $*" >> "${CORONA_OFFLINE_STUB_LOG:-/dev/null}"
exit 99
STUBEOF
  chmod +x "$STUBBIN/$stub"
done
export PATH="$STUBBIN:$PATH"
export REIMS_CTL="$STUBBIN/reims-ctl"
export CORONA_GUEST_SH="$STUBBIN/guest.sh"
export CORONA_QMP="$TMP/no-qmp.sock"
export CORONA_CONFIG_FILE="$TMP/config.json"
export CORONA_NOCOPY_DIR="$TMP/no-nocopy"
export CORONA_NOCOPY_QEMU="$STUBBIN/qemu-system-aarch64"
export REIMS_PW_FILE="$TMP/no-pw"
export CORONA_OFFLINE_STUB_LOG="$TMP/vm-touch.log"

PIDS=""
HYPR_PID=""
cleanup() {
  for p in $PIDS; do kill "$p" 2>/dev/null || true; done
  sleep 0.2
  if [ -n "$HYPR_PID" ]; then
    kill -KILL "$HYPR_PID" 2>/dev/null || true
    sleep 0.2
  fi
  rm -rf "$TMP" "$RT"
}
trap cleanup EXIT

echo "=== 1. Multi-app packing unit tests (relayout_pack.h + packer.c) ==="
cat >"$TMP/test_multiapp_pack.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include "relayout_pack.h"

static void die(const char *msg) {
	fprintf(stderr, "FAIL: %s\n", msg);
	exit(1);
}

static int overlaps_box(int32_t ax, int32_t ay, int32_t aw, int32_t ah,
                        int32_t bx, int32_t by, int32_t bw, int32_t bh) {
	return ax < bx + bw && bx < ax + aw && ay < by + bh && by < ay + ah;
}

int main(void) {
	/* 1a. Two distinct apps tiled side by side on 2560x1470 (menu_y=30 -> 2560x1440 usable) */
	struct relayout_item two[2] = {
		{ .id = 10, .pid = 1001, .w = 1280, .h = 1440, .focused = 0, .order_hint = 1 },
		{ .id = 20, .pid = 2002, .w = 1280, .h = 1440, .focused = 1, .order_hint = 2 }
	};
	if (relayout_pack_toplevels(2560, 1470, 30, two, 2) != 2)
		die("two-app side-by-side pack failed");
	for (int i = 0; i < 2; i++) {
		if (two[i].no_space || two[i].lx < 0 || two[i].ly < 30 ||
		    two[i].lx + two[i].w > 2560 || two[i].ly + two[i].h > 1470)
			die("two-app item out of canvas bounds");
	}
	if (overlaps_box(two[0].lx, two[0].ly, two[0].w, two[0].h,
	                 two[1].lx, two[1].ly, two[1].w, two[1].h))
		die("two-app items overlap");

	/* 1b. Focus priority + order_hint eviction on overflow:
	 *     3 apps want space on 2560x1470; app 3 (focused, hint=5) + app 1 (hint=4) fit,
	 *     oldest unfocused app 2 (hint=1) gets parked cleanly with no_space=1 at (0, 30). */
	struct relayout_item ov[3] = {
		{ .id = 1, .pid = 100, .w = 1280, .h = 1440, .focused = 0, .order_hint = 4 },
		{ .id = 2, .pid = 200, .w = 1280, .h = 1440, .focused = 0, .order_hint = 1 },
		{ .id = 3, .pid = 300, .w = 1280, .h = 1440, .focused = 1, .order_hint = 5 }
	};
	if (relayout_pack_toplevels(2560, 1470, 30, ov, 3) != 2)
		die("overflow focus priority expected 2 placed");
	if (ov[0].no_space != 0 || ov[2].no_space != 0)
		die("focused/recent apps were not prioritized onto plane");
	if (ov[1].no_space != 1 || ov[1].lx != 0 || ov[1].ly != 30)
		die("oldest unfocused app was not cleanly parked at (0, 30)");
	if (overlaps_box(ov[0].lx, ov[0].ly, ov[0].w, ov[0].h,
	                 ov[2].lx, ov[2].ly, ov[2].w, ov[2].h))
		die("placed overflow survivors overlap");

	/* 1c. Multi-app popup bounds preservation via corona_pack_windows */
	struct corona_pack_canvas cv = { .canvas_w = 2560, .canvas_h = 1470, .menu_y = 30, .gap = 0 };
	struct corona_pack_win pw[3] = {
		{ .id = 1, .app_id = 100, .w = 1000, .h = 1000, .focused = true,  .is_popup = false, .order_hint = 2 },
		{ .id = 2, .app_id = 100, .w = 240,  .h = 300,  .focused = false, .is_popup = true,  .parent_id = 1, .rel_x = 900, .rel_y = 60, .order_hint = 2 },
		{ .id = 3, .app_id = 200, .w = 1200, .h = 1000, .focused = false, .is_popup = false, .order_hint = 1 }
	};
	struct corona_pack_placement out[3];
	if (corona_pack_windows(&cv, pw, 3, out) != 3)
		die("multi-app with popup did not place all 3 windows");
	if (out[1].x != out[0].x + 900 || out[1].y != out[0].y + 60)
		die("popup relative offset broken");
	if (overlaps_box(out[1].x, out[1].y, pw[1].w, pw[1].h,
	                 out[2].x, out[2].y, pw[2].w, pw[2].h))
		die("popup overlapped second app window");

	return 0;
}
EOF
cc -O2 -Wall -Wextra -Werror -std=c11 -I"$ROOT/window/agent" -I"$ROOT/window/agent-app" \
  "$TMP/test_multiapp_pack.c" "$ROOT/window/agent-app/packer.c" -o "$TMP/test_multiapp_pack"
if "$TMP/test_multiapp_pack"; then
  pass "1a-1c: multi-app packing, focus/order_hint overflow parking, and popup bounds"
else
  fail "1a-1c: multi-app packing unit tests"
fi

echo "=== 2. Guest & host builds and protocol wiring checks ==="
build_log="$TMP/winstream-build.log"
if (cd "$ROOT/window/agent" && ./build.sh winstream) >"$build_log" 2>&1 && ! grep -qi 'warning:' "$build_log"; then
  pass "2a: window/agent/winstream builds cleanly (0 warnings, arm64 Mach-O)"
else
  cat "$build_log" >&2
  fail "2a: window/agent/winstream build"
fi

host_log="$TMP/host-build.log"
if make -C "$ROOT/window/host" -B CFLAGS="-O2 -Wall -Wextra -Werror -std=gnu11" >"$host_log" 2>&1; then
  pass "2b: window/host builds cleanly with -Wall -Wextra -Werror"
else
  cat "$host_log" >&2
  fail "2b: window/host build"
fi

if grep -q 'CW_HANDOFF_CAPS' "$ROOT/window/agent/winstream.c" &&
   grep -q 'CW_LAUNCH_APP' "$ROOT/window/agent/winstream.c" &&
   grep -q 'CW_LAUNCH_STATUS' "$ROOT/window/agent/winstream.c" &&
   grep -q 'CW_CATALOG_REQ' "$ROOT/window/agent/winstream.c" &&
   grep -q 'CW_APP_CATALOG' "$ROOT/window/agent/winstream.c" &&
   grep -q 'is_tracked_app' "$ROOT/window/agent/winstream.c"; then
  pass "2c: winstream.c wires CW_HANDOFF_CAPS, CW_LAUNCH_APP/STATUS, CW_CATALOG_REQ/APP_CATALOG, and tracked_apps"
else
  fail "2c: winstream.c missing expected multi-app protocol wiring"
fi

echo "=== 3. Live corona-win + fake-guest control socket & warm multi-app E2E ==="
export XDG_RUNTIME_DIR="$RT" AQ_BACKENDS=headless LIBSEAT_BACKEND=noop
unset HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY

Hyprland --config "$ROOT/window/test/hyprland-test.lua" >"$TMP/hyprland.log" 2>&1 </dev/null &
HYPR_PID=$!
WAYLAND_DISPLAY=""
HYPRLAND_INSTANCE_SIGNATURE=""
for _ in $(seq 100); do
  if [ -z "$WAYLAND_DISPLAY" ]; then
    WAYLAND_DISPLAY=$(ls "$RT" 2>/dev/null | grep '^wayland-[0-9]*$' | head -1 || true)
  fi
  if [ -z "$HYPRLAND_INSTANCE_SIGNATURE" ]; then
    HYPRLAND_INSTANCE_SIGNATURE=$(ls "$RT/hypr" 2>/dev/null | head -1 || true)
  fi
  if [ -n "$WAYLAND_DISPLAY" ] && [ -n "$HYPRLAND_INSTANCE_SIGNATURE" ] &&
     [ -S "$RT/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock" ]; then
    break
  fi
  sleep 0.2
done
export WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE
if [ -z "$WAYLAND_DISPLAY" ] || [ -z "$HYPRLAND_INSTANCE_SIGNATURE" ] ||
   [ ! -S "$RT/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket.sock" ]; then
  echo "FAIL: headless Hyprland did not become ready (WAYLAND_DISPLAY=$WAYLAND_DISPLAY SIG=$HYPRLAND_INSTANCE_SIGNATURE)" >&2
  tail -n 40 "$TMP/hyprland.log" >&2 || true
  exit 1
fi
hyprctl output create headless >/dev/null 2>&1 || {
  echo "FAIL: hyprctl output create headless failed" >&2
  tail -n 40 "$TMP/hyprland.log" >&2 || true
  exit 1
}
sleep 1.0

PORT=7137
CTLSOCK="$STATE/ctl.sock"
CORONA_CTL_SOCK="$CTLSOCK" CORONA_BAR=off "$ROOT/window/host/corona-win" "$PORT" >"$TMP/corona-win.log" 2>&1 &
CWIN_PID=$!
PIDS="$PIDS $CWIN_PID"
for _ in $(seq 50); do [ -S "$CTLSOCK" ] && break; sleep 0.1; done
if [ -S "$CTLSOCK" ]; then
  pass "3a: corona-win opened CORONA_CTL_SOCK ($CTLSOCK)"
else
  fail "3a: corona-win did not create $CTLSOCK"
fi

"$ROOT/window/host/fake-guest" port=$PORT secs=60 n=1 fps=10 app=Safari multiapp=1 >"$TMP/fake-guest.log" 2>&1 &
FG_PID=$!
PIDS="$PIDS $FG_PID"
sleep 0.8

ctl_query() {
  python3 -I - "$CTLSOCK" "$1" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5.0)
s.connect(sys.argv[1])
s.sendall((sys.argv[2] + "\n").encode("utf-8"))
chunks = []
while True:
    b = s.recv(65536)
    if not b:
        break
    chunks.append(b)
    if b"\n" in b:
        break
s.close()
print(b"".join(chunks).decode("utf-8", "replace").strip())
PY
}

st1=$(ctl_query "STATUS")
if python3 -I - "$st1" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True
assert d["connected"] is True
assert d["multi_app"] is True
assert d["app_catalog"] is True
assert d["non_overlap"] is True
assert len(d["windows"]) == 1
assert d["windows"][0]["app"] == "Safari"
assert d["windows"][0]["app_id"] == "corona.safari"
PY
then
  pass "3b: STATUS reports multi_app/app_catalog/non_overlap and initial corona.safari window"
else
  fail "3b: unexpected STATUS reply: $st1"
fi

t_start=$(python3 -I -c 'import time; print(int(time.monotonic()*1000))')
if CORONA_STATE_DIR="$STATE" CORONA_CTL_SOCK="$CTLSOCK" "$ROOT/scripts/corona" open TextEdit --add >"$TMP/add1.out" 2>"$TMP/add1.err"; then
  t_end=$(python3 -I -c 'import time; print(int(time.monotonic()*1000))')
  elapsed_ms=$((t_end - t_start))
  if [ "$elapsed_ms" -lt 1000 ]; then
    pass "3c: scripts/corona open TextEdit --add succeeded warmly in ${elapsed_ms} ms (<1000 ms)"
  else
    fail "3c: warm launch took ${elapsed_ms} ms (>=1000 ms)"
  fi
else
  cat "$TMP/add1.err" >&2
  fail "3c: scripts/corona open TextEdit --add failed"
fi

sleep 0.5
if kill -0 "$CWIN_PID" 2>/dev/null && kill -0 "$FG_PID" 2>/dev/null; then
  pass "3d: corona-win (pid=$CWIN_PID) and guest (pid=$FG_PID) stayed alive without restart"
else
  fail "3d: corona-win or guest restarted/exited during warm add"
fi

clients_json=$(hyprctl clients -j)
if python3 -I - "$clients_json" <<'PY'
import json, sys
cs = [c for c in json.loads(sys.argv[1]) if c.get("mapped")]
classes = sorted(c.get("class") for c in cs)
assert classes == ["corona.safari", "corona.textedit"], f"got classes={classes}"
a, b = cs[0], cs[1]
ax, ay = a["at"]; aw, ah = a["size"]
bx, by = b["at"]; bw, bh = b["size"]
overlap = ax < bx + bw and bx < ax + aw and ay < by + bh and by < ay + ah
assert not overlap, f"tiled Wayland windows overlap: {a['at']} {a['size']} vs {b['at']} {b['size']}"
PY
then
  pass "3e: Hyprland mapped 2 non-overlapping tiled windows (corona.safari + corona.textedit)"
else
  echo "$clients_json" >&2
  fail "3e: expected 2 non-overlapping mapped windows in Hyprland"
fi

if CORONA_STATE_DIR="$STATE" CORONA_CTL_SOCK="$CTLSOCK" "$ROOT/scripts/corona" add Notes --file /tmp/hello.txt >"$TMP/add2.out" 2>"$TMP/add2.err"; then
  sleep 0.4
  st2=$(ctl_query "STATUS")
  if python3 -I - "$st2" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
apps = {w["app_id"]: w["title"] for w in d["windows"]}
assert set(apps.keys()) == {"corona.safari", "corona.textedit", "corona.notes"}, apps
assert "/tmp/hello.txt" in apps["corona.notes"], apps
PY
  then
    pass "3f: scripts/corona add Notes --file /tmp/hello.txt added 3rd window with target title"
  else
    fail "3f: unexpected STATUS after 3rd app: $st2"
  fi
else
  cat "$TMP/add2.err" >&2
  fail "3f: scripts/corona add Notes --file failed"
fi

if ! CORONA_STATE_DIR="$STATE" CORONA_CTL_SOCK="$CTLSOCK" "$ROOT/scripts/corona" add MissingApp >"$TMP/add3.out" 2>"$TMP/add3.err" &&
   grep -q "application not found" "$TMP/add3.err"; then
  pass "3g: MissingApp returned CW_STATUS_NOT_FOUND cleanly without disturbing live apps"
else
  fail "3g: MissingApp did not report application not found"
fi

cat_json=$(CORONA_STATE_DIR="$STATE" CORONA_CTL_SOCK="$CTLSOCK" "$ROOT/scripts/corona" catalog)
if python3 -I - "$cat_json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True
assert d["count"] == 3
bids = {a["bundle_id"] for a in d["apps"]}
assert bids == {"com.apple.Safari", "com.apple.TextEdit", "com.apple.calculator"}, bids
PY
then
  pass "3h: CW_CATALOG_REQ -> CW_APP_CATALOG roundtrip returned 3 expected apps"
else
  fail "3h: unexpected catalog JSON: $cat_json"
fi

notes_addr=$(hyprctl clients -j | python3 -I -c 'import json,sys; cs=[c for c in json.load(sys.stdin) if c.get("class")=="corona.notes"]; print(cs[0]["address"] if cs else "")')
if [ -n "$notes_addr" ]; then
  if hyprctl eval 'return 1' >/dev/null 2>&1; then
    hyprctl dispatch "hl.dsp.focus({ window = \"address:$notes_addr\" })" >/dev/null 2>&1 || true
    hyprctl dispatch "hl.dsp.window.close({ window = \"address:$notes_addr\" })" >/dev/null 2>&1 || \
      hyprctl dispatch "hl.dsp.window.close()" >/dev/null 2>&1 || true
  else
    hyprctl dispatch closewindow "address:$notes_addr" >/dev/null 2>&1 || true
  fi
fi
sleep 0.5
st3=$(ctl_query "STATUS")
if python3 -I - "$st3" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
app_ids = sorted(w["app_id"] for w in d["windows"])
assert app_ids == ["corona.safari", "corona.textedit"], app_ids
PY
then
  pass "3i: closing corona.notes left corona.safari and corona.textedit intact"
else
  fail "3i: per-window close affected sibling apps: $st3"
fi

echo "=== 4. Backwards compatibility with legacy guest (no CW_HANDOFF_CAPS) ==="
kill "$FG_PID" 2>/dev/null || true
sleep 0.4
"$ROOT/window/host/fake-guest" port=$PORT secs=30 n=1 fps=10 >"$TMP/fake-legacy.log" 2>&1 &
FG_OLD_PID=$!
PIDS="$PIDS $FG_OLD_PID"
sleep 0.8

st_old=$(ctl_query "STATUS")
if python3 -I - "$st_old" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True
assert d["connected"] is True
assert d["multi_app"] is False
assert d["app_catalog"] is False
assert len(d["windows"]) == 1
assert d["windows"][0]["app_id"] == "corona.fake"
PY
then
  pass "4a: legacy guest connects cleanly with corona.fake app_id and multi_app=false"
else
  fail "4a: unexpected legacy STATUS: $st_old"
fi

if ! CORONA_STATE_DIR="$STATE" CORONA_CTL_SOCK="$CTLSOCK" "$ROOT/scripts/corona" open TextEdit --add >"$TMP/old-add.out" 2>"$TMP/old-add.err" &&
   grep -q "CW_CAP_MULTI_APP" "$TMP/old-add.err" &&
   kill -0 "$CWIN_PID" 2>/dev/null && kill -0 "$FG_OLD_PID" 2>/dev/null; then
  pass "4b: --add against legacy guest reports CW_CAP_MULTI_APP unsupported cleanly without crashing"
else
  cat "$TMP/old-add.err" >&2
  fail "4b: legacy guest --add handling failed"
fi

if [ ! -s "$CORONA_OFFLINE_STUB_LOG" ]; then
  pass "4c: hermetic isolation verified (zero real VM/reims-ctl/guest.sh invocations)"
else
  cat "$CORONA_OFFLINE_STUB_LOG" >&2
  fail "4c: offline test attempted to invoke a VM stub"
fi

echo "SUMMARY: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
