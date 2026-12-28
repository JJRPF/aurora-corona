/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* fake-guest: stands in for the macOS agent so the host side can be tested with no VM.
 * usage: fake-guest [port=7077] [secs=10] [n=2] [fps=60] [mode=basic|die] [size=640x400]
 * It opens n windows and draws a static gradient plus a moving bar and a square that follows the pointer; only the
 * changed rectangles are sent. It sends title updates, reacts to focus, pointer, keys, close, popup dismissal and
 * configure (window 2 has a 400x300 minimum and refuses to go smaller, like an app would). A click in window 1 opens
 * a popup (a menu stand-in) at the click that closes itself after 3 s. The last window is removed by the guest at half
 * time. mode=die: after secs/2 it writes half a frame and exits, to test the host when the guest vanishes mid-frame. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <math.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include "../proto.h"
#include "../agent-app/handoff-proto.h"

struct fw { uint32_t id, kind, parent; int w, h, minw, minh; uint8_t *px; int live; int want_w, want_h; double apply_at;
            int barx, sqx, sqy, keys; uint64_t input_ns; int resized; double born; char app[64], title[96]; };
static int fd;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static uint64_t now_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec; }
static void writeall(const void *p, size_t n) {
	const char *c = p; while (n) { ssize_t k = write(fd, c, n); if (k < 0 && errno == EINTR) continue; if (k <= 0) { perror("fake-guest: write"); exit(1); } c += k; n -= (size_t)k; }
}
static int64_t clock_off;      /* clockoff=SECONDS: this guest's clock runs that far ahead of the host's, to test the ping */
static void sendm(uint32_t type, const void *b, size_t n, const void *x, size_t xn) {
	struct cw_hdr h = { (uint32_t)(n + xn), type }; writeall(&h, sizeof h); writeall(b, n); if (xn) writeall(x, xn);
}
static void px_set(struct fw *w, int x, int y, uint8_t r, uint8_t g, uint8_t b) {
	if (x < 0 || y < 0 || x >= w->w || y >= w->h) return;
	uint8_t *p = w->px + ((size_t)y * w->w + x) * 4; p[0] = b; p[1] = g; p[2] = r; p[3] = 255;
}
static void background(struct fw *w) {
	free(w->px); w->px = malloc((size_t)w->w * w->h * 4);
	for (int y = 0; y < w->h; y++) for (int x = 0; x < w->w; x++) {
		uint8_t r = (uint8_t)(255 * x / w->w), g = (uint8_t)(255 * y / w->h), b = w->kind == CW_KIND_POPUP ? 40 : (w->id == 1 ? 90 : 200);
		if (x < 3 || y < 3 || x >= w->w - 3 || y >= w->h - 3) r = g = b = 255;       /* 3 px white border: shows cropping */
		px_set(w, x, y, r, g, b);
	}
}
static void box(struct fw *w, int x0, int y0, int bw, int bh, uint8_t r, uint8_t g, uint8_t b) {
	for (int y = y0; y < y0 + bh; y++) for (int x = x0; x < x0 + bw; x++) px_set(w, x, y, r, g, b);
}
/* restore the gradient under a box, then the caller draws the moving things again */
static void restore(struct fw *w, int x0, int y0, int bw, int bh) {
	for (int y = y0; y < y0 + bh; y++) for (int x = x0; x < x0 + bw; x++) {
		if (x < 0 || y < 0 || x >= w->w || y >= w->h) continue;
		uint8_t r = (uint8_t)(255 * x / w->w), g = (uint8_t)(255 * y / w->h), b = w->kind == CW_KIND_POPUP ? 40 : (w->id == 1 ? 90 : 200);
		if (x < 3 || y < 3 || x >= w->w - 3 || y >= w->h - 3) r = g = b = 255;
		px_set(w, x, y, r, g, b);
	}
}
static void send_frame(struct fw *w, const struct cw_rect *rs, int nr) {
	size_t px = 0; for (int i = 0; i < nr; i++) px += (size_t)rs[i].w * rs[i].h * 4;
	struct cw_win_frame f = { w->id, w->w, w->h, CW_FMT_ARGB8888, (uint32_t)nr, 0, now_ns() + (uint64_t)clock_off, w->input_ns };
	struct cw_hdr h = { (uint32_t)(sizeof f + nr * sizeof *rs + px), CW_WIN_FRAME }; writeall(&h, sizeof h); writeall(&f, sizeof f); writeall(rs, nr * sizeof *rs);
	for (int i = 0; i < nr; i++) for (int y = 0; y < rs[i].h; y++) writeall(w->px + ((size_t)(rs[i].y + y) * w->w + rs[i].x) * 4, (size_t)rs[i].w * 4);
	w->input_ns = 0;
}
static struct cw_rect clip(struct fw *w, int x, int y, int bw, int bh) {
	int x1 = x + bw, y1 = y + bh; if (x < 0) x = 0; if (y < 0) y = 0; if (x1 > w->w) x1 = w->w; if (y1 > w->h) y1 = w->h;
	return (struct cw_rect){ x, y, x1 > x ? x1 - x : 0, y1 > y ? y1 - y : 0 };
}
static int g_scale = 1;
static void send_add(struct fw *w, int px, int py) {
	const char *app = w->app[0] ? w->app : "corona.fake";
	char title[96];
	if (w->title[0]) snprintf(title, sizeof title, "%s", w->title);
	else snprintf(title, sizeof title, w->kind == CW_KIND_POPUP ? "popup" : (w->id == 1 ? "Fake window one" : "Fake window two (min 400x300)"));
	struct cw_win_add a = { w->id, w->kind, w->parent, w->w, w->h, (uint32_t)(g_scale * 1000), w->minw, w->minh, 0, 0, px, py, (uint16_t)strlen(app), (uint16_t)strlen(title) };
	char x[256]; memcpy(x, app, a.applen); memcpy(x + a.applen, title, a.titlelen); sendm(CW_WIN_ADD, &a, sizeof a, x, a.applen + a.titlelen);
}
static void send_nc_rect(struct fw *w, int x, int y, int dw, int dh) {
	int rw = w->w * g_scale, rh = w->h * g_scale;
	if (x + rw > dw) rw = dw - x;
	if (y + rh > dh) rh = dh - y;
	if (rw < 1) rw = 1;
	if (rh < 1) rh = 1;
	struct cw_nc_rect r = { w->id, x, y, rw, rh, 1, dw, dh };
	sendm(CW_NC_RECT, &r, sizeof r, NULL, 0);
}
static void send_title(struct fw *w, const char *t) {
	struct cw_win_title m = { w->id, (uint16_t)strlen(t), 0 }; sendm(CW_WIN_TITLE, &m, sizeof m, t, m.titlelen);
}

