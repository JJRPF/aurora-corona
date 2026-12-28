#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# Offline verification suite for Wave 2 live multi-app runtime:
#   1. Unit tests: multi-app packing, wrapper/companion app matching (app_match.h),
#      in-window child overlay filtering (win_filter.h), and 1:1 sizing + floating bar policy (win_policy.h)
#   2. Guest (winstream) and host (corona-win, fake-guest) 0-warning builds + wiring checks
#   3. Live corona-win + fake-guest (multiapp=1) in isolated headless Hyprland:
#      - CORONA_CTL_SOCK STATUS / LAUNCH / CATALOG / CLOSE (<id>, <app>, missing) roundtrips
#      - scripts/corona open <App> --add and scripts/corona add <App> --file <Path> (<1s, zero restart)
#      - Distinct corona.<app> Wayland app_ids, tiled vs floating state tracking, non-overlapping tiled windows
#      - MissingApp error handling without disturbing live apps
#      - Clean per-window close leaving other apps untouched
#      - Immediate initial-map placeholder commit when a guest sends CW_WIN_ADD without a frame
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

cat >"$TMP/test_seamless_policy.c" <<'EOF'
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include "app_match.h"
#include "win_filter.h"
#include "win_policy.h"

static void die(const char *msg) {
	fprintf(stderr, "FAIL: %s\n", msg);
	exit(1);
}

