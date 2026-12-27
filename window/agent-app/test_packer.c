/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * test_packer.c: host-runnable unit test suite for window/agent-app/packer.c.
 */
#include "packer.h"

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int g_failures = 0;
static int g_tests = 0;

#define EXPECT(cond, msg) do {                                            \
	if (!(cond)) {                                                    \
		fprintf(stderr, "FAIL [%s:%d]: %s\n",                     \
		        __func__, __LINE__, (msg));                       \
		g_failures++;                                             \
		return;                                                   \
	}                                                                 \
} while (0)

#define RUN_TEST(fn) do {                                                 \
	int before = g_failures;                                          \
	g_tests++;                                                        \
	fn();                                                             \
	if (g_failures == before)                                         \
		printf("PASS %s\n", #fn);                                 \
} while (0)

static const struct corona_pack_placement *find_by_id(
	const struct corona_pack_placement *out, size_t n, uint32_t id)
{
	for (size_t i = 0; i < n; i++) {
		if (out[i].id == id)
			return &out[i];
	}
	return NULL;
}

static void test_single_window(void)
{
	struct corona_pack_canvas cv = { 1920, 1080, CORONA_PACKER_DEFAULT_MENU_Y, 0 };
	struct corona_pack_win wins[1] = {
		{ .id = 101, .app_id = 1, .w = 1200, .h = 900, .focused = true }
	};
	struct corona_pack_placement out[1];

	int vis = corona_pack_windows(&cv, wins, 1, out);
	EXPECT(vis == 1, "single window should be visible");
	EXPECT(corona_pack_verify(&cv, wins, out, 1), "invariants valid");
	EXPECT(out[0].visible_on_plane && !out[0].parked, "visible and not parked");
	EXPECT(out[0].x == 0 && out[0].y == 30, "placed at top-left below menu bar");
	EXPECT(out[0].w == 1200 && out[0].h == 900, "size preserved");
}

static void test_two_side_by_side(void)
{
	struct corona_pack_canvas cv = { 1920, 1080, 30, 0 };
	struct corona_pack_win wins[2] = {
		{ .id = 1, .app_id = 10, .w = 960, .h = 1050, .focused = true },
		{ .id = 2, .app_id = 20, .w = 960, .h = 1050, .focused = false }
	};
	struct corona_pack_placement out[2];

	int vis = corona_pack_windows(&cv, wins, 2, out);
	EXPECT(vis == 2, "both side-by-side windows should be visible");
	EXPECT(corona_pack_verify(&cv, wins, out, 2), "zero overlap & in-bounds");
	EXPECT(out[0].x == 0 && out[0].y == 30, "first tile at left half");
	EXPECT(out[1].x == 960 && out[1].y == 30, "second tile at right half");
}

static void test_three_dwindle_multi_app(void)
{
	/* Hyprland dwindle 3-tile geometry: tall left pane + two stacked right panes. */
	struct corona_pack_canvas cv = { 1920, 1080, 30, 0 };
	struct corona_pack_win wins_big_focused[3] = {
		{ .id = 1, .app_id = 10, .w = 960, .h = 1050, .focused = true },
		{ .id = 2, .app_id = 20, .w = 960, .h = 525,  .focused = false },
		{ .id = 3, .app_id = 30, .w = 960, .h = 525,  .focused = false }
	};
	struct corona_pack_placement out[3];

	int vis = corona_pack_windows(&cv, wins_big_focused, 3, out);
	EXPECT(vis == 3, "all 3 dwindle tiles fit when tall tile is focused");
	EXPECT(corona_pack_verify(&cv, wins_big_focused, out, 3), "zero overlap");

	/* Same 3 tiles, now with one of the smaller right tiles focused! */
	struct corona_pack_win wins_small_focused[3] = {
		{ .id = 1, .app_id = 10, .w = 960, .h = 1050, .focused = false },
		{ .id = 2, .app_id = 20, .w = 960, .h = 525,  .focused = true },
		{ .id = 3, .app_id = 30, .w = 960, .h = 525,  .focused = false }
	};
	vis = corona_pack_windows(&cv, wins_small_focused, 3, out);
	EXPECT(vis == 3, "all 3 dwindle tiles still fit when small tile is focused");
	EXPECT(corona_pack_verify(&cv, wins_small_focused, out, 3), "zero overlap");
}

