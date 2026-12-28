/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* corona-win: host side of "one macOS window = one Wayland window" (GH-7).
 * Listens on 127.0.0.1:PORT for the guest agent (or the fake guest) and shows each guest window as one xdg_toplevel,
 * each guest popup as an xdg_popup. Pixels arrive as damage rectangles and are kept in a shadow copy; wl_shm buffers
 * (pool of up to 4) are brought up to date from it, only over the area they are behind on.
 * Compositor size -> CW_CONFIGURE (one in flight per window). Keyboard focus, pointer, keys, close and popup dismissal go
 * back to the guest. Content is never squashed: see "fit" below.
 * Written from the Wayland protocol XML (xdg-shell, viewporter) and our own proto.h; nothing else.
 *
 * usage: corona-win [PORT] [--stats]  (default 7077)
 * env:   CORONA_FIT=clip|scale        clip (default): content stays 1:1; if the tile is smaller than the app's window it is
 *                                     cropped at the right and bottom, if larger the extra area is left empty (the
 *                                     compositor's background shows). scale: stretch the last frame to the tile.
 *        CORONA_STATS=1               show live stats overlay in top-right (also --stats, toggle at runtime with F9).
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/syscall.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <wayland-cursor.h>
#include "../proto.h"
#include "../agent-app/handoff-proto.h"
#include "win_policy.h"
#include "viewporter-client-protocol.h"
#include "xdg-shell-client-protocol.h"
#include "tablet-v2-client-protocol.h"
#include "cursor-shape-client-protocol.h"

#define MAXWIN 32
#define NBUF 4
struct win;
struct buf { struct win *w; struct wl_buffer *b; uint8_t *mem; size_t size; int busy; int ox0, oy0, ox1, oy1; /* owed box, empty if ox1<=ox0 */ };
struct win {
	int used; uint32_t id, kind, parent; int32_t px, py;
	struct wl_surface *surf; struct xdg_surface *xs; struct xdg_toplevel *tl; struct xdg_popup *pop; struct wp_viewport *vp;
	int configured; int ci;          /* ci: which guest connection owns this window */
	int32_t pend_w, pend_h;         /* last size the compositor asked for (0 = no preference) */
	int32_t sent_w, sent_h;         /* last size sent to the guest */
	int inflight, resizing, cfg_imm;
	uint64_t cfg_change_ns, cfg_due_ns, inflight_ns;
	int32_t minw, minh, maxw, maxh;
	int32_t fw, fh;                 /* content (shadow) size, in pixels */
	int32_t sc;                     /* pixels per point of the content (2 when the guest runs a HiDPI desktop); the tile and the protocol are in points */
	int nc_on, nc_live, nc_leaving, nc_buf, nc_x, nc_y, nc_w, nc_h, nc_sx, nc_sy, nc_sw, nc_sh, nc_dw, nc_dh, nc_gw, nc_gh, nc_dst_w, nc_dst_h;   /* no-copy route (plane-client.inc): the guest rectangle, whether a ring buffer is attached now */
	uint64_t nc_pt, nc_wait_ns;
	struct wp_linux_drm_syncobj_surface_v1 *nc_ss;
	struct wl_surface *nc_dmg_s; struct wl_subsurface *nc_dmg_sub; struct wp_viewport *nc_dmg_vp; int nc_dmg_att;
	uint64_t pr_t, pr_hash, pr_shows, pr_changed; uint64_t nc_wd, pr_lastchg; uint32_t pr_gap[512]; int pr_gk; uint32_t pr_s[512]; int pr_k;      /* the probe (CORONA_PROBE=1): input -> first changed picture, same definition on both routes */
	uint8_t *shadow; struct buf bufs[NBUF]; int dirty; int dx0, dy0, dx1, dy1;
	int focused;
	char app[128], app_id[160], title[256];
	unsigned long long born_ns;
	int fs, tiled;                  /* fs: full screen; tiled: compositor tiled state (xdg_wm_base v2+) */
	uint64_t map_due_ns; int map_placeholder;
	uint32_t in_s[512]; int in_k;   /* input-to-frame samples (us) of this interval, for p50/p95 */
	/* statistics for the current interval */
	uint64_t frames, commits, bytes, drops, lat_n, lat_sum, lat_max, in_n, in_sum, in_max;
	uint64_t tot_frames, tot_bytes;
};
static struct win wins[MAXWIN];
static struct wl_display *dpy; static struct wl_compositor *comp; static struct wl_shm *shm;
static struct xdg_wm_base *wm; static uint32_t wm_ver; static int wm_ssd;
static struct wp_viewporter *vpr; static struct wl_seat *seat;
static struct wl_pointer *ptr; static struct wl_keyboard *kbd;
static struct wp_cursor_shape_manager_v1 *cshape_mgr;
static struct wp_cursor_shape_device_v1 *cshape_dev;
static struct wl_cursor_theme *cur_theme;
static struct wl_cursor *cur_default;
static struct wl_surface *cur_surf;
static int cur_scale = 1;
static int clip_on;                                    /* CORONA_CLIPBOARD=1: text clipboard both ways, off by default; contents are never logged */
static struct wl_data_device_manager *ddm; static struct wl_data_device *ddev; static struct wl_data_source *clip_src;
static char *clip_text; static size_t clip_len;       /* what we last exchanged: also stops echoes */
static uint32_t last_serial; static struct win *ptr_win, *kbd_win;
#define NCONN 4
static struct { int fd; size_t rl; uint8_t *rb; uint32_t caps, handoff_ver, handoff_caps; int64_t off, offs[8]; uint64_t rtts[8], best_rtt; int ns, have_off; } conns[NCONN]; static int cur_ci, fit_scale;
static double guest_zoom = 1.0;        /* CORONA_GUEST_ZOOM (0.3..1.0): guest renders at guest_zoom of host tile points, host upscales via wp_viewport */
static int32_t guest_disp_w, guest_disp_h; /* CORONA_GUEST_DISP (WxH@S): logical guest display point size for per-window 1:1 sizing */
#define conn (conns[cur_ci].fd)       /* the connection of the window being handled; use(w) selects it */
static volatile sig_atomic_t quitting;

static double win_zoom(struct win *w) {
	if (guest_zoom >= 0.9999) return 1.0;
	if (!w) return guest_zoom;
	if (w->kind == CW_KIND_POPUP && w->parent) {
		for (int i = 0; i < MAXWIN; i++)
			if (wins[i].used && wins[i].id == w->parent && wins[i].ci == w->ci) { w = &wins[i]; break; }
	}
	int32_t gdw = guest_disp_w, gdh = guest_disp_h;
	if ((gdw <= 0 || gdh <= 0) && w->nc_dw > 0 && w->nc_dh > 0) {
		int q = w->sc > 0 ? w->sc : 1;
		gdw = w->nc_dw / q;
		gdh = w->nc_dh / q;
	}
	int n_top = 0;
	int32_t sum_w = 0;
	for (int i = 0; i < MAXWIN; i++) {
		if (wins[i].used && wins[i].kind == CW_KIND_TOPLEVEL) {
			n_top++;
			sum_w += wins[i].pend_w > 0 ? wins[i].pend_w : wins[i].sent_w;
		}
	}
	int32_t ww = w->pend_w > 0 ? w->pend_w : w->sent_w;
	int32_t wh = w->pend_h > 0 ? w->pend_h : w->sent_h;
	return corona_win_zoom(guest_zoom, gdw, gdh, ww, wh, w->tiled, n_top, sum_w);
}
static int32_t to_guest_pt_w(struct win *w, int32_t host_pt) {
	double z = win_zoom(w);
	if (z >= 0.9999 || host_pt <= 0) return host_pt;
	int32_t g = (int32_t)lround((double)host_pt * z);
	return g < 1 ? 1 : g;
}
static int32_t to_host_pt_w(struct win *w, int32_t guest_pt) {
	double z = win_zoom(w);
	if (z >= 0.9999 || guest_pt <= 0) return guest_pt;
	int32_t h = (int32_t)lround((double)guest_pt / z);
	return h < 1 ? 1 : h;
}
static void format_app_id(const char *app, char *out, size_t cap);
static uint64_t now_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec; }
static void use(struct win *w) { cur_ci = w->ci; }
static struct win *find(uint32_t id) { for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].id == id && wins[i].ci == cur_ci) return &wins[i]; return NULL; }   /* ids are per guest connection */
static struct win *by_surface(struct wl_surface *s) { for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].surf == s) return &wins[i]; return NULL; }
static int probe_on, stats_on;         /* CORONA_PROBE=1: time from an input event to the first picture that differs from the one before; CORONA_STATS=1/--stats/F9: live overlay */
static int out_px_h, out_scale = 1;
static int host_chrome_scale(struct win *w) {
	int s = (w && w->sc > 0) ? w->sc : 1;
	if (out_scale > s) s = out_scale;
	return s > 0 ? s : 1;
}
static void nc_arm(struct win *w);
static int nc_buf_dims(int buf, int *bw, int *bh);
static void nc_dmg_sync(struct win *w);
static void stats_on_commit(struct win *w, uint64_t t_ns, int is_ring);
static void stats_on_probe_change(struct win *w, uint64_t t_ns);
static void stats_arm_input(struct win *w, uint64_t t_ns);
static void stats_record_input(struct win *w, uint64_t lat_ns);
static void stats_theme_changed(void);
static void stats_destroy(struct win *w);
static void stats_toggle(void);
static int stats_pending(void);
static void stats_tick(void);
static int cmp_u32(const void *a, const void *b);
static void win_content_pts(struct win *w, int *cw, int *ch) {
	int sc = w->sc > 0 ? w->sc : 1;
	if (w->nc_live && w->nc_gw > 0 && w->nc_gh > 0) { *cw = w->nc_gw / sc; *ch = w->nc_gh / sc; }
	else if (w->nc_live && w->nc_w > 0 && w->nc_h > 0) { *cw = w->nc_w / sc; *ch = w->nc_h / sc; }
	else { *cw = w->fw / sc; *ch = w->fh / sc; }
}
static void host_to_guest(struct win *w, int ix, int iy, int32_t *gx, int32_t *gy) {
	if (w->kind == CW_KIND_TOPLEVEL && fit_scale && w->pend_w > 0 && w->pend_h > 0) {
		int cw = 0, ch = 0; win_content_pts(w, &cw, &ch);
		if (cw > 0 && ch > 0) { *gx = (int32_t)lround((double)ix * cw / w->pend_w); *gy = (int32_t)lround((double)iy * ch / w->pend_h); return; }
	}
	double z = win_zoom(w);
	if (z < 0.9999) { *gx = (int32_t)lround((double)ix * z); *gy = (int32_t)lround((double)iy * z); return; }
	*gx = ix; *gy = iy;
}
static void probe_arm(struct win *w) { nc_arm(w); if (probe_on && w && !w->pr_t) w->pr_t = now_ns(); }
static void probe_hit(struct win *w) { if (!w->pr_t) return; uint64_t l = now_ns() - w->pr_t; w->pr_t = 0; if (l < 2000000000ull && w->pr_k < 512) { w->pr_s[w->pr_k++] = (uint32_t)(l / 1000); fprintf(stderr, "corona-win: probe-sample id=%u %s %.1f ms\n", w->id, w->nc_live ? "ring" : "frames", l / 1e6); } }
static int send_all(int fd, const void *p, size_t n) {
	const char *c = p; while (n) { ssize_t k = write(fd, c, n); if (k <= 0) { if (errno == EINTR) continue; return -1; } c += k; n -= (size_t)k; }
	return 0;
}
/* Header and body leave in ONE write and the socket has TCP_NODELAY: two small writes in a row, with Nagle's algorithm on the sender and a delayed
 * ACK on the receiver, waited 40 ms for each other (the best clock round trip in the user's session was 41 ms all the time). */
