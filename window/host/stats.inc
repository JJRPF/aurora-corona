/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* Opt-in live stats overlay (CORONA_STATS=1 / --stats / F9 toggle), included by corona-win.c after plane-client.inc.
 * Drawn on the host as a compact, semi-transparent, pointer-passthrough wl_subsurface in the top-right of each tile
 * (below BAR_H so it never collides with the bar), using the same Omarchy theme colors/font as bar.inc.
 * Updates at ~2 Hz (500 ms) and uses only arrival/commit timestamps (zero dma-buf CPU reads when CORONA_PROBE is off). */

#define STATS_INTERVAL_NS 500000000ull
#define STATS_WINDOW_NS   2000000000ull
#define STATS_RING_N      256
#define STATS_IN_N        32

struct wstat {
	struct { uint64_t ts; uint32_t gap_us; } ev[STATS_RING_N];
	int ev_head, ev_cnt;
	uint64_t last_ts;
	uint64_t chg_ts[STATS_RING_N];
	int chg_head, chg_cnt;
	uint64_t in_arm_ns;
	uint32_t in_us[STATS_IN_N];
	int in_head, in_cnt;
	uint32_t in_last_us;
	int last_is_ring;
};

struct stats_ov {
	struct wl_surface *s;
	struct wl_subsurface *sub;
	int vis, x_pts, y_pts, w_pts, h_pts, last_tw;
};

static struct wstat wstats[MAXWIN];
static struct stats_ov stats_ovs[MAXWIN];
static uint64_t stats_last_draw;
static int stats_dirty;

static void stats_on_commit(struct win *w, uint64_t t_ns, int is_ring) {
	if (!w || !w->used) return;
	struct wstat *st = &wstats[w - wins];
	uint32_t gap_us = 0;
	if (st->last_ts && t_ns > st->last_ts && t_ns - st->last_ts < 5000000000ull) {
		uint64_t g = (t_ns - st->last_ts) / 1000ull;
		gap_us = g > 0xffffffffu ? 0xffffffffu : (uint32_t)g;
	}
	st->last_ts = t_ns;
	st->last_is_ring = is_ring;
	st->ev[st->ev_head].ts = t_ns;
	st->ev[st->ev_head].gap_us = gap_us;
	st->ev_head = (st->ev_head + 1) % STATS_RING_N;
	if (st->ev_cnt < STATS_RING_N) st->ev_cnt++;
	if (st->in_arm_ns && t_ns >= st->in_arm_ns) {
		uint64_t l = t_ns - st->in_arm_ns;
		st->in_arm_ns = 0;
		if (l < 2000000000ull) {
			uint32_t us = (uint32_t)(l / 1000ull);
			st->in_last_us = us;
			st->in_us[st->in_head] = us;
			st->in_head = (st->in_head + 1) % STATS_IN_N;
			if (st->in_cnt < STATS_IN_N) st->in_cnt++;
		}
	}
}

static void stats_on_probe_change(struct win *w, uint64_t t_ns) {
	if (!w || !w->used) return;
	struct wstat *st = &wstats[w - wins];
	st->chg_ts[st->chg_head] = t_ns;
	st->chg_head = (st->chg_head + 1) % STATS_RING_N;
	if (st->chg_cnt < STATS_RING_N) st->chg_cnt++;
}

static void stats_arm_input(struct win *w, uint64_t t_ns) {
	if (!w || !w->used) return;
	struct wstat *st = &wstats[w - wins];
	if (!st->in_arm_ns || (t_ns > st->in_arm_ns && t_ns - st->in_arm_ns > 2000000000ull))
		st->in_arm_ns = t_ns;
}

static void stats_record_input(struct win *w, uint64_t lat_ns) {
	if (!w || !w->used) return;
	struct wstat *st = &wstats[w - wins];
	st->in_arm_ns = 0;
	if (lat_ns >= 2000000000ull) return;
	uint32_t us = (uint32_t)(lat_ns / 1000ull);
	st->in_last_us = us;
	st->in_us[st->in_head] = us;
	st->in_head = (st->in_head + 1) % STATS_IN_N;
	if (st->in_cnt < STATS_IN_N) st->in_cnt++;
}

