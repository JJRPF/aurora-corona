/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * packer.c: dependency-free non-overlapping multi-app window packer.
 *
 * Algorithm overview:
 *  1. Group each toplevel with any attached child popups into a single packing
 *     unit whose footprint is the exact union bounding box of the parent and
 *     its popups. This preserves exact parent-relative popup offsets while
 *     ensuring neighboring toplevels never overlap protruding popups.
 *  2. Sort units by priority:
 *       - focused units first (either the toplevel or one of its popups is
 *         focused),
 *       - then higher order_hint (more recently active),
 *       - then larger footprint area (improves 2D packing density),
 *       - then deterministic input index.
 *  3. Place units onto the usable canvas [0, canvas_w] x [menu_y, canvas_h]
 *     using a MaxRects Best-Short-Side-Fit (BSSF) free-rectangle list. Unlike
 *     naive shelf packing, MaxRects naturally fits both side-by-side shelves
 *     and Hyprland dwindle splits (e.g. one tall left pane + two stacked right
 *     panes) regardless of whether a smaller focused pane is placed first.
 *  4. If a focused unit exceeds the usable canvas, clamp it onto the plane so
 *     the focused window stays unobstructed; any unfocused unit that cannot
 *     fit in remaining free space without overlap is cleanly marked parked.
 */
#include "packer.h"

#include <limits.h>
#include <string.h>

#define MAX_FREE_RECTS 256

struct rect {
	int32_t x;
	int32_t y;
	int32_t w;
	int32_t h;
};

struct pack_unit {
	size_t   root_idx;   /* index in wins[] for toplevel or orphan popup */
	bool     focused;    /* root or any child popup is focused */
	bool     valid;      /* root has positive dimensions */
	uint32_t order_hint; /* max order_hint across root and children */
	int32_t  min_x;      /* footprint min X relative to root top-left (<= 0) */
	int32_t  min_y;      /* footprint min Y relative to root top-left (<= 0) */
	int32_t  foot_w;     /* combined footprint width (points) */
	int32_t  foot_h;     /* combined footprint height (points) */
};

struct free_list {
	struct rect r[MAX_FREE_RECTS];
	size_t      n;
};

static int32_t min_i32(int32_t a, int32_t b)
{
	return a < b ? a : b;
}

static int32_t max_i32(int32_t a, int32_t b)
{
	return a > b ? a : b;
}

static bool rects_overlap(struct rect a, struct rect b)
{
	if (a.w <= 0 || a.h <= 0 || b.w <= 0 || b.h <= 0)
		return false;
	return a.x < b.x + b.w && b.x < a.x + a.w &&
	       a.y < b.y + b.h && b.y < a.y + a.h;
}

static bool rect_contains(struct rect outer, struct rect inner)
{
	return inner.x >= outer.x &&
	       inner.y >= outer.y &&
	       inner.x + inner.w <= outer.x + outer.w &&
	       inner.y + inner.h <= outer.y + outer.h;
}

static void free_list_push(struct free_list *fl, struct rect r)
{
	if (r.w <= 0 || r.h <= 0)
		return;
	if (fl->n < MAX_FREE_RECTS) {
		fl->r[fl->n++] = r;
		return;
	}
	/* If the pool is full, replace the smallest free rect if r is larger. */
	size_t worst = 0;
	int64_t worst_area = (int64_t)fl->r[0].w * (int64_t)fl->r[0].h;
	for (size_t i = 1; i < fl->n; i++) {
		int64_t a = (int64_t)fl->r[i].w * (int64_t)fl->r[i].h;
		if (a < worst_area) {
			worst_area = a;
			worst = i;
		}
	}
	if ((int64_t)r.w * (int64_t)r.h > worst_area)
		fl->r[worst] = r;
}