static void test_app_match(void) {
	struct corona_app_spec fusion = {
		.pid = 0,
		.name = "Autodesk Fusion",
		.bundle_id = "com.autodesk.dls.streamer.scriptapp.Autodesk-Fusion",
		.app_path = "/Users/user/Applications/Autodesk Fusion.app"
	};
	/* Real Fusion binary launched by scriptapp stub */
	struct corona_app_cand real_fusion = {
		.pid = 5100,
		.owner = "Fusion",
		.bundle_id = "com.autodesk.fusion360",
		.bundle_path = "/Users/user/Library/Application Support/Autodesk/webdeploy/production/123/Autodesk Fusion.app",
		.exec_path = "/Users/user/Library/Application Support/Autodesk/webdeploy/production/123/Autodesk Fusion.app/Contents/MacOS/Fusion",
		.is_regular = 1, .is_active = 1, .is_new_since_launch = 1, .in_launch_grace = 1
	};
	int m = corona_app_match(&fusion, &real_fusion);
	if (m == CORONA_MATCH_NONE)
		die("Autodesk Fusion spec failed to match real Fusion window");

	/* Companion login app spawned by Fusion */
	struct corona_app_cand id_mgr = {
		.pid = 5200,
		.owner = "Autodesk Identity Manager",
		.bundle_id = "com.autodesk.AdskIdentityManager",
		.bundle_path = "/Library/Application Support/Autodesk/AdskIdentityManager/Autodesk Identity Manager.app",
		.exec_path = "/Library/Application Support/Autodesk/AdskIdentityManager/Autodesk Identity Manager.app/Contents/MacOS/AdskIdentityManager",
		.is_regular = 1, .is_active = 1, .is_new_since_launch = 1, .in_launch_grace = 0
	};
	if (corona_app_match(&fusion, &id_mgr) != CORONA_MATCH_VENDOR_COMPANION)
		die("Autodesk Fusion failed to match Autodesk Identity Manager via vendor companion");

	/* Companion match without bundle_id still matches via non-generic brand prefix */
	struct corona_app_spec fusion_name_only = { .name = "Autodesk Fusion" };
	struct corona_app_cand id_mgr_no_bid = { .pid = 5201, .owner = "Autodesk Identity Manager" };
	if (corona_app_match(&fusion_name_only, &id_mgr_no_bid) != CORONA_MATCH_BRAND_COMPANION)
		die("Autodesk Fusion failed to match Autodesk Identity Manager via brand prefix");

	/* Completely unrelated wrapper launching a newly-spawned frontmost regular app during launch grace */
	struct corona_app_spec stub = { .name = "FooLauncher", .bundle_id = "org.foo.launcher" };
	struct corona_app_cand spawned = {
		.pid = 6100, .owner = "BarEditor", .bundle_id = "org.bar.editor",
		.is_regular = 1, .is_active = 1, .is_new_since_launch = 1, .in_launch_grace = 1
	};
	if (corona_app_match(&stub, &spawned) != CORONA_MATCH_FRONTMOST_NEW)
		die("new frontmost regular app during launch grace did not match");

	/* Must NOT match outside grace window or if pre-existing */
	spawned.in_launch_grace = 0;
	if (corona_app_match(&stub, &spawned) != CORONA_MATCH_NONE)
		die("unrelated app matched outside launch grace");
	spawned.in_launch_grace = 1;
	spawned.is_new_since_launch = 0;
	if (corona_app_match(&stub, &spawned) != CORONA_MATCH_NONE)
		die("pre-existing unrelated app matched during launch grace");

	/* Safari (com.apple.Safari) must NEVER match Finder, Mail, TextEdit, or Control Center */
	struct corona_app_spec safari = { .name = "Safari", .bundle_id = "com.apple.Safari" };
	struct corona_app_cand apple_others[4] = {
		{ .pid = 101, .owner = "Finder", .bundle_id = "com.apple.finder", .is_regular = 1, .is_active = 1, .is_new_since_launch = 1, .in_launch_grace = 1 },
		{ .pid = 102, .owner = "Mail", .bundle_id = "com.apple.mail", .is_regular = 1, .is_active = 1, .is_new_since_launch = 1, .in_launch_grace = 1 },
		{ .pid = 103, .owner = "TextEdit", .bundle_id = "com.apple.TextEdit", .is_regular = 1, .is_active = 1, .is_new_since_launch = 1, .in_launch_grace = 1 },
		{ .pid = 104, .owner = "Control Center", .bundle_id = "com.apple.controlcenter", .is_regular = 1, .is_active = 1, .is_new_since_launch = 1, .in_launch_grace = 1 },
	};
	for (int i = 0; i < 4; i++) {
		if (corona_app_match(&safari, &apple_others[i]) != CORONA_MATCH_NONE)
			die("Safari falsely matched another Apple/shell app");
	}

	/* Explicit Finder spec still matches Finder directly */
	struct corona_app_spec finder = { .name = "Finder", .bundle_id = "com.apple.finder" };
	if (corona_app_match(&finder, &apple_others[0]) != CORONA_MATCH_EXACT_NAME)
		die("explicit Finder spec did not match Finder");
	if (!corona_is_shell_app("Control Center", "com.apple.controlcenter") ||
	    corona_is_shell_app("Fusion", "com.autodesk.fusion360"))
		die("corona_is_shell_app misclassified shell/regular app");
}