static struct cw_pointer pm; static int pm_valid, pm_ci, in_flush;     /* pointer motion is coalesced: only the newest position leaves, before the next other message or at the end of the event batch */
static void send_msg(uint32_t type, const void *body, size_t n);
static void flush_motion(void) {
	if (!pm_valid || in_flush) return;
	int save = cur_ci; in_flush = 1; pm_valid = 0; cur_ci = pm_ci; send_msg(CW_POINTER, &pm, sizeof pm); cur_ci = save; in_flush = 0;
}
static void send_msg(uint32_t type, const void *body, size_t n) {
	flush_motion(); if (conn < 0) return;
	uint8_t stackbuf[512]; uint8_t *buf = n + sizeof(struct cw_hdr) <= sizeof stackbuf ? stackbuf : malloc(n + sizeof(struct cw_hdr)); if (!buf) return;
	struct cw_hdr h = { (uint32_t)n, type }; memcpy(buf, &h, sizeof h); memcpy(buf + sizeof h, body, n);
	if (send_all(conn, buf, n + sizeof h) < 0) fprintf(stderr, "corona-win: write to guest failed\n");
	if (buf != stackbuf) free(buf);
}
#define CFG_DEBOUNCE_NS         50000000ull
#define CFG_RESIZE_NS           110000000ull
#define CFG_INFLIGHT_TIMEOUT_NS 1500000000ull
static void send_configure(struct win *w, int32_t cw, int32_t ch) {
	use(w); if (conn < 0 || cw <= 0 || ch <= 0) return;
	struct cw_configure c = { w->id, cw, ch }; send_msg(CW_CONFIGURE, &c, sizeof c);
	w->sent_w = cw; w->sent_h = ch; w->inflight = 1; w->inflight_ns = now_ns(); w->cfg_due_ns = 0;
	fprintf(stderr, "corona-win: configure id=%u %dx%d -> guest\n", w->id, cw, ch);
}
static int cfg_pending(void) {
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used && (wins[i].cfg_due_ns || wins[i].inflight)) return 1;
	return 0;
}
static void cfg_tick(void) {
	uint64_t t = now_ns();
	for (int i = 0; i < MAXWIN; i++) {
		struct win *w = &wins[i];
		if (!w->used || w->kind != CW_KIND_TOPLEVEL) continue;
		if (w->inflight && w->inflight_ns && t - w->inflight_ns > CFG_INFLIGHT_TIMEOUT_NS) { w->inflight = 0; w->inflight_ns = 0; }
		if (!w->inflight && w->cfg_due_ns && t >= w->cfg_due_ns) {
			w->cfg_due_ns = 0;
			int32_t gw = to_guest_pt_w(w, w->pend_w), gh = to_guest_pt_w(w, w->pend_h);
			if (w->pend_w > 0 && w->pend_h > 0 && (gw != w->sent_w || gh != w->sent_h))
				send_configure(w, gw, gh);
		}
	}
}

#include "bar.inc"
#include "menu.inc"

/* ---- buffers ---- */
static void buf_release(void *d, struct wl_buffer *b) { (void)b; struct buf *x = d; x->busy = 0; }
static const struct wl_buffer_listener buf_l = { buf_release };
static void free_bufs(struct win *w) {
	for (int i = 0; i < NBUF; i++) if (w->bufs[i].b) { wl_buffer_destroy(w->bufs[i].b); munmap(w->bufs[i].mem, w->bufs[i].size); memset(&w->bufs[i], 0, sizeof w->bufs[i]); }
}
static struct buf *get_buf(struct win *w) {
	for (int i = 0; i < NBUF; i++) if (w->bufs[i].b && !w->bufs[i].busy) return &w->bufs[i];
	for (int i = 0; i < NBUF; i++) if (!w->bufs[i].b) {
		struct buf *x = &w->bufs[i]; x->size = (size_t)w->fw * (size_t)w->fh * 4;
		int fd = memfd_create("corona-frame", MFD_CLOEXEC); if (fd < 0 || ftruncate(fd, (off_t)x->size) < 0) { if (fd >= 0) close(fd); return NULL; }
		x->mem = mmap(NULL, x->size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0); if (x->mem == MAP_FAILED) { close(fd); return NULL; }
		struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int32_t)x->size); close(fd);
		x->b = wl_shm_pool_create_buffer(pool, 0, w->fw, w->fh, w->fw * 4, WL_SHM_FORMAT_ARGB8888); wl_shm_pool_destroy(pool);
		wl_buffer_add_listener(x->b, &buf_l, x); x->w = w; x->ox0 = 0; x->oy0 = 0; x->ox1 = w->fw; x->oy1 = w->fh; return x;
	}
	return NULL;
}
static void fit(struct win *w) {
	if (!w->vp) return;
	double z = win_zoom(w);
	int sc = w->sc > 0 ? w->sc : 1, lw = w->fw / sc, lh = w->fh / sc;      /* content size in guest points */
	if (w->kind == CW_KIND_POPUP) {
		if (z < 0.9999 && lw > 0 && lh > 0) {
			wp_viewport_set_source(w->vp, wl_fixed_from_int(-1), wl_fixed_from_int(-1), wl_fixed_from_int(-1), wl_fixed_from_int(-1));
			wp_viewport_set_destination(w->vp, to_host_pt_w(w, lw), to_host_pt_w(w, lh));
		}
		return;
	}
	if (w->kind != CW_KIND_TOPLEVEL) return;
	int tw = w->pend_w, th = w->pend_h;
	if (tw <= 0 || th <= 0) { win_content_pts(w, &tw, &th); tw = to_host_pt_w(w, tw); th = to_host_pt_w(w, th); }
	if (w->nc_live) {
		int bw = 0, bh = 0;
		if (!nc_buf_dims(w->nc_buf, &bw, &bh)) return;
		if (w->nc_sx < 0 || w->nc_sy < 0 || w->nc_sw <= 0 || w->nc_sh <= 0 || w->nc_sx + w->nc_sw > bw || w->nc_sy + w->nc_sh > bh) return;
		int dw = fit_scale ? tw : (z < 0.9999 ? (int)lround(((double)w->nc_gw / (double)sc) / z) : (w->nc_gw / sc));
		int dh = fit_scale ? th : (z < 0.9999 ? (int)lround(((double)w->nc_gh / (double)sc) / z) : (w->nc_gh / sc));
		if (dw < 1) dw = 1;
		if (dh < 1) dh = 1;
		if (!fit_scale && tw > 0 && th > 0) { if (dw > tw) dw = tw; if (dh > th) dh = th; }
		w->nc_dst_w = dw; w->nc_dst_h = dh;
		wp_viewport_set_source(w->vp, wl_fixed_from_int(w->nc_sx), wl_fixed_from_int(w->nc_sy), wl_fixed_from_int(w->nc_sw), wl_fixed_from_int(w->nc_sh));
		wp_viewport_set_destination(w->vp, dw, dh);
		return;
	}
	if (lw <= 0 || lh <= 0 || tw <= 0 || th <= 0) return;
	if (fit_scale) { wp_viewport_set_source(w->vp, wl_fixed_from_int(-1), wl_fixed_from_int(-1), wl_fixed_from_int(-1), wl_fixed_from_int(-1)); wp_viewport_set_destination(w->vp, tw, th); return; }
	int gtw = to_guest_pt_w(w, tw), gth = to_guest_pt_w(w, th);
	int cw = gtw < lw ? gtw : lw, ch = gth < lh ? gth : lh;     /* 1:1 (or upscaled by 1/z), cropped to the tile */
	if (cw <= 0 || ch <= 0) return;
	int dw = z < 0.9999 ? (int)lround((double)cw / z) : cw;
	int dh = z < 0.9999 ? (int)lround((double)ch / z) : ch;
	if (dw < 1) dw = 1;
	if (dh < 1) dh = 1;
	if (dw > tw) dw = tw;
	if (dh > th) dh = th;
	wp_viewport_set_source(w->vp, 0, 0, wl_fixed_from_int(cw * sc), wl_fixed_from_int(ch * sc)); wp_viewport_set_destination(w->vp, dw, dh);
}
#define MAP_PLACEHOLDER_NS 120000000ull
static void map_commit_placeholder(struct win *w) {
	if (!w->used || w->kind != CW_KIND_TOPLEVEL || !w->configured || w->nc_live || w->shadow || !w->vp || !shm) return;
	int tw = w->pend_w > 0 ? w->pend_w : to_host_pt_w(w, w->sent_w);
	int th = w->pend_h > 0 ? w->pend_h : to_host_pt_w(w, w->sent_h);
	if (tw < 1) tw = 1;
	if (th < 1) th = 1;
	int fd = memfd_create("corona-map", MFD_CLOEXEC);
	if (fd < 0 || ftruncate(fd, 4) < 0) { if (fd >= 0) close(fd); return; }
	uint32_t *px = mmap(NULL, 4, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (px == MAP_FAILED) { close(fd); return; }
	uint32_t r = (uint32_t)lround(theme.bg[0] * 255.0);
	uint32_t g = (uint32_t)lround(theme.bg[1] * 255.0);
	uint32_t b = (uint32_t)lround(theme.bg[2] * 255.0);
	*px = 0xff000000u | ((r & 0xffu) << 16) | ((g & 0xffu) << 8) | (b & 0xffu);
	munmap(px, 4);
	struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, 4);
	struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, 1, 1, 4, WL_SHM_FORMAT_XRGB8888);
	wl_shm_pool_destroy(pool); close(fd);
	if (!buf) return;
	wl_buffer_add_listener(buf, &bar_buf_l, NULL);
	wp_viewport_set_source(w->vp, wl_fixed_from_int(-1), wl_fixed_from_int(-1), wl_fixed_from_int(-1), wl_fixed_from_int(-1));
	wp_viewport_set_destination(w->vp, tw, th);
	wl_surface_attach(w->surf, buf, 0, 0);
	wl_surface_damage_buffer(w->surf, 0, 0, 1, 1);
	wl_surface_commit(w->surf);
	w->map_placeholder = 1;
	w->map_due_ns = 0;
	fprintf(stderr, "corona-win: id=%u committed initial map placeholder (%dx%d)\n", w->id, tw, th);
}
static int map_pending(void) {
	for (int i = 0; i < MAXWIN; i++)
		if (wins[i].used && wins[i].map_due_ns) return 1;
	return 0;
}
static void map_tick(void) {
	uint64_t t = now_ns();
	for (int i = 0; i < MAXWIN; i++) {
		struct win *w = &wins[i];
		if (!w->used || !w->map_due_ns) continue;
		if (w->nc_live || w->shadow) { w->map_due_ns = 0; continue; }
		if (t >= w->map_due_ns) map_commit_placeholder(w);
	}
}
static void present(struct win *w) {
	if (w->nc_live) { w->map_due_ns = 0; w->map_placeholder = 0; fit(w); nc_dmg_sync(w); wl_surface_commit(w->surf); w->dirty = 0; return; }       /* the picture comes from the ring: only the tile size may have changed */
	if (!w->dirty || !w->configured || !w->shadow) return;
	struct buf *x = get_buf(w); if (!x) { w->drops++; return; }          /* all buffers busy: stay dirty, retry on next frame */
	if (x->ox1 > x->ox0 && x->oy1 > x->oy0)
		for (int y = x->oy0; y < x->oy1; y++) memcpy(x->mem + ((size_t)y * w->fw + x->ox0) * 4, w->shadow + ((size_t)y * w->fw + x->ox0) * 4, (size_t)(x->ox1 - x->ox0) * 4);
	x->ox0 = x->oy0 = 1 << 30; x->ox1 = x->oy1 = 0; x->busy = 1;
	w->map_due_ns = 0; w->map_placeholder = 0;
	wl_surface_attach(w->surf, x->b, 0, 0); wl_surface_damage_buffer(w->surf, 0, 0, w->fw, w->fh); fit(w); wl_surface_commit(w->surf);
	w->dirty = 0; w->commits++; stats_on_commit(w, now_ns(), 0);
}
static void owe(struct win *w, int x0, int y0, int x1, int y1) {
	for (int i = 0; i < NBUF; i++) if (w->bufs[i].b) {
		struct buf *b = &w->bufs[i]; if (b->ox1 <= b->ox0) { b->ox0 = x0; b->oy0 = y0; b->ox1 = x1; b->oy1 = y1; continue; }
		if (x0 < b->ox0) b->ox0 = x0;
		if (y0 < b->oy0) b->oy0 = y0;
		if (x1 > b->ox1) b->ox1 = x1;
		if (y1 > b->oy1) b->oy1 = y1;
	}
}

