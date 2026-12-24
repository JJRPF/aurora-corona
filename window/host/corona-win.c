/* corona-win: host side of "one macOS window = one Wayland window" (GH-7, step 3a).
 * Listens on 127.0.0.1:PORT for the guest agent (or the fake guest), shows each guest window as one xdg_toplevel
 * (wl_shm buffers, wp_viewport so the last frame is scaled while the app catches up) and sends the compositor's
 * size back to the guest (CW_CONFIGURE), one in flight per window.
 * Written from the Wayland protocol XML (xdg-shell, viewporter) and our own proto.h; nothing else.
 * usage: corona-win [PORT]   (default 7077; token check is not done in the fake setup, see DESIGN.md)
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>
#include <wayland-client.h>
#include "../proto.h"
#include "viewporter-client-protocol.h"
#include "xdg-shell-client-protocol.h"

#define MAXWIN 32
struct win {
	int used; uint32_t id;
	struct wl_surface *surf; struct xdg_surface *xs; struct xdg_toplevel *tl; struct wp_viewport *vp;
	int configured;                 /* first xdg_surface.configure acked */
	int32_t pend_w, pend_h;         /* last size the compositor asked for (0 = no preference) */
	int32_t sent_w, sent_h;         /* last size sent to the guest */
	int inflight;                   /* a CONFIGURE was sent and no GEOM has come back yet */
	int32_t geom_w, geom_h;         /* size the app really has */
	int32_t frame_w, frame_h;
	int32_t minw, minh;             /* announced or learned minimum size */
	uint64_t frames;
};
static struct win wins[MAXWIN];
static struct wl_display *dpy; static struct wl_compositor *comp; static struct wl_shm *shm;
static struct xdg_wm_base *wm; static struct wp_viewporter *vpr;
static int conn = -1;
static volatile sig_atomic_t quitting;

static struct win *find(uint32_t id) { for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].id == id) return &wins[i]; return NULL; }

static int send_all(int fd, const void *p, size_t n) {
	const char *c = p; while (n) { ssize_t k = write(fd, c, n); if (k <= 0) { if (errno == EINTR) continue; return -1; } c += k; n -= (size_t)k; }
	return 0;
}
static void send_configure(struct win *w, int32_t cw, int32_t ch) {
	if (conn < 0 || cw <= 0 || ch <= 0) return;
	struct { struct cw_hdr h; struct cw_configure b; } m = { { sizeof m.b, CW_CONFIGURE }, { w->id, cw, ch } };
	if (send_all(conn, &m, sizeof m) == 0) { w->sent_w = cw; w->sent_h = ch; w->inflight = 1; fprintf(stderr, "corona-win: configure id=%u %dx%d -> guest\n", w->id, cw, ch); }
}
static void send_close(struct win *w) {
	if (conn < 0) return;
	struct { struct cw_hdr h; struct cw_close b; } m = { { sizeof m.b, CW_CLOSE }, { w->id } };
	send_all(conn, &m, sizeof m);
}

/* ---- xdg ---- */
static void wm_ping(void *d, struct xdg_wm_base *b, uint32_t s) { (void)d; xdg_wm_base_pong(b, s); }
static const struct xdg_wm_base_listener wm_l = { wm_ping };

static void xs_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
	struct win *w = d; xdg_surface_ack_configure(xs, serial); w->configured = 1;
	/* one in flight: a newer size waits for the guest's GEOM answer (see on_geom) */
	if (w->pend_w > 0 && w->pend_h > 0 && (w->pend_w != w->sent_w || w->pend_h != w->sent_h) && !w->inflight)
		send_configure(w, w->pend_w, w->pend_h);
	if (w->vp && w->pend_w > 0 && w->pend_h > 0) { wp_viewport_set_destination(w->vp, w->pend_w, w->pend_h); wl_surface_commit(w->surf); }
}
static const struct xdg_surface_listener xs_l = { xs_configure };
static void tl_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) { (void)t; (void)st; struct win *x = d; x->pend_w = w; x->pend_h = h; }
static void tl_close(void *d, struct xdg_toplevel *t) { (void)t; struct win *w = d; fprintf(stderr, "corona-win: close requested id=%u\n", w->id); send_close(w); }
static void tl_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) { (void)d; (void)t; (void)w; (void)h; }
static void tl_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) { (void)d; (void)t; (void)c; }
static const struct xdg_toplevel_listener tl_l = { tl_configure, tl_close, tl_bounds, tl_caps };