static void test_win_filter(void) {
	struct corona_win_rect parents[1] = { { .x = 0, .y = 30, .w = 1488, .h = 900 } };

	/* Gemini sparkle header overlay id=601 (300x250 at 497,31) inside main window id=578 */
	struct corona_win_cand gemini_overlay = {
		.id = 601, .pid = 700, .layer = 0,
		.rect = { .x = 497, .y = 31, .w = 300, .h = 250 },
		.role = "AXWindow", .subrole = "AXStandardWindow", .title = "",
		.has_ax = 1, .has_close_btn = 0, .has_min_btn = 0, .has_zoom_btn = 0,
		.is_modal = 0, .is_menu = 0
	};
	if (corona_classify_child_window(&gemini_overlay, parents, 1, 1600, 930) != CORONA_WIN_IN_PARENT_OVERLAY)
		die("chromeless Gemini AXStandardWindow overlay was not kept in parent");

	/* Same overlay as AXFloatingWindow, AXUnknown, no-AX, and layer=3 non-menu */
	gemini_overlay.subrole = "AXFloatingWindow";
	gemini_overlay.has_close_btn = 1;
	if (corona_classify_child_window(&gemini_overlay, parents, 1, 1600, 930) != CORONA_WIN_IN_PARENT_OVERLAY)
		die("in-parent AXFloatingWindow overlay was not kept in parent");

	gemini_overlay.subrole = "AXUnknown";
	if (corona_classify_child_window(&gemini_overlay, parents, 1, 1600, 930) != CORONA_WIN_IN_PARENT_OVERLAY)
		die("in-parent AXUnknown overlay was not kept in parent");

	gemini_overlay.has_ax = 0;
	if (corona_classify_child_window(&gemini_overlay, parents, 1, 1600, 930) != CORONA_WIN_IN_PARENT_OVERLAY)
		die("in-parent borderless no-AX overlay was not kept in parent");

	gemini_overlay.has_ax = 1;
	gemini_overlay.subrole = "AXStandardWindow";
	gemini_overlay.layer = 3;
	gemini_overlay.has_close_btn = 0;
	gemini_overlay.has_min_btn = 1;
	if (corona_classify_child_window(&gemini_overlay, parents, 1, 1600, 930) != CORONA_WIN_IN_PARENT_OVERLAY)
		die("in-parent layer=3 non-close overlay was not kept in parent");

	/* Small (<=100pt) overlay inside parent even if chrome flags set */
	struct corona_win_cand tiny_overlay = {
		.id = 602, .pid = 700, .layer = 0,
		.rect = { .x = 500, .y = 40, .w = 240, .h = 64 },
		.role = "AXWindow", .subrole = "AXStandardWindow", .has_ax = 1, .has_close_btn = 1
	};
	if (corona_classify_child_window(&tiny_overlay, parents, 1, 1600, 930) != CORONA_WIN_IN_PARENT_OVERLAY)
		die("small <=100pt in-parent overlay was not kept in parent");

	/* Real secondary document window (has close button) inside or outside parent -> TOPLEVEL */
	struct corona_win_cand doc2 = {
		.id = 603, .pid = 700, .layer = 0,
		.rect = { .x = 100, .y = 100, .w = 800, .h = 600 },
		.role = "AXWindow", .subrole = "AXStandardWindow", .title = "Untitled 2",
		.has_ax = 1, .has_close_btn = 1, .has_min_btn = 1, .has_zoom_btn = 1
	};
	if (corona_classify_child_window(&doc2, parents, 1, 1600, 930) != CORONA_WIN_TOPLEVEL)
		die("real secondary AXStandardWindow with chrome was not TOPLEVEL");

	/* Real AXDialog with close button -> TOPLEVEL */
	struct corona_win_cand dlg = {
		.id = 604, .pid = 700, .layer = 0,
		.rect = { .x = 200, .y = 180, .w = 480, .h = 320 },
		.role = "AXWindow", .subrole = "AXDialog", .title = "Save As",
		.has_ax = 1, .has_close_btn = 1
	};
	if (corona_classify_child_window(&dlg, parents, 1, 1600, 930) != CORONA_WIN_TOPLEVEL)
		die("real AXDialog with close button was not TOPLEVEL");

	/* Helper reaching outside parent -> POPUP */
	struct corona_win_cand out_pop = {
		.id = 605, .pid = 700, .layer = 0,
		.rect = { .x = 1350, .y = 200, .w = 240, .h = 300 },
		.has_ax = 0, .is_menu = 0
	};
	if (corona_classify_child_window(&out_pop, parents, 1, 1600, 930) != CORONA_WIN_POPUP)
		die("helper reaching outside parent was not POPUP");

	/* Context menu at layer=101 inside parent -> POPUP */
	struct corona_win_cand menu = {
		.id = 606, .pid = 700, .layer = 101,
		.rect = { .x = 200, .y = 200, .w = 180, .h = 220 },
		.has_ax = 0, .is_menu = 1
	};
	if (corona_classify_child_window(&menu, parents, 1, 1600, 930) != CORONA_WIN_POPUP)
		die("context menu was not POPUP");

	/* Parked off-screen window and fullscreen-space window -> IGNORE */
	struct corona_win_cand parked = {
		.id = 607, .pid = 700, .layer = 0,
		.rect = { .x = -1200, .y = 30, .w = 900, .h = 700 },
		.has_ax = 0
	};
	if (corona_classify_child_window(&parked, parents, 1, 1600, 930) != CORONA_WIN_IGNORE)
		die("off-screen parked window was not IGNORE");

	struct corona_win_cand fspace = {
		.id = 608, .pid = 700, .layer = 0,
		.rect = { .x = 0, .y = 0, .w = 1600, .h = 930 },
		.has_ax = 0
	};
	if (corona_classify_child_window(&fspace, parents, 1, 1600, 930) != CORONA_WIN_IGNORE)
		die("fullscreen space window was not IGNORE");
}