#include "plane-client.inc"
#include "stats.inc"
#include "ctl.inc"
#include "hypr.inc"

/* ---- xdg ---- */
static void wm_ping(void *d, struct xdg_wm_base *b, uint32_t s) { (void)d; xdg_wm_base_pong(b, s); }
static const struct xdg_wm_base_listener wm_l = { wm_ping };
static void xs_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
	struct win *w = d; xdg_surface_ack_configure(xs, serial); int first = !w->configured; w->configured = 1;
	int imm = first || w->cfg_imm; w->cfg_imm = 0;
	int32_t gw = to_guest_pt_w(w, w->pend_w), gh = to_guest_pt_w(w, w->pend_h);
	if (w->kind == CW_KIND_TOPLEVEL && w->pend_w > 0 && w->pend_h > 0 && (gw != w->sent_w || gh != w->sent_h)) {
		if (imm && !w->inflight) send_configure(w, gw, gh);
		else w->cfg_due_ns = now_ns() + (w->resizing ? CFG_RESIZE_NS : CFG_DEBOUNCE_NS);
	}
	if (w->nc_live) {
		int sx, sy, sw, sh;
		if (w->nc_buf >= 0 && nbuf[w->nc_buf] && nc_source(w, w->nc_buf, &sx, &sy, &sw, &sh)) { w->nc_sx = sx; w->nc_sy = sy; w->nc_sw = sw; w->nc_sh = sh; }
		fit(w); nc_dmg_sync(w); wl_surface_commit(w->surf); w->dirty = 0; return;
	}
	if (first && !w->shadow) {
		wl_surface_commit(w->surf);
		if (w->kind == CW_KIND_TOPLEVEL && !w->map_placeholder && w->vp && shm)
			w->map_due_ns = now_ns() + MAP_PLACEHOLDER_NS;
	} else if (w->map_placeholder && !w->shadow && w->vp && w->pend_w > 0 && w->pend_h > 0) {
		wp_viewport_set_destination(w->vp, w->pend_w, w->pend_h);
		wl_surface_commit(w->surf);
	}
	if (w->shadow) { w->dirty = 1; if (first) { w->dx0 = 0; w->dy0 = 0; w->dx1 = w->fw; w->dy1 = w->fh; } present(w); }
}
static const struct xdg_surface_listener xs_l = { xs_configure };
static void tl_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {
	(void)t; struct win *x = d;
	int fs = 0, rs = 0, tiled = hypr_active ? x->tiled : (wm_ver < 2);
	if (st) for (uint32_t *q = st->data; (char *)q < (char *)st->data + st->size; q++) {
		if (*q == XDG_TOPLEVEL_STATE_FULLSCREEN) fs = 1;
		else if (*q == XDG_TOPLEVEL_STATE_RESIZING) rs = 1;
		else if (!hypr_active &&
		         (*q == XDG_TOPLEVEL_STATE_TILED_LEFT || *q == XDG_TOPLEVEL_STATE_TILED_RIGHT ||
		          *q == XDG_TOPLEVEL_STATE_TILED_TOP || *q == XDG_TOPLEVEL_STATE_TILED_BOTTOM)) tiled = 1;
	}
	int tiled_changed = (tiled != x->tiled);
	int fs_changed = (fs != x->fs);
	if (w != x->pend_w || h != x->pend_h) x->cfg_change_ns = now_ns();
	if (fs_changed || tiled_changed || (x->resizing && !rs)) x->cfg_imm = 1;
	x->pend_w = w; x->pend_h = h; x->resizing = rs; x->tiled = tiled;
	if (fs_changed) { x->fs = fs; fprintf(stderr, "corona-win: id=%u is %s full screen by the compositor\n", x->id, fs ? "now" : "no longer");
		/* a window that opens while another tile is full screen takes the full screen over from it (the compositor's way): when the video is over and the app's
		 * own window comes back, it must not stay full screen */
		if (fs && x->tl && x->born_ns && now_ns() - x->born_ns < 1500000000ull) for (int i = 0; i < MAXWIN; i++) if (wins[i].used && &wins[i] != x && wins[i].fs && wins[i].kind == CW_KIND_TOPLEVEL) { xdg_toplevel_unset_fullscreen(x->tl); fprintf(stderr, "corona-win: id=%u took the full screen over from id=%u: not kept\n", x->id, wins[i].id); break; } }
	if (tiled_changed || fs_changed) {
		if (bar_mode == BAR_AUTO && !corona_bar_auto_hover_allowed(bar_mode, x->tiled, x->fs, wm_ssd) && !bar_menu_open(x)) {
			bar_hide(x);
		} else if (bar_of(x)->vis) {
			bar_draw(x);
		}
	}
}
static void tl_close(void *d, struct xdg_toplevel *t) { (void)t; struct win *w = d; fprintf(stderr, "corona-win: close requested by compositor id=%u\n", w->id); use(w); struct cw_close c = { w->id }; send_msg(CW_CLOSE, &c, sizeof c); }
static void tl_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) { (void)d; (void)t; (void)w; (void)h; }
static void tl_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) { (void)d; (void)t; (void)c; }
static const struct xdg_toplevel_listener tl_l = { tl_configure, tl_close, tl_bounds, tl_caps };
static void pop_configure(void *d, struct xdg_popup *p, int32_t x, int32_t y, int32_t w, int32_t h) { (void)d; (void)p; fprintf(stderr, "corona-win: popup placed at %d,%d %dx%d\n", x, y, w, h); }
static void destroy_win(struct win *w);
static void pop_done(void *d, struct xdg_popup *p) {
	(void)p; struct win *w = d; fprintf(stderr, "corona-win: popup dismissed by compositor id=%u\n", w->id);
	use(w); struct cw_popup_done m = { w->id }; send_msg(CW_POPUP_DONE, &m, sizeof m); destroy_win(w);
}
static void pop_repos(void *d, struct xdg_popup *p, uint32_t t) { (void)d; (void)p; (void)t; }
static const struct xdg_popup_listener pop_l = { pop_configure, pop_done, pop_repos };