static void reg_global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver) {
	(void)d;
	if (!strcmp(iface, "wl_compositor")) comp = wl_registry_bind(r, name, &wl_compositor_interface, ver < 4 ? ver : 4);
	else if (!strcmp(iface, "wl_shm")) shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
	else if (!strcmp(iface, "xdg_wm_base")) { wm = wl_registry_bind(r, name, &xdg_wm_base_interface, 1); xdg_wm_base_add_listener(wm, &wm_l, NULL); }
	else if (!strcmp(iface, "wp_viewporter")) vpr = wl_registry_bind(r, name, &wp_viewporter_interface, 1);
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_l = { reg_global, reg_remove };

/* ---- guest messages ---- */
static void on_add(const uint8_t *b, size_t n) {
	struct cw_win_add a; if (n < sizeof a) return; memcpy(&a, b, sizeof a);
	if (n < sizeof a + a.applen + a.titlelen) return;
	char app[128] = "corona", title[256] = "";
	if (a.applen && a.applen < sizeof app) { memcpy(app, b + sizeof a, a.applen); app[a.applen] = 0; }
	if (a.titlelen && a.titlelen < sizeof title) { memcpy(title, b + sizeof a + a.applen, a.titlelen); title[a.titlelen] = 0; }
	if (find(a.id)) return;
	struct win *w = NULL; for (int i = 0; i < MAXWIN; i++) if (!wins[i].used) { w = &wins[i]; break; }
	if (!w) return;
	memset(w, 0, sizeof *w); w->used = 1; w->id = a.id; w->geom_w = a.w; w->geom_h = a.h; w->sent_w = a.w; w->sent_h = a.h;
	w->surf = wl_compositor_create_surface(comp);
	w->vp = vpr ? wp_viewporter_get_viewport(vpr, w->surf) : NULL;
	w->xs = xdg_wm_base_get_xdg_surface(wm, w->surf); xdg_surface_add_listener(w->xs, &xs_l, w);
	w->tl = xdg_surface_get_toplevel(w->xs); xdg_toplevel_add_listener(w->tl, &tl_l, w);
	xdg_toplevel_set_title(w->tl, title); xdg_toplevel_set_app_id(w->tl, app);
	w->minw = a.minw; w->minh = a.minh;
	if (a.minw > 0 || a.minh > 0) xdg_toplevel_set_min_size(w->tl, a.minw, a.minh);
	if (a.maxw > 0 || a.maxh > 0) xdg_toplevel_set_max_size(w->tl, a.maxw, a.maxh);
	wl_surface_commit(w->surf);
	fprintf(stderr, "corona-win: window id=%u app=%s title=\"%s\" %dx%d\n", a.id, app, title, a.w, a.h);
}
static void on_geom(const uint8_t *b, size_t n) {
	struct cw_win_geom g; if (n < sizeof g) return; memcpy(&g, b, sizeof g); struct win *w = find(g.id); if (!w) return;
	w->geom_w = g.w; w->geom_h = g.h; w->inflight = 0;
	fprintf(stderr, "corona-win: geom id=%u guest has %dx%d (wanted %dx%d)\n", g.id, g.w, g.h, w->sent_w, w->sent_h);
	/* the app took MORE than we asked for: that is its minimum. Tell the compositor (public xdg_toplevel hint), so it
	 * stops asking for less (Hyprland tiles below an unannounced minimum). The AX API has no min-size attribute. */
	if ((g.w > w->sent_w || g.h > w->sent_h) && w->sent_w > 0) {
		if (g.w > w->minw && g.w > w->sent_w) w->minw = g.w;
		if (g.h > w->minh && g.h > w->sent_h) w->minh = g.h;
		xdg_toplevel_set_min_size(w->tl, w->minw, w->minh); wl_surface_commit(w->surf);
		fprintf(stderr, "corona-win: id=%u learned min size %dx%d\n", g.id, w->minw, w->minh);
	}
	/* a newer compositor size arrived while waiting: send it now */
	if (w->pend_w > 0 && w->pend_h > 0 && (w->pend_w != w->sent_w || w->pend_h != w->sent_h) && (w->pend_w != g.w || w->pend_h != g.h))
		send_configure(w, w->pend_w, w->pend_h);
}
static void buf_release(void *d, struct wl_buffer *b) { (void)d; wl_buffer_destroy(b); }
static const struct wl_buffer_listener buf_l = { buf_release };
static void on_frame(const uint8_t *b, size_t n) {
	struct cw_win_frame f; if (n < sizeof f) return; memcpy(&f, b, sizeof f); struct win *w = find(f.id);
	if (!w || !w->configured || f.w <= 0 || f.h <= 0 || f.stride < (uint32_t)f.w * 4) return;
	size_t sz = (size_t)f.stride * (size_t)f.h; if (n < sizeof f + sz) return;
	int fd = memfd_create("corona-frame", MFD_CLOEXEC); if (fd < 0 || ftruncate(fd, (off_t)sz) < 0) { if (fd >= 0) close(fd); return; }
	void *p = mmap(NULL, sz, PROT_WRITE, MAP_SHARED, fd, 0); if (p == MAP_FAILED) { close(fd); return; }
	memcpy(p, b + sizeof f, sz); munmap(p, sz);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int32_t)sz); close(fd);
	struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, f.w, f.h, (int32_t)f.stride, WL_SHM_FORMAT_ARGB8888);
	wl_shm_pool_destroy(pool); wl_buffer_add_listener(buf, &buf_l, NULL);
	w->frame_w = f.w; w->frame_h = f.h;
	/* scale the last frame to the size the compositor gave us until the guest catches up */
	if (w->vp) { if (w->pend_w > 0 && w->pend_h > 0) wp_viewport_set_destination(w->vp, w->pend_w, w->pend_h); else wp_viewport_set_destination(w->vp, f.w, f.h); }
	wl_surface_attach(w->surf, buf, 0, 0); wl_surface_damage_buffer(w->surf, 0, 0, f.w, f.h); wl_surface_commit(w->surf);
	if (++w->frames == 1 || w->frames % 300 == 0) fprintf(stderr, "corona-win: frame id=%u #%llu %dx%d\n", f.id, (unsigned long long)w->frames, f.w, f.h);
}
static void on_remove(const uint8_t *b, size_t n) {
	struct cw_win_remove r; if (n < sizeof r) return; memcpy(&r, b, sizeof r); struct win *w = find(r.id); if (!w) return;
	if (w->vp) wp_viewport_destroy(w->vp);
	xdg_toplevel_destroy(w->tl); xdg_surface_destroy(w->xs); wl_surface_destroy(w->surf); w->used = 0;
	fprintf(stderr, "corona-win: removed id=%u\n", r.id);
}
static void drop_all(void) {
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used) { uint32_t id = wins[i].id; on_remove((uint8_t *)&id, sizeof id); }
}

