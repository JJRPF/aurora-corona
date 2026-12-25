/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* Host-drawn app menus (issue #14), included by corona-win.c after bar.inc.
 * Clicking a menu name in the bar (or pressing F10) asks the guest helper for that menu's items via CW_MENU_GET.
 * The host draws the menu and any submenus as Wayland xdg_popups in the current Omarchy theme (free to extend
 * past the tile, scrolling if taller than the screen). Choosing an item sends CW_MENU_ACT with the item's path
 * and expected title so the helper verifies and presses it without opening macOS's menu (keeping no-copy alive).
 * If the guest is old (no CW_CAP_MENU_TREE), replies with no usable items, or times out, the host falls back to
 * CW_MENU (opening macOS's own menu as before). All text from macOS is untrusted: lengths/counts are validated,
 * bytes are sanitized to valid UTF-8 without control chars, and Pango always receives plain text (never markup). */

#define MENU_PAD_X    6
#define MENU_PAD_Y    5
#define MENU_ITEM_H   26
#define MENU_SEP_H    9
#define MENU_CHECK_W  20
#define MENU_SUB_W    18
#define MENU_KEY_GAP  24
#define MENU_MIN_W    160
#define MENU_MAX_W    420
#define MENU_SCROLL_H 18
#define MENU_TIMEOUT_NS 800000000ull
#define MENU_SCROLL_STEP_NS 60000000ull

struct menu_node {
	int32_t parent;
	uint32_t ax_index, flags;
	uint16_t raw_off, raw_len;
	int has_children;
	char title[256];
	char key[48];
};

struct menu_pop {
	int active, configured, grabbed;
	int parent_item;
	int items[CW_MENU_MAX_ITEMS], nitems;
	int iy[CW_MENU_MAX_ITEMS], ih[CW_MENU_MAX_ITEMS];
	int w, content_h, view_h, scroll_y;
	int sel, sc;
	int px, py;
	struct wl_surface *s;
	struct xdg_surface *xs;
	struct xdg_popup *pop;
};

static struct menu_node m_nodes[CW_MENU_MAX_ITEMS];
static uint32_t m_ncount;
static char m_raw[CW_MENU_MAX_STR + 1];
static uint32_t m_raw_len;
static struct menu_pop m_pops[CW_MENU_MAX_DEPTH];
static int m_npops;
static struct win *m_win;
static uint32_t m_index, m_grab_serial;
static int m_ptr_pop = -1, m_kbd;
static int m_scroll_dir;
static uint64_t m_scroll_ns;

/* pending CW_MENU_GET request */
static int m_req_pending;
static struct win *m_req_win;
static uint32_t m_req_index, m_req_seq, m_req_serial, m_seq_gen;
static uint64_t m_req_ns;

/* logical screen height hint from wl_output (0 if unknown), used only if the compositor does not constrain RESIZE_Y */
static int m_out_h;

static int menu_is_any_open(void) { return m_npops > 0 && m_win != NULL; }
static int menu_is_open(struct win *w) { return m_npops > 0 && m_win == w; }
static int menu_active_index(struct win *w) { return (m_npops > 0 && m_win == w) ? (int)m_index : (m_req_pending && m_req_win == w) ? (int)m_req_index : 0; }
static int menu_pending(void) { return m_req_pending || m_scroll_dir != 0; }

static int menu_of_surface(struct wl_surface *s) {
	for (int i = 0; i < m_npops; i++) if (m_pops[i].active && m_pops[i].s == s) return i;
	return -1;
}

static void menu_fallback(struct win *w, uint32_t index) {
	if (!w || !w->used) return;
	use(w);
	struct cw_menu m = { w->id, index };
	send_msg(CW_MENU, &m, sizeof m);
	bar_of(w)->hold_ns = now_ns() + 1500000000ull;
}

/* Sanitize untrusted bytes into valid UTF-8 display text with no control characters. */
static void menu_sanitize(const uint8_t *src, size_t len, char *dst, size_t cap) {
	if (!cap) return;
	size_t i = 0, o = 0;
	while (i < len && o + 1 < cap) {
		uint8_t c = src[i];
		if (c < 0x80) {
			dst[o++] = (c < 0x20 || c == 0x7f) ? ' ' : (char)c;
			i++;
		} else if ((c & 0xe0) == 0xc0 && i + 1 < len && (src[i + 1] & 0xc0) == 0x80) {
			uint32_t cp = ((uint32_t)(c & 0x1f) << 6) | (src[i + 1] & 0x3f);
			if (cp >= 0x80 && o + 2 < cap) { dst[o++] = (char)src[i]; dst[o++] = (char)src[i + 1]; }
			else dst[o++] = '?';
			i += 2;
		} else if ((c & 0xf0) == 0xe0 && i + 2 < len && (src[i + 1] & 0xc0) == 0x80 && (src[i + 2] & 0xc0) == 0x80) {
			uint32_t cp = ((uint32_t)(c & 0x0f) << 12) | ((uint32_t)(src[i + 1] & 0x3f) << 6) | (src[i + 2] & 0x3f);
			if (cp >= 0x800 && !(cp >= 0xd800 && cp <= 0xdfff) && o + 3 < cap) {
				dst[o++] = (char)src[i]; dst[o++] = (char)src[i + 1]; dst[o++] = (char)src[i + 2];
			} else dst[o++] = '?';
			i += 3;
		} else if ((c & 0xf8) == 0xf0 && i + 3 < len && (src[i + 1] & 0xc0) == 0x80 && (src[i + 2] & 0xc0) == 0x80 && (src[i + 3] & 0xc0) == 0x80) {
			uint32_t cp = ((uint32_t)(c & 0x07) << 18) | ((uint32_t)(src[i + 1] & 0x3f) << 12) | ((uint32_t)(src[i + 2] & 0x3f) << 6) | (src[i + 3] & 0x3f);
			if (cp >= 0x10000 && cp <= 0x10ffff && o + 4 < cap) {
				dst[o++] = (char)src[i]; dst[o++] = (char)src[i + 1]; dst[o++] = (char)src[i + 2]; dst[o++] = (char)src[i + 3];
			} else dst[o++] = '?';
			i += 4;
		} else {
			dst[o++] = '?';
			i++;
		}
	}
	dst[o] = 0;
}

static int menu_item_selectable(int node_idx) {
	uint32_t f = m_nodes[node_idx].flags;
	return (f & CW_MI_ENABLED) && !(f & (CW_MI_SEP | CW_MI_HEADER));
}

/* Destroy popups strictly top-down down to target depth (xdg_popup requires topmost-first destruction). */
static void menu_pop_to(int target_depth) {
	if (target_depth < 0) target_depth = 0;
	int had = m_npops > 0;
	while (m_npops > target_depth) {
		int d = m_npops - 1;
		struct menu_pop *p = &m_pops[d];
		if (m_ptr_pop == d) { m_ptr_pop = -1; m_scroll_dir = 0; }
		if (p->pop) xdg_popup_destroy(p->pop);
		if (p->xs) xdg_surface_destroy(p->xs);
		if (p->s) wl_surface_destroy(p->s);
		memset(p, 0, sizeof *p);
		m_npops--;
	}
	if (had && m_npops == 0) {
		struct win *old = m_win;
		m_win = NULL; m_index = 0; m_kbd = 0; m_ptr_pop = -1; m_scroll_dir = 0;
		if (old && old->used) {
			struct bar *b = bar_of(old);
			if (b->vis) {
				bar_draw(old);
				if (bar_mode == BAR_AUTO && bar_ptr != b && !b->leave_ns) b->leave_ns = now_ns();
			}
		}
	}
}

static void menu_close(void) {
	m_req_pending = 0;
	m_req_win = NULL;
	m_grab_serial = 0;
	menu_pop_to(0);
}

static void menu_win_gone(struct win *w) {
	if (m_req_pending && m_req_win == w) { m_req_pending = 0; m_req_win = NULL; }
	if (m_win == w) menu_pop_to(0);
}

static void menu_draw_pop(int depth) {
	if (depth < 0 || depth >= m_npops) return;
	struct menu_pop *p = &m_pops[depth];
	if (!p->active || !p->configured || !p->s || p->w <= 0 || p->view_h <= 0) return;
	int sc = p->sc > 0 ? p->sc : 1;
	int pw = p->w * sc, ph = p->view_h * sc, stride = pw * 4;
	size_t size = (size_t)stride * (size_t)ph;
	int fd = memfd_create("corona-menu", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, (off_t)size) < 0) { if (fd >= 0) close(fd); return; }
	uint8_t *mem = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (mem == MAP_FAILED) { close(fd); return; }

	cairo_surface_t *cs = cairo_image_surface_create_for_data(mem, CAIRO_FORMAT_ARGB32, pw, ph, stride);
	cairo_t *cr = cairo_create(cs);
	cairo_scale(cr, sc, sc);

	/* background and border */
	cairo_set_source_rgba(cr, theme.bg[0], theme.bg[1], theme.bg[2], 0.97);
	cairo_paint(cr);
	cairo_set_source_rgba(cr, theme.accent[0], theme.accent[1], theme.accent[2], 0.55);
	cairo_set_line_width(cr, 1.0);
	cairo_rectangle(cr, 0.5, 0.5, p->w - 1.0, p->view_h - 1.0);
	cairo_stroke(cr);

	int max_scroll = p->content_h > p->view_h ? p->content_h - p->view_h : 0;
	if (p->scroll_y < 0) p->scroll_y = 0;
	if (p->scroll_y > max_scroll) p->scroll_y = max_scroll;
	int show_up = max_scroll > 0 && p->scroll_y > 0;
	int show_dn = max_scroll > 0 && p->scroll_y < max_scroll;
	int clip_y0 = show_up ? MENU_SCROLL_H : 2;
	int clip_y1 = show_dn ? p->view_h - MENU_SCROLL_H : p->view_h - 2;

	PangoLayout *ly = pango_cairo_create_layout(cr);
	char fdsc[96];
	snprintf(fdsc, sizeof fdsc, "%s 10", theme.font);
	PangoFontDescription *fdesc = pango_font_description_from_string(fdsc);
	pango_layout_set_font_description(ly, fdesc);

	cairo_save(cr);
	cairo_rectangle(cr, 1, clip_y0, p->w - 2, clip_y1 - clip_y0);
	cairo_clip(cr);

	for (int k = 0; k < p->nitems; k++) {
		int ry = p->iy[k] - p->scroll_y;
		int rh = p->ih[k];
		if (ry + rh < clip_y0 || ry > clip_y1) continue;
		struct menu_node *nd = &m_nodes[p->items[k]];
		if (nd->flags & CW_MI_SEP) {
			cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], 0.20);
			cairo_rectangle(cr, MENU_PAD_X + 6, ry + rh / 2, p->w - 2 * (MENU_PAD_X + 6), 1);
			cairo_fill(cr);
			continue;
		}
		if (k == p->sel) {
			cairo_set_source_rgba(cr, theme.accent[0], theme.accent[1], theme.accent[2], 0.38);
			cairo_rectangle(cr, MENU_PAD_X - 2, ry + 1, p->w - 2 * (MENU_PAD_X - 2), rh - 2);
			cairo_fill(cr);
		}
		double alpha = (nd->flags & CW_MI_HEADER) ? 0.55 : (nd->flags & CW_MI_ENABLED) ? 1.0 : 0.40;
		double cy = ry + rh / 2.0;

		/* tick / mixed mark (drawn with lines, no icon font needed) */
		if (nd->flags & CW_MI_TICKED) {
			cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], alpha);
			cairo_set_line_width(cr, 1.6);
			double gx = MENU_PAD_X + 5;
			cairo_move_to(cr, gx, cy + 0.5);
			cairo_line_to(cr, gx + 3.5, cy + 4.0);
			cairo_line_to(cr, gx + 9.5, cy - 4.0);
			cairo_stroke(cr);
		} else if (nd->flags & CW_MI_MIXED) {
			cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], alpha);
			cairo_set_line_width(cr, 1.6);
			double gx = MENU_PAD_X + 5;
			cairo_move_to(cr, gx, cy);
			cairo_line_to(cr, gx + 8.5, cy);
			cairo_stroke(cr);
		}

		/* shortcut (right-aligned) */
		int kw = 0, kh = 0;
		if (nd->key[0]) {
			pango_layout_set_width(ly, -1);
			pango_layout_set_ellipsize(ly, PANGO_ELLIPSIZE_NONE);
			pango_layout_set_text(ly, nd->key, -1);
			pango_layout_get_pixel_size(ly, &kw, &kh);
			cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], alpha * 0.72);
			cairo_move_to(cr, p->w - MENU_PAD_X - MENU_SUB_W - kw, ry + (rh - kh) / 2.0 - 0.5);
			pango_cairo_show_layout(cr, ly);
		}

		/* title (plain text only, ellipsized to fit) */
		int avail = p->w - MENU_PAD_X - MENU_CHECK_W - MENU_SUB_W - MENU_PAD_X - (kw > 0 ? kw + MENU_KEY_GAP : 0);
		if (avail < 20) avail = 20;
		pango_layout_set_width(ly, avail * PANGO_SCALE);
		pango_layout_set_ellipsize(ly, PANGO_ELLIPSIZE_END);
		pango_layout_set_text(ly, nd->title, -1);
		int lw = 0, lh = 0;
		pango_layout_get_pixel_size(ly, &lw, &lh);
		cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], alpha);
		cairo_move_to(cr, MENU_PAD_X + MENU_CHECK_W, ry + (rh - lh) / 2.0 - 0.5);
		pango_cairo_show_layout(cr, ly);

		/* submenu arrow */
		if (nd->flags & CW_MI_SUBMENU) {
			double ax = p->w - MENU_PAD_X - 10;
			cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], alpha * 0.85);
			cairo_move_to(cr, ax, cy - 4.0);
			cairo_line_to(cr, ax + 5.0, cy);
			cairo_line_to(cr, ax, cy + 4.0);
			cairo_close_path(cr);
			cairo_fill(cr);
		}
	}
	cairo_restore(cr);

	/* scroll indicators when taller than viewport */
	if (show_up) {
		cairo_set_source_rgba(cr, theme.bg[0], theme.bg[1], theme.bg[2], 0.98);
		cairo_rectangle(cr, 1, 1, p->w - 2, MENU_SCROLL_H - 1);
		cairo_fill(cr);
		double mx = p->w / 2.0, my = MENU_SCROLL_H / 2.0;
		cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], 0.8);
		cairo_move_to(cr, mx - 5, my + 2.5);
		cairo_line_to(cr, mx, my - 3.0);
		cairo_line_to(cr, mx + 5, my + 2.5);
		cairo_close_path(cr);
		cairo_fill(cr);
	}
	if (show_dn) {
		cairo_set_source_rgba(cr, theme.bg[0], theme.bg[1], theme.bg[2], 0.98);
		cairo_rectangle(cr, 1, p->view_h - MENU_SCROLL_H, p->w - 2, MENU_SCROLL_H - 1);
		cairo_fill(cr);
		double mx = p->w / 2.0, my = p->view_h - MENU_SCROLL_H / 2.0;
		cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], 0.8);
		cairo_move_to(cr, mx - 5, my - 2.5);
		cairo_line_to(cr, mx, my + 3.0);
		cairo_line_to(cr, mx + 5, my - 2.5);
		cairo_close_path(cr);
		cairo_fill(cr);
	}

	g_object_unref(ly);
	pango_font_description_free(fdesc);
	cairo_destroy(cr);
	cairo_surface_flush(cs);
	cairo_surface_destroy(cs);

	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int32_t)size);
	struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, pw, ph, stride, WL_SHM_FORMAT_ARGB8888);
	wl_shm_pool_destroy(pool);
	close(fd);
	munmap(mem, size);
	wl_buffer_add_listener(buf, &bar_buf_l, NULL);
	wl_surface_set_buffer_scale(p->s, sc);
	wl_surface_attach(p->s, buf, 0, 0);
	wl_surface_damage_buffer(p->s, 0, 0, pw, ph);
	wl_surface_commit(p->s);
}