/* ---- seat ---- */
static uint32_t btn_serial; static int last_py;      /* pointer height in the tile, in points */
static void set_default_cursor(struct wl_pointer *p, uint32_t serial) {
	if (!p) return;
	if (cshape_mgr) {
		if (!cshape_dev) cshape_dev = wp_cursor_shape_manager_v1_get_pointer(cshape_mgr, p);
		if (cshape_dev) {
			wp_cursor_shape_device_v1_set_shape(cshape_dev, serial, WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
			return;
		}
	}
	if (!comp || !shm) return;
	int sc = out_scale > 0 ? out_scale : 1;
	if (!cur_theme || cur_scale != sc) {
		if (cur_theme) { wl_cursor_theme_destroy(cur_theme); cur_theme = NULL; cur_default = NULL; }
		int sz = 24;
		const char *es = getenv("XCURSOR_SIZE");
		if (es && atoi(es) > 0) sz = atoi(es);
		cur_theme = wl_cursor_theme_load(getenv("XCURSOR_THEME"), sz * sc, shm);
		cur_scale = sc;
		if (cur_theme) {
			cur_default = wl_cursor_theme_get_cursor(cur_theme, "left_ptr");
			if (!cur_default) cur_default = wl_cursor_theme_get_cursor(cur_theme, "default");
		}
	}
	if (!cur_default || cur_default->image_count == 0) return;
	if (!cur_surf) cur_surf = wl_compositor_create_surface(comp);
	if (!cur_surf) return;
	struct wl_cursor_image *img = cur_default->images[0];
	struct wl_buffer *buf = wl_cursor_image_get_buffer(img);
	if (!buf) return;
	if (cur_scale > 1) wl_surface_set_buffer_scale(cur_surf, cur_scale);
	wl_surface_attach(cur_surf, buf, 0, 0);
	wl_surface_damage_buffer(cur_surf, 0, 0, (int32_t)img->width, (int32_t)img->height);
	wl_surface_commit(cur_surf);
	wl_pointer_set_cursor(p, serial, cur_surf,
		(int32_t)(img->hotspot_x / (uint32_t)cur_scale),
		(int32_t)(img->hotspot_y / (uint32_t)cur_scale));
}
static void p_enter(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf, wl_fixed_t x, wl_fixed_t y) {
	(void)d; last_serial = s;
	set_default_cursor(p, s);
	int mp = menu_of_surface(sf); if (mp >= 0) { ptr_win = NULL; bar_ptr = NULL; menu_ptr_enter(mp, wl_fixed_to_int(x), wl_fixed_to_int(y)); return; }
	struct win *bw = win_of_bar_surface(sf); if (bw) { ptr_win = NULL; bar_ptr = bar_of(bw); bar_motion(bar_ptr, wl_fixed_to_int(x)); return; }
	ptr_win = by_surface(sf); if (!ptr_win) return; use(ptr_win);
	int ix = wl_fixed_to_int(x), iy = wl_fixed_to_int(y);
	last_py = iy;
	bar_main_motion(ptr_win, ix, iy);
	int32_t gx = ix, gy = iy; host_to_guest(ptr_win, ix, iy, &gx, &gy);
	struct cw_pointer m = { ptr_win->id, CW_PTR_ENTER, gx, gy, 0, 0, 0, 0, 0, now_ns() }; send_msg(CW_POINTER, &m, sizeof m);
}
static void p_leave(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf) {
	(void)d; (void)p; (void)s;
	int mp = menu_of_surface(sf); if (mp >= 0) { menu_ptr_leave(mp); return; }
	struct win *bw = win_of_bar_surface(sf); if (bw) { if (bar_ptr == bar_of(bw)) bar_ptr = NULL; bar_pointer_gone(bw); return; }
	struct win *w = by_surface(sf); if (!w) return; bar_pointer_gone(w); use(w);
	struct cw_pointer m = { w->id, CW_PTR_LEAVE, 0, 0, 0, 0, 0, 0, 0, now_ns() }; send_msg(CW_POINTER, &m, sizeof m); if (ptr_win == w) ptr_win = NULL;
}
static void p_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
	(void)d; (void)p; (void)t;
	if (m_ptr_pop >= 0) { menu_ptr_motion(wl_fixed_to_int(x), wl_fixed_to_int(y)); return; }
	if (!ptr_win && bar_ptr) { bar_motion(bar_ptr, wl_fixed_to_int(x)); return; }
	if (!ptr_win) return;
	int ix = wl_fixed_to_int(x), iy = wl_fixed_to_int(y);
	last_py = iy;
	bar_main_motion(ptr_win, ix, iy);
	if (menu_is_any_open()) return;
	use(ptr_win);
	int32_t gx = ix, gy = iy; host_to_guest(ptr_win, ix, iy, &gx, &gy);
	struct cw_pointer m = { ptr_win->id, CW_PTR_MOTION, gx, gy, 0, 0, 0, 0, 0, now_ns() };
	if (pm_valid && pm_ci == cur_ci && pm.id == m.id) m.ts_ns = pm.ts_ns;      /* the oldest unsent input keeps its time: the latency we report is the user's wait */
	pm = m; pm_valid = 1; pm_ci = cur_ci;      /* sent by flush_motion */
}
/* the macOS menu bar is not in any window: F10, or a middle click on the title area (the top 48 points of a tile), opens the app's own menu */
static void open_menu(struct win *w, uint32_t serial) { bar_show(w); menu_open_req(w, 1, serial); }
static void p_button(void *d, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t b, uint32_t st) {
	(void)d; (void)p; (void)t; last_serial = s;
	if (m_ptr_pop >= 0) { menu_ptr_button(s, b, st); return; }
	if (!ptr_win && bar_ptr) { bar_button(bar_ptr, s, b, st); return; }
	if (menu_is_any_open()) {
		if (ptr_win && bar_of(ptr_win)->vis && last_py >= 0 && last_py < BAR_H) { bar_button(bar_of(ptr_win), s, b, st); return; }
		if (st == WL_POINTER_BUTTON_STATE_PRESSED) menu_close();
		return;
	}
	if (!ptr_win) return;
	if (st == WL_POINTER_BUTTON_STATE_PRESSED) { btn_serial = s; probe_arm(ptr_win); stats_arm_input(ptr_win, now_ns()); }
	if (b == 274 /* BTN_MIDDLE */ && ptr_win->kind == CW_KIND_TOPLEVEL && last_py < 48) { if (st == WL_POINTER_BUTTON_STATE_PRESSED) open_menu(ptr_win, s); return; }
	use(ptr_win);
	struct cw_pointer m = { ptr_win->id, CW_PTR_BUTTON, 0, 0, b, st, 0, 0, 0, now_ns() }; send_msg(CW_POINTER, &m, sizeof m);
}
static void p_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t v) {
	(void)d; (void)p; (void)t;
	if (m_ptr_pop >= 0) { if (axis == 0) menu_ptr_axis(wl_fixed_to_double(v)); return; }
	if (getenv("CORONA_PROBE")) fprintf(stderr, "corona-win: axis %u %.1f win=%d\n", axis, wl_fixed_to_double(v), ptr_win ? (int)ptr_win->id : -1);
	if (!ptr_win) return;
	use(ptr_win); probe_arm(ptr_win); stats_arm_input(ptr_win, now_ns());
	struct cw_pointer m = { ptr_win->id, CW_PTR_AXIS, 0, 0, 0, 0, 0, 0, 0, now_ns() };
	int32_t q = (int32_t)(wl_fixed_to_double(v) * 256);          /* axis 0 = vertical, 1 = horizontal */
	if (axis == 0) m.dy256 = q; else m.dx256 = q;
	send_msg(CW_POINTER, &m, sizeof m);
}
static void p_frame(void *d, struct wl_pointer *p) { (void)d; (void)p; }
static void p_src(void *d, struct wl_pointer *p, uint32_t s) { (void)d; (void)p; (void)s; }
static void p_stop(void *d, struct wl_pointer *p, uint32_t t, uint32_t a) { (void)d; (void)p; (void)t; (void)a; }
static void p_disc(void *d, struct wl_pointer *p, uint32_t a, int32_t v) { (void)d; (void)p; (void)a; (void)v; }
static const struct wl_pointer_listener p_l = { p_enter, p_leave, p_motion, p_button, p_axis, p_frame, p_src, p_stop, p_disc, NULL, NULL, NULL };
static void k_keymap(void *d, struct wl_keyboard *k, uint32_t f, int32_t fd, uint32_t sz) { (void)d; (void)k; (void)f; (void)sz; close(fd); }   /* raw evdev codes go to the guest */
static void k_enter(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf, struct wl_array *keys) {
	(void)d; (void)k; (void)keys; last_serial = s;
	if (menu_of_surface(sf) >= 0) { m_kbd = 1; return; }
	struct win *w = by_surface(sf); if (!w) return; kbd_win = w; w->focused = 1; use(w);
	struct cw_focus m = { w->id, 1 }; send_msg(CW_FOCUS, &m, sizeof m); fprintf(stderr, "corona-win: keyboard focus id=%u\n", w->id);
}
static void k_leave(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf) {
	(void)d; (void)k; (void)s;
	if (menu_of_surface(sf) >= 0) { m_kbd = 0; return; }
	struct win *w = by_surface(sf); if (!w) return; w->focused = 0; if (kbd_win == w) kbd_win = NULL; use(w); if (getenv("CORONA_PROBE")) fprintf(stderr, "corona-win: keyboard focus left id=%u\n", w->id);
	struct cw_focus m = { w->id, 0 }; send_msg(CW_FOCUS, &m, sizeof m);
}
static uint32_t cur_mods;
static void k_key(void *d, struct wl_keyboard *k, uint32_t s, uint32_t t, uint32_t key, uint32_t st) {
	(void)d; (void)k; (void)t; last_serial = s;
	if (menu_is_any_open()) { menu_key(key, st, s); return; }
	if (!kbd_win) return;
	if (key == 67 /* KEY_F9 */) { if (st == WL_KEYBOARD_KEY_STATE_PRESSED) stats_toggle(); return; }
	if (key == 68 /* KEY_F10 */) { if (st == WL_KEYBOARD_KEY_STATE_PRESSED) { use(kbd_win); struct win *tl = kbd_win; if (tl->kind == CW_KIND_POPUP && tl->parent) { struct win *pw = find(tl->parent); if (pw) tl = pw; } open_menu(tl, s); } return; }
	if (key == 33 /* KEY_F */ && (cur_mods & 4 /* ctrl */) && (cur_mods & 64 /* logo */)) {        /* Ctrl+Cmd+F: full screen of the TILE, never of the guest (a guest full-screen space cannot be left from the host) */
		if (st == WL_KEYBOARD_KEY_STATE_PRESSED && kbd_win->kind == CW_KIND_TOPLEVEL && kbd_win->tl) { if (kbd_win->fs) xdg_toplevel_unset_fullscreen(kbd_win->tl); else xdg_toplevel_set_fullscreen(kbd_win->tl, NULL); }
		return; }
	use(kbd_win); if (st == WL_KEYBOARD_KEY_STATE_PRESSED) { probe_arm(kbd_win); stats_arm_input(kbd_win, now_ns()); }
	struct cw_key m = { kbd_win->id, key, st, cur_mods, now_ns() }; send_msg(CW_KEY, &m, sizeof m);
}
static void k_mods(void *d, struct wl_keyboard *k, uint32_t s, uint32_t dep, uint32_t lat, uint32_t lock, uint32_t grp) { (void)d; (void)k; (void)s; (void)lat; (void)lock; (void)grp; cur_mods = dep; }
static void k_rep(void *d, struct wl_keyboard *k, int32_t r, int32_t dl) { (void)d; (void)k; (void)r; (void)dl; }
static const struct wl_keyboard_listener k_l = { k_keymap, k_enter, k_leave, k_key, k_mods, k_rep };
static void seat_caps(void *d, struct wl_seat *s, uint32_t caps) {
	(void)d;
	/* a device can go away and come back (a mouse unplugged, a KVM switch, the test driver's virtual pointer): drop the dead wl_pointer / wl_keyboard and ask again when the capability returns */
	if (!(caps & WL_SEAT_CAPABILITY_POINTER) && ptr) { if (cshape_dev) { wp_cursor_shape_device_v1_destroy(cshape_dev); cshape_dev = NULL; } wl_pointer_release(ptr); ptr = NULL; ptr_win = NULL; bar_ptr = NULL; m_ptr_pop = -1; m_scroll_dir = 0; }
	if (!(caps & WL_SEAT_CAPABILITY_KEYBOARD) && kbd) { wl_keyboard_release(kbd); kbd = NULL; kbd_win = NULL; m_kbd = 0; }
	if ((caps & WL_SEAT_CAPABILITY_POINTER) && !ptr) { ptr = wl_seat_get_pointer(s); wl_pointer_add_listener(ptr, &p_l, NULL); }
	if ((caps & WL_SEAT_CAPABILITY_KEYBOARD) && !kbd) { kbd = wl_seat_get_keyboard(s); wl_keyboard_add_listener(kbd, &k_l, NULL); }
}
static void seat_name(void *d, struct wl_seat *s, const char *n) { (void)d; (void)s; (void)n; }
static const struct wl_seat_listener seat_l = { seat_caps, seat_name };