/* ---- connection ---- */
static uint8_t rbuf[16 << 20]; static size_t rlen;
static int pump_guest(void) {
	ssize_t k = read(conn, rbuf + rlen, sizeof rbuf - rlen); if (k <= 0) return -1; rlen += (size_t)k;
	for (;;) {
		struct cw_hdr h; if (rlen < sizeof h) break; memcpy(&h, rbuf, sizeof h);
		if (h.len > sizeof rbuf - sizeof h) return -1;
		if (rlen < sizeof h + h.len) break;
		const uint8_t *body = rbuf + sizeof h;
		switch (h.type) {
		case CW_HELLO: fprintf(stderr, "corona-win: guest hello\n"); break;
		case CW_WIN_ADD: on_add(body, h.len); break;
		case CW_WIN_GEOM: on_geom(body, h.len); break;
		case CW_WIN_FRAME: on_frame(body, h.len); break;
		case CW_WIN_REMOVE: on_remove(body, h.len); break;
		default: break;
		}
		memmove(rbuf, rbuf + sizeof h + h.len, rlen - sizeof h - h.len); rlen -= sizeof h + h.len;
	}
	return 0;
}
static void on_sig(int s) { (void)s; quitting = 1; }

int main(int argc, char **argv) {
	int port = argc > 1 ? atoi(argv[1]) : 7077;
	signal(SIGINT, on_sig); signal(SIGTERM, on_sig); signal(SIGPIPE, SIG_IGN);
	dpy = wl_display_connect(NULL); if (!dpy) { fprintf(stderr, "corona-win: no Wayland display\n"); return 1; }
	struct wl_registry *reg = wl_display_get_registry(dpy); wl_registry_add_listener(reg, &reg_l, NULL); wl_display_roundtrip(dpy);
	if (!comp || !shm || !wm) { fprintf(stderr, "corona-win: compositor lacks wl_compositor/wl_shm/xdg_wm_base\n"); return 1; }
	fprintf(stderr, "corona-win: viewporter %s\n", vpr ? "yes" : "NO (frames will not be scaled)");
	int ls = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), one = 1; setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in sa = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	if (bind(ls, (void *)&sa, sizeof sa) < 0 || listen(ls, 1) < 0) { perror("corona-win: listen"); return 1; }
	fprintf(stderr, "corona-win: listening on 127.0.0.1:%d\n", port);
	while (!quitting) {
		wl_display_flush(dpy);
		struct pollfd p[3] = { { wl_display_get_fd(dpy), POLLIN, 0 }, { ls, POLLIN, 0 }, { conn, POLLIN, 0 } };
		/* standard prepare_read dance so queued events are never missed */
		while (wl_display_prepare_read(dpy) != 0) wl_display_dispatch_pending(dpy);
		wl_display_flush(dpy);
		int r = poll(p, conn >= 0 ? 3 : 2, 1000);
		if (r > 0 && (p[0].revents & POLLIN)) wl_display_read_events(dpy); else wl_display_cancel_read(dpy);
		wl_display_dispatch_pending(dpy);
		if (r > 0 && (p[1].revents & POLLIN)) {
			int c = accept4(ls, NULL, NULL, SOCK_CLOEXEC);
			if (c >= 0) { if (conn >= 0) { drop_all(); close(conn); } conn = c; rlen = 0; fprintf(stderr, "corona-win: guest connected\n"); }
		}
		if (conn >= 0 && r > 0 && (p[2].revents & (POLLIN | POLLHUP | POLLERR))) {
			if (pump_guest() < 0) { fprintf(stderr, "corona-win: guest gone\n"); drop_all(); close(conn); conn = -1; }
		}
	}
	drop_all(); wl_display_roundtrip(dpy); return 0;
}
