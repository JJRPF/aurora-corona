/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * win_policy.h: per-window 1:1 sizing zoom and floating/SSD bar policy.
 *
 * Pure C11 header shared between corona-win.c and Linux host unit tests.
 */
#ifndef CORONA_WIN_POLICY_H
#define CORONA_WIN_POLICY_H

#include <stdint.h>

enum corona_bar_mode {
	CORONA_BAR_AUTO = 0,
	CORONA_BAR_ALWAYS = 1,
	CORONA_BAR_OFF = 2,
};

/* macOS top menu bar height in points reserved at the top of the guest display. */
#define CORONA_GUEST_MENU_Y 30

/* Compute the effective Wayland-to-macOS point zoom factor for one top-level window.
 *
 * - When global_zoom >= 1.0: always 1.0 (native 1:1).
 * - When guest display logical point dimensions (guest_disp_w, guest_disp_h) are
 *   known (> 0):
 *     * If this window fits 1:1 inside the guest display AND either it is the only
 *       top-level, it is floating, or all top-levels' total width fits inside
 *       guest_disp_w, return 1.0 (exact 1:1 Retina, never shrink & stretch).
 *     * If it is the sole top-level (or floating) and slightly exceeds the guest
 *       display in either dimension, shrink only as much as physically required
 *       to fit the guest display (clamped to [global_zoom, 1.0]).
 *     * When multiple tiled windows exceed guest_disp_w together (e.g. two half-
 *       screen tiles on a 5K monitor with a 3K guest preset), use global_zoom so
 *       both tiles pack side-by-side without overlapping on the guest display.
 * - When guest_disp_w/h are unknown (e.g. copy mode without CORONA_GUEST_DISP),
 *   preserve global_zoom directly.
 */
static inline double corona_win_zoom(
	double global_zoom,
	int32_t guest_disp_w,
	int32_t guest_disp_h,
	int32_t win_w,
	int32_t win_h,
	int tiled,
	int n_toplevels,
	int32_t sum_toplevel_w)
{
	if (global_zoom >= 0.9999) return 1.0;
	if (global_zoom < 0.3) global_zoom = 0.3;
	if (guest_disp_w <= 0 || guest_disp_h <= CORONA_GUEST_MENU_Y) return global_zoom;
	if (win_w <= 0 || win_h <= 0) return global_zoom;

	int32_t usable_h = guest_disp_h - CORONA_GUEST_MENU_Y;
	int fits_1to1 = (win_w <= guest_disp_w && win_h <= usable_h);
	int multi_tiled_overflow = (n_toplevels > 1 && tiled && sum_toplevel_w > guest_disp_w);

	if (fits_1to1 && !multi_tiled_overflow)
		return 1.0;

	if (!multi_tiled_overflow) {
		double zw = (win_w > guest_disp_w) ? ((double)guest_disp_w / (double)win_w) : 1.0;
		double zh = (win_h > usable_h) ? ((double)usable_h / (double)win_h) : 1.0;
		double need = zw < zh ? zw : zh;
		if (need < global_zoom) need = global_zoom;
		if (need > 1.0) need = 1.0;
		return need;
	}

	return global_zoom;
}

/* Auto-hover top bar is only shown in tiling or fullscreen mode when the WM/DE
 * does not already provide native server-side titlebar decorations. In floating
 * mode (or SSD DEs), macOS menus remain accessible via F10 / middle-click without
 * stacking a second titlebar under the WM's bar or clipping the app's toolbar. */
static inline int corona_bar_auto_hover_allowed(int bar_mode, int tiled, int fs, int wm_ssd) {
	if (bar_mode != CORONA_BAR_AUTO) return 0;
	if (wm_ssd) return 0;
	return (tiled || fs) ? 1 : 0;
}

/* Draw right-side Float / Fullscreen / Close window controls in Corona's bar only
 * when the WM has no native titlebar (tiling or fullscreen, and !wm_ssd). When the
 * bar is explicitly opened in floating mode (F10, middle-click, or BAR_ALWAYS),
 * only the macOS application menus are drawn so window controls are never duplicated. */
static inline int corona_bar_draw_win_controls(int tiled, int fs, int wm_ssd) {
	if (wm_ssd) return 0;
	return (tiled || fs) ? 1 : 0;
}

#endif /* CORONA_WIN_POLICY_H */