/* ---- clipboard (text only, opt in) ---- */
struct offer_mimes { int text; const char *mime; };
static void clip_set_last(const char *t, size_t n) { free(clip_text); clip_text = malloc(n + 1); if (clip_text) { memcpy(clip_text, t, n); clip_text[n] = 0; clip_len = n; } }
static void src_target(void *d, struct wl_data_source *s, const char *m) { (void)d; (void)s; (void)m; }
static void src_send(void *d, struct wl_data_source *s, const char *m, int32_t fd) {
	(void)d; (void)s; (void)m; if (clip_text) send_all(fd, clip_text, clip_len); close(fd); }
static void src_cancelled(void *d, struct wl_data_source *s) { (void)d; if (s == clip_src) clip_src = NULL; wl_data_source_destroy(s); }
static void src_dnd_drop(void *d, struct wl_data_source *s) { (void)d; (void)s; }
static void src_dnd_fin(void *d, struct wl_data_source *s) { (void)d; (void)s; }
static void src_action(void *d, struct wl_data_source *s, uint32_t a) { (void)d; (void)s; (void)a; }
static const struct wl_data_source_listener src_l = { src_target, src_send, src_cancelled, src_dnd_drop, src_dnd_fin, src_action };
static void on_clip(const uint8_t *b, size_t n) {      /* the guest's pasteboard changed: become the Wayland selection owner */
	if (!clip_on || !ddm || !ddev) return;
	struct cw_clip c; if (n < sizeof c) return; memcpy(&c, b, sizeof c);
	if (c.len == 0 || c.len > CW_CLIP_MAX || n < sizeof c + c.len) return;
	const char *t = (const char *)b + sizeof c; if (clip_text && c.len == clip_len && !memcmp(t, clip_text, c.len)) return;
	clip_set_last(t, c.len);
	if (clip_src) { wl_data_source_destroy(clip_src); clip_src = NULL; }
	clip_src = wl_data_device_manager_create_data_source(ddm); wl_data_source_add_listener(clip_src, &src_l, NULL);
	wl_data_source_offer(clip_src, "text/plain;charset=utf-8"); wl_data_source_offer(clip_src, "text/plain"); wl_data_source_offer(clip_src, "UTF8_STRING");
	wl_data_device_set_selection(ddev, clip_src, last_serial); wl_display_flush(dpy);
	fprintf(stderr, "corona-win: clipboard guest -> host\n");
}
static void off_offer(void *d, struct wl_data_offer *o, const char *m) {
	struct offer_mimes *om = d; (void)o;
	if (!strcmp(m, "text/plain;charset=utf-8")) { om->text = 3; om->mime = "text/plain;charset=utf-8"; }
	else if (!strcmp(m, "text/plain") && om->text < 2) { om->text = 2; om->mime = "text/plain"; }
	else if (!strcmp(m, "UTF8_STRING") && om->text < 1) { om->text = 1; om->mime = "UTF8_STRING"; }
}
static void off_source_actions(void *d, struct wl_data_offer *o, uint32_t a) { (void)d; (void)o; (void)a; }
static void off_action(void *d, struct wl_data_offer *o, uint32_t a) { (void)d; (void)o; (void)a; }
static const struct wl_data_offer_listener off_l = { off_offer, off_source_actions, off_action };
static void dd_data_offer(void *d, struct wl_data_device *dd, struct wl_data_offer *o) { (void)d; (void)dd; struct offer_mimes *om = calloc(1, sizeof *om); wl_data_offer_add_listener(o, &off_l, om); wl_data_offer_set_user_data(o, om); }
static void dd_enter(void *d, struct wl_data_device *dd, uint32_t s, struct wl_surface *sf, wl_fixed_t x, wl_fixed_t y, struct wl_data_offer *o) { (void)d; (void)dd; (void)s; (void)sf; (void)x; (void)y; (void)o; }
static void dd_leave(void *d, struct wl_data_device *dd) { (void)d; (void)dd; }
static void dd_motion(void *d, struct wl_data_device *dd, uint32_t t, wl_fixed_t x, wl_fixed_t y) { (void)d; (void)dd; (void)t; (void)x; (void)y; }
static void dd_drop(void *d, struct wl_data_device *dd) { (void)d; (void)dd; }
static void dd_selection(void *d, struct wl_data_device *dd, struct wl_data_offer *o) {   /* the Linux side copied: send the text to the guest */
	(void)d; (void)dd; if (!o) return; struct offer_mimes *om = wl_data_offer_get_user_data(o);
	if (!clip_on || !om || !om->text || conn < 0) { if (om) free(om); wl_data_offer_destroy(o); return; }
	int fds[2]; if (pipe(fds) < 0) { free(om); wl_data_offer_destroy(o); return; }
	wl_data_offer_receive(o, om->mime, fds[1]); close(fds[1]); wl_display_flush(dpy);
	size_t cap = CW_CLIP_MAX + 1, len = 0; char *buf = malloc(cap + sizeof(struct cw_clip));
	if (buf) { char *t = buf + sizeof(struct cw_clip);
		for (;;) { struct pollfd p = { fds[0], POLLIN, 0 }; if (poll(&p, 1, 400) <= 0) break; ssize_t k = read(fds[0], t + len, cap - len); if (k <= 0) break; len += (size_t)k; if (len >= cap) break; }
		if (len > 0 && len <= CW_CLIP_MAX && !(clip_text && len == clip_len && !memcmp(t, clip_text, len))) {
			clip_set_last(t, len); struct cw_clip c = { (uint32_t)len }; memcpy(buf, &c, sizeof c);
			struct cw_hdr hd = { (uint32_t)(sizeof c + len), CW_CLIP_SET }; if (send_all(conn, &hd, sizeof hd) == 0) send_all(conn, buf, sizeof c + len);
			fprintf(stderr, "corona-win: clipboard host -> guest\n"); }
		free(buf); }
	close(fds[0]); free(om); wl_data_offer_destroy(o);
}
static const struct wl_data_device_listener dd_l = { dd_data_offer, dd_enter, dd_leave, dd_motion, dd_drop, dd_selection };
static void out_geom(void *d, struct wl_output *o, int32_t x, int32_t y, int32_t pw, int32_t ph, int32_t sub, const char *mk, const char *md, int32_t tr) { (void)d; (void)o; (void)x; (void)y; (void)pw; (void)ph; (void)sub; (void)mk; (void)md; (void)tr; }
static void out_mode(void *d, struct wl_output *o, uint32_t fl, int32_t w, int32_t h, int32_t r) { (void)d; (void)o; (void)w; (void)r; if (fl & WL_OUTPUT_MODE_CURRENT) { out_px_h = h; m_out_h = out_px_h / (out_scale > 0 ? out_scale : 1); } }
static void out_done(void *d, struct wl_output *o) { (void)d; (void)o; }
static void out_sc(void *d, struct wl_output *o, int32_t f) { (void)d; (void)o; if (f > 0) { out_scale = f; if (out_px_h > 0) m_out_h = out_px_h / out_scale; } }
static const struct wl_output_listener out_l = { out_geom, out_mode, out_done, out_sc, NULL, NULL };
static void reg_global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver) {
	(void)d;
	if (!strcmp(iface, "wl_compositor")) comp = wl_registry_bind(r, name, &wl_compositor_interface, ver < 4 ? ver : 4);
	else if (!strcmp(iface, "wl_shm")) shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
	else if (!strcmp(iface, "xdg_wm_base")) { wm_ver = ver < 5 ? ver : 5; wm = wl_registry_bind(r, name, &xdg_wm_base_interface, wm_ver); xdg_wm_base_add_listener(wm, &wm_l, NULL); }
	else if (!strcmp(iface, "wl_data_device_manager")) ddm = wl_registry_bind(r, name, &wl_data_device_manager_interface, ver < 3 ? ver : 3);
	else if (!strcmp(iface, "wl_subcompositor")) subc = wl_registry_bind(r, name, &wl_subcompositor_interface, 1);
	else if (!strcmp(iface, "wp_viewporter")) vpr = wl_registry_bind(r, name, &wp_viewporter_interface, 1);
	else if (!strcmp(iface, "wp_cursor_shape_manager_v1")) cshape_mgr = wl_registry_bind(r, name, &wp_cursor_shape_manager_v1_interface, 1);
	else if (!strcmp(iface, "zwp_linux_dmabuf_v1")) dmabuf = wl_registry_bind(r, name, &zwp_linux_dmabuf_v1_interface, ver < 4 ? ver : 4);
	else if (!strcmp(iface, "wp_linux_drm_syncobj_manager_v1")) smgr = wl_registry_bind(r, name, &wp_linux_drm_syncobj_manager_v1_interface, 1);
	else if (!strcmp(iface, "wl_output")) { struct wl_output *o = wl_registry_bind(r, name, &wl_output_interface, ver < 2 ? ver : 2); wl_output_add_listener(o, &out_l, NULL); }
	else if (!strcmp(iface, "wl_seat")) { seat = wl_registry_bind(r, name, &wl_seat_interface, ver < 5 ? ver : 5); wl_seat_add_listener(seat, &seat_l, NULL); }
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_l = { reg_global, reg_remove };

/* ---- windows ---- */
static void destroy_win(struct win *w) {
	if (ptr_win == w) ptr_win = NULL;
	if (kbd_win == w) kbd_win = NULL;
	menu_win_gone(w); bar_destroy(w); stats_destroy(w); nc_win_gone(w);
	free_bufs(w); free(w->shadow);
	if (w->vp) wp_viewport_destroy(w->vp);
	if (w->pop) xdg_popup_destroy(w->pop);
	if (w->tl) xdg_toplevel_destroy(w->tl);
	xdg_surface_destroy(w->xs); wl_surface_destroy(w->surf); memset(w, 0, sizeof *w);
}
static void format_app_id(const char *app, char *out, size_t cap) {
	if (!cap) return;
	if (!app || !app[0]) { snprintf(out, cap, "corona.app"); return; }
	if (!strncmp(app, "corona.", 7)) { snprintf(out, cap, "%s", app); return; }
	size_t w = (size_t)snprintf(out, cap, "corona.");
	int prev_dash = 1;
	for (size_t i = 0; app[i] && w + 1 < cap; i++) {
		unsigned char c = (unsigned char)app[i];
		if (c >= 'A' && c <= 'Z') { out[w++] = (char)(c + ('a' - 'A')); prev_dash = 0; }
		else if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') { out[w++] = (char)c; prev_dash = 0; }
		else if (!prev_dash) { out[w++] = '-'; prev_dash = 1; }
	}
	while (w > 7 && out[w - 1] == '-') w--;
	if (w <= 7 && cap > 10) snprintf(out, cap, "corona.app");
	else out[w] = '\0';
}
static void on_add(const uint8_t *b, size_t n) {
	struct cw_win_add a; if (n < sizeof a) return; memcpy(&a, b, sizeof a);
	if (n < sizeof a + a.applen + a.titlelen) return;
	char app[128] = "corona", title[256] = "";
	if (a.applen && a.applen < sizeof app) { memcpy(app, b + sizeof a, a.applen); app[a.applen] = 0; }
	if (a.titlelen && a.titlelen < sizeof title) { memcpy(title, b + sizeof a + a.applen, a.titlelen); title[a.titlelen] = 0; }
	if (find(a.id) || a.w <= 0 || a.h <= 0) return;
	struct win *par = NULL;
	if (a.kind == CW_KIND_POPUP) { par = find(a.parent); if (!par || !par->configured) { fprintf(stderr, "corona-win: popup id=%u has no usable parent %u\n", a.id, a.parent); return; } }
	struct win *w = NULL; for (int i = 0; i < MAXWIN; i++) if (!wins[i].used) { w = &wins[i]; break; }
	if (!w) return;
	memset(w, 0, sizeof *w); w->used = 1; w->tiled = 1; w->nc_buf = -1; w->born_ns = now_ns(); w->ci = cur_ci; w->id = a.id; w->kind = a.kind; w->parent = a.parent; w->px = a.px; w->py = a.py; w->sent_w = a.w; w->sent_h = a.h;
	w->minw = a.minw; w->minh = a.minh;
	snprintf(w->app, sizeof w->app, "%s", app);
	format_app_id(app, w->app_id, sizeof w->app_id);
	snprintf(w->title, sizeof w->title, "%s", title);
	double z = (a.kind == CW_KIND_POPUP && par) ? win_zoom(par) : win_zoom(w);
	w->surf = wl_compositor_create_surface(comp);
	w->vp = (vpr && (a.kind == CW_KIND_TOPLEVEL || z < 0.9999)) ? wp_viewporter_get_viewport(vpr, w->surf) : NULL;
	w->xs = xdg_wm_base_get_xdg_surface(wm, w->surf); xdg_surface_add_listener(w->xs, &xs_l, w);
	if (a.kind == CW_KIND_POPUP) {
		struct xdg_positioner *pos = xdg_wm_base_create_positioner(wm);
		int32_t pw = to_host_pt_w(par, a.w), ph = to_host_pt_w(par, a.h);
		int32_t px = z < 0.9999 ? (int32_t)lround((double)a.px / z) : a.px;
		int32_t py = z < 0.9999 ? (int32_t)lround((double)a.py / z) : a.py;
		xdg_positioner_set_size(pos, pw, ph); xdg_positioner_set_anchor_rect(pos, px, py, 1, 1);
		xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_TOP_LEFT); xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
		xdg_positioner_set_constraint_adjustment(pos, XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_NONE);   /* the guest already placed it */
		w->pop = xdg_surface_get_popup(w->xs, par->xs, pos); xdg_positioner_destroy(pos); xdg_popup_add_listener(w->pop, &pop_l, w);
		if (seat && last_serial) xdg_popup_grab(w->pop, seat, last_serial);
	} else {
		w->tl = xdg_surface_get_toplevel(w->xs); xdg_toplevel_add_listener(w->tl, &tl_l, w);
		xdg_toplevel_set_title(w->tl, title); xdg_toplevel_set_app_id(w->tl, w->app_id);
		if (a.minw > 0 || a.minh > 0) xdg_toplevel_set_min_size(w->tl, to_host_pt_w(w, a.minw), to_host_pt_w(w, a.minh));
		if (a.maxw > 0 || a.maxh > 0) xdg_toplevel_set_max_size(w->tl, to_host_pt_w(w, a.maxw), to_host_pt_w(w, a.maxh));
	}
	w->sc = a.scale_milli >= 1000 ? (int32_t)((a.scale_milli + 500) / 1000) : 1; w->fw = a.w * w->sc; w->fh = a.h * w->sc;      /* the first frame sets the real content size */
	if (w->sc > 1 && a.kind == CW_KIND_POPUP) wl_surface_set_buffer_scale(w->surf, w->sc);
	wl_surface_commit(w->surf);
	fprintf(stderr, "corona-win: %s id=%u app=%s title=\"%s\" %dx%d (app_id=%s)\n", a.kind == CW_KIND_POPUP ? "popup" : "window", a.id, app, title, a.w, a.h, w->app_id);
}
static void on_title(const uint8_t *b, size_t n) {
	struct cw_win_title t; if (n < sizeof t) return; memcpy(&t, b, sizeof t); struct win *w = find(t.id);
	if (!w || !w->tl || n < sizeof t + t.titlelen) return;
	char s[256];
	unsigned l = t.titlelen < 255 ? t.titlelen : 255; memcpy(s, b + sizeof t, l); s[l] = 0;
	snprintf(w->title, sizeof w->title, "%s", s);
	xdg_toplevel_set_title(w->tl, s); fprintf(stderr, "corona-win: title id=%u \"%s\"\n", t.id, s);
}
static void on_geom(const uint8_t *b, size_t n) {
	struct cw_win_geom g; if (n < sizeof g) return; memcpy(&g, b, sizeof g); struct win *w = find(g.id); if (!w) return;
	w->inflight = 0; w->inflight_ns = 0;
	fprintf(stderr, "corona-win: geom id=%u guest has %dx%d (wanted %dx%d)\n", g.id, g.w, g.h, w->sent_w, w->sent_h);
	/* the app took MORE than we asked for: that is its minimum. Announce it (xdg_toplevel hint); the AX API has no such attribute. */
	if (w->tl && !w->fs && !w->resizing && (g.w > w->sent_w || g.h > w->sent_h)) {
		if (g.w > w->sent_w && g.w > w->minw) w->minw = g.w;
		if (g.h > w->sent_h && g.h > w->minh) w->minh = g.h;
		xdg_toplevel_set_min_size(w->tl, to_host_pt_w(w, w->minw), to_host_pt_w(w, w->minh)); wl_surface_commit(w->surf);
		fprintf(stderr, "corona-win: id=%u learned min size %dx%d\n", g.id, w->minw, w->minh);
	}
	/* the app took LESS than we asked for (Calculator and the like): that is its maximum. With min == max the compositor floats the
	 * tile at the app's own size instead of tiling it as a mostly black rectangle. Skip when the guest display itself clamped it. */
	int sc = w->sc > 0 ? w->sc : 1;
	int hit_dw = w->nc_dw > 0 && g.w * sc >= w->nc_dw - 16;
	int hit_dh = w->nc_dh > 0 && g.h * sc >= w->nc_dh - 96;
	if (w->tl && !w->fs && !w->resizing && ((!hit_dw && g.w + 48 <= w->sent_w) || (!hit_dh && g.h + 48 <= w->sent_h))) {
		int chg = 0;
		if (!hit_dw && g.w + 48 <= w->sent_w && w->maxw != g.w) { w->maxw = g.w; chg = 1; }
		if (!hit_dh && g.h + 48 <= w->sent_h && w->maxh != g.h) { w->maxh = g.h; chg = 1; }
		if (chg && w->maxw > 0 && w->maxh > 0 && w->maxw == g.w && w->maxh == g.h) {
			int32_t hgw = to_host_pt_w(w, g.w), hgh = to_host_pt_w(w, g.h);
			xdg_toplevel_set_min_size(w->tl, hgw, hgh); xdg_toplevel_set_max_size(w->tl, hgw, hgh); wl_surface_commit(w->surf);
			fprintf(stderr, "corona-win: id=%u is fixed size %dx%d: min = max, so the compositor can float it\n", g.id, g.w, g.h);
		} else if (chg && (w->maxw > 0 || w->maxh > 0)) { xdg_toplevel_set_max_size(w->tl, to_host_pt_w(w, w->maxw), to_host_pt_w(w, w->maxh)); wl_surface_commit(w->surf); }
	}
	int32_t gw = to_guest_pt_w(w, w->pend_w), gh = to_guest_pt_w(w, w->pend_h);
	if (w->tl && w->pend_w > 0 && w->pend_h > 0 && (gw != w->sent_w || gh != w->sent_h) && (gw != g.w || gh != g.h)) {
		uint64_t t = now_ns(), wait_ns = w->resizing ? CFG_RESIZE_NS : CFG_DEBOUNCE_NS;
		if (!w->cfg_change_ns || t - w->cfg_change_ns >= wait_ns) send_configure(w, gw, gh);
		else w->cfg_due_ns = w->cfg_change_ns + wait_ns;
	}
}
static void on_frame(const uint8_t *b, size_t n) {
	uint64_t t_in = now_ns(); struct cw_win_frame f; if (n < sizeof f) return; memcpy(&f, b, sizeof f); struct win *w = find(f.id);
	if (w && w->nc_on && !w->nc_leaving) { struct cw_ack a = { f.id }; send_msg(CW_ACK, &a, sizeof a); return; }      /* a frame still on its way from before the guest switched this window to the ring: not needed. (Frames take over again once CW_NC_RECT enable=0 or CW_NC_OFF arrives.) */
	if (!w || f.w <= 0 || f.h <= 0 || f.w > 16384 || f.h > 16384 || f.nrects > 4096) return;
	if (n < sizeof f + (size_t)f.nrects * sizeof(struct cw_rect)) return;
	const struct cw_rect *rs = (const void *)(b + sizeof f); const uint8_t *px = b + sizeof f + (size_t)f.nrects * sizeof(struct cw_rect);
	size_t need = 0; for (uint32_t i = 0; i < f.nrects; i++) {
		if (rs[i].x < 0 || rs[i].y < 0 || rs[i].w <= 0 || rs[i].h <= 0 || rs[i].x + rs[i].w > f.w || rs[i].y + rs[i].h > f.h) return;   /* whole frame rejected */
		need += (size_t)rs[i].w * rs[i].h * 4;
	}
	if (n < (size_t)(px - b) + need) return;
	{ int q = f.scale >= 1 && f.scale <= 4 ? (int)f.scale : 1; if (q != w->sc) { w->sc = q; if (w->kind == CW_KIND_POPUP) wl_surface_set_buffer_scale(w->surf, q); } }
	if (!w->shadow || w->fw != f.w || w->fh != f.h || (!w->shadow)) {
		int full = f.nrects == 1 && rs[0].x == 0 && rs[0].y == 0 && rs[0].w == f.w && rs[0].h == f.h;
		if (!full) { fprintf(stderr, "corona-win: id=%u size change without a full rect, frame dropped\n", f.id); return; }
		free_bufs(w); free(w->shadow); w->shadow = calloc((size_t)f.w * f.h, 4); w->fw = f.w; w->fh = f.h;
	}
	for (uint32_t i = 0; i < f.nrects; i++) {
		for (int y = 0; y < rs[i].h; y++) memcpy(w->shadow + ((size_t)(rs[i].y + y) * w->fw + rs[i].x) * 4, px + (size_t)y * rs[i].w * 4, (size_t)rs[i].w * 4);
		px += (size_t)rs[i].w * rs[i].h * 4; owe(w, rs[i].x, rs[i].y, rs[i].x + rs[i].w, rs[i].y + rs[i].h); w->dirty = 1;
	}
	if (f.nrects) { w->nc_wait_ns = 0; if (w->nc_on || w->nc_live || w->nc_leaving) nc_detach(w); if (f.input_ns && t_in >= f.input_ns) stats_record_input(w, t_in - f.input_ns); present(w); probe_hit(w); }
	{ struct cw_ack a = { f.id }; send_msg(CW_ACK, &a, sizeof a); }      /* the guest sends the next frame of this window only after this */
	/* statistics: delivery latency (guest send time moved to our clock with the offset from the ping), and input-to-frame when the frame echoes an input timestamp */
	w->frames++; w->tot_frames++; w->bytes += n; w->tot_bytes += n;
	if (f.sent_ns && conns[cur_ci].have_off && (int64_t)t_in >= (int64_t)f.sent_ns - conns[cur_ci].off) { uint64_t l = (uint64_t)((int64_t)t_in - ((int64_t)f.sent_ns - conns[cur_ci].off)); w->lat_n++; w->lat_sum += l; if (l > w->lat_max) w->lat_max = l; }
	if (f.input_ns && t_in >= f.input_ns) { uint64_t l = t_in - f.input_ns; w->in_n++; w->in_sum += l; if (l > w->in_max) w->in_max = l; if (w->in_k < 512) w->in_s[w->in_k++] = (uint32_t)(l / 1000); }
}
static void on_fullscreen(const uint8_t *b, size_t n) {
	struct cw_fullscreen f; if (n < sizeof f) return; memcpy(&f, b, sizeof f); struct win *w = find(f.id); if (!w || !w->tl) return;
	fprintf(stderr, "corona-win: id=%u asked for full screen %s: %s\n", f.id, f.on ? "on" : "off", f.on ? "xdg_toplevel_set_fullscreen" : "unset_fullscreen");
	/* the green button of a window that is already full screen (here) asks "on" again, as the guest window never is full screen: that means off */
	if (f.on && !w->fs) xdg_toplevel_set_fullscreen(w->tl, NULL); else xdg_toplevel_unset_fullscreen(w->tl);
}
static void on_move(const uint8_t *b, size_t n) {
	struct cw_move m; if (n < sizeof m) return; memcpy(&m, b, sizeof m); struct win *w = find(m.id); if (!w || !w->tl || !seat || !btn_serial) return;
	fprintf(stderr, "corona-win: id=%u dragged by its title: xdg_toplevel_move\n", m.id); xdg_toplevel_move(w->tl, seat, btn_serial);
}
static void on_remove(const uint8_t *b, size_t n) {
	struct cw_win_remove r; if (n < sizeof r) return; memcpy(&r, b, sizeof r); struct win *w = find(r.id); if (!w) return;
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].ci == cur_ci && wins[i].kind == CW_KIND_POPUP && wins[i].parent == r.id) destroy_win(&wins[i]);   /* popups die with their parent */
	destroy_win(w); fprintf(stderr, "corona-win: removed id=%u\n", r.id);
}
static void on_focus(const uint8_t *b, size_t n) {
	struct cw_win_focus f; if (n < sizeof f) return; memcpy(&f, b, sizeof f);
	/* A Wayland client cannot take keyboard focus for itself; the compositor and the user decide. Logged only. */
	fprintf(stderr, "corona-win: guest focus id=%u %s (not forced on the host)\n", f.id, f.focused ? "gained" : "lost");
}
static void drop_all(void) {
	for (int i = MAXWIN - 1; i >= 0; i--) if (wins[i].used) destroy_win(&wins[i]);
}
static int cmp_u32(const void *a, const void *b) { uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b; return x < y ? -1 : x > y; }
static void print_stats(double secs) {
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used && (wins[i].pr_k || wins[i].pr_shows)) {
		struct win *w = &wins[i];
		if (w->pr_shows) { static uint64_t last_shows, last_back; if (w->pr_gk) { qsort(w->pr_gap, (size_t)w->pr_gk, 4, cmp_u32); fprintf(stderr, "corona-win: probe id=%u gaps between different pictures: p50 %.1f ms p95 %.1f ms longest %.1f ms (n=%d)\n", w->id, w->pr_gap[w->pr_gk / 2] / 1000.0, w->pr_gap[(w->pr_gk * 95) / 100] / 1000.0, w->pr_gap[w->pr_gk - 1] / 1000.0, w->pr_gk); w->pr_gk = 0; }
			fprintf(stderr, "corona-win: probe id=%u ring shows %.1f/s, of them with a different picture %.1f/s (Reims sent %.1f/s, given back %.1f/s)\n", w->id, w->pr_shows / secs, w->pr_changed / secs, (nc_shows - last_shows) / secs, (nc_gaveback - last_back) / secs); last_shows = nc_shows; last_back = nc_gaveback; w->pr_shows = w->pr_changed = 0; }
		w->pr_k = 0;
	}
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used) {
		struct win *w = &wins[i];
		if (w->frames) {
			fprintf(stderr, "corona-win: stats id=%u received %.1f fps, committed %.1f fps, %.0f kB/s | delivery avg %.2f ms max %.2f ms (n=%llu) | input->frame avg %.2f ms max %.2f ms (n=%llu) | drops %llu\n",
				w->id, w->frames / secs, w->commits / secs, w->bytes / 1000.0 / secs, w->lat_n ? w->lat_sum / 1e6 / w->lat_n : 0.0, w->lat_max / 1e6, (unsigned long long)w->lat_n,
				w->in_n ? w->in_sum / 1e6 / w->in_n : 0.0, w->in_max / 1e6, (unsigned long long)w->in_n, (unsigned long long)w->drops);
			if (w->in_k >= 5) { qsort(w->in_s, (size_t)w->in_k, 4, cmp_u32); fprintf(stderr, "corona-win: stats id=%u input->frame p50 %.1f ms p95 %.1f ms (n=%d)\n", w->id, w->in_s[w->in_k / 2] / 1000.0, w->in_s[(w->in_k * 95) / 100] / 1000.0, w->in_k); }
			w->in_k = 0;
			w->frames = w->bytes = w->lat_n = w->lat_sum = w->lat_max = w->in_n = w->in_sum = w->in_max = 0;
		}
		w->commits = 0;
	}
}

