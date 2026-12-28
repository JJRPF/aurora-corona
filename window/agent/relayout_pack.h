/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * relayout_pack.h: bridge between winstream's relayout() toplevel slots and
 * corona_pack_windows() (MaxRects BSSF non-overlapping packer).
 *
 * Kept as a freestanding header so both window/agent/winstream.c (arm64-macos
 * freestanding) and host-side C11 unit tests exercise the exact same wrapper.
 */
#ifndef CORONA_RELAYOUT_PACK_H
#define CORONA_RELAYOUT_PACK_H

#include "../agent-app/packer.h"

struct relayout_item {
	uint32_t id;         /* guest window ID */
	uint32_t pid;        /* owning app PID */
	int32_t  w;          /* current window width (points) */
	int32_t  h;          /* current window height (points) */
	int32_t  lx;         /* out: packed top-left X (points) */
	int32_t  ly;         /* out: packed top-left Y (points) */
	int      no_space;   /* out: 1 if window did not fit cleanly, else 0 */
	uint32_t focused;    /* in: 1 if focused and fits canvas, else 0 */
	uint32_t order_hint; /* in: higher = more recently focused/opened */
};

static inline int relayout_pack_toplevels(int32_t disp_w, int32_t disp_h,
                                          int32_t menu_y,
                                          struct relayout_item *items,
                                          size_t count)
{
	if (count == 0)
		return 0;
	if (!items || count > CORONA_PACKER_MAX_WINDOWS)
		return -1;

	struct corona_pack_canvas canvas = {
		.canvas_w = disp_w,
		.canvas_h = disp_h,
		.menu_y   = menu_y,
		.gap      = 0
	};
	struct corona_pack_win wins[CORONA_PACKER_MAX_WINDOWS];
	struct corona_pack_placement out[CORONA_PACKER_MAX_WINDOWS];

	for (size_t i = 0; i < count; i++) {
		wins[i] = (struct corona_pack_win){
			.id         = items[i].id,
			.app_id     = items[i].pid,
			.w          = items[i].w,
			.h          = items[i].h,
			.focused    = items[i].focused != 0,
			.is_popup   = false,
			.parent_id  = 0,
			.rel_x      = 0,
			.rel_y      = 0,
			.order_hint = items[i].order_hint
		};
	}

	int placed = corona_pack_windows(&canvas, wins, count, out);
	if (placed < 0)
		return -1;

	int32_t fallback_y = menu_y >= 0 ? menu_y : 0;
	for (size_t i = 0; i < count; i++) {
		if (out[i].visible_on_plane) {
			items[i].lx = out[i].x;
			items[i].ly = out[i].y;
			items[i].no_space = 0;
		} else {
			items[i].lx = 0;
			items[i].ly = fallback_y;
			items[i].no_space = 1;
		}
	}
	return placed;
}

#endif /* CORONA_RELAYOUT_PACK_H */