static void test_four_multi_app_tiles_and_gap(void)
{
	struct corona_pack_canvas cv = { 2560, 1470, 30, 0 };
	struct corona_pack_win wins[4] = {
		{ .id = 11, .app_id = 1, .w = 1280, .h = 720, .focused = true },
		{ .id = 12, .app_id = 2, .w = 1280, .h = 720, .focused = false },
		{ .id = 13, .app_id = 3, .w = 1280, .h = 720, .focused = false },
		{ .id = 14, .app_id = 4, .w = 1280, .h = 720, .focused = false }
	};
	struct corona_pack_placement out[4];

	int vis = corona_pack_windows(&cv, wins, 4, out);
	EXPECT(vis == 4, "all 4 grid tiles fit on 2560x1440 usable plane");
	EXPECT(corona_pack_verify(&cv, wins, out, 4), "zero overlap");

	/* Also verify shadow-margin gap spacing between tiles. */
	struct corona_pack_canvas cv_gap = { 2560, 1470, 30, 8 };
	struct corona_pack_win wins_gap[4] = {
		{ .id = 21, .app_id = 1, .w = 1200, .h = 700, .focused = false },
		{ .id = 22, .app_id = 2, .w = 1200, .h = 700, .focused = true },
		{ .id = 23, .app_id = 3, .w = 1200, .h = 700, .focused = false },
		{ .id = 24, .app_id = 4, .w = 1200, .h = 700, .focused = false }
	};
	vis = corona_pack_windows(&cv_gap, wins_gap, 4, out);
	EXPECT(vis == 4, "all 4 tiles fit with 8pt shadow gap");
	EXPECT(corona_pack_verify(&cv_gap, wins_gap, out, 4), "zero overlap with gap");
}

static void test_resize_and_relayout(void)
{
	struct corona_pack_canvas cv = { 1920, 1080, 30, 0 };
	struct corona_pack_win wins[2] = {
		{ .id = 1, .app_id = 1, .w = 960, .h = 1050, .focused = true },
		{ .id = 2, .app_id = 2, .w = 960, .h = 1050, .focused = false }
	};
	struct corona_pack_placement out[2];

	/* Step 1: initial 50/50 split */
	EXPECT(corona_pack_windows(&cv, wins, 2, out) == 2, "initial 50/50 fits");
	EXPECT(corona_pack_verify(&cv, wins, out, 2), "initial valid");

	/* Step 2: Hyprland resizes split to 1200 / 720 */
	wins[0].w = 1200;
	wins[1].w = 720;
	EXPECT(corona_pack_windows(&cv, wins, 2, out) == 2, "1200/720 split fits");
	EXPECT(corona_pack_verify(&cv, wins, out, 2), "resized split valid");
	EXPECT(out[0].x == 0 && out[1].x == 1200, "repacked to exact split edge");

	/* Step 3: focused window expands past remaining space -> unfocused parks */
	wins[0].w = 1600;
	wins[1].w = 720;
	EXPECT(corona_pack_windows(&cv, wins, 2, out) == 1, "only focused fits during overflow");
	EXPECT(corona_pack_verify(&cv, wins, out, 2), "overflow relayout valid");
	EXPECT(out[0].visible_on_plane && !out[0].parked, "focused stays visible");
	EXPECT(!out[1].visible_on_plane && out[1].parked, "unfocused cleanly parked");

	/* Step 4: focused window shrinks back -> unfocused returns to plane */
	wins[0].w = 1000;
	wins[1].w = 900;
	EXPECT(corona_pack_windows(&cv, wins, 2, out) == 2, "both return after shrink");
	EXPECT(corona_pack_verify(&cv, wins, out, 2), "post-shrink valid");
}

static void test_popup_child_preservation(void)
{
	/*
	 * Parent window (id 10) has two popups:
	 *  - id 11: in-window dropdown at rel (100, 80) size 200x150
	 *  - id 12: protruding popover extending 120pt right and 80pt below parent
	 * Neighboring app window (id 20) sits beside them and MUST NOT overlap
	 * either parent 10 or protruding popup 12.
	 */
	struct corona_pack_canvas cv = { 1920, 1080, 30, 0 };
	struct corona_pack_win wins[4] = {
		{ .id = 10, .app_id = 1, .w = 800, .h = 700, .focused = true },
		{ .id = 11, .app_id = 1, .w = 200, .h = 150, .focused = false,
		  .is_popup = true, .parent_id = 10, .rel_x = 100, .rel_y = 80 },
		{ .id = 12, .app_id = 1, .w = 220, .h = 180, .focused = true,
		  .is_popup = true, .parent_id = 10, .rel_x = 700, .rel_y = 600 },
		{ .id = 20, .app_id = 2, .w = 800, .h = 900, .focused = false }
	};
	struct corona_pack_placement out[4];

	int vis = corona_pack_windows(&cv, wins, 4, out);
	EXPECT(vis == 4, "parent, both popups, and neighbor fit cleanly");
	EXPECT(corona_pack_verify(&cv, wins, out, 4), "zero overlap with protruding popup");

	const struct corona_pack_placement *p10 = find_by_id(out, 4, 10);
	const struct corona_pack_placement *p11 = find_by_id(out, 4, 11);
	const struct corona_pack_placement *p12 = find_by_id(out, 4, 12);
	const struct corona_pack_placement *p20 = find_by_id(out, 4, 20);
	EXPECT(p10 && p11 && p12 && p20, "all placements present");
	EXPECT(p11->x == p10->x + 100 && p11->y == p10->y + 80, "inner popup offset preserved");
	EXPECT(p12->x == p10->x + 700 && p12->y == p10->y + 600, "protruding popup offset preserved");
	/* Parent footprint right edge is p10->x + 920; neighbor must start at or after 920. */
	EXPECT(p20->x >= p10->x + 920, "neighbor clears protruding popup");

	/* Negative rel_x popup (protruding left of parent) must stay inside x >= 0. */
	struct corona_pack_win neg_wins[2] = {
		{ .id = 30, .app_id = 1, .w = 600, .h = 500, .focused = true },
		{ .id = 31, .app_id = 1, .w = 150, .h = 100, .focused = false,
		  .is_popup = true, .parent_id = 30, .rel_x = -50, .rel_y = 20 }
	};
	struct corona_pack_placement neg_out[2];
	vis = corona_pack_windows(&cv, neg_wins, 2, neg_out);
	EXPECT(vis == 2, "parent + left-protruding popup both fit");
	EXPECT(corona_pack_verify(&cv, neg_wins, neg_out, 2), "negative rel_x kept in bounds");
	EXPECT(neg_out[0].x >= 50 && neg_out[1].x == neg_out[0].x - 50,
	       "parent shifted right so left-protruding popup stays >= 0");
}