/* ---- clock offset from the ping ---- */
static void on_pong(const uint8_t *b, size_t n) {
	if (n < sizeof(struct cw_ping)) return;
	struct cw_ping pg; memcpy(&pg, b, sizeof pg); uint64_t t1 = now_ns(); if (t1 < pg.host_ns) return;
	int k = conns[cur_ci].ns++ % 8; uint64_t rtt = t1 - pg.host_ns; conns[cur_ci].rtts[k] = rtt; conns[cur_ci].offs[k] = (int64_t)pg.guest_ns - (int64_t)(pg.host_ns + rtt / 2);
	int m = conns[cur_ci].ns < 8 ? conns[cur_ci].ns : 8, best = 0; for (int i = 1; i < m; i++) if (conns[cur_ci].rtts[i] < conns[cur_ci].rtts[best]) best = i;   /* the quickest of the last 8 */
	conns[cur_ci].off = conns[cur_ci].offs[best]; conns[cur_ci].best_rtt = conns[cur_ci].rtts[best]; conns[cur_ci].have_off = 1;
}
/* ---- connection ---- */
static int pump_guest(void) {
	if (!conns[cur_ci].rb) conns[cur_ci].rb = malloc((size_t)128 << 20);
	uint8_t *rbuf = conns[cur_ci].rb; size_t *rlen = &conns[cur_ci].rl; const size_t cap = (size_t)128 << 20;      /* a full frame of a 5120x2880 window is 59 MB: 32 MB closed the connection on a 4K screen at scale 1.5 */
	ssize_t k = read(conn, rbuf + *rlen, cap - *rlen); if (k <= 0) return -1; *rlen += (size_t)k;
	for (;;) {
		struct cw_hdr h; if (*rlen < sizeof h) break; memcpy(&h, rbuf, sizeof h);
		if (h.len > cap - sizeof h) return -1;
		if (*rlen < sizeof h + h.len) break;
		const uint8_t *body = rbuf + sizeof h;
		switch (h.type) {
		case CW_HELLO: fprintf(stderr, "corona-win: guest hello (connection %d)\n", cur_ci); break;
		case CW_WIN_ADD: on_add(body, h.len); break;
		case CW_WIN_TITLE: on_title(body, h.len); break;
		case CW_WIN_GEOM: on_geom(body, h.len); break;
		case CW_WIN_FRAME: on_frame(body, h.len); break;
		case CW_WIN_REMOVE: on_remove(body, h.len); break;
		case CW_WIN_FOCUS: on_focus(body, h.len); break;
		case CW_PONG: on_pong(body, h.len); break;
		case CW_CLIP: on_clip(body, h.len); break;
		case CW_MENUS: on_menus(body, h.len); break;
		case CW_CAPS: on_caps(body, h.len); break;
		case CW_MENU_TREE: on_menu_tree(body, h.len); break;
		case CW_FULLSCREEN: on_fullscreen(body, h.len); break;
		case CW_MOVE: on_move(body, h.len); break;
		case CW_NC_RECT: nc_rect(body, h.len); break;
		case CW_HANDOFF_CAPS: on_handoff_caps(body, h.len); break;
		case CW_LAUNCH_STATUS: on_launch_status(body, h.len); break;
		case CW_APP_CATALOG: on_app_catalog(body, h.len); break;
		default: break;
		}
		memmove(rbuf, rbuf + sizeof h + h.len, *rlen - sizeof h - h.len); *rlen -= sizeof h + h.len;
	}
	return 0;
}
static void drop_conn(int ci) {
	for (int i = MAXWIN - 1; i >= 0; i--) if (wins[i].used && wins[i].ci == ci) destroy_win(&wins[i]);
	fprintf(stderr, "corona-win: guest connection %d gone (%zu bytes of a partial message dropped)\n", ci, conns[ci].rl);
	close(conns[ci].fd); conns[ci].fd = -1; conns[ci].rl = 0; conns[ci].caps = 0; conns[ci].handoff_ver = 0; conns[ci].handoff_caps = 0;
	ctl_on_conn_drop(ci);
}
static void on_sig(int s) { (void)s; quitting = 1; }