static void free_list_prune(struct free_list *fl)
{
	for (size_t i = 0; i < fl->n; i++) {
		for (size_t j = i + 1; j < fl->n; j++) {
			if (rect_contains(fl->r[j], fl->r[i])) {
				fl->r[i] = fl->r[--fl->n];
				i--;
				break;
			}
			if (rect_contains(fl->r[i], fl->r[j])) {
				fl->r[j] = fl->r[--fl->n];
				j--;
			}
		}
	}
}

/* Split all free rects overlapping `used` and prune contained duplicates. */
static void free_list_subtract(struct free_list *fl, struct rect used)
{
	size_t orig_n = fl->n;
	for (size_t i = 0; i < orig_n; i++) {
		struct rect fr = fl->r[i];
		if (!rects_overlap(fr, used))
			continue;

		/* Remove fr by swapping with last active element. */
		fl->r[i] = fl->r[--fl->n];
		if (orig_n > fl->n)
			orig_n = fl->n;
		i--;

		/* Up to four maximal non-overlapping remainders around `used`. */
		if (used.x > fr.x) {
			struct rect left = { fr.x, fr.y, used.x - fr.x, fr.h };
			free_list_push(fl, left);
		}
		if (used.x + used.w < fr.x + fr.w) {
			int32_t rx = used.x + used.w;
			struct rect right = { rx, fr.y, (fr.x + fr.w) - rx, fr.h };
			free_list_push(fl, right);
		}
		if (used.y > fr.y) {
			struct rect top = { fr.x, fr.y, fr.w, used.y - fr.y };
			free_list_push(fl, top);
		}
		if (used.y + used.h < fr.y + fr.h) {
			int32_t by = used.y + used.h;
			struct rect bottom = { fr.x, by, fr.w, (fr.y + fr.h) - by };
			free_list_push(fl, bottom);
		}
	}
	free_list_prune(fl);
}

/*
 * Find the best free rectangle for a (w, h) box using Best Short Side Fit
 * (BSSF), with Best Long Side Fit, top-most Y, then left-most X as deterministic
 * tie-breakers so side-by-side / shelf placement stays predictable.
 */
static bool free_list_find_bssf(const struct free_list *fl,
                                int32_t w, int32_t h,
                                int32_t *out_x, int32_t *out_y)
{
	bool found = false;
	int32_t best_short = INT32_MAX;
	int32_t best_long = INT32_MAX;
	int32_t best_x = 0;
	int32_t best_y = 0;

	for (size_t i = 0; i < fl->n; i++) {
		struct rect fr = fl->r[i];
		if (fr.w < w || fr.h < h)
			continue;

		int32_t rem_x = fr.w - w;
		int32_t rem_y = fr.h - h;
		int32_t short_side = min_i32(rem_x, rem_y);
		int32_t long_side = max_i32(rem_x, rem_y);

		if (!found ||
		    short_side < best_short ||
		    (short_side == best_short && long_side < best_long) ||
		    (short_side == best_short && long_side == best_long && fr.y < best_y) ||
		    (short_side == best_short && long_side == best_long && fr.y == best_y && fr.x < best_x)) {
			found = true;
			best_short = short_side;
			best_long = long_side;
			best_x = fr.x;
			best_y = fr.y;
		}
	}

	if (found) {
		*out_x = best_x;
		*out_y = best_y;
	}
	return found;
}

/* Find index of owning toplevel for a popup, or count if none exists. */
static size_t find_parent_toplevel(const struct corona_pack_win *wins,
                                   size_t count,
                                   uint32_t parent_id)
{
	if (parent_id == 0)
		return count;
	for (size_t i = 0; i < count; i++) {
		if (!wins[i].is_popup && wins[i].id == parent_id)
			return i;
	}
	return count;
}

static bool unit_higher_priority(const struct pack_unit *a,
                                 const struct pack_unit *b)
{
	if (a->focused != b->focused)
		return a->focused;
	if (a->order_hint != b->order_hint)
		return a->order_hint > b->order_hint;
	int64_t area_a = (int64_t)a->foot_w * (int64_t)a->foot_h;
	int64_t area_b = (int64_t)b->foot_w * (int64_t)b->foot_h;
	if (area_a != area_b)
		return area_a > area_b;
	return a->root_idx < b->root_idx;
}

