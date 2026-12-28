/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* The auto-hiding bar of a tile (issue #10), drawn by the host: nothing of it comes from macOS, so showing it sends no frames.
 * A wl_subsurface of the tile's surface, above the picture, drawn with cairo and pango at the tile's scale. It shows when the pointer
 * rests at the top edge (or F10), hides shortly after the pointer leaves, and stays while a menu of the tile is open.
 * Left: the app's menus (names from the guest, a click opens the real menu). Right: float/tile, full screen, close.
 * The empty part drags the tile (xdg_toplevel_move). CORONA_BAR=auto (default) | always | off. */
#include <cairo/cairo.h>
#include <pango/pangocairo.h>
#include <sys/inotify.h>
#include <wayland-client.h>

#define BAR_H 30            /* points */
#define BAR_REST_NS 100000000ull
#define BAR_HIDE_NS 500000000ull
enum { BAR_AUTO = CORONA_BAR_AUTO, BAR_ALWAYS = CORONA_BAR_ALWAYS, BAR_OFF = CORONA_BAR_OFF };
static int bar_mode = BAR_AUTO; static struct wl_subcompositor *subc;
static struct { double bg[3], fg[3], accent[3]; char font[64]; } theme = { {0.08, 0.09, 0.15}, {0.9, 0.89, 0.93}, {0.95, 0.45, 0.35}, "monospace" };
static int theme_ifd = -1;
struct bar { struct wl_surface *s; struct wl_subsurface *sub; int vis, hover, w_pts; uint64_t rest_ns, leave_ns, hold_ns; int nm; char menus[1024]; int mx0[24], mx1[24], px; uint64_t ign_ns; int bx[3]; struct win *owner; };
static void bar_motion(struct bar *b, int x);
static int menu_is_open(struct win *w);
static int menu_active_index(struct win *w);
static void menu_open_req(struct win *w, uint32_t index, uint32_t serial);
static void menu_bar_click(struct win *w, uint32_t index, uint32_t serial);
static void menu_close(void);
static void menu_theme_changed(void);
static struct bar bars[MAXWIN]; static struct bar *bar_ptr;      /* the bar the pointer is over */
static struct bar *bar_of(struct win *w) { return &bars[w - wins]; }
static struct win *win_of_bar_surface(struct wl_surface *s) { for (int i = 0; i < MAXWIN; i++) if (wins[i].used && bars[i].s == s) return &wins[i]; return NULL; }

static int hexcol(const char *p, double *c) { unsigned v; if (sscanf(p, "%x", &v) != 1) return 0; c[0] = ((v >> 16) & 255) / 255.0; c[1] = ((v >> 8) & 255) / 255.0; c[2] = (v & 255) / 255.0; return 1; }
static void theme_load(void) {      /* read the Omarchy theme colors and fontconfig family directly from disk, never popen */
	const char *home = getenv("HOME"); if (!home || !*home) return;
	char path[320]; FILE *tf = NULL;
	snprintf(path, sizeof path, "%s/.local/state/omarchy/current/theme/colors.toml", home); tf = fopen(path, "r");
	if (!tf) {
		char name[96] = "", slug[96] = "";
		snprintf(path, sizeof path, "%s/.local/state/omarchy/current/theme.name", home);
		FILE *nf = fopen(path, "r"); if (nf) { if (fgets(name, sizeof name, nf)) name[strcspn(name, "\r\n")] = 0; fclose(nf); }
		size_t k = 0; for (const char *c = name; *c && k < sizeof slug - 1; c++) slug[k++] = *c == ' ' ? '-' : (*c >= 'A' && *c <= 'Z') ? (char)(*c + 32) : *c;
		if (slug[0]) { snprintf(path, sizeof path, "%s/.config/omarchy/themes/%s/colors.toml", home, slug); tf = fopen(path, "r");
			if (!tf) { snprintf(path, sizeof path, "/usr/share/omarchy/themes/%s/colors.toml", slug); tf = fopen(path, "r"); } }
	}
	if (tf) { char l[256]; while (fgets(l, sizeof l, tf)) { char key[32], val[32]; if (sscanf(l, " %31[a-z_] = \"#%31[0-9a-fA-F]\"", key, val) == 2) { if (!strcmp(key, "background")) hexcol(val, theme.bg); else if (!strcmp(key, "foreground")) hexcol(val, theme.fg); else if (!strcmp(key, "accent")) hexcol(val, theme.accent); } } fclose(tf); }
	snprintf(path, sizeof path, "%s/.config/fontconfig/fonts.conf", home);
	FILE *ff = fopen(path, "r");
	if (ff) { char buf[4096]; size_t nr = fread(buf, 1, sizeof buf - 1, ff); buf[nr] = 0; fclose(ff);
		const char *ed = strstr(buf, "<edit");
		if (ed) { const char *s0 = strstr(ed, "<string>"), *s1 = s0 ? strstr(s0 + 8, "</string>") : NULL;
			if (s0 && s1 && s1 > s0 + 8 && (size_t)(s1 - (s0 + 8)) < sizeof theme.font) { memcpy(theme.font, s0 + 8, (size_t)(s1 - (s0 + 8))); theme.font[s1 - (s0 + 8)] = 0; } } }
	fprintf(stderr, "corona-win: theme loaded (font=\"%s\")\n", theme.font);
}
static void theme_watch_add(void) {
	const char *home = getenv("HOME"); if (theme_ifd < 0 || !home || !*home) return;
	char p[320]; const uint32_t m = IN_MOVED_TO | IN_CLOSE_WRITE | IN_CREATE | IN_ATTRIB;
	snprintf(p, sizeof p, "%s/.local/state/omarchy/current", home); inotify_add_watch(theme_ifd, p, m);
	snprintf(p, sizeof p, "%s/.local/state/omarchy/current/theme", home); inotify_add_watch(theme_ifd, p, m);
	snprintf(p, sizeof p, "%s/.config/fontconfig", home); inotify_add_watch(theme_ifd, p, m);
}
static void bar_draw(struct win *w);
static void bar_init(void) {
	theme_load();
	theme_ifd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC); theme_watch_add();
	/* warm fontconfig/pango once at startup so the first bar_show does not stall the event loop */
	cairo_surface_t *cs = cairo_image_surface_create(CAIRO_FORMAT_RGB24, 1, 1); cairo_t *cr = cairo_create(cs);
	PangoLayout *ly = pango_cairo_create_layout(cr); char fdsc[96]; snprintf(fdsc, sizeof fdsc, "%s 10", theme.font);
	PangoFontDescription *fd2 = pango_font_description_from_string(fdsc); pango_layout_set_font_description(ly, fd2);
	pango_layout_set_text(ly, "A", 1); int lw, lh; pango_layout_get_pixel_size(ly, &lw, &lh);
	g_object_unref(ly); pango_font_description_free(fd2); cairo_destroy(cr); cairo_surface_destroy(cs);
}
static void bar_theme_event(void) {
	char ev[1024]; int got = 0; while (read(theme_ifd, ev, sizeof ev) > 0) got = 1;
	if (!got) return;
	theme_watch_add(); theme_load();
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used && bars[i].vis) bar_draw(&wins[i]);
	menu_theme_changed();
	stats_theme_changed();
}
static void bar_release(void *d, struct wl_buffer *b) { (void)d; wl_buffer_destroy(b); }
static const struct wl_buffer_listener bar_buf_l = { bar_release };
static void bar_draw(struct win *w) {
	struct bar *b = bar_of(w); if (!b->vis || w->kind != CW_KIND_TOPLEVEL || !w->surf || !subc) return;
	int sc = host_chrome_scale(w), cw = 0, ch = 0; win_content_pts(w, &cw, &ch);
	int tw = w->pend_w > 0 ? w->pend_w : to_host_pt_w(w, cw); if (tw < 120) return;
	if (!b->s) { b->s = wl_compositor_create_surface(comp); b->sub = wl_subcompositor_get_subsurface(subc, b->s, w->surf); wl_subsurface_set_position(b->sub, 0, 0); wl_subsurface_set_desync(b->sub); b->owner = w; }
	b->w_pts = tw; int pw = tw * sc, ph = BAR_H * sc, stride = pw * 4; size_t size = (size_t)stride * (size_t)ph;
	int fd = memfd_create("corona-bar", MFD_CLOEXEC); if (fd < 0 || ftruncate(fd, (off_t)size) < 0) { if (fd >= 0) close(fd); return; }
	uint8_t *mem = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0); if (mem == MAP_FAILED) { close(fd); return; }
	cairo_surface_t *cs = cairo_image_surface_create_for_data(mem, CAIRO_FORMAT_RGB24, pw, ph, stride); cairo_t *cr = cairo_create(cs); cairo_scale(cr, sc, sc);
	cairo_set_source_rgb(cr, theme.bg[0], theme.bg[1], theme.bg[2]); cairo_paint(cr);
	cairo_set_source_rgb(cr, theme.accent[0], theme.accent[1], theme.accent[2]); cairo_rectangle(cr, 0, BAR_H - 1, tw, 1); cairo_fill(cr);
	PangoLayout *ly = pango_cairo_create_layout(cr); char fdsc[96]; snprintf(fdsc, sizeof fdsc, "%s 10", theme.font); PangoFontDescription *fd2 = pango_font_description_from_string(fdsc); pango_layout_set_font_description(ly, fd2);
	int x = 10; b->nm = 0; const char *p = b->menus;
	while (*p && b->nm < 24) {
		const char *e = strchr(p, '\n'); size_t l = e ? (size_t)(e - p) : strlen(p); if (l >= 64) l = 63; char nm[64]; memcpy(nm, p, l); nm[l] = 0; p = e ? e + 1 : p + strlen(p);
		pango_layout_set_text(ly, nm, -1); int lw, lh; pango_layout_get_pixel_size(ly, &lw, &lh);
		if (b->hover == b->nm + 1 || menu_active_index(w) == b->nm + 1) { cairo_set_source_rgba(cr, theme.accent[0], theme.accent[1], theme.accent[2], 0.35); cairo_rectangle(cr, x - 6, 3, lw + 12, BAR_H - 7); cairo_fill(cr); }
		cairo_set_source_rgb(cr, theme.fg[0], theme.fg[1], theme.fg[2]); cairo_move_to(cr, x, (BAR_H - lh) / 2.0 - 0.5); pango_cairo_show_layout(cr, ly);
		b->mx0[b->nm] = x - 8; b->mx1[b->nm] = x + lw + 8; b->nm++; x += lw + 16;
	}
	/* right side: float/tile, full screen, close — drawn only in tiling/fullscreen mode without WM SSD so
	 * floating windows never duplicate the WM/DE's native titlebar controls while keeping macOS menus clickable. */
	if (corona_bar_draw_win_controls(w->tiled, w->fs, wm_ssd)) {
		for (int i = 0; i < 3; i++) {
			int bx = tw - 10 - (3 - i) * 28; b->bx[i] = bx; double cx = bx + 14, cy = BAR_H / 2.0;
			if (b->hover == 100 + i) { cairo_set_source_rgba(cr, theme.accent[0], theme.accent[1], theme.accent[2], 0.35); cairo_rectangle(cr, bx + 1, 3, 26, BAR_H - 7); cairo_fill(cr); }
			cairo_set_source_rgb(cr, theme.fg[0], theme.fg[1], theme.fg[2]); cairo_set_line_width(cr, 1.3);
			if (i == 0) { cairo_rectangle(cr, cx - 6, cy - 3, 8, 7); cairo_stroke(cr); cairo_rectangle(cr, cx - 2, cy - 6.5, 8, 7); cairo_stroke(cr); }
			else if (i == 1) { double a = 6, s = 3; cairo_move_to(cr, cx - a, cy - a + s); cairo_line_to(cr, cx - a, cy - a); cairo_line_to(cr, cx - a + s, cy - a); cairo_move_to(cr, cx + a - s, cy - a); cairo_line_to(cr, cx + a, cy - a); cairo_line_to(cr, cx + a, cy - a + s); cairo_move_to(cr, cx + a, cy + a - s); cairo_line_to(cr, cx + a, cy + a); cairo_line_to(cr, cx + a - s, cy + a); cairo_move_to(cr, cx - a + s, cy + a); cairo_line_to(cr, cx - a, cy + a); cairo_line_to(cr, cx - a, cy + a - s); cairo_stroke(cr); }
			else { cairo_move_to(cr, cx - 5, cy - 5); cairo_line_to(cr, cx + 5, cy + 5); cairo_move_to(cr, cx + 5, cy - 5); cairo_line_to(cr, cx - 5, cy + 5); cairo_stroke(cr); }
		}
	} else {
		for (int i = 0; i < 3; i++) b->bx[i] = -1000;
	}
	g_object_unref(ly); pango_font_description_free(fd2); cairo_destroy(cr); cairo_surface_flush(cs); cairo_surface_destroy(cs);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int32_t)size); struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, pw, ph, stride, WL_SHM_FORMAT_XRGB8888); wl_shm_pool_destroy(pool); close(fd); munmap(mem, size);
	struct wl_region *reg = wl_compositor_create_region(comp); wl_region_add(reg, 0, 0, tw, BAR_H); wl_surface_set_opaque_region(b->s, reg); wl_region_destroy(reg);
	wl_buffer_add_listener(buf, &bar_buf_l, NULL); wl_surface_set_buffer_scale(b->s, sc); wl_surface_attach(b->s, buf, 0, 0); wl_surface_damage_buffer(b->s, 0, 0, pw, ph); wl_surface_commit(b->s);
}
static void bar_show(struct win *w) {
	if (bar_mode == BAR_OFF || w->kind != CW_KIND_TOPLEVEL || !subc) return;
	struct bar *b = bar_of(w);
	b->leave_ns = 0; b->rest_ns = 0;
	if (!b->vis) { b->vis = 1; b->hover = 0; fprintf(stderr, "corona-win: bar of id=%u shown (%d menus)\n", w->id, b->menus[0] ? 1 : 0); }
	bar_draw(w);
}
static void bar_hide(struct win *w) {
	struct bar *b = bar_of(w);
	if (!b->vis || !b->s) { b->vis = 0; return; }
	b->vis = 0; b->hover = 0;
	if (bar_ptr == b) bar_ptr = NULL;
	wl_surface_set_opaque_region(b->s, NULL);
	wl_surface_attach(b->s, NULL, 0, 0); wl_surface_commit(b->s);
}
static void bar_destroy(struct win *w) { struct bar *b = bar_of(w); if (bar_ptr == b) bar_ptr = NULL; if (b->sub) wl_subsurface_destroy(b->sub); if (b->s) wl_surface_destroy(b->s); memset(b, 0, sizeof *b); }
static int bar_menu_open(struct win *w) { if (menu_is_open(w)) return 1; for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].kind == CW_KIND_POPUP && wins[i].parent == w->id && wins[i].ci == w->ci) return 1; return 0; }
static void on_menus(const uint8_t *b, size_t n) {
	struct cw_menus m; if (n < sizeof m) return; memcpy(&m, b, sizeof m); struct win *w = find(m.id); if (!w || n < sizeof m + m.len || m.len >= sizeof bar_of(w)->menus) return;
	struct bar *r = bar_of(w); memcpy(r->menus, b + sizeof m, m.len); r->menus[m.len] = 0; if (r->vis) bar_draw(w);
}
/* the pointer in the tile's own surface: resting at the top edge shows the bar; being low in the tile hides it */
static void bar_main_motion(struct win *w, int x, int y) {
	if (w->kind != CW_KIND_TOPLEVEL) return;
	struct bar *b = bar_of(w);
	if (b->vis && menu_is_open(w) && y >= 0 && y < BAR_H) { bar_motion(b, x); return; }
	if (bar_mode != BAR_AUTO) return;
	if (!corona_bar_auto_hover_allowed(bar_mode, w->tiled, w->fs, wm_ssd)) {
		b->rest_ns = 0;
	} else {
		if (y >= 0 && y < 8 && !b->vis) { if (!b->rest_ns) b->rest_ns = now_ns(); } else b->rest_ns = 0;
	}
	if (b->vis) { if (y > BAR_H + 6) { if (!b->leave_ns) b->leave_ns = now_ns(); } else b->leave_ns = 0; }
}
static void bar_pointer_gone(struct win *w) { struct bar *b = bar_of(w); b->rest_ns = 0; if (b->hover) { b->hover = 0; if (b->vis) bar_draw(w); } if (b->vis && !b->leave_ns) b->leave_ns = now_ns(); }
static int bar_pending(void) { for (int i = 0; i < MAXWIN; i++) if (wins[i].used && (bars[i].rest_ns || bars[i].leave_ns || bars[i].hold_ns)) return 1; return 0; }
static void bar_tick(void) {
	uint64_t t = now_ns();
	for (int i = 0; i < MAXWIN; i++) {
		if (!wins[i].used || wins[i].kind != CW_KIND_TOPLEVEL) continue;
		struct bar *b = &bars[i]; struct win *w = &wins[i];
		if (bar_mode == BAR_ALWAYS && !b->vis && w->configured && w->fw > 0) { bar_show(w); continue; }
		if (b->vis) { int cw = 0, ch = 0; win_content_pts(w, &cw, &ch); int tw = w->pend_w > 0 ? w->pend_w : to_host_pt_w(w, cw); if (tw != b->w_pts) { b->ign_ns = t + 300000000ull; bar_draw(w); if (bar_ptr == b) bar_motion(b, b->px); } }      /* the tile was resized (full screen, floating): lay the bar out again, its buttons moved */
		if (b->rest_ns && t - b->rest_ns >= BAR_REST_NS) {
			if (corona_bar_auto_hover_allowed(bar_mode, w->tiled, w->fs, wm_ssd)) bar_show(w);
			else b->rest_ns = 0;
		}
		if (bar_mode == BAR_ALWAYS) continue;
		if (b->hold_ns && t > b->hold_ns) b->hold_ns = 0;
		if (b->vis && (bar_menu_open(w) || b->hold_ns || bar_ptr == b)) { if (b->leave_ns) b->leave_ns = 0; continue; }
		if (b->vis && b->leave_ns && t - b->leave_ns >= BAR_HIDE_NS) { b->leave_ns = 0; bar_hide(w); }
	}
}
static void bar_run_float(void) {      /* float/tile has no Wayland request: ask the compositor (Hyprland) to toggle the focused window, which is this one */
	pid_t p = fork(); if (p == 0) { const char *c = getenv("CORONA_FLOAT_CMD"); if (c && *c) execlp("sh", "sh", "-c", c, (char *)NULL); else execlp("hyprctl", "hyprctl", "dispatch", "hl.dsp.window.float({ action = \"toggle\" })", (char *)NULL); _exit(1); }
	else if (p > 0) { signal(SIGCHLD, SIG_IGN); }
}
static int bar_hit(struct bar *b, int x) { for (int i = 0; i < b->nm; i++) if (x >= b->mx0[i] && x < b->mx1[i]) return i + 1; for (int i = 0; i < 3; i++) if (b->bx[i] >= 0 && x >= b->bx[i] && x < b->bx[i] + 28) return 100 + i; return 0; }
static void bar_motion(struct bar *b, int x) {
	struct win *w = b->owner; b->px = x; int h = bar_hit(b, x);
	if (h != b->hover) { b->hover = h; bar_draw(w); }
	if (menu_is_open(w) && h >= 1 && h <= b->nm && h != menu_active_index(w)) menu_open_req(w, (uint32_t)h, 0);
}
static void bar_button(struct bar *b, uint32_t serial, uint32_t btn, uint32_t st) {
	struct win *w = b->owner; int h = bar_hit(b, b->px);      /* from the layout as drawn now, not from a hover that may predate a resize */
	if (btn != 272 /* BTN_LEFT */ || st != WL_POINTER_BUTTON_STATE_PRESSED) return;
	if (now_ns() < b->ign_ns) { fprintf(stderr, "corona-win: bar of id=%u: click ignored, the tile is being resized\n", w->id); return; }      /* the buttons move when the size changes: a click right after one may mean the old layout */
	fprintf(stderr, "corona-win: bar of id=%u clicked at %d, item %d (tile %d wide, buttons at %d %d %d)\n", w->id, b->px, h, b->w_pts, b->bx[0], b->bx[1], b->bx[2]);
	if (h >= 100 && h <= 101) b->ign_ns = now_ns() + 600000000ull;
	if (h >= 1 && h <= 24) { menu_bar_click(w, (uint32_t)h, serial); }
	else {
		if (menu_is_open(w)) menu_close();
		if (h == 100) bar_run_float();
		else if (h == 101) { if (w->fs) xdg_toplevel_unset_fullscreen(w->tl); else xdg_toplevel_set_fullscreen(w->tl, NULL); }
		else if (h == 102) { use(w); struct cw_close c = { w->id }; send_msg(CW_CLOSE, &c, sizeof c); }
		else if (w->tl && seat) xdg_toplevel_move(w->tl, seat, serial);
	}
}