static void menu_theme_changed(void) {
	for (int i = 0; i < m_npops; i++) menu_draw_pop(i);
}

static void menu_layout_pop(struct menu_pop *p, int parent_item) {
	p->parent_item = parent_item;
	p->nitems = 0;
	p->sel = -1;
	p->scroll_y = 0;
	for (uint32_t i = 0; i < m_ncount && p->nitems < (int)CW_MENU_MAX_ITEMS; i++) {
		if (m_nodes[i].parent == parent_item) p->items[p->nitems++] = (int)i;
	}
	/* measure text widths */
	cairo_surface_t *cs = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 1, 1);
	cairo_t *cr = cairo_create(cs);
	PangoLayout *ly = pango_cairo_create_layout(cr);
	char fdsc[96];
	snprintf(fdsc, sizeof fdsc, "%s 10", theme.font);
	PangoFontDescription *fdesc = pango_font_description_from_string(fdsc);
	pango_layout_set_font_description(ly, fdesc);

	int max_tw = 0, max_kw = 0, y = MENU_PAD_Y;
	for (int k = 0; k < p->nitems; k++) {
		struct menu_node *nd = &m_nodes[p->items[k]];
		p->iy[k] = y;
		if (nd->flags & CW_MI_SEP) {
			p->ih[k] = MENU_SEP_H;
		} else {
			p->ih[k] = MENU_ITEM_H;
			int lw = 0, lh = 0;
			pango_layout_set_text(ly, nd->title, -1);
			pango_layout_get_pixel_size(ly, &lw, &lh);
			if (lw > max_tw) max_tw = lw;
			if (nd->key[0]) {
				pango_layout_set_text(ly, nd->key, -1);
				pango_layout_get_pixel_size(ly, &lw, &lh);
				if (lw > max_kw) max_kw = lw;
			}
		}
		y += p->ih[k];
	}
	g_object_unref(ly);
	pango_font_description_free(fdesc);
	cairo_destroy(cr);
	cairo_surface_destroy(cs);

	int w = MENU_PAD_X + MENU_CHECK_W + max_tw + (max_kw > 0 ? MENU_KEY_GAP + max_kw : 0) + MENU_SUB_W + MENU_PAD_X;
	if (w < MENU_MIN_W) w = MENU_MIN_W;
	if (w > MENU_MAX_W) w = MENU_MAX_W;
	p->w = w;
	p->content_h = y + MENU_PAD_Y;
	p->view_h = p->content_h;
	if (m_out_h > 120 && p->view_h > m_out_h - BAR_H - 24) p->view_h = m_out_h - BAR_H - 24;
}

