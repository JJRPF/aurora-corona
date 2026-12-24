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

struct fw { uint32_t id, kind, parent; int w, h, minw, minh; uint8_t *px; int live; int want_w, want_h; double apply_at;
            int barx, sqx, sqy, keys; uint64_t input_ns; int resized; double born; };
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
static void send_add(struct fw *w, int px, int py) {
	const char *app = "corona.fake"; char title[64]; snprintf(title, sizeof title, w->kind == CW_KIND_POPUP ? "popup" : (w->id == 1 ? "Fake window one" : "Fake window two (min 400x300)"));
	struct cw_win_add a = { w->id, w->kind, w->parent, w->w, w->h, 1000, w->minw, w->minh, 0, 0, px, py, (uint16_t)strlen(app), (uint16_t)strlen(title) };
	char x[256]; memcpy(x, app, a.applen); memcpy(x + a.applen, title, a.titlelen); sendm(CW_WIN_ADD, &a, sizeof a, x, a.applen + a.titlelen);
}
static void send_title(struct fw *w, const char *t) {
	struct cw_win_title m = { w->id, (uint16_t)strlen(t), 0 }; sendm(CW_WIN_TITLE, &m, sizeof m, t, m.titlelen);
}
int main(int argc, char **argv) {
	int port = 7077, n = 2, fps = 60, W = 640, H = 400; double secs = 10; int die = 0;
	for (int i = 1; i < argc; i++) {
		if (!strchr(argv[i], '=')) { if (i == 1) port = atoi(argv[i]); else if (i == 2) secs = atof(argv[i]); else if (i == 3) n = atoi(argv[i]); continue; }
		if (!strncmp(argv[i], "port=", 5)) port = atoi(argv[i] + 5); else if (!strncmp(argv[i], "secs=", 5)) secs = atof(argv[i] + 5);
		else if (!strncmp(argv[i], "n=", 2)) n = atoi(argv[i] + 2); else if (!strncmp(argv[i], "fps=", 4)) fps = atoi(argv[i] + 4);
		else if (!strcmp(argv[i], "mode=die")) die = 1; else if (!strncmp(argv[i], "clockoff=", 9)) clock_off = (int64_t)(atof(argv[i] + 9) * 1e9); else if (!strncmp(argv[i], "size=", 5)) sscanf(argv[i] + 5, "%dx%d", &W, &H);
	}
	if (n < 1 || n > 6) n = 2;
	if (fps < 1) fps = 60;
	fd = socket(AF_INET, SOCK_STREAM, 0); int one = 1; setsockopt(fd, IPPROTO_TCP, 1 /* TCP_NODELAY */, &one, sizeof one);
	struct sockaddr_in sa = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	if (connect(fd, (void *)&sa, sizeof sa) < 0) { perror("fake-guest: connect"); return 1; }
	struct cw_hello hello = { CW_VERSION, "fake" }; sendm(CW_HELLO, &hello, sizeof hello, NULL, 0);
	struct fw ws[10]; memset(ws, 0, sizeof ws); int nw = n;     /* index n is the popup slot */
	for (int i = 0; i < n; i++) {
		ws[i] = (struct fw){ .id = (uint32_t)i + 1, .w = W, .h = H, .live = 1, .sqx = -100, .sqy = -100 }; if (i == 1) { ws[i].minw = 400; ws[i].minh = 300; }
		background(&ws[i]); send_add(&ws[i], 0, 0);
		struct cw_rect all = { 0, 0, ws[i].w, ws[i].h }; send_frame(&ws[i], &all, 1);
	}
	struct fw *pop = &ws[n]; double t0 = now(), last = 0, last_title = 0; int removed = 0, focus_sent = 0, ticks = 0; uint8_t rb[1 << 16]; size_t rl = 0;
	for (;;) {
		double t = now() - t0; if (t >= secs) break;
		struct pollfd p = { fd, POLLIN, 0 };
		if (poll(&p, 1, 4) > 0) { ssize_t k = read(fd, rb + rl, sizeof rb - rl); if (k <= 0) { fprintf(stderr, "fake-guest: host gone\n"); return 1; } rl += (size_t)k; }
		while (rl >= sizeof(struct cw_hdr)) {
			struct cw_hdr h; memcpy(&h, rb, sizeof h); if (rl < sizeof h + h.len) break; const uint8_t *b = rb + sizeof h;
			if (h.type == CW_CONFIGURE && h.len >= sizeof(struct cw_configure)) {
				struct cw_configure c; memcpy(&c, b, sizeof c);
				for (int i = 0; i < n; i++) if (ws[i].live && ws[i].id == c.id) { ws[i].want_w = c.w; ws[i].want_h = c.h; ws[i].apply_at = now() + 0.03; fprintf(stderr, "fake-guest: configure id=%u %dx%d\n", c.id, c.w, c.h); }
			} else if (h.type == CW_CLOSE && h.len >= sizeof(struct cw_close)) {
				struct cw_close c; memcpy(&c, b, sizeof c);
				for (int i = 0; i < n; i++) if (ws[i].live && ws[i].id == c.id) {
					ws[i].live = 0; struct cw_win_remove r = { c.id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); fprintf(stderr, "fake-guest: close requested id=%u, window closed\n", c.id);
				}
			} else if (h.type == CW_PING && h.len >= sizeof(struct cw_ping)) {
				struct cw_ping pg; memcpy(&pg, b, sizeof pg); pg.guest_ns = now_ns() + (uint64_t)clock_off; sendm(CW_PONG, &pg, sizeof pg, NULL, 0);
			} else if (h.type == CW_FOCUS && h.len >= sizeof(struct cw_focus)) {
				struct cw_focus f; memcpy(&f, b, sizeof f); fprintf(stderr, "fake-guest: host focus id=%u %u\n", f.id, f.focused);
			} else if (h.type == CW_POPUP_DONE) { if (pop->live) { pop->live = 0; fprintf(stderr, "fake-guest: popup dismissed by compositor\n"); }
			} else if (h.type == CW_POINTER && h.len >= sizeof(struct cw_pointer)) {
				struct cw_pointer m; memcpy(&m, b, sizeof m);
				for (int i = 0; i < n; i++) if (ws[i].live && ws[i].id == m.id) {
					struct fw *w = &ws[i];
					if (m.type == CW_PTR_MOTION || m.type == CW_PTR_ENTER) {
						struct cw_rect old = clip(w, w->sqx, w->sqy, 16, 16); restore(w, w->sqx, w->sqy, 16, 16); w->sqx = m.x - 8; w->sqy = m.y - 8;
						box(w, w->sqx, w->sqy, 16, 16, 255, 255, 0); struct cw_rect rs[2] = { old, clip(w, w->sqx, w->sqy, 16, 16) };
						w->input_ns = m.ts_ns; if (m.type == CW_PTR_MOTION) { send_frame(w, rs, 2); }
					} else if (m.type == CW_PTR_BUTTON && m.state == 1) {
						fprintf(stderr, "fake-guest: click id=%u at %d,%d button %u\n", m.id, w->sqx + 8, w->sqy + 8, m.button);
						if (w->id == 1 && !pop->live) {
							*pop = (struct fw){ .id = 10, .kind = CW_KIND_POPUP, .parent = 1, .w = 160, .h = 120, .live = 1, .born = t }; background(pop);
							send_add(pop, w->sqx + 8, w->sqy + 8); struct cw_rect all = { 0, 0, 160, 120 }; send_frame(pop, &all, 1); nw = n + 1;
						}
					} else if (m.type == CW_PTR_AXIS) fprintf(stderr, "fake-guest: scroll id=%u %d,%d\n", m.id, m.dx256, m.dy256);
				}
			} else if (h.type == CW_KEY && h.len >= sizeof(struct cw_key)) {
				struct cw_key k; memcpy(&k, b, sizeof k); fprintf(stderr, "fake-guest: key id=%u code=%u %s mods=%u\n", k.id, k.code, k.state ? "down" : "up", k.mods);
				for (int i = 0; i < n; i++) if (ws[i].live && ws[i].id == k.id && k.state) {
					struct fw *w = &ws[i]; box(w, 20 + 18 * (w->keys++ % 20), 20, 16, 16, (uint8_t)(k.code * 7), (uint8_t)(k.code * 13), 255);
					struct cw_rect r = clip(w, 20 + 18 * ((w->keys - 1) % 20), 20, 16, 16); w->input_ns = k.ts_ns; send_frame(w, &r, 1);
				}
			}
			memmove(rb, rb + sizeof h + h.len, rl - sizeof h - h.len); rl -= sizeof h + h.len;
		}
		for (int i = 0; i < n; i++) if (ws[i].live && ws[i].want_w && now() >= ws[i].apply_at) {   /* the app "redraws" a little later */
			struct fw *w = &ws[i]; int nw2 = w->want_w < w->minw ? w->minw : w->want_w, nh = w->want_h < w->minh ? w->minh : w->want_h;
			w->w = nw2; w->h = nh; w->want_w = w->want_h = 0; background(w); w->barx = 0; w->sqx = w->sqy = -100;
			struct cw_win_geom g = { w->id, nw2, nh, 1000 }; sendm(CW_WIN_GEOM, &g, sizeof g, NULL, 0);
			struct cw_rect all = { 0, 0, nw2, nh }; send_frame(w, &all, 1); fprintf(stderr, "fake-guest: id=%u now %dx%d\n", w->id, nw2, nh);
		}
		if (t - last >= 1.0 / fps) {
			last = t;
			for (int i = 0; i < n; i++) if (ws[i].live) {
				struct fw *w = &ws[i]; int by = w->h / 2 - 10; struct cw_rect old = clip(w, w->barx, by, 40, 20); restore(w, w->barx, by, 40, 20);
				w->barx = (int)((sin(t * 2) * 0.5 + 0.5) * (w->w > 44 ? w->w - 44 : 0)); box(w, w->barx, by, 40, 20, 0, 0, 0);
				struct cw_rect rs[2] = { old, clip(w, w->barx, by, 40, 20) }; send_frame(w, rs, 2);
			}
		}
		if (pop->live && t - pop->born > 6.0) { pop->live = 0; struct cw_win_remove r = { pop->id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); fprintf(stderr, "fake-guest: popup closed by the guest\n"); }
		if (t - last_title >= 1.0) { last_title = t; ticks++; char s[64]; for (int i = 0; i < n; i++) if (ws[i].live) { snprintf(s, sizeof s, "Fake window %u - tick %d", ws[i].id, ticks); send_title(&ws[i], s); } }
		if (!focus_sent && t > 1.5 && n > 1 && ws[1].live) { focus_sent = 1; struct cw_win_focus f = { 2, 1 }; sendm(CW_WIN_FOCUS, &f, sizeof f, NULL, 0); }
		if (die && t > secs / 2) {       /* the guest dies in the middle of a frame: header says a lot, only a little arrives */
			struct fw *w = &ws[0]; struct cw_hdr h = { (uint32_t)(sizeof(struct cw_win_frame) + sizeof(struct cw_rect) + (size_t)w->w * w->h * 4), CW_WIN_FRAME };
			struct cw_win_frame f = { w->id, w->w, w->h, CW_FMT_ARGB8888, 1, 0, now_ns(), 0 }; struct cw_rect all = { 0, 0, w->w, w->h };
			writeall(&h, sizeof h); writeall(&f, sizeof f); writeall(&all, sizeof all); writeall(w->px, (size_t)w->w * w->h * 2);
			fprintf(stderr, "fake-guest: dying mid-frame now\n"); _exit(0);
		}
		if (!removed && n > 1 && t > secs / 2 && ws[n - 1].live) { removed = 1; ws[n - 1].live = 0; struct cw_win_remove r = { ws[n - 1].id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); fprintf(stderr, "fake-guest: removed id=%u\n", r.id); }
	}
	(void)nw; for (int i = 0; i < n; i++) if (ws[i].live) { struct cw_win_remove r = { ws[i].id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); }
	return 0;
}