/* Optional made-up menu tree for testing GH-14 host menus (menus=host | menus=old). */
static int spell_ticked = 1;
struct mbuild { struct cw_menu_item it[CW_MENU_MAX_ITEMS]; uint32_t n; char str[CW_MENU_MAX_STR]; uint32_t sl; };
static int mb_add(struct mbuild *mb, int32_t parent, uint32_t ax_idx, uint32_t flags, const char *title, const char *key) {
	if (mb->n >= CW_MENU_MAX_ITEMS) return -1;
	size_t tl = title ? strlen(title) : 0, kl = key ? strlen(key) : 0;
	if (mb->sl + tl + kl > CW_MENU_MAX_STR) return -1;
	int idx = (int)mb->n++;
	mb->it[idx] = (struct cw_menu_item){ parent, ax_idx, flags, (uint16_t)mb->sl, (uint16_t)tl, (uint16_t)(mb->sl + tl), (uint16_t)kl };
	if (tl) { memcpy(mb->str + mb->sl, title, tl); mb->sl += (uint32_t)tl; }
	if (kl) { memcpy(mb->str + mb->sl, key, kl); mb->sl += (uint32_t)kl; }
	return idx;
}
static void build_fake_menu(uint32_t menu_idx, struct mbuild *mb) {
	memset(mb, 0, sizeof *mb);
	if (menu_idx == 1) {
		mb_add(mb, -1, 0, CW_MI_ENABLED, "About FakeApp", "");
		mb_add(mb, -1, 1, CW_MI_SEP, "", "");
		mb_add(mb, -1, 2, CW_MI_ENABLED, "Settings\xe2\x80\xa6", "\xe2\x8c\x98" ",");
		mb_add(mb, -1, 3, 0, "Disabled Item", "\xe2\x87\xa7\xe2\x8c\x98" "D");
		mb_add(mb, -1, 4, CW_MI_SEP, "", "");
		mb_add(mb, -1, 5, CW_MI_ENABLED, "Quit FakeApp", "\xe2\x8c\x98" "Q");
	} else if (menu_idx == 2) {
		mb_add(mb, -1, 0, CW_MI_ENABLED, "New Window", "\xe2\x8c\x98" "N");
		mb_add(mb, -1, 1, CW_MI_ENABLED, "New Tab", "\xe2\x8c\x98" "T");
		int r = mb_add(mb, -1, 2, CW_MI_ENABLED | CW_MI_SUBMENU, "Open Recent", "");
		mb_add(mb, r, 0, CW_MI_ENABLED, "README.md", "");
		mb_add(mb, r, 1, CW_MI_ENABLED | CW_MI_TICKED, "DESIGN.md", "");
		int r2 = mb_add(mb, r, 2, CW_MI_ENABLED | CW_MI_SUBMENU, "More Files", "");
		mb_add(mb, r2, 0, CW_MI_ENABLED, "deep-file-1.c", "");
		mb_add(mb, r2, 1, CW_MI_ENABLED, "deep-file-2.c", "");
		mb_add(mb, r, 3, CW_MI_SEP, "", "");
		mb_add(mb, r, 4, 0, "Clear Menu", "");
		mb_add(mb, -1, 3, CW_MI_SEP, "", "");
		mb_add(mb, -1, 4, CW_MI_ENABLED, "Save", "\xe2\x8c\x98" "S");
		mb_add(mb, -1, 5, CW_MI_ENABLED, "Export <b>Markup</b> & Test", "\xe2\x87\xa7\xe2\x8c\x98" "E");
		mb_add(mb, -1, 6, 0, "Locked Action", "");
	} else if (menu_idx == 3) {
		mb_add(mb, -1, 0, 0, "Undo", "\xe2\x8c\x98" "Z");
		mb_add(mb, -1, 1, CW_MI_ENABLED, "Cut", "\xe2\x8c\x98" "X");
		mb_add(mb, -1, 2, CW_MI_ENABLED, "Copy", "\xe2\x8c\x98" "C");
		mb_add(mb, -1, 3, CW_MI_ENABLED, "Paste", "\xe2\x8c\x98" "V");
		mb_add(mb, -1, 4, CW_MI_SEP, "", "");
		mb_add(mb, -1, 5, CW_MI_ENABLED | (spell_ticked ? CW_MI_TICKED : 0), "Spell Check", "");
		mb_add(mb, -1, 6, CW_MI_ENABLED | CW_MI_MIXED, "Smart Quotes", "");
	} else if (menu_idx == 4) {
		mb_add(mb, -1, 0, CW_MI_ENABLED | CW_MI_TICKED, "Show Toolbar", "\xe2\x8c\xa5\xe2\x8c\x98" "T");
		mb_add(mb, -1, 1, CW_MI_ENABLED, "Show Sidebar", "\xe2\x87\xa7\xe2\x8c\x98" "L");
		int z = mb_add(mb, -1, 2, CW_MI_ENABLED | CW_MI_SUBMENU, "Zoom", "");
		mb_add(mb, z, 0, CW_MI_ENABLED, "Zoom In", "\xe2\x8c\x98" "+");
		mb_add(mb, z, 1, CW_MI_ENABLED, "Zoom Out", "\xe2\x8c\x98" "-");
		mb_add(mb, z, 2, CW_MI_ENABLED, "Actual Size", "\xe2\x8c\x98" "0");
	} else if (menu_idx == 5) {
		uint32_t ax = 0;
		for (int k = 1; k <= 55; k++) {
			char lb[48]; snprintf(lb, sizeof lb, "Tall Item %02d", k);
			mb_add(mb, -1, ax++, CW_MI_ENABLED | (k == 25 ? CW_MI_TICKED : 0), lb, k == 1 ? "\xe2\x8c\x98" "1" : k == 55 ? "\xe2\x8c\x98" "9" : "");
			if (k % 10 == 0 && k < 55) mb_add(mb, -1, ax++, CW_MI_SEP, "", "");
		}
	}
}
static void send_fake_menu_tree(uint32_t id, uint32_t idx, uint32_t seq) {
	struct mbuild mb; build_fake_menu(idx, &mb);
	struct cw_menu_tree hdr = { id, idx, seq, mb.n == 0 ? CW_MT_FALLBACK : 0, mb.n, mb.sl };
	size_t ib = (size_t)mb.n * sizeof(struct cw_menu_item), tot = sizeof hdr + ib + mb.sl;
	struct cw_hdr h = { (uint32_t)tot, CW_MENU_TREE };
	writeall(&h, sizeof h); writeall(&hdr, sizeof hdr);
	if (ib) writeall(mb.it, ib);
	if (mb.sl) writeall(mb.str, mb.sl);
	fprintf(stderr, "fake-guest: sent menu tree id=%u idx=%u seq=%u count=%u flags=0x%x\n", id, idx, seq, mb.n, hdr.flags);
}
static void handle_fake_menu_act(const uint8_t *b, size_t n) {
	struct cw_menu_act act; if (n < sizeof act) return; memcpy(&act, b, sizeof act);
	if (act.depth < 1 || act.depth > CW_MENU_MAX_DEPTH || n < sizeof act + act.title_len) return;
	struct mbuild mb; build_fake_menu(act.menu_index, &mb);
	int cur = -1;
	for (uint32_t d = 0; d < act.depth; d++) {
		int found = -1;
		for (uint32_t i = 0; i < mb.n; i++) if (mb.it[i].parent == cur && mb.it[i].ax_index == act.path[d]) { found = (int)i; break; }
		if (found < 0) { fprintf(stderr, "fake-guest: menu act path not found\n"); return; }
		cur = found;
	}
	int match = (mb.it[cur].title_len == act.title_len && !memcmp(mb.str + mb.it[cur].title_off, b + sizeof act, act.title_len));
	char tbuf[128]; size_t tl = act.title_len < sizeof tbuf - 1 ? act.title_len : sizeof tbuf - 1;
	memcpy(tbuf, b + sizeof act, tl); tbuf[tl] = 0;
	fprintf(stderr, "fake-guest: menu act id=%u menu=%u depth=%u \"%s\" match=%d\n", act.id, act.menu_index, act.depth, tbuf, match);
	if (match && act.menu_index == 3 && !strcmp(tbuf, "Spell Check")) spell_ticked = !spell_ticked;
}
static void send_fake_catalog(uint32_t seq, uint32_t flags) {
	struct { const char *bid, *name, *path; uint32_t ef; } entries[3] = {
		{ "com.apple.Safari", "Safari", "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app", CW_APP_ENTRY_SYSTEM },
		{ "com.apple.TextEdit", "TextEdit", "/System/Applications/TextEdit.app", CW_APP_ENTRY_SYSTEM },
		{ "com.apple.calculator", "Calculator", "/System/Applications/Calculator.app", CW_APP_ENTRY_SYSTEM }
	};
	uint8_t buf[2048];
	size_t len = 0;
	for (int i = 0; i < 3; i++) {
		size_t bl = strlen(entries[i].bid), nl = strlen(entries[i].name), pl = strlen(entries[i].path);
		struct cw_app_entry e = { entries[i].ef, (uint16_t)bl, (uint16_t)nl, (uint16_t)pl, 0 };
		size_t wsz = cw_app_entry_wire_size(&e);
		memset(buf + len, 0, wsz);
		memcpy(buf + len, &e, sizeof e);
		memcpy(buf + len + sizeof e, entries[i].bid, bl);
		memcpy(buf + len + sizeof e + bl, entries[i].name, nl);
		memcpy(buf + len + sizeof e + bl + nl, entries[i].path, pl);
		len += wsz;
	}
	struct cw_app_catalog cat = { seq, 3, (uint32_t)len, CW_CAT_FLAG_FULL | (flags & CW_CAT_FLAG_INCLUDE_ICONS) };
	sendm(CW_APP_CATALOG, &cat, sizeof cat, buf, len);
	fprintf(stderr, "fake-guest: sent app catalog seq=%u count=3 bytes=%zu\n", seq, len);
}
int main(int argc, char **argv) {
	int port = 7077, n = 2, fps = 60, W = 640, H = 400, menu_mode = 0, multiapp = 0; double secs = 10; int die = 0;
	int nc_mode = 0, nc_x = 0, nc_y = 0, disp_w = 3024, disp_h = 1964;
	const char *init_app = NULL;
	for (int i = 1; i < argc; i++) {
		if (!strchr(argv[i], '=')) { if (i == 1) port = atoi(argv[i]); else if (i == 2) secs = atof(argv[i]); else if (i == 3) n = atoi(argv[i]); continue; }
		if (!strncmp(argv[i], "port=", 5)) port = atoi(argv[i] + 5); else if (!strncmp(argv[i], "secs=", 5)) secs = atof(argv[i] + 5);
		else if (!strncmp(argv[i], "n=", 2)) n = atoi(argv[i] + 2); else if (!strncmp(argv[i], "fps=", 4)) fps = atoi(argv[i] + 4);
		else if (!strcmp(argv[i], "mode=die")) die = 1; else if (!strcmp(argv[i], "menus=host")) menu_mode = 1; else if (!strcmp(argv[i], "menus=old")) menu_mode = 2;
		else if (!strcmp(argv[i], "multiapp=1")) multiapp = 1;
		else if (!strncmp(argv[i], "app=", 4)) init_app = argv[i] + 4;
		else if (!strncmp(argv[i], "clockoff=", 9)) clock_off = (int64_t)(atof(argv[i] + 9) * 1e9); else if (!strncmp(argv[i], "size=", 5)) sscanf(argv[i] + 5, "%dx%d", &W, &H);
		else if (!strncmp(argv[i], "scale=", 6)) { g_scale = atoi(argv[i] + 6); if (g_scale < 1) g_scale = 1; }
		else if (!strncmp(argv[i], "ncrect=", 7)) { if (sscanf(argv[i] + 7, "%d,%d", &nc_x, &nc_y) == 2) nc_mode = 1; }
		else if (!strncmp(argv[i], "disp=", 5)) sscanf(argv[i] + 5, "%dx%d", &disp_w, &disp_h);
	}
	if (n < 1 || n > 6) n = 2;
	if (fps < 1) fps = 60;
	fd = socket(AF_INET, SOCK_STREAM, 0); int one = 1; setsockopt(fd, IPPROTO_TCP, 1 /* TCP_NODELAY */, &one, sizeof one);
	struct sockaddr_in sa = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	if (connect(fd, (void *)&sa, sizeof sa) < 0) { perror("fake-guest: connect"); return 1; }
	struct cw_hello hello = { CW_VERSION, "fake" }; sendm(CW_HELLO, &hello, sizeof hello, NULL, 0);
	if (menu_mode == 1) { struct cw_caps caps = { CW_CAP_MENU_TREE }; sendm(CW_CAPS, &caps, sizeof caps, NULL, 0); }
	if (multiapp) {
		struct cw_handoff_caps hc = { CW_HANDOFF_PROTO_VERSION, CW_CAP_MULTI_APP | CW_CAP_APP_CATALOG | CW_CAP_NON_OVERLAP };
		sendm(CW_HANDOFF_CAPS, &hc, sizeof hc, NULL, 0);
	}
	struct fw ws[16]; memset(ws, 0, sizeof ws); struct fw pop_win; memset(&pop_win, 0, sizeof pop_win);
	int ntop = n;
	uint32_t next_id = (uint32_t)n + 1;
	for (int i = 0; i < ntop; i++) {
		ws[i] = (struct fw){ .id = (uint32_t)i + 1, .w = W, .h = H, .live = 1, .sqx = -100, .sqy = -100 }; if (i == 1) { ws[i].minw = 400; ws[i].minh = 300; }
		if (init_app) { snprintf(ws[i].app, sizeof ws[i].app, "%s", init_app); snprintf(ws[i].title, sizeof ws[i].title, "%s window %d", init_app, i + 1); }
		background(&ws[i]); send_add(&ws[i], 0, 0);
		struct cw_rect all = { 0, 0, ws[i].w, ws[i].h }; send_frame(&ws[i], &all, 1);
		if (nc_mode) send_nc_rect(&ws[i], nc_x, nc_y, disp_w, disp_h);
		if (menu_mode > 0) {
			const char *ms = "FakeApp\nFile\nEdit\nView\nTall\nEmpty\n";
			struct cw_menus mm = { ws[i].id, 6, (uint32_t)strlen(ms) };
			sendm(CW_MENUS, &mm, sizeof mm, ms, mm.len);
		}
	}
	struct fw *pop = &pop_win; double t0 = now(), last = 0, last_title = 0; int removed = 0, focus_sent = 0, ticks = 0; uint8_t rb[1 << 16]; size_t rl = 0;
	for (;;) {
		double t = now() - t0; if (t >= secs) break;
		struct pollfd p = { fd, POLLIN, 0 };
		if (poll(&p, 1, 4) > 0) { ssize_t k = read(fd, rb + rl, sizeof rb - rl); if (k <= 0) { fprintf(stderr, "fake-guest: host gone\n"); return 1; } rl += (size_t)k; }
		while (rl >= sizeof(struct cw_hdr)) {
			struct cw_hdr h; memcpy(&h, rb, sizeof h); if (rl < sizeof h + h.len) break; const uint8_t *b = rb + sizeof h;
			if (h.type == CW_CONFIGURE && h.len >= sizeof(struct cw_configure)) {
				struct cw_configure c; memcpy(&c, b, sizeof c);
				for (int i = 0; i < ntop; i++) if (ws[i].live && ws[i].id == c.id) { ws[i].want_w = c.w; ws[i].want_h = c.h; ws[i].apply_at = now() + 0.03; fprintf(stderr, "fake-guest: configure id=%u %dx%d\n", c.id, c.w, c.h); }
			} else if (h.type == CW_CLOSE && h.len >= sizeof(struct cw_close)) {
				struct cw_close c; memcpy(&c, b, sizeof c);
				for (int i = 0; i < ntop; i++) if (ws[i].live && ws[i].id == c.id) {
					ws[i].live = 0; struct cw_win_remove r = { c.id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); fprintf(stderr, "fake-guest: close requested id=%u, window closed\n", c.id);
				}
			} else if (h.type == CW_LAUNCH_APP && h.len >= sizeof(struct cw_launch_app) && multiapp) {
				struct cw_launch_app la; memcpy(&la, b, sizeof la);
				char appn[CW_HANDOFF_BUNDLE_MAX + 1] = "", tgt[256] = "";
				if (h.len >= sizeof la + la.bundle_id_len + la.target_len && la.bundle_id_len <= CW_HANDOFF_BUNDLE_MAX) {
					memcpy(appn, b + sizeof la, la.bundle_id_len); appn[la.bundle_id_len] = '\0';
					size_t tl = la.target_len < sizeof tgt - 1 ? la.target_len : sizeof tgt - 1;
					if (tl) { memcpy(tgt, b + sizeof la + la.bundle_id_len, tl); tgt[tl] = '\0'; }
				}
				if (!strcmp(appn, "MissingApp") || !strcmp(appn, "com.example.missing")) {
					const char *msg = "application not found";
					struct cw_handoff_status st = { la.req_id, CW_STATUS_NOT_FOUND, 0, (uint16_t)strlen(msg), 0 };
					sendm(CW_LAUNCH_STATUS, &st, sizeof st, msg, st.detail_len);
				} else if (ntop >= 16) {
					const char *msg = "window table full";
					struct cw_handoff_status st = { la.req_id, CW_STATUS_FAILED, 0, (uint16_t)strlen(msg), 0 };
					sendm(CW_LAUNCH_STATUS, &st, sizeof st, msg, st.detail_len);
				} else {
					struct fw *nw_slot = &ws[ntop++];
					*nw_slot = (struct fw){ .id = next_id++, .w = W, .h = H, .live = 1, .sqx = -100, .sqy = -100 };
					snprintf(nw_slot->app, sizeof nw_slot->app, "%s", appn);
					if (tgt[0]) snprintf(nw_slot->title, sizeof nw_slot->title, "%s - %s", appn, tgt);
					else snprintf(nw_slot->title, sizeof nw_slot->title, "%s", appn);
					background(nw_slot); send_add(nw_slot, 0, 0);
					struct cw_rect all = { 0, 0, nw_slot->w, nw_slot->h }; send_frame(nw_slot, &all, 1);
					if (nc_mode) send_nc_rect(nw_slot, nc_x, nc_y, disp_w, disp_h);
					struct cw_handoff_status st = { la.req_id, CW_STATUS_OK, (int32_t)(1000 + nw_slot->id), (uint16_t)strlen(nw_slot->app), 0 };
					sendm(CW_LAUNCH_STATUS, &st, sizeof st, nw_slot->app, st.detail_len);
					fprintf(stderr, "fake-guest: launched app=\"%s\" target=\"%s\" -> id=%u pid=%d\n", appn, tgt, nw_slot->id, st.pid);
				}
			} else if (h.type == CW_CATALOG_REQ && h.len >= sizeof(struct cw_catalog_req) && multiapp) {
				struct cw_catalog_req cr; memcpy(&cr, b, sizeof cr);
				send_fake_catalog(cr.seq, cr.flags);
			} else if (h.type == CW_PING && h.len >= sizeof(struct cw_ping)) {
				struct cw_ping pg; memcpy(&pg, b, sizeof pg); pg.guest_ns = now_ns() + (uint64_t)clock_off; sendm(CW_PONG, &pg, sizeof pg, NULL, 0);
			} else if (h.type == CW_FOCUS && h.len >= sizeof(struct cw_focus)) {
				struct cw_focus f; memcpy(&f, b, sizeof f); fprintf(stderr, "fake-guest: host focus id=%u %u\n", f.id, f.focused);
			} else if (h.type == CW_POPUP_DONE) { if (pop->live) { pop->live = 0; fprintf(stderr, "fake-guest: popup dismissed by compositor\n"); }
			} else if (h.type == CW_POINTER && h.len >= sizeof(struct cw_pointer)) {
				struct cw_pointer m; memcpy(&m, b, sizeof m);
				for (int i = 0; i < ntop; i++) if (ws[i].live && ws[i].id == m.id) {
					struct fw *w = &ws[i];
					if (m.type == CW_PTR_MOTION || m.type == CW_PTR_ENTER) {
						struct cw_rect old = clip(w, w->sqx, w->sqy, 16, 16); restore(w, w->sqx, w->sqy, 16, 16); w->sqx = m.x - 8; w->sqy = m.y - 8;
						box(w, w->sqx, w->sqy, 16, 16, 255, 255, 0); struct cw_rect rs[2] = { old, clip(w, w->sqx, w->sqy, 16, 16) };
						w->input_ns = m.ts_ns; if (m.type == CW_PTR_MOTION) { send_frame(w, rs, 2); }
					} else if (m.type == CW_PTR_BUTTON && m.state == 1) {
						fprintf(stderr, "fake-guest: click id=%u at %d,%d button %u\n", m.id, w->sqx + 8, w->sqy + 8, m.button);
						if (w->id == 1 && !pop->live && menu_mode == 0) {
							*pop = (struct fw){ .id = 100, .kind = CW_KIND_POPUP, .parent = 1, .w = 160, .h = 120, .live = 1, .born = t }; background(pop);
							send_add(pop, w->sqx + 8, w->sqy + 8); struct cw_rect all = { 0, 0, 160, 120 }; send_frame(pop, &all, 1);
						}
					} else if (m.type == CW_PTR_AXIS) fprintf(stderr, "fake-guest: scroll id=%u %d,%d\n", m.id, m.dx256, m.dy256);
				}
			} else if (h.type == CW_MENU_GET && h.len >= sizeof(struct cw_menu_get)) {
				struct cw_menu_get mg; memcpy(&mg, b, sizeof mg);
				send_fake_menu_tree(mg.id, mg.index, mg.seq);
			} else if (h.type == CW_MENU_ACT) {
				handle_fake_menu_act(b, h.len);
			} else if (h.type == CW_MENU && h.len >= sizeof(struct cw_menu)) {
				struct cw_menu mm; memcpy(&mm, b, sizeof mm);
				fprintf(stderr, "fake-guest: fallback CW_MENU id=%u index=%u\n", mm.id, mm.index);
				if (!pop->live) {
					*pop = (struct fw){ .id = 100, .kind = CW_KIND_POPUP, .parent = mm.id, .w = 180, .h = 120, .live = 1, .born = t }; background(pop);
					send_add(pop, 20, 30); struct cw_rect all = { 0, 0, 180, 120 }; send_frame(pop, &all, 1);
				}
			} else if (h.type == CW_KEY && h.len >= sizeof(struct cw_key)) {
				struct cw_key k; memcpy(&k, b, sizeof k); fprintf(stderr, "fake-guest: key id=%u code=%u %s mods=%u\n", k.id, k.code, k.state ? "down" : "up", k.mods);
				if (k.code == 1 && k.state && pop->live) { pop->live = 0; struct cw_win_remove r = { pop->id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); fprintf(stderr, "fake-guest: popup closed on Esc\n"); }
				for (int i = 0; i < ntop; i++) if (ws[i].live && ws[i].id == k.id && k.state) {
					struct fw *w = &ws[i]; box(w, 20 + 18 * (w->keys++ % 20), 20, 16, 16, (uint8_t)(k.code * 7), (uint8_t)(k.code * 13), 255);
					struct cw_rect r = clip(w, 20 + 18 * ((w->keys - 1) % 20), 20, 16, 16); w->input_ns = k.ts_ns; send_frame(w, &r, 1);
				}
			}
			memmove(rb, rb + sizeof h + h.len, rl - sizeof h - h.len); rl -= sizeof h + h.len;
		}
		for (int i = 0; i < ntop; i++) if (ws[i].live && ws[i].want_w && now() >= ws[i].apply_at) {   /* the app "redraws" a little later */
			struct fw *w = &ws[i]; int nw2 = w->want_w < w->minw ? w->minw : w->want_w, nh = w->want_h < w->minh ? w->minh : w->want_h;
			w->w = nw2; w->h = nh; w->want_w = w->want_h = 0; background(w); w->barx = 0; w->sqx = w->sqy = -100;
			struct cw_win_geom g = { w->id, nw2, nh, (uint32_t)(g_scale * 1000) }; sendm(CW_WIN_GEOM, &g, sizeof g, NULL, 0);
			if (nc_mode) send_nc_rect(w, nc_x, nc_y, disp_w, disp_h);
			else { struct cw_rect all = { 0, 0, nw2, nh }; send_frame(w, &all, 1); }
			fprintf(stderr, "fake-guest: id=%u now %dx%d\n", w->id, nw2, nh);
		}
		if (!nc_mode && t - last >= 1.0 / fps) {
			last = t;
			for (int i = 0; i < ntop; i++) if (ws[i].live) {
				struct fw *w = &ws[i]; int by = w->h / 2 - 10; struct cw_rect old = clip(w, w->barx, by, 40, 20); restore(w, w->barx, by, 40, 20);
				w->barx = (int)((sin(t * 2) * 0.5 + 0.5) * (w->w > 44 ? w->w - 44 : 0)); box(w, w->barx, by, 40, 20, 0, 0, 0);
				struct cw_rect rs[2] = { old, clip(w, w->barx, by, 40, 20) }; send_frame(w, rs, 2);
			}
		}
		if (pop->live && t - pop->born > 6.0) { pop->live = 0; struct cw_win_remove r = { pop->id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); fprintf(stderr, "fake-guest: popup closed by the guest\n"); }
		if (!multiapp && t - last_title >= 1.0) { last_title = t; ticks++; char s[64]; for (int i = 0; i < ntop; i++) if (ws[i].live) { snprintf(s, sizeof s, "Fake window %u - tick %d", ws[i].id, ticks); send_title(&ws[i], s); } }
		if (!focus_sent && t > 1.5 && n > 1 && ws[1].live) { focus_sent = 1; struct cw_win_focus f = { 2, 1 }; sendm(CW_WIN_FOCUS, &f, sizeof f, NULL, 0); }
		if (die && t > secs / 2) {       /* the guest dies in the middle of a frame: header says a lot, only a little arrives */
			struct fw *w = &ws[0]; struct cw_hdr h = { (uint32_t)(sizeof(struct cw_win_frame) + sizeof(struct cw_rect) + (size_t)w->w * w->h * 4), CW_WIN_FRAME };
			struct cw_win_frame f = { w->id, w->w, w->h, CW_FMT_ARGB8888, 1, 0, now_ns(), 0 }; struct cw_rect all = { 0, 0, w->w, w->h };
			writeall(&h, sizeof h); writeall(&f, sizeof f); writeall(&all, sizeof all); writeall(w->px, (size_t)w->w * w->h * 2);
			fprintf(stderr, "fake-guest: dying mid-frame now\n"); _exit(0);
		}
		if (!removed && menu_mode == 0 && !multiapp && n > 1 && t > secs / 2 && ws[n - 1].live) { removed = 1; ws[n - 1].live = 0; struct cw_win_remove r = { ws[n - 1].id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); fprintf(stderr, "fake-guest: removed id=%u\n", r.id); }
	}
	for (int i = 0; i < ntop; i++) if (ws[i].live) { struct cw_win_remove r = { ws[i].id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); }
	return 0;
}