static void mxs_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
	struct menu_pop *p = d;
	xdg_surface_ack_configure(xs, serial);
	p->configured = 1;
	menu_draw_pop((int)(p - m_pops));
}
static const struct xdg_surface_listener mxs_l = { mxs_configure };

static void mpop_configure(void *d, struct xdg_popup *pop, int32_t x, int32_t y, int32_t w, int32_t h) {
	(void)pop;
	struct menu_pop *p = d;
	int depth = (int)(p - m_pops);
	if (w >= 120 && w < p->w) p->w = w;
	if (h > 0 && h < p->content_h) {
		p->view_h = h < 64 ? 64 : h;
	} else if (h >= p->content_h) {
		p->view_h = p->content_h;
	}
	fprintf(stderr, "corona-win: menu popup depth=%d placed at %d,%d %dx%d (view %dx%d, content %d)\n",
		depth, x, y, w, h, p->w, p->view_h, p->content_h);
}

static void mpop_done(void *d, struct xdg_popup *pop) {
	(void)pop;
	struct menu_pop *p = d;
	int depth = (int)(p - m_pops);
	fprintf(stderr, "corona-win: menu popup depth=%d dismissed by compositor\n", depth);
	menu_pop_to(depth);
}

static void mpop_repos(void *d, struct xdg_popup *pop, uint32_t token) { (void)d; (void)pop; (void)token; }
static const struct xdg_popup_listener mpop_l = { mpop_configure, mpop_done, mpop_repos };