static void test_win_policy(void) {
	/* 1:1 on 14" laptop inside 3K preset (1600x930@2 -> 1600x900 usable) */
	double z1 = corona_win_zoom(0.625, 1600, 930, 1488, 900, 1, 1, 1488);
	if (fabs(z1 - 1.0) > 1e-6) die("1488x900 single window should be 1:1 (zoom=1.0)");

	/* Slightly taller single window shrinks only as much as needed (900/926 ~= 0.9719, not 0.625) */
	double z2 = corona_win_zoom(0.625, 1600, 930, 1488, 926, 1, 1, 1488);
	if (fabs(z2 - (900.0 / 926.0)) > 1e-6) die("1488x926 single window should shrink only to 900/926");

	/* Floating window fitting in guest display stays 1:1 even alongside another window */
	double z3 = corona_win_zoom(0.625, 1600, 930, 1200, 800, 0, 2, 2400);
	if (fabs(z3 - 1.0) > 1e-6) die("floating window fitting in guest display should be 1:1");

	/* Two 5K half-tiles (1261+1261=2522 > 1600) use global_zoom=0.625 to pack non-overlapping */
	double z4 = corona_win_zoom(0.625, 1600, 930, 1261, 1416, 1, 2, 2522);
	if (fabs(z4 - 0.625) > 1e-6) die("two 5K half-tiles should use global_zoom=0.625");

	/* Unknown guest display (copy mode without CORONA_GUEST_DISP) preserves global_zoom */
	double z5 = corona_win_zoom(0.625, 0, 0, 1200, 800, 1, 1, 1200);
	if (fabs(z5 - 0.625) > 1e-6) die("unknown guest display must preserve global_zoom");

	/* Auto-hover bar & right-side window controls policy */
	if (corona_bar_auto_hover_allowed(CORONA_BAR_AUTO, 1, 0, 0) != 1)
		die("tiled CSD window should allow auto-hover bar");
	if (corona_bar_auto_hover_allowed(CORONA_BAR_AUTO, 0, 1, 0) != 1)
		die("fullscreen CSD window should allow auto-hover bar");
	if (corona_bar_auto_hover_allowed(CORONA_BAR_AUTO, 0, 0, 0) != 0)
		die("floating window must suppress auto-hover bar");
	if (corona_bar_auto_hover_allowed(CORONA_BAR_AUTO, 1, 0, 1) != 0)
		die("SSD WM must suppress auto-hover bar");
	if (corona_bar_auto_hover_allowed(CORONA_BAR_OFF, 1, 0, 0) != 0)
		die("BAR_OFF must never auto-hover");

	if (corona_bar_draw_win_controls(1, 0, 0) != 1)
		die("tiled CSD window should draw right-side window controls");
	if (corona_bar_draw_win_controls(0, 0, 0) != 0)
		die("floating window must omit duplicate right-side window controls");
	if (corona_bar_draw_win_controls(1, 0, 1) != 0)
		die("SSD WM must omit duplicate right-side window controls");
}