static void stats_hide_win(struct win *w) {
	struct stats_ov *ov = &stats_ovs[w - wins];
	if (!ov->vis || !ov->s) { ov->vis = 0; return; }
	ov->vis = 0;
	wl_surface_attach(ov->s, NULL, 0, 0);
	wl_surface_commit(ov->s);
}

static void stats_destroy(struct win *w) {
	int idx = (int)(w - wins);
	struct stats_ov *ov = &stats_ovs[idx];
	if (ov->sub) wl_subsurface_destroy(ov->sub);
	if (ov->s) wl_surface_destroy(ov->s);
	memset(ov, 0, sizeof *ov);
	memset(&wstats[idx], 0, sizeof wstats[idx]);
}

static void stats_draw_win(struct win *w, uint64_t now) {
	if (!stats_on || !subc || !w->used || w->kind != CW_KIND_TOPLEVEL || !w->surf || !w->configured) return;
	struct stats_ov *ov = &stats_ovs[w - wins];
	struct wstat *st = &wstats[w - wins];
	int gsc = w->sc > 0 ? w->sc : 1;
	int sc = host_chrome_scale(w);
	int cw = 0, ch = 0;
	win_content_pts(w, &cw, &ch);
	int tw = w->pend_w > 0 ? w->pend_w : to_host_pt_w(w, cw);
	int th = w->pend_h > 0 ? w->pend_h : to_host_pt_w(w, ch);
	if (tw < 160 || th < 100) { stats_hide_win(w); return; }

	/* Gather 2 s rolling window metrics */
	uint32_t gaps[STATS_RING_N];
	int ngaps = 0, nev = 0;
	for (int i = 0; i < st->ev_cnt; i++) {
		int idx = (st->ev_head - 1 - i + STATS_RING_N) % STATS_RING_N;
		if (now < st->ev[idx].ts || now - st->ev[idx].ts > STATS_WINDOW_NS) break;
		nev++;
		if (st->ev[idx].gap_us > 0 && ngaps < STATS_RING_N) gaps[ngaps++] = st->ev[idx].gap_us;
	}
	int nchg = 0;
	if (probe_on) {
		for (int i = 0; i < st->chg_cnt; i++) {
			int idx = (st->chg_head - 1 - i + STATS_RING_N) % STATS_RING_N;
			if (now < st->chg_ts[idx] || now - st->chg_ts[idx] > STATS_WINDOW_NS) break;
			nchg++;
		}
	}
	double fps = nev / (STATS_WINDOW_NS / 1e9);
	double chg_fps = nchg / (STATS_WINDOW_NS / 1e9);

	char l1[96], l2[96], l3[96], l4[96], l5[96];
	int rbw = 0, rbh = 0;
	int ring_ok = w->nc_live && w->nc_buf >= 0 && nc_buf_dims(w->nc_buf, &rbw, &rbh);
	if (ring_ok)
		snprintf(l1, sizeof l1, "no-copy  %dx%d@%d / %dx%d", tw, th, gsc, rbw, rbh);
	else
		snprintf(l1, sizeof l1, "frames   %dx%d@%d", tw, th, gsc);

	if (w->nc_live && probe_on)
		snprintf(l2, sizeof l2, "shows %5.1f/s  chg %5.1f/s", fps, chg_fps);
	else if (w->nc_live)
		snprintf(l2, sizeof l2, "shows %5.1f/s", fps);
	else
		snprintf(l2, sizeof l2, "commits %5.1f/s  drops %llu", fps, (unsigned long long)w->drops);

	if (ngaps > 0) {
		qsort(gaps, (size_t)ngaps, sizeof(uint32_t), cmp_u32);
		double p50 = gaps[ngaps / 2] / 1000.0;
		double p95 = gaps[(ngaps * 95) / 100] / 1000.0;
		double mx = gaps[ngaps - 1] / 1000.0;
		snprintf(l3, sizeof l3, "gap p50 %4.1f  p95 %4.1f  max %4.1f ms", p50, p95, mx);
	} else {
		snprintf(l3, sizeof l3, "gap idle");
	}

	if (st->in_cnt > 0) {
		uint32_t ins[STATS_IN_N];
		memcpy(ins, st->in_us, (size_t)st->in_cnt * sizeof(uint32_t));
		qsort(ins, (size_t)st->in_cnt, sizeof(uint32_t), cmp_u32);
		double ip50 = ins[st->in_cnt / 2] / 1000.0;
		snprintf(l4, sizeof l4, "in->pic last %4.1f  p50 %4.1f ms", st->in_last_us / 1000.0, ip50);
	} else {
		snprintf(l4, sizeof l4, "in->pic --");
	}

	if (conns[w->ci].have_off)
		snprintf(l5, sizeof l5, "rec %llu  det %llu  frc %llu  rtt %.1f ms",
			(unsigned long long)nc_recoveries, (unsigned long long)nc_detaches,
			(unsigned long long)nc_forced, conns[w->ci].best_rtt / 1e6);
	else
		snprintf(l5, sizeof l5, "rec %llu  det %llu  frc %llu  rtt --",
			(unsigned long long)nc_recoveries, (unsigned long long)nc_detaches,
			(unsigned long long)nc_forced);

	const char *lines[5] = { l1, l2, l3, l4, l5 };
	int pad_x = 10, pad_y = 7, gap_y = 2;

	/* Measure text using a tiny scratch surface so the card fits tightly */
	cairo_surface_t *mcs = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 1, 1);
	cairo_t *mcr = cairo_create(mcs);
	PangoLayout *mly = pango_cairo_create_layout(mcr);
	char fdsc[96];
	snprintf(fdsc, sizeof fdsc, "%s 9", theme.font);
	PangoFontDescription *fdesc = pango_font_description_from_string(fdsc);
	pango_layout_set_font_description(mly, fdesc);
	int max_lw = 0, line_h = 13;
	for (int i = 0; i < 5; i++) {
		int lw = 0, lh = 0;
		pango_layout_set_text(mly, lines[i], -1);
		pango_layout_get_pixel_size(mly, &lw, &lh);
		if (lw > max_lw) max_lw = lw;
		if (lh > line_h) line_h = lh;
	}
	g_object_unref(mly);
	cairo_destroy(mcr);
	cairo_surface_destroy(mcs);

	int bw = max_lw + pad_x * 2;
	if (bw < 210) bw = 210;
	if (bw > tw - 16) bw = tw - 16;
	int bh = pad_y * 2 + 5 * line_h + 4 * gap_y;
	if (bh > th - BAR_H - 16) { pango_font_description_free(fdesc); stats_hide_win(w); return; }

	int x = tw - bw - 10;
	if (x < 8) x = 8;
	int y = BAR_H + 8;

	if (!ov->s) {
		ov->s = wl_compositor_create_surface(comp);
		ov->sub = wl_subcompositor_get_subsurface(subc, ov->s, w->surf);
		wl_subsurface_set_desync(ov->sub);
		struct wl_region *empty = wl_compositor_create_region(comp);
		wl_surface_set_input_region(ov->s, empty);
		wl_region_destroy(empty);
	}
	if (!ov->vis || ov->x_pts != x || ov->y_pts != y) {
		wl_subsurface_set_position(ov->sub, x, y);
		ov->x_pts = x; ov->y_pts = y;
	}
	ov->w_pts = bw; ov->h_pts = bh; ov->last_tw = tw; ov->vis = 1;

	int pw = bw * sc, ph = bh * sc, stride = pw * 4;
	size_t size = (size_t)stride * (size_t)ph;
	int fd = memfd_create("corona-stats", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, (off_t)size) < 0) { if (fd >= 0) close(fd); pango_font_description_free(fdesc); return; }
	uint8_t *mem = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (mem == MAP_FAILED) { close(fd); pango_font_description_free(fdesc); return; }

	cairo_surface_t *cs = cairo_image_surface_create_for_data(mem, CAIRO_FORMAT_ARGB32, pw, ph, stride);
	cairo_t *cr = cairo_create(cs);
	cairo_scale(cr, sc, sc);
	cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
	cairo_set_source_rgba(cr, 0, 0, 0, 0);
	cairo_paint(cr);
	cairo_set_operator(cr, CAIRO_OPERATOR_OVER);

	/* Rounded semi-transparent panel */
	double r = 6.0;
	cairo_new_sub_path(cr);
	cairo_arc(cr, bw - r, r, r, -1.5707963, 0);
	cairo_arc(cr, bw - r, bh - r, r, 0, 1.5707963);
	cairo_arc(cr, r, bh - r, r, 1.5707963, 3.1415927);
	cairo_arc(cr, r, r, r, 3.1415927, 4.7123890);
	cairo_close_path(cr);
	cairo_set_source_rgba(cr, theme.bg[0], theme.bg[1], theme.bg[2], 0.84);
	cairo_fill_preserve(cr);
	cairo_set_source_rgba(cr, theme.accent[0], theme.accent[1], theme.accent[2], 0.65);
	cairo_set_line_width(cr, 1.0);
	cairo_stroke(cr);

	PangoLayout *ly = pango_cairo_create_layout(cr);
	pango_layout_set_font_description(ly, fdesc);
	int cy = pad_y;
	for (int i = 0; i < 5; i++) {
		if (i == 0)
			cairo_set_source_rgba(cr, theme.accent[0], theme.accent[1], theme.accent[2], 1.0);
		else if (i == 4)
			cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], 0.80);
		else
			cairo_set_source_rgba(cr, theme.fg[0], theme.fg[1], theme.fg[2], 0.96);
		cairo_move_to(cr, pad_x, cy);
		pango_layout_set_text(ly, lines[i], -1);
		pango_cairo_show_layout(cr, ly);
		cy += line_h + gap_y;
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
	wl_surface_set_buffer_scale(ov->s, sc);
	wl_surface_attach(ov->s, buf, 0, 0);
	wl_surface_damage_buffer(ov->s, 0, 0, pw, ph);
	wl_surface_commit(ov->s);
}