static int menu_open_level(int depth, int parent_item, int ax, int ay, int aw, int ah, int is_sub) {
	if (depth < 0 || depth >= (int)CW_MENU_MAX_DEPTH || !m_win || !m_win->xs || !wm || !comp) return 0;
	menu_pop_to(depth);
	struct menu_pop *p = &m_pops[depth];
	memset(p, 0, sizeof *p);
	menu_layout_pop(p, parent_item);
	if (p->nitems <= 0) return 0;

	p->active = 1;
	p->sc = m_win->sc > 0 ? m_win->sc : 1;
	p->s = wl_compositor_create_surface(comp);
	p->xs = xdg_wm_base_get_xdg_surface(wm, p->s);
	xdg_surface_add_listener(p->xs, &mxs_l, p);

	struct xdg_positioner *pos = xdg_wm_base_create_positioner(wm);
	xdg_positioner_set_size(pos, p->w, p->view_h);
	xdg_positioner_set_anchor_rect(pos, ax, ay, aw > 0 ? aw : 1, ah > 0 ? ah : 1);
	if (is_sub) {
		xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_TOP_RIGHT);
		xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
		xdg_positioner_set_offset(pos, -2, -MENU_PAD_Y);
	} else {
		xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_BOTTOM_LEFT);
		xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
	}
	xdg_positioner_set_constraint_adjustment(pos,
		XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X |
		XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y |
		XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X |
		XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_Y |
		XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_RESIZE_Y);

	struct xdg_surface *parent_xs = depth == 0 ? m_win->xs : m_pops[depth - 1].xs;
	p->pop = xdg_surface_get_popup(p->xs, parent_xs, pos);
	xdg_positioner_destroy(pos);
	xdg_popup_add_listener(p->pop, &mpop_l, p);
	if (depth == 0 && seat && m_grab_serial) {
		xdg_popup_grab(p->pop, seat, m_grab_serial);
		p->grabbed = 1;
	}
	wl_surface_commit(p->s);
	m_npops = depth + 1;
	return 1;
}