static void park_placement(struct corona_pack_placement *p,
                           const struct corona_pack_win *w,
                           int32_t menu_y)
{
	p->id = w->id;
	p->x = 0;
	p->y = menu_y;
	p->w = w->w > 0 ? w->w : 0;
	p->h = w->h > 0 ? w->h : 0;
	p->visible_on_plane = false;
	p->parked = true;
	p->clamped = false;
}

static struct rect expand_with_gap(struct rect r, int32_t gap,
                                   int32_t canvas_w, int32_t menu_y,
                                   int32_t canvas_h)
{
	if (gap <= 0)
		return r;
	int32_t x0 = max_i32(0, r.x - gap);
	int32_t y0 = max_i32(menu_y, r.y - gap);
	int32_t x1 = min_i32(canvas_w, r.x + r.w + gap);
	int32_t y1 = min_i32(canvas_h, r.y + r.h + gap);
	struct rect out = { x0, y0, max_i32(0, x1 - x0), max_i32(0, y1 - y0) };
	return out;
}

int corona_pack_windows(const struct corona_pack_canvas *canvas,
                        const struct corona_pack_win *wins,
                        size_t count,
                        struct corona_pack_placement *out)
{
	if (!canvas || count > CORONA_PACKER_MAX_WINDOWS)
		return -1;
	if (count == 0)
		return 0;
	if (!wins || !out)
		return -1;

	int32_t menu_y = canvas->menu_y >= 0 ? canvas->menu_y : 0;
	int32_t gap = canvas->gap > 0 ? canvas->gap : 0;
	int32_t usable_w = canvas->canvas_w;
	int32_t usable_h = canvas->canvas_h - menu_y;

	/* Initialize all placements to cleanly parked. */
	for (size_t i = 0; i < count; i++)
		park_placement(&out[i], &wins[i], menu_y);

	if (usable_w <= 0 || usable_h <= 0)
		return 0;

	/* Map each window to its owning toplevel (or itself if toplevel / orphan). */
	size_t parent_idx[CORONA_PACKER_MAX_WINDOWS];
	bool is_root[CORONA_PACKER_MAX_WINDOWS];
	for (size_t i = 0; i < count; i++) {
		if (wins[i].is_popup) {
			size_t pidx = find_parent_toplevel(wins, count, wins[i].parent_id);
			if (pidx < count) {
				parent_idx[i] = pidx;
				is_root[i] = false;
			} else {
				/* Orphan popup: treat as standalone unit so it never overlaps. */
				parent_idx[i] = i;
				is_root[i] = true;
			}
		} else {
			parent_idx[i] = i;
			is_root[i] = true;
		}
	}

	/* Build packing units (each root + its child popups). */
	struct pack_unit units[CORONA_PACKER_MAX_WINDOWS];
	size_t n_units = 0;

	for (size_t i = 0; i < count; i++) {
		if (!is_root[i])
			continue;

		struct pack_unit u;
		memset(&u, 0, sizeof(u));
		u.root_idx = i;
		u.focused = wins[i].focused;
		u.order_hint = wins[i].order_hint;
		u.valid = (wins[i].w > 0 && wins[i].h > 0);
		u.min_x = 0;
		u.min_y = 0;
		int32_t max_x = u.valid ? wins[i].w : 0;
		int32_t max_y = u.valid ? wins[i].h : 0;

		if (u.valid && !wins[i].is_popup) {
			for (size_t c = 0; c < count; c++) {
				if (c == i || parent_idx[c] != i || !wins[c].is_popup)
					continue;
				if (wins[c].focused)
					u.focused = true;
				if (wins[c].order_hint > u.order_hint)
					u.order_hint = wins[c].order_hint;
				if (wins[c].w <= 0 || wins[c].h <= 0)
					continue;
				u.min_x = min_i32(u.min_x, wins[c].rel_x);
				u.min_y = min_i32(u.min_y, wins[c].rel_y);
				max_x = max_i32(max_x, wins[c].rel_x + wins[c].w);
				max_y = max_i32(max_y, wins[c].rel_y + wins[c].h);
			}
		}

		u.foot_w = max_x - u.min_x;
		u.foot_h = max_y - u.min_y;
		units[n_units++] = u;
	}

