/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * win_filter.h: classify secondary windows of an already-tracked app.
 *
 * Pure C11 header (freestanding-safe) shared between the macOS guest agent
 * (winstream.c) and Linux host unit tests.
 *
 * Distinguishes real secondary windows (e.g. Cmd+N documents, titled dialogs)
 * from in-window child overlay/accessory windows (e.g. Gemini's sparkle header
 * overlay pinned inside its main window, SwiftUI/Electron borderless child
 * windows, popovers, HUD overlays). In-window overlays stay composited inside
 * their parent window's DMA-BUF crop instead of being detached as separate
 * Wayland windows or triggering no-copy overlap fallback.
 */
#ifndef CORONA_WIN_FILTER_H
#define CORONA_WIN_FILTER_H

#include <stddef.h>

struct corona_win_rect {
	int x, y, w, h;
};

struct corona_win_cand {
	int id;
	int pid;
	int layer;
	struct corona_win_rect rect;
	const char *role;
	const char *subrole;
	const char *title;
	int has_ax;
	int has_close_btn;
	int has_min_btn;
	int has_zoom_btn;
	int is_modal;
	int is_menu;
};

enum corona_win_class {
	CORONA_WIN_TOPLEVEL = 0,
	CORONA_WIN_IN_PARENT_OVERLAY = 1,
	CORONA_WIN_POPUP = 2,
	CORONA_WIN_IGNORE = 3,
};

static inline int corona_wf_streq(const char *a, const char *b) {
	if (!a || !b) return 0;
	while (*a && *b) {
		if (*a != *b) return 0;
		a++; b++;
	}
	return *a == 0 && *b == 0;
}

static inline int corona_wf_is_standard_or_dialog(const char *subrole) {
	return corona_wf_streq(subrole, "AXStandardWindow") ||
	       corona_wf_streq(subrole, "AXDialog") ||
	       corona_wf_streq(subrole, "AXSystemDialog");
}

static inline int corona_wf_is_real_subrole(const char *subrole) {
	return corona_wf_is_standard_or_dialog(subrole) ||
	       corona_wf_streq(subrole, "AXFloatingWindow");
}

static inline int corona_wf_contained_in(struct corona_win_rect c, struct corona_win_rect p, int tol) {
	return c.x >= p.x - tol &&
	       c.y >= p.y - tol &&
	       c.x + c.w <= p.x + p.w + tol &&
	       c.y + c.h <= p.y + p.h + tol;
}

static inline int corona_wf_strictly_smaller(struct corona_win_rect c, struct corona_win_rect p) {
	if (c.w <= 0 || c.h <= 0 || p.w <= 0 || p.h <= 0) return 0;
	return (c.w < p.w - 8 || c.h < p.h - 8);
}

static inline enum corona_win_class corona_classify_child_window(
	const struct corona_win_cand *cand,
	const struct corona_win_rect *parents,
	size_t nparents,
	int disp_w,
	int disp_h)
{
	if (!cand) return CORONA_WIN_IGNORE;

	int inside_parent = 0;
	int smaller_than_parent = 0;
	for (size_t i = 0; i < nparents; i++) {
		if (parents[i].w <= 0 || parents[i].h <= 0) continue;
		if (corona_wf_contained_in(cand->rect, parents[i], 12)) {
			inside_parent = 1;
			if (corona_wf_strictly_smaller(cand->rect, parents[i])) {
				smaller_than_parent = 1;
				break;
			}
		}
	}

	int has_chrome = cand->has_close_btn || cand->has_min_btn || cand->has_zoom_btn;
	int std_or_dlg = cand->has_ax && corona_wf_is_standard_or_dialog(cand->subrole);
	int real_any = cand->has_ax && corona_wf_is_real_subrole(cand->subrole);

	/* Any non-menu overlay/accessory window living inside a parent window's bounds stays
	 * composited inside the parent's DMA-BUF crop:
	 *  - no AX element at all (borderless child/overlay surface)
	 *  - non-standard/auxiliary subrole (AXFloatingWindow, AXPopover, AXHelpTag, AXUnknown, empty)
	 *  - chromeless borderless child (no close/minimize/zoom controls, even if AXStandardWindow)
	 *  - floating-level (layer > 0) non-menu overlay inside parent */
	if (inside_parent && smaller_than_parent && !cand->is_menu) {
		if (!cand->has_ax) return CORONA_WIN_IN_PARENT_OVERLAY;
		if (!std_or_dlg) return CORONA_WIN_IN_PARENT_OVERLAY;
		if (!has_chrome) return CORONA_WIN_IN_PARENT_OVERLAY;
		if (cand->layer > 0 && !cand->has_close_btn) return CORONA_WIN_IN_PARENT_OVERLAY;
	}

	/* Small floating/overlay windows (<= 100pt in either axis) at layer <= 3 inside a parent
	 * are never independent top-levels or detached popups unless they are explicit menus. */
	if (inside_parent && !cand->is_menu && cand->layer <= 3 &&
	    (cand->rect.w <= 100 || cand->rect.h <= 100)) {
		return CORONA_WIN_IN_PARENT_OVERLAY;
	}

	/* Real secondary window (standard window, dialog, or standalone floating panel outside parent) */
	if (real_any && (cand->layer == 0 || cand->layer == 3) &&
	    cand->rect.w > 100 && cand->rect.h > 100) {
		return CORONA_WIN_TOPLEVEL;
	}

	/* A big window parked off-screen while another window of the app is full screen */
	if (cand->layer == 0 && cand->rect.w > 300 && cand->rect.h > 300 && !cand->has_ax &&
	    (cand->rect.x < -50 || cand->rect.y < -50 ||
	     (disp_w > 0 && cand->rect.x + cand->rect.w > disp_w + 50) ||
	     (disp_h > 0 && cand->rect.y + cand->rect.h > disp_h + 50))) {
		return CORONA_WIN_IGNORE;
	}

	/* A full-screen space window as big as the whole display is never a popup */
	if (disp_w > 0 && disp_h > 0 &&
	    cand->rect.w >= disp_w - 4 && cand->rect.h >= disp_h - 4) {
		return CORONA_WIN_IGNORE;
	}

	/* Non-real helper strictly inside a parent is already shown in the parent's picture */
	if (inside_parent && !cand->is_menu) {
		return CORONA_WIN_IN_PARENT_OVERLAY;
	}

	/* Helper or menu reaching outside the parent becomes an xdg_popup */
	return CORONA_WIN_POPUP;
}

#endif /* CORONA_WIN_FILTER_H */