static void menu_ensure_visible(struct menu_pop *p, int idx) {
	if (idx < 0 || idx >= p->nitems) return;
	int max_scroll = p->content_h > p->view_h ? p->content_h - p->view_h : 0;
	if (max_scroll <= 0) { p->scroll_y = 0; return; }
	int top_margin = MENU_SCROLL_H + 2;
	int bot_margin = MENU_SCROLL_H + 2;
	int top = p->iy[idx], bot = p->iy[idx] + p->ih[idx];
	if (top - p->scroll_y < top_margin) p->scroll_y = top - top_margin;
	if (bot - p->scroll_y > p->view_h - bot_margin) p->scroll_y = bot - (p->view_h - bot_margin);
	if (p->scroll_y < 0) p->scroll_y = 0;
	if (p->scroll_y > max_scroll) p->scroll_y = max_scroll;
}

static int menu_open_sub(int depth, int row) {
	if (depth < 0 || depth >= m_npops || depth + 1 >= (int)CW_MENU_MAX_DEPTH) return 0;
	struct menu_pop *p = &m_pops[depth];
	if (row < 0 || row >= p->nitems) return 0;
	int node_idx = p->items[row];
	if (!(m_nodes[node_idx].flags & CW_MI_SUBMENU) || !m_nodes[node_idx].has_children) return 0;
	if (m_npops > depth + 1 && m_pops[depth + 1].parent_item == node_idx) return 1;
	int ry = p->iy[row] - p->scroll_y;
	if (ry < 0) ry = 0;
	if (ry > p->view_h - p->ih[row]) ry = p->view_h - p->ih[row];
	return menu_open_level(depth + 1, node_idx, 0, ry, p->w, p->ih[row], 1);
}

static void menu_activate(int depth, int row) {
	if (!m_win || !m_win->used || depth < 0 || depth >= m_npops) return;
	struct menu_pop *p = &m_pops[depth];
	if (row < 0 || row >= p->nitems) return;
	int node_idx = p->items[row];
	if (!menu_item_selectable(node_idx)) return;
	if (m_nodes[node_idx].flags & CW_MI_SUBMENU) return;

	uint32_t rev[CW_MENU_MAX_DEPTH];
	uint32_t npath = 0;
	int cur = node_idx;
	while (cur >= 0 && npath < CW_MENU_MAX_DEPTH) {
		rev[npath++] = m_nodes[cur].ax_index;
		cur = m_nodes[cur].parent;
	}
	if (npath == 0 || cur >= 0) return;

	struct cw_menu_act act;
	memset(&act, 0, sizeof act);
	act.id = m_win->id;
	act.menu_index = m_index;
	act.depth = npath;
	for (uint32_t i = 0; i < npath; i++) act.path[i] = rev[npath - 1 - i];
	uint16_t tlen = m_nodes[node_idx].raw_len;
	if (tlen > 1024) tlen = 1024;
	act.title_len = tlen;

	uint8_t pkt[sizeof act + 1024];
	memcpy(pkt, &act, sizeof act);
	if (tlen) memcpy(pkt + sizeof act, m_raw + m_nodes[node_idx].raw_off, tlen);

	struct win *w = m_win;
	fprintf(stderr, "corona-win: menu activate id=%u menu=%u depth=%u \"%s\"\n",
		w->id, m_index, npath, m_nodes[node_idx].title);
	use(w);
	send_msg(CW_MENU_ACT, pkt, sizeof act + tlen);
	menu_close();
}