	/* Insertion sort units by priority (stable, tiny N <= 64). */
	for (size_t i = 1; i < n_units; i++) {
		struct pack_unit key = units[i];
		size_t j = i;
		while (j > 0 && unit_higher_priority(&key, &units[j - 1])) {
			units[j] = units[j - 1];
			j--;
		}
		units[j] = key;
	}

	struct free_list fl;
	fl.n = 1;
	fl.r[0] = (struct rect){ 0, menu_y, usable_w, usable_h };

	int visible_count = 0;

	for (size_t ui = 0; ui < n_units; ui++) {
		const struct pack_unit *u = &units[ui];
		if (!u->valid)
			continue;

		const struct corona_pack_win *rw = &wins[u->root_idx];
		int32_t fx = 0;
		int32_t fy = 0;
		bool placed = false;
		bool clamped_mode = false;
		int32_t eff_root_w = rw->w;
		int32_t eff_root_h = rw->h;

		if (u->foot_w <= usable_w && u->foot_h <= usable_h) {
			placed = free_list_find_bssf(&fl, u->foot_w, u->foot_h, &fx, &fy);
		} else if (u->focused) {
			/*
			 * Focused unit's combined footprint exceeds the usable canvas:
			 * clamp the root to the usable canvas and try placing it so the
			 * focused window remains unobstructed on the plane.
			 */
			eff_root_w = min_i32(rw->w, usable_w);
			eff_root_h = min_i32(rw->h, usable_h);
			placed = free_list_find_bssf(&fl, eff_root_w, eff_root_h, &fx, &fy);
			clamped_mode = placed;
		}

		if (!placed)
			continue;

		int32_t root_x = clamped_mode ? fx : (fx - u->min_x);
		int32_t root_y = clamped_mode ? fy : (fy - u->min_y);

		out[u->root_idx].id = rw->id;
		out[u->root_idx].x = root_x;
		out[u->root_idx].y = root_y;
		out[u->root_idx].w = eff_root_w;
		out[u->root_idx].h = eff_root_h;
		out[u->root_idx].visible_on_plane = true;
		out[u->root_idx].parked = false;
		out[u->root_idx].clamped = (eff_root_w != rw->w || eff_root_h != rw->h);
		visible_count++;

		struct rect reserved;
		if (!clamped_mode) {
			reserved = (struct rect){ fx, fy, u->foot_w, u->foot_h };
		} else {
			reserved = (struct rect){ root_x, root_y, eff_root_w, eff_root_h };
		}

		/* Place attached child popups relative to their placed parent. */
		if (!rw->is_popup) {
			for (size_t c = 0; c < count; c++) {
				if (c == u->root_idx || parent_idx[c] != u->root_idx || !wins[c].is_popup)
					continue;
				if (wins[c].w <= 0 || wins[c].h <= 0)
					continue;

				int32_t cx = root_x + wins[c].rel_x;
				int32_t cy = root_y + wins[c].rel_y;
				int32_t cw = wins[c].w;
				int32_t ch = wins[c].h;
				bool c_clamped = false;

				if (clamped_mode) {
					if (cw > usable_w) {
						cw = usable_w;
						c_clamped = true;
					}
					if (ch > usable_h) {
						ch = usable_h;
						c_clamped = true;
					}
					if (cx < 0) {
						cx = 0;
						c_clamped = true;
					}
					if (cx + cw > canvas->canvas_w) {
						cx = canvas->canvas_w - cw;
						c_clamped = true;
					}
					if (cy < menu_y) {
						cy = menu_y;
						c_clamped = true;
					}
					if (cy + ch > canvas->canvas_h) {
						cy = canvas->canvas_h - ch;
						c_clamped = true;
					}
					/* Ensure clamped popup does not overlap any previously placed unit. */
					struct rect cr = { cx, cy, cw, ch };
					bool collides = false;
					for (size_t k = 0; k < count; k++) {
						if (!out[k].visible_on_plane || k == u->root_idx || parent_idx[k] == u->root_idx)
							continue;
						struct rect kr = { out[k].x, out[k].y, out[k].w, out[k].h };
						if (rects_overlap(cr, kr)) {
							collides = true;
							break;
						}
					}
					if (collides)
						continue;

					int32_t rx0 = min_i32(reserved.x, cx);
					int32_t ry0 = min_i32(reserved.y, cy);
					int32_t rx1 = max_i32(reserved.x + reserved.w, cx + cw);
					int32_t ry1 = max_i32(reserved.y + reserved.h, cy + ch);
					reserved = (struct rect){ rx0, ry0, rx1 - rx0, ry1 - ry0 };
				}

				out[c].id = wins[c].id;
				out[c].x = cx;
				out[c].y = cy;
				out[c].w = cw;
				out[c].h = ch;
				out[c].visible_on_plane = true;
				out[c].parked = false;
				out[c].clamped = c_clamped;
				visible_count++;
			}
		}

		struct rect subtract_r = expand_with_gap(reserved, gap,
		                                         canvas->canvas_w, menu_y,
		                                         canvas->canvas_h);
		free_list_subtract(&fl, subtract_r);
	}