static void stats_toggle(void) {
	if (!subc) { fprintf(stderr, "corona-win: stats overlay needs wl_subcompositor\n"); return; }
	stats_on = !stats_on;
	fprintf(stderr, "corona-win: stats overlay %s\n", stats_on ? "ON" : "OFF");
	if (!stats_on) {
		for (int i = 0; i < MAXWIN; i++) if (wins[i].used) stats_hide_win(&wins[i]);
	} else {
		stats_dirty = 1;
		stats_last_draw = 0;
	}
}

static void stats_theme_changed(void) {
	if (stats_on) stats_dirty = 1;
}

static int stats_pending(void) {
	return stats_on && subc != NULL;
}

static void stats_tick(void) {
	if (!stats_on || !subc) return;
	uint64_t t = now_ns();
	int need = stats_dirty || !stats_last_draw || (t - stats_last_draw >= STATS_INTERVAL_NS);
	if (!need) {
		for (int i = 0; i < MAXWIN; i++) {
			if (!wins[i].used || wins[i].kind != CW_KIND_TOPLEVEL || !wins[i].configured) continue;
			int cw = 0, ch = 0; win_content_pts(&wins[i], &cw, &ch);
			int tw = wins[i].pend_w > 0 ? wins[i].pend_w : cw;
			if (!stats_ovs[i].vis || stats_ovs[i].last_tw != tw) { need = 1; break; }
		}
	}
	if (!need) return;
	stats_dirty = 0;
	stats_last_draw = t;
	for (int i = 0; i < MAXWIN; i++)
		if (wins[i].used && wins[i].kind == CW_KIND_TOPLEVEL && wins[i].configured)
			stats_draw_win(&wins[i], t);
}