static void menu_open_req(struct win *w, uint32_t index, uint32_t serial) {
	if (!w || !w->used || w->kind != CW_KIND_TOPLEVEL || index == 0) return;
	if (!(conns[w->ci].caps & CW_CAP_MENU_TREE)) {
		menu_close();
		menu_fallback(w, index);
		return;
	}
	m_req_pending = 1;
	m_req_win = w;
	m_req_index = index;
	m_req_seq = ++m_seq_gen;
	if (!m_req_seq) m_req_seq = ++m_seq_gen;
	if (serial) m_req_serial = serial;
	else m_req_serial = m_grab_serial;
	m_req_ns = now_ns();
	struct bar *b = bar_of(w);
	b->hold_ns = m_req_ns + 1500000000ull;
	if (bar_mode != BAR_OFF && !b->vis) bar_show(w);
	use(w);
	struct cw_menu_get g = { w->id, index, m_req_seq, 0 };
	send_msg(CW_MENU_GET, &g, sizeof g);
}

static void menu_bar_click(struct win *w, uint32_t index, uint32_t serial) {
	if (menu_is_open(w) && m_index == index) {
		menu_close();
		return;
	}
	menu_open_req(w, index, serial);
}

static void on_caps(const uint8_t *b, size_t n) {
	struct cw_caps c;
	if (n < sizeof c) return;
	memcpy(&c, b, sizeof c);
	conns[cur_ci].caps = c.caps;
	fprintf(stderr, "corona-win: guest connection %d caps=0x%x\n", cur_ci, c.caps);
}

static void on_menu_tree(const uint8_t *b, size_t n) {
	struct cw_menu_tree hdr;
	if (n < sizeof hdr) return;
	memcpy(&hdr, b, sizeof hdr);
	if (!m_req_pending || hdr.seq != m_req_seq) return;
	struct win *w = find(hdr.id);
	if (!w || w != m_req_win) return;
	m_req_pending = 0;

	if ((hdr.flags & CW_MT_FALLBACK) || hdr.count == 0 || hdr.count > CW_MENU_MAX_ITEMS || hdr.str_len > CW_MENU_MAX_STR) {
		fprintf(stderr, "corona-win: menu %u of id=%u unusable (flags=0x%x count=%u), falling back to macOS menu\n",
			hdr.index, hdr.id, hdr.flags, hdr.count);
		menu_pop_to(0);
		menu_fallback(w, hdr.index);
		return;
	}
	size_t items_bytes = (size_t)hdr.count * sizeof(struct cw_menu_item);
	if (n < sizeof hdr + items_bytes + hdr.str_len) return;

	const uint8_t *items_ptr = b + sizeof hdr;
	const uint8_t *str_ptr = items_ptr + items_bytes;
	memcpy(m_raw, str_ptr, hdr.str_len);
	m_raw[hdr.str_len] = 0;
	m_raw_len = hdr.str_len;

	int usable = 0;
	for (uint32_t i = 0; i < hdr.count; i++) {
		struct cw_menu_item it;
		memcpy(&it, items_ptr + (size_t)i * sizeof it, sizeof it);
		if (it.parent < -1 || it.parent >= (int32_t)i) {
			fprintf(stderr, "corona-win: menu tree rejected (invalid parent %d at %u)\n", it.parent, i);
			menu_pop_to(0);
			menu_fallback(w, hdr.index);
			return;
		}
		if ((uint32_t)it.title_off + it.title_len > hdr.str_len || (uint32_t)it.key_off + it.key_len > hdr.str_len) {
			fprintf(stderr, "corona-win: menu tree rejected (string out of bounds at %u)\n", i);
			menu_pop_to(0);
			menu_fallback(w, hdr.index);
			return;
		}
		/* verify depth <= CW_MENU_MAX_DEPTH */
		uint32_t d = 1;
		for (int32_t p = it.parent; p >= 0; p = m_nodes[p].parent) {
			if (++d > CW_MENU_MAX_DEPTH) {
				fprintf(stderr, "corona-win: menu tree rejected (depth > %u)\n", CW_MENU_MAX_DEPTH);
				menu_pop_to(0);
				menu_fallback(w, hdr.index);
				return;
			}
		}
		struct menu_node *nd = &m_nodes[i];
		memset(nd, 0, sizeof *nd);
		nd->parent = it.parent;
		nd->ax_index = it.ax_index;
		nd->flags = it.flags;
		nd->raw_off = it.title_off;
		nd->raw_len = it.title_len;
		menu_sanitize(str_ptr + it.title_off, it.title_len, nd->title, sizeof nd->title);
		menu_sanitize(str_ptr + it.key_off, it.key_len, nd->key, sizeof nd->key);
		if (it.parent >= 0) m_nodes[it.parent].has_children = 1;
		if (it.parent == -1 && !(it.flags & CW_MI_SEP)) usable++;
	}
	m_ncount = hdr.count;
	if (!usable) {
		fprintf(stderr, "corona-win: menu %u of id=%u has 0 usable top-level items, falling back to macOS menu\n", hdr.index, hdr.id);
		menu_pop_to(0);
		menu_fallback(w, hdr.index);
		return;
	}

	menu_pop_to(0);
	m_win = w;
	m_index = hdr.index;
	m_grab_serial = m_req_serial ? m_req_serial : last_serial;

	struct bar *bar = bar_of(w);
	int ax = 8, aw = 40;
	if (hdr.index >= 1 && (int)hdr.index <= bar->nm) {
		ax = bar->mx0[hdr.index - 1];
		aw = bar->mx1[hdr.index - 1] - bar->mx0[hdr.index - 1];
		if (ax < 0) ax = 0;
	}
	if (!menu_open_level(0, -1, ax, 0, aw, BAR_H, 0)) {
		menu_pop_to(0);
		menu_fallback(w, hdr.index);
		return;
	}
	if (bar->vis) bar_draw(w);
	fprintf(stderr, "corona-win: host menu %u of id=%u opened (%u items%s)\n",
		hdr.index, hdr.id, hdr.count, (hdr.flags & CW_MT_PARTIAL) ? ", partial" : "");
}

