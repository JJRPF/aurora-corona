/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * packer.h: non-overlapping multi-app window packer for Corona's guest plane.
 *
 * Corona crops each macOS window directly out of the guest display scanout
 * (zero-copy DMA-BUF ring or single display stream). For crops to stay clean,
 * visible toplevel windows across all open macOS apps must sit side by side on
 * the virtual canvas below the macOS menu bar with zero overlap.
 *
 * When the combined area of open windows exceeds the canvas, focused windows
 * (and their attached popups) keep unobstructed placement on the plane while
 * overflow unfocused windows are cleanly marked as parked.
 */
#ifndef CORONA_AGENT_PACKER_H
#define CORONA_AGENT_PACKER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CORONA_PACKER_DEFAULT_MENU_Y 30
#define CORONA_PACKER_MAX_WINDOWS    64

/* Virtual macOS display canvas in points (top-left origin). */
struct corona_pack_canvas {
	int32_t canvas_w; /* total display width in points */
	int32_t canvas_h; /* total display height in points */
	int32_t menu_y;   /* reserved top menu bar height in points (default 30) */
	int32_t gap;      /* optional spacing between packed footprints (>= 0) */
};

/* Input specification for one open macOS window (toplevel or popup/child). */
struct corona_pack_win {
	uint32_t id;        /* guest window ID (non-zero) */
	uint32_t app_id;    /* owning application identifier (e.g. PID / slot) */
	int32_t  w;         /* desired width in points */
	int32_t  h;         /* desired height in points */
	bool     focused;   /* true if this window currently has focus */
	bool     is_popup;  /* true if this is a popup/child attached to parent_id */
	uint32_t parent_id; /* owning toplevel id when is_popup is true, else 0 */
	int32_t  rel_x;     /* popup top-left offset relative to parent (points) */
	int32_t  rel_y;     /* popup top-left offset relative to parent (points) */
	uint32_t order_hint;/* higher = more recently active (tie-breaker) */
};

/* Computed placement for the corresponding input window (same index). */
struct corona_pack_placement {
	uint32_t id;               /* echoed window ID */
	int32_t  x;                /* assigned top-left X on canvas (points) */
	int32_t  y;                /* assigned top-left Y on canvas (points) */
	int32_t  w;                /* placed width on canvas (clamped if oversized) */
	int32_t  h;                /* placed height on canvas (clamped if oversized) */
	bool     visible_on_plane; /* true: placed cleanly on virtual plane */
	bool     parked;           /* true: overflow/evicted or parent parked */
	bool     clamped;          /* true: size exceeded usable canvas & clamped */
};

/*
 * Pack `count` windows onto `canvas` and write `count` placements to `out`.
 *
 * Returns the number of windows placed with `visible_on_plane == true`,
 * or -1 on invalid arguments (NULL pointers when count > 0, or count >
 * CORONA_PACKER_MAX_WINDOWS).
 *
 * Guarantees when return >= 0:
 *  1. Every placement with visible_on_plane == true lies strictly within
 *     [0, canvas_w] x [menu_y, canvas_h] with w > 0 and h > 0.
 *  2. No two visible placements overlap unless one is a popup of the other
 *     or both are popups of the same parent.
 *  3. Focused toplevels (and toplevels owning a focused popup) are always
 *     prioritized ahead of unfocused windows when area exceeds the canvas.
 *  4. Overflow unfocused windows are marked visible_on_plane = false,
 *     parked = true.
 */
int corona_pack_windows(const struct corona_pack_canvas *canvas,
                        const struct corona_pack_win *wins,
                        size_t count,
                        struct corona_pack_placement *out);

/*
 * Verify all non-overlap and bounds invariants for a placement array.
 * Returns true if valid, false if any invariant is violated.
 */
bool corona_pack_verify(const struct corona_pack_canvas *canvas,
                        const struct corona_pack_win *wins,
                        const struct corona_pack_placement *out,
                        size_t count);

#ifdef __cplusplus
}
#endif

#endif /* CORONA_AGENT_PACKER_H */