static void test_focus_priority_eviction_on_overflow(void)
{
	/*
	 * Total area vastly exceeds 1920x1050 usable canvas:
	 * Four 1200x900 windows (plus a popup on the focused one) across 4 apps.
	 * Only the focused window + its popup can fit (a second 1200x900 cannot
	 * fit without overlapping), and a small unfocused side window (600x400)
	 * CAN fit in the remaining right strip.
	 */
	struct corona_pack_canvas cv = { 1920, 1080, 30, 0 };
	struct corona_pack_win wins[6] = {
		{ .id = 1, .app_id = 1, .w = 1200, .h = 900, .focused = false, .order_hint = 10 },
		{ .id = 2, .app_id = 2, .w = 1200, .h = 900, .focused = false, .order_hint = 20 },
		{ .id = 3, .app_id = 3, .w = 1200, .h = 900, .focused = true,  .order_hint = 30 },
		{ .id = 4, .app_id = 3, .w = 240,  .h = 180, .focused = false,
		  .is_popup = true, .parent_id = 3, .rel_x = 100, .rel_y = 100 },
		{ .id = 5, .app_id = 4, .w = 1200, .h = 900, .focused = false, .order_hint = 25 },
		{ .id = 6, .app_id = 5, .w = 600,  .h = 400, .focused = false, .order_hint = 5 }
	};
	struct corona_pack_placement out[6];

	int vis = corona_pack_windows(&cv, wins, 6, out);
	EXPECT(vis == 3, "focused window, its popup, and fitting side window visible");
	EXPECT(corona_pack_verify(&cv, wins, out, 6), "zero overlap on overflow");

	EXPECT(out[2].visible_on_plane && !out[2].parked, "focused window kept on plane");
	EXPECT(out[3].visible_on_plane && !out[3].parked, "focused window's popup kept unobstructed");
	EXPECT(out[5].visible_on_plane && !out[5].parked, "non-overlapping small window packed in free strip");
	EXPECT(!out[0].visible_on_plane && out[0].parked, "overflow window 1 parked");
	EXPECT(!out[1].visible_on_plane && out[1].parked, "overflow window 2 parked");
	EXPECT(!out[4].visible_on_plane && out[4].parked, "overflow window 5 parked");

	/* Switch focus from window 3 to window 1: window 1 must take plane priority. */
	wins[2].focused = false;
	wins[0].focused = true;
	vis = corona_pack_windows(&cv, wins, 6, out);
	EXPECT(vis == 2, "newly focused window 1 + small window 6 visible; window 3 + popup parked");
	EXPECT(corona_pack_verify(&cv, wins, out, 6), "zero overlap after focus switch");
	EXPECT(out[0].visible_on_plane && !out[0].parked, "newly focused window 1 on plane");
	EXPECT(!out[2].visible_on_plane && out[2].parked, "previous window 3 parked");
	EXPECT(!out[3].visible_on_plane && out[3].parked, "popup of parked window 3 also parked");
}