/* ---- pointer and keyboard interaction inside host menus ---- */
static int menu_row_at(struct menu_pop *p, int y) {
	int max_scroll = p->content_h > p->view_h ? p->content_h - p->view_h : 0;
	if (max_scroll > 0 && p->scroll_y > 0 && y < MENU_SCROLL_H) return -2; /* top scroll arrow */
	if (max_scroll > 0 && p->scroll_y < max_scroll && y >= p->view_h - MENU_SCROLL_H) return -3; /* bottom scroll arrow */
	int cy = y + p->scroll_y;
	for (int k = 0; k < p->nitems; k++) {
		if (cy >= p->iy[k] && cy < p->iy[k] + p->ih[k]) return k;
	}
	return -1;
}

static void menu_update_hover(int depth, int x, int y) {
	if (depth < 0 || depth >= m_npops) return;
	struct menu_pop *p = &m_pops[depth];
	p->px = x; p->py = y;
	int r = menu_row_at(p, y);
	if (r == -2) { m_scroll_dir = -1; return; }
	if (r == -3) { m_scroll_dir = 1; return; }
	m_scroll_dir = 0;

	int nsel = (r >= 0 && menu_item_selectable(p->items[r])) ? r : -1;
	int changed = nsel != p->sel;
	p->sel = nsel;
	if (nsel >= 0) {
		int node_idx = p->items[nsel];
		if ((m_nodes[node_idx].flags & CW_MI_SUBMENU) && m_nodes[node_idx].has_children) {
			menu_open_sub(depth, nsel);
		} else if (m_npops > depth + 1) {
			menu_pop_to(depth + 1);
		}
	} else if (m_npops > depth + 1) {
		menu_pop_to(depth + 1);
	}
	if (changed) menu_draw_pop(depth);
}

static void menu_ptr_enter(int depth, int x, int y) {
	m_ptr_pop = depth;
	menu_update_hover(depth, x, y);
}

static void menu_ptr_leave(int depth) {
	if (m_ptr_pop == depth) { m_ptr_pop = -1; m_scroll_dir = 0; }
	if (depth >= 0 && depth < m_npops && m_npops == depth + 1) {
		if (m_pops[depth].sel != -1) { m_pops[depth].sel = -1; menu_draw_pop(depth); }
	}
}

static void menu_ptr_motion(int x, int y) {
	if (m_ptr_pop >= 0 && m_ptr_pop < m_npops) menu_update_hover(m_ptr_pop, x, y);
}

static void menu_ptr_axis(double dy) {
	if (m_ptr_pop < 0 || m_ptr_pop >= m_npops) return;
	struct menu_pop *p = &m_pops[m_ptr_pop];
	int max_scroll = p->content_h > p->view_h ? p->content_h - p->view_h : 0;
	if (max_scroll <= 0) return;
	int step = (int)(dy * 3.0);
	if (step == 0) step = dy > 0 ? MENU_ITEM_H : -MENU_ITEM_H;
	int ny = p->scroll_y + step;
	if (ny < 0) ny = 0;
	if (ny > max_scroll) ny = max_scroll;
	if (ny != p->scroll_y) {
		p->scroll_y = ny;
		menu_update_hover(m_ptr_pop, p->px, p->py);
		menu_draw_pop(m_ptr_pop);
	}
}

static void menu_ptr_button(uint32_t serial, uint32_t btn, uint32_t st) {
	(void)serial;
	if (btn != 272 /* BTN_LEFT */ || st != WL_POINTER_BUTTON_STATE_PRESSED) return;
	if (m_ptr_pop < 0 || m_ptr_pop >= m_npops) return;
	struct menu_pop *p = &m_pops[m_ptr_pop];
	int r = menu_row_at(p, p->py);
	if (r == -2 || r == -3) {
		int max_scroll = p->content_h > p->view_h ? p->content_h - p->view_h : 0;
		p->scroll_y += (r == -2 ? -MENU_ITEM_H * 3 : MENU_ITEM_H * 3);
		if (p->scroll_y < 0) p->scroll_y = 0;
		if (p->scroll_y > max_scroll) p->scroll_y = max_scroll;
		menu_draw_pop(m_ptr_pop);
		return;
	}
	if (r < 0 || !menu_item_selectable(p->items[r])) return;
	int node_idx = p->items[r];
	if ((m_nodes[node_idx].flags & CW_MI_SUBMENU) && m_nodes[node_idx].has_children) {
		menu_open_sub(m_ptr_pop, r);
		return;
	}
	menu_activate(m_ptr_pop, r);
}