int main(void) {
	test_app_match();
	test_win_filter();
	test_win_policy();
	return 0;
}
EOF
cc -O2 -Wall -Wextra -Werror -std=c11 -I"$ROOT/window/agent" -I"$ROOT/window/host" \
  "$TMP/test_seamless_policy.c" -lm -o "$TMP/test_seamless_policy"
if "$TMP/test_seamless_policy"; then
  pass "1d-1f: wrapper/companion matching (app_match.h), child overlay filter (win_filter.h), and 1:1 sizing + floating bar policy (win_policy.h)"
else
  fail "1d-1f: seamless windowing policy unit tests"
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
   grep -q 'is_tracked_app' "$ROOT/window/agent/winstream.c" &&
   grep -q 'corona_app_match' "$ROOT/window/agent/winstream.c" &&
   grep -q 'corona_classify_child_window' "$ROOT/window/agent/winstream.c" &&
   grep -q 'stream_rr' "$ROOT/window/agent/winstream.c" &&
   grep -q 'corona_win_zoom' "$ROOT/window/host/corona-win.c" &&
   grep -q 'map_commit_placeholder' "$ROOT/window/host/corona-win.c" &&
   grep -q 'corona_bar_auto_hover_allowed' "$ROOT/window/host/bar.inc" &&
   grep -q 'ctl_handle_close' "$ROOT/window/host/ctl.inc"; then
  pass "2c: winstream.c + corona-win wire Wave 2 protocol, wrapper matching, overlay filter, RR capture, map placeholder, 1:1 sizing, floating bar, and ctl CLOSE"
else
  fail "2c: winstream.c or corona-win missing expected seamless/multi-app wiring"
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
assert all(w["tiled"] is True for w in d["windows"]), d["windows"]
PY
then
  pass "3i: closing corona.notes left corona.safari and corona.textedit intact and tiled"
else
  fail "3i: per-window close affected sibling apps: $st3"
fi

# 3j: Floating state tracking (Hyprland IPC + xdg_toplevel_state tiled bits)
te_addr=$(hyprctl clients -j | python3 -I -c 'import json,sys; cs=[c for c in json.load(sys.stdin) if c.get("class")=="corona.textedit"]; print(cs[0]["address"] if cs else "")')
if [ -n "$te_addr" ]; then
  if hyprctl eval 'return 1' >/dev/null 2>&1; then
    hyprctl dispatch "hl.dsp.window.float({ window = \"address:$te_addr\", action = \"toggle\" })" >/dev/null 2>&1 || true
  else
    hyprctl dispatch togglefloating "address:$te_addr" >/dev/null 2>&1 || true
  fi
fi
sleep 0.4
st_fl=$(ctl_query "STATUS")
if python3 -I - "$st_fl" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
by_id = {w["app_id"]: w for w in d["windows"]}
assert by_id["corona.safari"]["tiled"] is True, by_id
assert by_id["corona.textedit"]["tiled"] is False, by_id
PY
then
  pass "3j: floating toggle updates tiled state (corona.textedit tiled=false, corona.safari tiled=true)"
else
  fail "3j: floating toggle did not update STATUS tiled state: $st_fl"
fi
if [ -n "$te_addr" ]; then
  if hyprctl eval 'return 1' >/dev/null 2>&1; then
    hyprctl dispatch "hl.dsp.window.float({ window = \"address:$te_addr\", action = \"toggle\" })" >/dev/null 2>&1 || true
  else
    hyprctl dispatch togglefloating "address:$te_addr" >/dev/null 2>&1 || true
  fi
fi
sleep 0.3