static void test_edge_cases(void)
{
	struct corona_pack_canvas cv = { 1920, 1080, 30, 0 };
	struct corona_pack_placement out[CORONA_PACKER_MAX_WINDOWS];

	/* 1. Zero windows */
	EXPECT(corona_pack_windows(&cv, NULL, 0, NULL) == 0, "0 windows returns 0");
	EXPECT(corona_pack_windows(NULL, NULL, 0, NULL) == -1, "NULL canvas returns -1");

	/* 2. Zero/negative window sizes parked cleanly */
	struct corona_pack_win bad_sz[2] = {
		{ .id = 1, .app_id = 1, .w = 0,   .h = 500, .focused = true },
		{ .id = 2, .app_id = 1, .w = 400, .h = -10, .focused = false }
	};
	EXPECT(corona_pack_windows(&cv, bad_sz, 2, out) == 0, "non-positive sizes parked");
	EXPECT(corona_pack_verify(&cv, bad_sz, out, 2), "parked non-positive sizes valid");

	/* 3. Degenerate canvas (menu_y >= canvas_h) */
	struct corona_pack_canvas tiny_cv = { 1920, 30, 30, 0 };
	struct corona_pack_win w1[1] = {
		{ .id = 1, .app_id = 1, .w = 400, .h = 300, .focused = true }
	};
	EXPECT(corona_pack_windows(&tiny_cv, w1, 1, out) == 0, "zero usable height parks all");
	EXPECT(corona_pack_verify(&tiny_cv, w1, out, 1), "degenerate canvas valid");

	/* 4. Focused window oversized beyond canvas: clamped cleanly, unfocused parked */
	struct corona_pack_win huge[3] = {
		{ .id = 1, .app_id = 1, .w = 2560, .h = 1600, .focused = true },
		{ .id = 2, .app_id = 1, .w = 200,  .h = 150,  .focused = false,
		  .is_popup = true, .parent_id = 1, .rel_x = 1800, .rel_y = 1000 },
		{ .id = 3, .app_id = 2, .w = 500,  .h = 500,  .focused = false }
	};
	int vis = corona_pack_windows(&cv, huge, 3, out);
	EXPECT(vis == 2, "oversized focused window + its clamped popup stay visible");
	EXPECT(corona_pack_verify(&cv, huge, out, 3), "clamped oversized focused valid");
	EXPECT(out[0].visible_on_plane && out[0].clamped, "oversized focused marked clamped");
	EXPECT(out[0].w == 1920 && out[0].h == 1050, "clamped to usable canvas");
	EXPECT(out[1].visible_on_plane && out[1].clamped, "protruding popup clamped to canvas");
	EXPECT(!out[2].visible_on_plane && out[2].parked, "unfocused parked");

	/* 5. Orphan popup (missing parent_id) handled safely without crash */
	struct corona_pack_win orphan[2] = {
		{ .id = 1, .app_id = 1, .w = 800, .h = 600, .focused = true },
		{ .id = 2, .app_id = 2, .w = 200, .h = 150, .focused = false,
		  .is_popup = true, .parent_id = 9999, .rel_x = 10, .rel_y = 10 }
	};
	vis = corona_pack_windows(&cv, orphan, 2, out);
	EXPECT(vis == 2, "orphan popup packed as standalone without overlapping");
	EXPECT(corona_pack_verify(&cv, orphan, out, 2), "orphan popup valid");

	/* 6. Custom notch menu_y = 38 and stress packing 32 small tiles on 4K canvas */
	struct corona_pack_canvas cv4k = { 3840, 2160, 38, 4 };
	struct corona_pack_win many[32];
	memset(many, 0, sizeof(many));
	for (size_t i = 0; i < 32; i++) {
		many[i].id = (uint32_t)(100 + i);
		many[i].app_id = (uint32_t)(1 + (i % 8));
		many[i].w = 460;
		many[i].h = 500;
		many[i].focused = (i == 17);
		many[i].order_hint = (uint32_t)i;
	}
	vis = corona_pack_windows(&cv4k, many, 32, out);
	EXPECT(vis == 32, "32 tiles (8x4) pack cleanly on 4K canvas with 4pt gap");
	EXPECT(corona_pack_verify(&cv4k, many, out, 32), "32-tile packing has zero overlap");
	EXPECT(out[17].visible_on_plane && out[17].y >= 38, "focused tile respects notch menu_y");
}

int main(void)
{
	RUN_TEST(test_single_window);
	RUN_TEST(test_two_side_by_side);
	RUN_TEST(test_three_dwindle_multi_app);
	RUN_TEST(test_four_multi_app_tiles_and_gap);
	RUN_TEST(test_resize_and_relayout);
	RUN_TEST(test_popup_child_preservation);
	RUN_TEST(test_focus_priority_eviction_on_overflow);
	RUN_TEST(test_edge_cases);

	if (g_failures > 0) {
		fprintf(stderr, "packer tests: %d failure(s) across %d tests\n",
		        g_failures, g_tests);
		return 1;
	}
	printf("packer tests: all %d tests passed\n", g_tests);
	return 0;
}