static void menu_move_sel(struct menu_pop *p, int dir) {
	if (p->nitems <= 0) return;
	int start = p->sel;
	for (int step = 1; step <= p->nitems; step++) {
		int idx = start < 0 ? (dir > 0 ? step - 1 : p->nitems - step) : (start + dir * step + p->nitems * 2) % p->nitems;
		if (menu_item_selectable(p->items[idx])) {
			p->sel = idx;
			menu_ensure_visible(p, idx);
			menu_draw_pop((int)(p - m_pops));
			return;
		}
	}
}

static void menu_switch_bar(int dir, uint32_t serial) {
	if (!m_win || !m_win->used) return;
	struct bar *b = bar_of(m_win);
	int nm = b->nm;
	if (nm <= 0 && b->menus[0]) {
		for (const char *q = b->menus; *q; q++) if (*q == '\n') nm++;
	}
	if (nm <= 1) return;
	int next = (int)m_index + dir;
	if (next < 1) next = nm;
	if (next > nm) next = 1;
	menu_open_req(m_win, (uint32_t)next, serial);
}

static void menu_key(uint32_t key, uint32_t st, uint32_t serial) {
	if (st != WL_KEYBOARD_KEY_STATE_PRESSED || m_npops <= 0) return;
	int d = m_npops - 1;
	struct menu_pop *p = &m_pops[d];
	if (key == 1 /* KEY_ESC */ || key == 68 /* KEY_F10 */) {
		menu_close();
	} else if (key == 108 /* KEY_DOWN */) {
		menu_move_sel(p, 1);
	} else if (key == 103 /* KEY_UP */) {
		menu_move_sel(p, -1);
	} else if (key == 102 /* KEY_HOME */) {
		p->sel = -1;
		menu_move_sel(p, 1);
	} else if (key == 107 /* KEY_END */) {
		p->sel = -1;
		menu_move_sel(p, -1);
	} else if (key == 104 /* KEY_PAGEUP */ || key == 109 /* KEY_PAGEDOWN */) {
		int dir = key == 109 ? 1 : -1;
		for (int k = 0; k < 6; k++) menu_move_sel(p, dir);
	} else if (key == 106 /* KEY_RIGHT */) {
		if (p->sel >= 0 && (m_nodes[p->items[p->sel]].flags & CW_MI_SUBMENU) && m_nodes[p->items[p->sel]].has_children) {
			if (menu_open_sub(d, p->sel) && m_npops > d + 1) menu_move_sel(&m_pops[d + 1], 1);
		} else if (m_npops > 1 && p->sel < 0) {
			menu_move_sel(p, 1);
		} else {
			menu_switch_bar(1, serial);
		}
	} else if (key == 105 /* KEY_LEFT */) {
		if (m_npops > 1) menu_pop_to(m_npops - 1);
		else menu_switch_bar(-1, serial);
	} else if (key == 28 /* KEY_ENTER */ || key == 96 /* KEY_KPENTER */ || key == 57 /* KEY_SPACE */) {
		if (p->sel >= 0) {
			int node_idx = p->items[p->sel];
			if ((m_nodes[node_idx].flags & CW_MI_SUBMENU) && m_nodes[node_idx].has_children) {
				if (menu_open_sub(d, p->sel) && m_npops > d + 1) menu_move_sel(&m_pops[d + 1], 1);
			} else {
				menu_activate(d, p->sel);
			}
		}
	}
}

static void menu_tick(void) {
	uint64_t t = now_ns();
	if (m_req_pending && t - m_req_ns >= MENU_TIMEOUT_NS) {
		struct win *w = m_req_win;
		uint32_t idx = m_req_index;
		m_req_pending = 0;
		m_req_win = NULL;
		fprintf(stderr, "corona-win: menu %u of id=%u timed out, falling back to macOS menu\n", idx, w ? w->id : 0);
		if (w && w->used) menu_fallback(w, idx);
	}
	if (m_scroll_dir != 0 && m_ptr_pop >= 0 && m_ptr_pop < m_npops && t - m_scroll_ns >= MENU_SCROLL_STEP_NS) {
		m_scroll_ns = t;
		struct menu_pop *p = &m_pops[m_ptr_pop];
		int max_scroll = p->content_h > p->view_h ? p->content_h - p->view_h : 0;
		int ny = p->scroll_y + m_scroll_dir * MENU_ITEM_H;
		if (ny < 0) ny = 0;
		if (ny > max_scroll) ny = max_scroll;
		if (ny != p->scroll_y) { p->scroll_y = ny; menu_draw_pop(m_ptr_pop); }
	}
}