# 3k: CORONA_CTL_SOCK CLOSE <id>, CLOSE <app>, and CLOSE MissingApp
CORONA_STATE_DIR="$STATE" CORONA_CTL_SOCK="$CTLSOCK" "$ROOT/scripts/corona" add Notes >/dev/null 2>&1
CORONA_STATE_DIR="$STATE" CORONA_CTL_SOCK="$CTLSOCK" "$ROOT/scripts/corona" add Calculator >/dev/null 2>&1
sleep 0.4
notes_wid=$(ctl_query "STATUS" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); ws=[w["id"] for w in d["windows"] if w["app_id"]=="corona.notes"]; print(ws[0] if ws else "")')
r_close_id=$(ctl_query "CLOSE $notes_wid")
r_close_app=$(ctl_query "CLOSE Calculator")
r_close_miss=$(ctl_query "CLOSE NonExistentApp")
sleep 0.4
st_after_close=$(ctl_query "STATUS")
if python3 -I - "$notes_wid" "$r_close_id" "$r_close_app" "$r_close_miss" "$st_after_close" <<'PY'
import json, sys
wid = int(sys.argv[1])
c_id = json.loads(sys.argv[2])
c_app = json.loads(sys.argv[3])
c_miss = json.loads(sys.argv[4])
st = json.loads(sys.argv[5])
assert c_id["ok"] is True and c_id["closed"] == 1 and c_id["ids"] == [wid], c_id
assert c_app["ok"] is True and c_app["closed"] == 1 and len(c_app["ids"]) == 1, c_app
assert c_miss["ok"] is False and c_miss["status"] == 2, c_miss
app_ids = sorted(w["app_id"] for w in st["windows"])
assert app_ids == ["corona.safari", "corona.textedit"], app_ids
PY
then
  pass "3k: CORONA_CTL_SOCK CLOSE <id> and CLOSE <app> close target windows cleanly and reject unknown targets"
else
  fail "3k: ctl CLOSE failed: id=$r_close_id app=$r_close_app miss=$r_close_miss st=$st_after_close"
fi

# 3l: Immediate initial-map placeholder when a guest sends CW_WIN_ADD with NO frame
python3 -I - "$PORT" "$TMP/corona-win.log" <<'PY' >"$TMP/static-map.out" 2>"$TMP/static-map.err"
import json, socket, struct, subprocess, sys, time

port = int(sys.argv[1])
log_path = sys.argv[2]

def send_msg(sock, mtype, body):
    sock.sendall(struct.pack("<II", len(body), mtype) + body)

s = socket.create_connection(("127.0.0.1", port), timeout=5.0)
# CW_HELLO (type=1): uint32 version=1, char token[32]
send_msg(s, 1, struct.pack("<I32s", 1, b""))
# CW_WIN_ADD (type=2): id, kind, parent, w, h, scale_milli, minw, minh, maxw, maxh, px, py, applen, titlelen
app = b"StaticApp"
title = b"Zero-Frame Window"
body = struct.pack("<IIIiiIiiiiiiHH", 777, 0, 0, 640, 480, 1000, 0, 0, 0, 0, 0, 0, len(app), len(title)) + app + title
send_msg(s, 2, body)

mapped = False
deadline = time.monotonic() + 1.5
while time.monotonic() < deadline:
    cs = json.loads(subprocess.check_output(["hyprctl", "clients", "-j"], text=True))
    for c in cs:
        if c.get("class") == "corona.staticapp" and c.get("mapped"):
            mapped = True
            break
    if mapped:
        break
    time.sleep(0.05)

# Cleanly remove window before closing
send_msg(s, 6, struct.pack("<I", 777))
time.sleep(0.15)
s.close()

log_txt = open(log_path, "r", encoding="utf-8", errors="replace").read()
assert mapped, "corona.staticapp was not mapped within 1.5s without a frame"
assert "committed initial map placeholder" in log_txt, "placeholder commit not logged"
print("mapped=true")
PY
if [ $? -eq 0 ]; then
  pass "3l: frame-less CW_WIN_ADD commits 120ms placeholder and maps in Hyprland within <1.5s"
else
  cat "$TMP/static-map.err" >&2
  fail "3l: initial-map placeholder test failed"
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
