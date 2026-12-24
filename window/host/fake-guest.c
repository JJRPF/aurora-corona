/* fake-guest: stands in for the macOS agent so the host side can be tested with no VM.
 * Opens N windows, draws animated test frames (a border, a diagonal gradient, a moving bar, a size marker),
 * obeys CW_CONFIGURE like an app would: window 2 has a minimum size and refuses to go smaller (so the
 * "the app took another size" path is exercised), window 1 follows exactly, with a small delay like a real redraw.
 * usage: fake-guest [PORT] [SECONDS] [NWIN]       (defaults 7077, 10, 2; the last window is removed at half time)
 */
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

struct fw { uint32_t id; int w, h, minw, minh; uint8_t *px; int live; int want_w, want_h; double apply_at; };
static int fd;
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void sendm(uint32_t type, const void *b, size_t n, const void *x, size_t xn) {
	struct cw_hdr h = { (uint32_t)(n + xn), type };
	char *m = malloc(sizeof h + n + xn); memcpy(m, &h, sizeof h); memcpy(m + sizeof h, b, n); if (xn) memcpy(m + sizeof h + n, x, xn);
	size_t tot = sizeof h + n + xn, off = 0;
	while (off < tot) { ssize_t k = write(fd, m + off, tot - off); if (k < 0 && errno == EINTR) continue; if (k <= 0) { perror("fake-guest: write"); exit(1); } off += (size_t)k; }
	free(m);
}
static void draw(struct fw *w, double t) {
	free(w->px); w->px = malloc((size_t)w->w * w->h * 4);
	for (int y = 0; y < w->h; y++) for (int x = 0; x < w->w; x++) {
		uint8_t *p = w->px + ((size_t)y * w->w + x) * 4; /* BGRA bytes = ARGB8888 little endian, premultiplied; fully opaque here */
		uint8_t r = (uint8_t)(255 * x / w->w), g = (uint8_t)(255 * y / w->h), b = w->id == 1 ? 90 : 200;
		if (x < 3 || y < 3 || x >= w->w - 3 || y >= w->h - 3) { r = 255; g = 255; b = 255; }       /* 3 px white border: shows cropping */
		int bar = (int)((sin(t * 2) * 0.5 + 0.5) * (w->w - 40));
		if (y > w->h / 2 - 10 && y < w->h / 2 + 10 && x >= bar && x < bar + 40) { r = 0; g = 0; b = 0; }  /* moving bar: shows live frames */
		p[0] = b; p[1] = g; p[2] = r; p[3] = 255;
	}
}
static void send_add(struct fw *w) {
	const char *app = "corona.fake", *title = w->id == 1 ? "Fake window one" : "Fake window two (min 400x300)";
	struct cw_win_add a = { w->id, CW_KIND_TOPLEVEL, 0, w->w, w->h, 1000, w->minw, w->minh, 0, 0, (uint16_t)strlen(app), (uint16_t)strlen(title) };
	char x[256]; memcpy(x, app, a.applen); memcpy(x + a.applen, title, a.titlelen); sendm(CW_WIN_ADD, &a, sizeof a, x, a.applen + a.titlelen);
}
int main(int argc, char **argv) {
	int port = argc > 1 ? atoi(argv[1]) : 7077; double secs = argc > 2 ? atof(argv[2]) : 10; int n = argc > 3 ? atoi(argv[3]) : 2; if (n < 1 || n > 8) n = 2;
	fd = socket(AF_INET, SOCK_STREAM, 0);
	struct sockaddr_in sa = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	if (connect(fd, (void *)&sa, sizeof sa) < 0) { perror("fake-guest: connect"); return 1; }
	struct cw_hello hello = { CW_VERSION, "fake" }; sendm(CW_HELLO, &hello, sizeof hello, NULL, 0);
	struct fw ws[8]; memset(ws, 0, sizeof ws);
	for (int i = 0; i < n; i++) { ws[i] = (struct fw){ .id = (uint32_t)i + 1, .w = 640, .h = 400, .live = 1 }; if (i == 1) { ws[i].minw = 400; ws[i].minh = 300; } send_add(&ws[i]); }
	double t0 = now(), last = 0; int removed = 0; uint8_t rb[4096]; size_t rl = 0;
	while (now() - t0 < secs) {
		struct pollfd p = { fd, POLLIN, 0 };
		if (poll(&p, 1, 10) > 0) { ssize_t k = read(fd, rb + rl, sizeof rb - rl); if (k <= 0) { fprintf(stderr, "fake-guest: host gone\n"); return 1; } rl += (size_t)k; }
		while (rl >= sizeof(struct cw_hdr)) {
			struct cw_hdr h; memcpy(&h, rb, sizeof h); if (rl < sizeof h + h.len) break;
			if (h.type == CW_CONFIGURE && h.len >= sizeof(struct cw_configure)) {
				struct cw_configure c; memcpy(&c, rb + sizeof h, sizeof c);
				for (int i = 0; i < n; i++) if (ws[i].live && ws[i].id == c.id) { ws[i].want_w = c.w; ws[i].want_h = c.h; ws[i].apply_at = now() + 0.03; fprintf(stderr, "fake-guest: configure id=%u %dx%d\n", c.id, c.w, c.h); }
			} else if (h.type == CW_CLOSE) fprintf(stderr, "fake-guest: close requested\n");
			memmove(rb, rb + sizeof h + h.len, rl - sizeof h - h.len); rl -= sizeof h + h.len;
		}
		double t = now() - t0;
		for (int i = 0; i < n; i++) if (ws[i].live && ws[i].want_w && now() >= ws[i].apply_at) {   /* the app "redraws" a little later */
			int nw = ws[i].want_w < ws[i].minw ? ws[i].minw : ws[i].want_w, nh = ws[i].want_h < ws[i].minh ? ws[i].minh : ws[i].want_h;
			ws[i].w = nw; ws[i].h = nh; ws[i].want_w = ws[i].want_h = 0;
			struct cw_win_geom g = { ws[i].id, nw, nh, 1000 }; sendm(CW_WIN_GEOM, &g, sizeof g, NULL, 0);
			fprintf(stderr, "fake-guest: id=%u now %dx%d\n", ws[i].id, nw, nh);
		}
		if (t - last >= 1.0 / 30) {
			last = t;
			for (int i = 0; i < n; i++) if (ws[i].live) {
				draw(&ws[i], t); struct cw_win_frame f = { ws[i].id, ws[i].w, ws[i].h, (uint32_t)ws[i].w * 4, CW_FMT_ARGB8888 };
				sendm(CW_WIN_FRAME, &f, sizeof f, ws[i].px, (size_t)ws[i].w * ws[i].h * 4);
			}
		}
		if (!removed && n > 1 && t > secs / 2) { removed = 1; ws[n - 1].live = 0; struct cw_win_remove r = { ws[n - 1].id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); fprintf(stderr, "fake-guest: removed id=%u\n", r.id); }
	}
	for (int i = 0; i < n; i++) if (ws[i].live) { struct cw_win_remove r = { ws[i].id }; sendm(CW_WIN_REMOVE, &r, sizeof r, NULL, 0); }
	return 0;
}