int main(int argc, char **argv) {
	int port = 7077;
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--stats")) stats_on = 1;
		else if (argv[i][0] >= '0' && argv[i][0] <= '9') port = atoi(argv[i]);
	}
	if (getenv("CORONA_STATS") && !strcmp(getenv("CORONA_STATS"), "1")) stats_on = 1;
	const char *f = getenv("CORONA_FIT"); fit_scale = f && !strcmp(f, "scale");
	{ const char *gz = getenv("CORONA_GUEST_ZOOM"); if (gz && *gz) { double z = atof(gz); if (z >= 0.3 && z < 0.9999) { guest_zoom = z; fprintf(stderr, "corona-win: guest zoom %.4f (host upscale %.3fx)\n", guest_zoom, 1.0 / guest_zoom); } } }
	{ const char *gd = getenv("CORONA_GUEST_DISP"); if (gd && *gd) { int dw = 0, dh = 0; if (sscanf(gd, "%dx%d", &dw, &dh) == 2 && dw > 0 && dh > 0) { guest_disp_w = dw; guest_disp_h = dh; fprintf(stderr, "corona-win: guest display %dx%d pt (1:1 sizing when window fits)\n", guest_disp_w, guest_disp_h); } } }
	{ const char *ssd = getenv("CORONA_WM_SSD"); if (ssd && !strcmp(ssd, "1")) { wm_ssd = 1; fprintf(stderr, "corona-win: WM server-side decorations enabled (CORONA_WM_SSD=1)\n"); } }
	signal(SIGINT, on_sig); signal(SIGTERM, on_sig); signal(SIGPIPE, SIG_IGN);
	dpy = wl_display_connect(NULL); if (!dpy) { fprintf(stderr, "corona-win: no Wayland display\n"); return 1; }
	struct wl_registry *reg = wl_display_get_registry(dpy); wl_registry_add_listener(reg, &reg_l, NULL); wl_display_roundtrip(dpy); wl_display_roundtrip(dpy);
	{ const char *bm = getenv("CORONA_BAR"); if (bm && !strcmp(bm, "off")) bar_mode = BAR_OFF; else if (bm && !strcmp(bm, "always")) bar_mode = BAR_ALWAYS; if (!subc) bar_mode = BAR_OFF; }
	clip_on = getenv("CORONA_CLIPBOARD") && !strcmp(getenv("CORONA_CLIPBOARD"), "1");
	if (clip_on && ddm && seat) { ddev = wl_data_device_manager_get_data_device(ddm, seat); wl_data_device_add_listener(ddev, &dd_l, NULL); fprintf(stderr, "corona-win: clipboard sharing is ON (text only, contents are never logged)\n"); }
	else if (clip_on) { fprintf(stderr, "corona-win: clipboard asked for, but the compositor has no data device\n"); clip_on = 0; }
	if (!comp || !shm || !wm) { fprintf(stderr, "corona-win: compositor lacks wl_compositor/wl_shm/xdg_wm_base\n"); return 1; }
	fprintf(stderr, "corona-win: viewporter %s, fit=%s, seat %s\n", vpr ? "yes" : "NO", fit_scale ? "scale" : "clip", seat ? "yes" : "NO (no input)");
	probe_on = getenv("CORONA_PROBE") && !strcmp(getenv("CORONA_PROBE"), "1"); nc_init(); bar_init(); ctl_init(); hypr_init();
	if (stats_on) { if (!subc) { fprintf(stderr, "corona-win: stats overlay needs wl_subcompositor: off\n"); stats_on = 0; } else fprintf(stderr, "corona-win: stats overlay ON\n"); }
	int ls = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0), one = 1; setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in sa = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	if (bind(ls, (void *)&sa, sizeof sa) < 0 || listen(ls, 1) < 0) { perror("corona-win: listen"); hypr_fini(); ctl_fini(); return 1; }
	fprintf(stderr, "corona-win: listening on 127.0.0.1:%d\n", port);
	for (int i = 0; i < NCONN; i++) conns[i].fd = -1;
	uint64_t last_stats = now_ns(), last_ping = 0;
	while (!quitting) {
		wl_display_flush(dpy);
		struct pollfd p[7 + NCONN + MAXCTL];
		p[0] = (struct pollfd){ wl_display_get_fd(dpy), POLLIN, 0 };
		p[1] = (struct pollfd){ ls, POLLIN, 0 };
		for (int i = 0; i < NCONN; i++) p[2 + i] = (struct pollfd){ conns[i].fd, POLLIN, 0 };    /* fd -1 is ignored by poll */
		p[2 + NCONN] = (struct pollfd){ nc_fd, POLLIN, 0 };
		p[3 + NCONN] = (struct pollfd){ theme_ifd, POLLIN, 0 };
		p[4 + NCONN] = (struct pollfd){ nc_evfd, POLLIN, 0 };
		p[5 + NCONN] = (struct pollfd){ ctl_ls, POLLIN, 0 };
		p[6 + NCONN] = (struct pollfd){ hypr_ev_fd, POLLIN, 0 };
		for (int i = 0; i < MAXCTL; i++) p[7 + NCONN + i] = (struct pollfd){ ctl_clis[i].fd, POLLIN, 0 };
		while (wl_display_prepare_read(dpy) != 0) wl_display_dispatch_pending(dpy);
		wl_display_flush(dpy);
		int ncp = nc_pending();
		int tmo = ncp == 2 ? 2 : (cfg_pending() || map_pending()) ? 20 : (bar_pending() || menu_pending() || ctl_pending()) ? 25 : ncp ? 50 : stats_pending() ? 250 : 500;
		int r = poll(p, 7 + NCONN + MAXCTL, tmo);
		if (r > 0 && (p[0].revents & POLLIN)) wl_display_read_events(dpy); else wl_display_cancel_read(dpy);
		wl_display_dispatch_pending(dpy);
		if (nc_evfd >= 0 && r > 0 && (p[4 + NCONN].revents & POLLIN)) nc_evfd_drain();
		flush_motion(); cfg_tick(); map_tick(); nc_tick(); if (nc_fd >= 0 && r > 0 && (p[2 + NCONN].revents & (POLLIN | POLLHUP))) nc_read();
		bar_tick(); menu_tick(); stats_tick(); ctl_tick();
		if (theme_ifd >= 0 && r > 0 && (p[3 + NCONN].revents & POLLIN)) bar_theme_event();
		if (ctl_ls >= 0 && r > 0 && (p[5 + NCONN].revents & POLLIN)) ctl_accept();
		if (hypr_ev_fd >= 0 && r > 0 && (p[6 + NCONN].revents & (POLLIN | POLLHUP | POLLERR))) hypr_event();
		for (int i = 0; i < MAXCTL; i++) if (ctl_clis[i].fd >= 0 && r > 0 && (p[7 + NCONN + i].revents & (POLLIN | POLLHUP | POLLERR))) ctl_read_cli(&ctl_clis[i]);
		for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].dirty) present(&wins[i]);   /* retry frames that found no free buffer */
		if (r > 0 && (p[1].revents & POLLIN)) {
			int c = accept4(ls, NULL, NULL, SOCK_CLOEXEC), slot = -1; for (int i = 0; i < NCONN; i++) if (conns[i].fd < 0) { slot = i; break; }
			if (c >= 0 && slot < 0) { fprintf(stderr, "corona-win: too many guests, refused\n"); close(c); }
			else if (c >= 0) { int one2 = 1; setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one2, sizeof one2); conns[slot].fd = c; conns[slot].rl = 0; conns[slot].caps = 0; conns[slot].handoff_ver = 0; conns[slot].handoff_caps = 0; fprintf(stderr, "corona-win: guest connected (connection %d)\n", slot); }
		}
		for (int i = 0; i < NCONN; i++) if (conns[i].fd >= 0 && r > 0 && (p[2 + i].revents & (POLLIN | POLLHUP | POLLERR))) {
			cur_ci = i; if (pump_guest() < 0) drop_conn(i);
		}
		wl_display_flush(dpy); if (nc_fd >= 0) nc_ready();
		uint64_t t = now_ns();
		if (t - last_ping >= 1000000000ull) { last_ping = t; for (int i = 0; i < NCONN; i++) if (conns[i].fd >= 0) { cur_ci = i; struct cw_ping pg = { t, 0 }; send_msg(CW_PING, &pg, sizeof pg); } }
		if (t - last_stats >= 2000000000ull) { for (int i = 0; i < NCONN; i++) if (conns[i].fd >= 0 && conns[i].have_off) fprintf(stderr, "corona-win: clock connection %d: guest - host = %.3f s, best round trip %.2f ms\n", i, conns[i].off / 1e9, conns[i].best_rtt / 1e6);
			print_stats((t - last_stats) / 1e9); last_stats = t; }
	}
	if (cshape_dev) { wp_cursor_shape_device_v1_destroy(cshape_dev); cshape_dev = NULL; }
	if (cshape_mgr) { wp_cursor_shape_manager_v1_destroy(cshape_mgr); cshape_mgr = NULL; }
	if (cur_surf) { wl_surface_destroy(cur_surf); cur_surf = NULL; }
	if (cur_theme) { wl_cursor_theme_destroy(cur_theme); cur_theme = NULL; cur_default = NULL; }
	hypr_fini(); ctl_fini(); nc_stats(); drop_all(); wl_display_roundtrip(dpy); return 0;
}