	return visible_count;
}

bool corona_pack_verify(const struct corona_pack_canvas *canvas,
                        const struct corona_pack_win *wins,
                        const struct corona_pack_placement *out,
                        size_t count)
{
	if (!canvas || count > CORONA_PACKER_MAX_WINDOWS)
		return false;
	if (count == 0)
		return true;
	if (!wins || !out)
		return false;

	int32_t menu_y = canvas->menu_y >= 0 ? canvas->menu_y : 0;

	for (size_t i = 0; i < count; i++) {
		if (out[i].id != wins[i].id)
			return false;
		if (out[i].visible_on_plane == out[i].parked)
			return false;
		if (!out[i].visible_on_plane)
			continue;

		if (out[i].w <= 0 || out[i].h <= 0)
			return false;
		if (out[i].x < 0 || out[i].y < menu_y)
			return false;
		if (out[i].x + out[i].w > canvas->canvas_w ||
		    out[i].y + out[i].h > canvas->canvas_h)
			return false;

		if (wins[i].is_popup) {
			size_t pidx = find_parent_toplevel(wins, count, wins[i].parent_id);
			if (pidx < count) {
				if (!out[pidx].visible_on_plane)
					return false;
				if (!out[i].clamped) {
					if (out[i].x != out[pidx].x + wins[i].rel_x ||
					    out[i].y != out[pidx].y + wins[i].rel_y)
						return false;
				}
			}
		}
	}

	/* Check pairwise non-overlap across unrelated visible windows. */
	for (size_t i = 0; i < count; i++) {
		if (!out[i].visible_on_plane)
			continue;
		size_t grp_i = wins[i].is_popup
			? find_parent_toplevel(wins, count, wins[i].parent_id)
			: i;
		if (grp_i >= count)
			grp_i = i;
		struct rect ri = { out[i].x, out[i].y, out[i].w, out[i].h };

		for (size_t j = i + 1; j < count; j++) {
			if (!out[j].visible_on_plane)
				continue;
			size_t grp_j = wins[j].is_popup
				? find_parent_toplevel(wins, count, wins[j].parent_id)
				: j;
			if (grp_j >= count)
				grp_j = j;
			if (grp_i == grp_j)
				continue; /* popup may overlap its own parent or sibling popup */

			struct rect rj = { out[j].x, out[j].y, out[j].w, out[j].h };
			if (rects_overlap(ri, rj))
				return false;
		}
	}

	return true;
}
