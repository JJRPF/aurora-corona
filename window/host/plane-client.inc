/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* plane-client.inc: the host side of the no-copy route (GH-11), included by corona-win.c. Off unless CORONA_NOCOPY_SOCK names
 * the socket of a Reims started with REIMS_VGPU_WINDOW_EXPORT=<that path>.
 *
 * Reims' window sends the whole guest screen as a few shared dma-bufs (a ring of 3, protocol in ../nocopy/plane-proto.h). The guest
 * agent says where each macOS window sits on that screen (CW_NC_RECT, in screen pixels). A window with such a rectangle shows
 * that part of the newest buffer: wl_surface buffer = the dma-buf, wp_viewport source = the rectangle, destination = the tile,
 * explicit sync (acquire point from Reims, release point from this window's own timeline). No pixel is copied. Every buffer shown
 * goes to every such window, so all of them hold the same newest one and the ring never runs out of buffers; a buffer goes
 * back to Reims once each window that took it has put another buffer (or its shared-memory frame) in its place.
 * A window the agent sends frames for (CW_WIN_FRAME) goes back to the shared-memory route at once, and a rectangle that cannot
 * be used (no Reims connected, screen and buffer of different size) is answered with CW_NC_OFF, after which the agent sends frames. */
#include <dirent.h>
#include <sys/eventfd.h>
#include <sys/sysmacros.h>
#include <xf86drm.h>
#include "linux-dmabuf-client-protocol.h"
#include "syncobj-client-protocol.h"
#include "../nocopy/plane-proto.h"
#define NCB 64     /* slots a peer buffer id maps to (id % NCB): Reims numbers its ring slots on, a ring made again (another size) gets new ids */
static struct zwp_linux_dmabuf_v1 *dmabuf; static struct wp_linux_drm_syncobj_manager_v1 *smgr;
static const char *nc_path; static int nc_fd = -1, nc_on_env, drmfd = -1, nc_have_tl, nc_evfd = -1, nc_use_evfd; static uint64_t nc_last_try;
static unsigned dev_major, dev_minor; static struct zwp_linux_dmabuf_feedback_v1 *fback;
static uint32_t xr24_n; static uint64_t xr24_mod[16];
static struct { uint32_t fmt, pad; uint64_t mod; } *ftable; static size_t nftable;
static uint32_t wrel_h[MAXWIN], bufrel_h[NCB]; static uint64_t wnext[MAXWIN]; static struct wp_linux_drm_syncobj_timeline_v1 *rel_tl[MAXWIN], *acq_tl;
static struct wl_buffer *nbuf[NCB], *nc_dmg_buf; static struct { uint32_t w, h; } nbsz[NCB];
struct npend { int active, buf, n; uint64_t release_point, t, t_replaced; int idx[MAXWIN]; uint64_t point[MAXWIN]; } npend[16];
static uint64_t nc_shows, nc_gaveback, nc_forced, nc_detaches, nc_recoveries, nc_detach_ns;
static uint64_t nc_stat_t, nc_stat_shows, nc_stat_back, nc_stat_forced;
static int nc_last_buf = -1;
#define NC_DETACH_GRACE_NS 700000000ull     /* transient PL_DETACH (ring-full or Off::Late) recovers in 16-500 ms once buffers are returned; only fall back to frames if Reims stays detached past this */
static volatile uint8_t *pmap[NCB]; static uint32_t pstride[NCB];       /* probe only: the buffers read by the CPU, to tell whether the picture changed */
static uint64_t nc_crop_hash(struct win *w) {      /* every 3rd row of the window's crop; a change of a few text lines is hit */
	uint64_t h = 1469598103934665603ull; if (!pmap[w->nc_buf]) return 0;
	for (int y = w->nc_sy; y < w->nc_sy + w->nc_sh; y += 3) { const volatile uint64_t *r = (const volatile uint64_t *)(pmap[w->nc_buf] + (size_t)y * pstride[w->nc_buf] + (size_t)w->nc_sx * 4);
		for (int x = 0; x < w->nc_sw / 2; x++) h = (h ^ r[x]) * 1099511628211ull; }
	return h;
}
static void fb_nop(void) {}
static void fb_table(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, int fd, uint32_t size) { (void)d; (void)f; ftable = mmap(0, size, PROT_READ, MAP_PRIVATE, fd, 0); nftable = size / 16; close(fd); }
static void fb_main(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) { (void)d; (void)f; dev_t dev; memcpy(&dev, a->data, sizeof dev); dev_major = major(dev); dev_minor = minor(dev); }
static void fb_tformats(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) { (void)d; (void)f; uint16_t *p;
	wl_array_for_each(p, a) if (*p < nftable && ftable[*p].fmt == 0x34325258 && xr24_n < 16) { int dup = 0; for (uint32_t i = 0; i < xr24_n; i++) dup |= xr24_mod[i] == ftable[*p].mod; if (!dup) xr24_mod[xr24_n++] = ftable[*p].mod; } }
static const struct zwp_linux_dmabuf_feedback_v1_listener fb_l = { (void *)fb_nop, fb_table, fb_main, (void *)fb_nop, (void *)fb_nop, fb_tformats, (void *)fb_nop };

static int nc_init(void) {
	nc_path = getenv("CORONA_NOCOPY_SOCK"); if (!nc_path || !*nc_path) return 0;
	if (!dmabuf || !smgr || !vpr) { fprintf(stderr, "corona-win: no-copy route needs zwp_linux_dmabuf_v1, wp_linux_drm_syncobj_manager_v1 and wp_viewporter: off\n"); return 0; }
	fback = zwp_linux_dmabuf_v1_get_default_feedback(dmabuf); zwp_linux_dmabuf_feedback_v1_add_listener(fback, &fb_l, NULL); wl_display_roundtrip(dpy);
	char dirp[320]; snprintf(dirp, sizeof dirp, "/sys/dev/char/%u:%u/device/drm", dev_major, dev_minor); DIR *dd = opendir(dirp); struct dirent *de;
	while (dd && (de = readdir(dd))) if (!strncmp(de->d_name, "renderD", 7)) { char np[300]; snprintf(np, sizeof np, "/dev/dri/%s", de->d_name); drmfd = open(np, O_RDWR | O_CLOEXEC); break; }
	if (dd) closedir(dd);
	if (drmfd < 0) { fprintf(stderr, "corona-win: no render node for the compositor's device: no-copy route off\n"); return 0; }
	for (int i = 0; i < MAXWIN; i++) { int fd; if (drmSyncobjCreate(drmfd, 0, &wrel_h[i]) || drmSyncobjHandleToFD(drmfd, wrel_h[i], &fd)) return 0; rel_tl[i] = wp_linux_drm_syncobj_manager_v1_import_timeline(smgr, fd); close(fd); }
	nc_evfd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	if (nc_evfd >= 0) {
		uint32_t th = 0;
		if (drmSyncobjCreate(drmfd, DRM_SYNCOBJ_CREATE_SIGNALED, &th) == 0) {
			struct drm_syncobj_eventfd ev = { .handle = th, .flags = 0, .point = 0, .fd = nc_evfd, .pad = 0 };
			if (drmIoctl(drmfd, DRM_IOCTL_SYNCOBJ_EVENTFD, &ev) == 0) {
				uint64_t v; while (read(nc_evfd, &v, sizeof v) == (ssize_t)sizeof v) { }
				nc_use_evfd = 1;
			} else {
				close(nc_evfd); nc_evfd = -1;
			}
			drmSyncobjDestroy(drmfd, th);
		} else {
			close(nc_evfd); nc_evfd = -1;
		}
	}
	fprintf(stderr, "corona-win: no-copy route on, socket %s, compositor device %u:%u, %u XR24 modifiers, release=%s\n", nc_path, dev_major, dev_minor, xr24_n, nc_use_evfd ? "eventfd" : "poll");
	nc_on_env = 1; return 1;
}
/* Hyprland 0.57.2 CWLSurface::computeDamage() intersects buffer damage with viewport.source without subtracting
 * viewport.source.pos(), leaving top (sy>0) or left (sx>0) strips undamaged until cursor crossover. A synced 1x1
 * transparent subsurface with destination=(dest_w, dest_h) and NO viewport source (hasSource == false) commits
 * atomically with w->surf and emits full-tile damage starting at (tile_x, tile_y). */
static int nc_dmg_ensure(struct win *w) {
	if (!subc || !vpr || !shm || !w->surf || w->kind != CW_KIND_TOPLEVEL) return 0;
	if (!nc_dmg_buf) {
		int fd = memfd_create("corona-nc-dmg", MFD_CLOEXEC);
		if (fd < 0 || ftruncate(fd, 4) < 0) { if (fd >= 0) close(fd); return 0; }
		struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, 4);
		nc_dmg_buf = wl_shm_pool_create_buffer(pool, 0, 1, 1, 4, WL_SHM_FORMAT_ARGB8888);
		wl_shm_pool_destroy(pool); close(fd);
		if (!nc_dmg_buf) return 0;
	}
	if (!w->nc_dmg_s) {
		w->nc_dmg_s = wl_compositor_create_surface(comp);
		w->nc_dmg_sub = wl_subcompositor_get_subsurface(subc, w->nc_dmg_s, w->surf);
		wl_subsurface_set_sync(w->nc_dmg_sub);
		wl_subsurface_set_position(w->nc_dmg_sub, 0, 0);
		wl_subsurface_place_above(w->nc_dmg_sub, w->surf);
		struct wl_region *empty = wl_compositor_create_region(comp);
		wl_surface_set_input_region(w->nc_dmg_s, empty);
		wl_surface_set_opaque_region(w->nc_dmg_s, empty);
		wl_region_destroy(empty);
		w->nc_dmg_vp = wp_viewporter_get_viewport(vpr, w->nc_dmg_s);
		w->nc_dmg_att = 0;
	}
	return w->nc_dmg_s && w->nc_dmg_vp;
}
static void nc_dmg_hide(struct win *w) {
	if (!w->nc_dmg_s || !w->nc_dmg_att) return;
	wl_surface_attach(w->nc_dmg_s, NULL, 0, 0);
	wl_surface_commit(w->nc_dmg_s);
	w->nc_dmg_att = 0;
}
static void nc_dmg_destroy(struct win *w) {
	if (w->nc_dmg_vp) { wp_viewport_destroy(w->nc_dmg_vp); w->nc_dmg_vp = NULL; }
	if (w->nc_dmg_sub) { wl_subsurface_destroy(w->nc_dmg_sub); w->nc_dmg_sub = NULL; }
	if (w->nc_dmg_s) { wl_surface_destroy(w->nc_dmg_s); w->nc_dmg_s = NULL; }
	w->nc_dmg_att = 0;
}
static void nc_dmg_sync(struct win *w) {
	if (w->nc_live && (w->nc_sx > 0 || w->nc_sy > 0) && w->nc_dst_w > 0 && w->nc_dst_h > 0) {
		if (!nc_dmg_ensure(w)) return;
		wl_surface_attach(w->nc_dmg_s, nc_dmg_buf, 0, 0);
		w->nc_dmg_att = 1;
		wp_viewport_set_destination(w->nc_dmg_vp, w->nc_dst_w, w->nc_dst_h);
		wl_surface_damage(w->nc_dmg_s, 0, 0, w->nc_dst_w, w->nc_dst_h);
		wl_surface_commit(w->nc_dmg_s);
	} else {
		nc_dmg_hide(w);
	}
}
static void nc_send(const void *m, size_t n) { if (nc_fd >= 0) send(nc_fd, m, n, MSG_DONTWAIT | MSG_NOSIGNAL); }
/* back to shared-memory frames: the compositor refuses a buffer without sync points on a surface that has a sync object, so the object goes first */
static void nc_detach(struct win *w) { nc_dmg_hide(w); w->nc_on = w->nc_live = w->nc_leaving = 0; w->nc_buf = -1; w->nc_pt = 0; w->nc_wait_ns = 0; if (w->nc_ss) { wp_linux_drm_syncobj_surface_v1_destroy(w->nc_ss); w->nc_ss = NULL; } }
static void nc_leave(struct win *w) { nc_detach(w); w->dirty = w->shadow != NULL; w->dx0 = w->dy0 = 0; w->dx1 = w->fw; w->dy1 = w->fh; }
static void nc_tell_off(struct win *w, uint32_t why) { use(w); struct cw_nc_off o = { w->id, why }; send_msg(CW_NC_OFF, &o, sizeof o); }
static void nc_give_back(int buf, uint64_t pt) { drmSyncobjTimelineSignal(drmfd, &bufrel_h[buf], &pt, 1); nc_gaveback++; }
static int nc_buf_dims(int buf, int *bw, int *bh) { if (buf < 0 || buf >= NCB || !nbuf[buf] || !nbsz[buf].w || !nbsz[buf].h) return 0; *bw = (int)nbsz[buf].w; *bh = (int)nbsz[buf].h; return 1; }
/* a buffer a window still shows is the compositor's until a newer commit replaces it: a still picture holds it for as long as it stays still */
static int nc_shown_now(const struct npend *p) {
	for (int k = 0; k < p->n; k++) {
		struct win *w = &wins[p->idx[k]];
		if (w->used && w->nc_on && w->nc_live && w->nc_buf == p->buf && w->nc_pt == p->point[k]) return 1;
	}
	return 0;
}
static void nc_ready(void) {        /* give buffers back whose windows have all let go */
	uint64_t t = now_ns();
	for (int i = 0; i < 16; i++) { struct npend *p = &npend[i]; if (!p->active) continue; int all = 1;
		for (int k = 0; k < p->n; k++) { uint64_t v = 0; if (drmSyncobjQuery(drmfd, &wrel_h[p->idx[k]], &v, 1) || v < p->point[k]) { all = 0; break; } }
		if (!all) {
			if (nc_shown_now(p)) {
				p->t_replaced = 0;
			} else {
				if (!p->t_replaced) p->t_replaced = t;
				else if (t - p->t_replaced > 2000000000ull) { all = 1; nc_forced++; fprintf(stderr, "corona-win: no-copy: a buffer was not released in 2 s, given back\n"); }   /* never keep Reims waiting for a window that is gone or stuck */
			}
		}
		if (all) { nc_give_back(p->buf, p->release_point); p->active = 0; } }
}
static void nc_evfd_drain(void) {
	if (nc_evfd < 0) return;
	uint64_t v;
	while (read(nc_evfd, &v, sizeof v) == (ssize_t)sizeof v) { }
	nc_ready();
}
/* 2 = urgent (2 ms poll: recently committed, replaced, or recovering from detach), 1 = idle still buffer (50 ms poll), 0 = none */
static int nc_pending(void) {
	if (nc_detach_ns) return nc_use_evfd ? 1 : 2;
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].nc_wait_ns) return 1;
	if (nc_use_evfd) return 0;   /* eventfd wakes poll() immediately on syncobj release; 500 ms idle loop handles 2 s safety net */
	uint64_t t = now_ns(); int mode = 0;
	for (int i = 0; i < 16; i++) {
		struct npend *p = &npend[i]; if (!p->active) continue;
		if (p->t_replaced || !nc_shown_now(p) || (t >= p->t && t - p->t < 200000000ull)) return 2;
		mode = 1;
	}
	return mode;
}
static void nc_drop(const char *why) {
	if (nc_fd < 0) return;
	fprintf(stderr, "corona-win: no-copy: Reims gone: %s\n", why); close(nc_fd); nc_fd = -1; nc_have_tl = 0; nc_detach_ns = 0; nc_last_buf = -1; memset(npend, 0, sizeof npend);
	if (nc_evfd >= 0) { uint64_t v; while (read(nc_evfd, &v, sizeof v) == (ssize_t)sizeof v) { } }
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].nc_on) { nc_tell_off(&wins[i], 1); nc_leave(&wins[i]); }
	for (int i = 0; i < NCB; i++) { if (nbuf[i]) { wl_buffer_destroy(nbuf[i]); nbuf[i] = 0; } nbsz[i].w = nbsz[i].h = 0; pmap[i] = 0; pstride[i] = 0; }
	if (acq_tl) { wp_linux_drm_syncobj_timeline_v1_destroy(acq_tl); acq_tl = 0; }
	wl_display_flush(dpy);
}
/* what part of the screen buffer does this window show: the rectangle, cut to the tile (clip) or whole (scale) */
static int nc_source(struct win *w, int buf, int *sx, int *sy, int *sw, int *sh) {
	if (buf < 0 || buf >= NCB || !nbuf[buf] || !nbsz[buf].w || !nbsz[buf].h || w->nc_dw <= 0 || w->nc_dh <= 0) return 0;
	int q = w->sc > 0 ? w->sc : 1;
	int rx = w->nc_x < 0 ? 0 : w->nc_x, ry = w->nc_y < 0 ? 0 : w->nc_y;
	if (rx >= w->nc_dw || ry >= w->nc_dh) return 0;
	int aw = w->nc_w, ah = w->nc_h;
	if (rx + aw > w->nc_dw) aw = w->nc_dw - rx;
	if (ry + ah > w->nc_dh) ah = w->nc_dh - ry;
	if (aw <= 0 || ah <= 0) return 0;
	int tw = w->pend_w > 0 ? w->pend_w : to_host_pt_w(w, (aw + q - 1) / q);
	int th = w->pend_h > 0 ? w->pend_h : to_host_pt_w(w, (ah + q - 1) / q);
	int gtw = to_guest_pt_w(w, tw), gth = to_guest_pt_w(w, th);
	int cw = fit_scale ? aw : (gtw * q < aw ? gtw * q : aw);
	int ch = fit_scale ? ah : (gth * q < ah ? gth * q : ah);
	if (!fit_scale) { if (cw >= q) cw = (cw / q) * q; if (ch >= q) ch = (ch / q) * q; }
	if (cw <= 0 || ch <= 0) return 0;
	/* the rectangle is in the guest screen's pixels; the ring may be another size (Reims scales the screen to its window: a 4K screen at scale 1.5), so the same part, in the ring's pixels */
	int bw = (int)nbsz[buf].w, bh = (int)nbsz[buf].h;
	int x0 = (int)(((int64_t)rx * bw + w->nc_dw / 2) / w->nc_dw), y0 = (int)(((int64_t)ry * bh + w->nc_dh / 2) / w->nc_dh);
	int x1 = (int)(((int64_t)(rx + cw) * bw + w->nc_dw / 2) / w->nc_dw), y1 = (int)(((int64_t)(ry + ch) * bh + w->nc_dh / 2) / w->nc_dh);
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > bw) x1 = bw;
	if (y1 > bh) y1 = bh;
	if (x1 <= x0 || y1 <= y0) return 0;
	*sx = x0; *sy = y0; *sw = x1 - x0; *sh = y1 - y0; w->nc_gw = cw; w->nc_gh = ch; return 1;
}
static int nc_attach(struct win *w, int buf, uint64_t acq, uint64_t *pt) {
	int sx, sy, sw, sh; if (!w->configured || !w->vp || !nbuf[buf] || !nc_source(w, buf, &sx, &sy, &sw, &sh)) return 0;
	if (!w->nc_ss) w->nc_ss = wp_linux_drm_syncobj_manager_v1_get_surface(smgr, w->surf);
	int idx = (int)(w - wins); *pt = ++wnext[idx]; w->nc_buf = buf; w->nc_pt = *pt; w->nc_wait_ns = 0; w->map_due_ns = 0; w->map_placeholder = 0; w->nc_live = 1; w->nc_sx = sx; w->nc_sy = sy; w->nc_sw = sw; w->nc_sh = sh; fit(w);
	wl_surface_attach(w->surf, nbuf[buf], 0, 0); wl_surface_damage_buffer(w->surf, sx, sy, sw, sh);
	wp_linux_drm_syncobj_surface_v1_set_acquire_point(w->nc_ss, acq_tl, acq >> 32, (uint32_t)acq);
	wp_linux_drm_syncobj_surface_v1_set_release_point(w->nc_ss, rel_tl[idx], *pt >> 32, (uint32_t)*pt);
	nc_dmg_sync(w);
	wl_surface_commit(w->surf); w->dirty = 0; w->commits++; stats_on_commit(w, now_ns(), 1);
	if (nc_use_evfd && nc_evfd >= 0) {
		struct drm_syncobj_eventfd ev = { .handle = wrel_h[idx], .flags = 0, .point = *pt, .fd = nc_evfd, .pad = 0 };
		if (drmIoctl(drmfd, DRM_IOCTL_SYNCOBJ_EVENTFD, &ev) != 0) {
			fprintf(stderr, "corona-win: no-copy: syncobj eventfd failed (%s), falling back to polling\n", strerror(errno));
			nc_use_evfd = 0; close(nc_evfd); nc_evfd = -1;
		}
	}
	return 1;
}
static void nc_show(const struct pl_show *s) {
	uint32_t id = s->id % NCB;
	nc_last_buf = (int)id;
	if (nc_detach_ns) {
		nc_recoveries++;
		fprintf(stderr, "corona-win: no-copy: Reims plane recovered after %.1f ms\n", (now_ns() - nc_detach_ns) / 1e6);
		nc_detach_ns = 0;
	}
	/* If Reims reused a buffer id that still has a stale pending slot, clear the stale slot cleanly. */
	for (int i = 0; i < 16; i++) if (npend[i].active && npend[i].buf == (int)id) npend[i].active = 0;
	struct npend *pp = 0; for (int i = 0; i < 16; i++) if (!npend[i].active) { pp = &npend[i]; break; }
	if (!pp) { nc_give_back((int)id, s->release_point); return; }          /* too many outstanding: give it back, never hold Reims */
	memset(pp, 0, sizeof *pp); pp->buf = (int)id; pp->release_point = s->release_point; pp->t = now_ns();
	for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].nc_on && !wins[i].nc_leaving && wins[i].kind == CW_KIND_TOPLEVEL) {
		uint64_t pt;
		if (nc_attach(&wins[i], (int)id, s->acquire_point, &pt)) { wins[i].nc_wd = 0; pp->idx[pp->n] = i; pp->point[pp->n++] = pt; }
	}
	if (!pp->n) { nc_give_back((int)id, s->release_point); return; }
	pp->active = 1; nc_shows++;
	/* Commit and return already-released buffers to Reims before CORONA_PROBE reads uncached dma-buf memory. */
	wl_display_flush(dpy); nc_ready();
	if (probe_on) {
		for (int k = 0; k < pp->n; k++) {
			struct win *w = &wins[pp->idx[k]];
			uint64_t hh = nc_crop_hash(w); w->pr_shows++;
			if (hh != w->pr_hash) {
				w->pr_hash = hh; w->pr_changed++;
				uint64_t tn = now_ns();
				stats_on_probe_change(w, tn);
				if (w->pr_lastchg && w->pr_gk < 512) { uint64_t g = (tn - w->pr_lastchg) / 1000; w->pr_gap[w->pr_gk++] = g > 0xffffffffu ? 0xffffffffu : (uint32_t)g; }
				w->pr_lastchg = tn; probe_hit(w);
			}
		}
		nc_ready();
	}
}
static void nc_message(char *m, ssize_t n, int *fds, int nfds) {
	uint32_t tag; if (n < 4) goto out; memcpy(&tag, m, 4);
	if (tag == PL_TIMELINE && nfds == 1) { if (acq_tl) wp_linux_drm_syncobj_timeline_v1_destroy(acq_tl); acq_tl = wp_linux_drm_syncobj_manager_v1_import_timeline(smgr, fds[0]); nc_have_tl = 1; }
	else if (tag == PL_BUFFER && nfds == 2 && n >= (ssize_t)sizeof(struct pl_buffer)) {
		struct pl_buffer b; memcpy(&b, m, sizeof b); b.id %= NCB;
		struct zwp_linux_buffer_params_v1 *p = zwp_linux_dmabuf_v1_create_params(dmabuf);
		uint32_t np = b.planes && b.planes <= 4 ? b.planes : 1;
		for (uint32_t k = 0; k < np; k++)
			zwp_linux_buffer_params_v1_add(p, fds[0], k, b.parts[k * 2], b.parts[k * 2 + 1], b.modifier >> 32, (uint32_t)b.modifier);
		if (nbuf[b.id]) wl_buffer_destroy(nbuf[b.id]);
		nbuf[b.id] = zwp_linux_buffer_params_v1_create_immed(p, b.width, b.height, b.fourcc, 0); zwp_linux_buffer_params_v1_destroy(p);
		nbsz[b.id].w = b.width; nbsz[b.id].h = b.height; nc_last_buf = (int)b.id; drmSyncobjFDToHandle(drmfd, fds[1], &bufrel_h[b.id]);
		if (probe_on && b.modifier == 0) { void *mp = mmap(0, (size_t)b.parts[1] * b.height + b.parts[0], PROT_READ, MAP_SHARED, fds[0], 0); pmap[b.id] = mp == MAP_FAILED ? 0 : (volatile uint8_t *)mp + b.parts[0]; pstride[b.id] = b.parts[1]; }
		else { pmap[b.id] = 0; pstride[b.id] = 0; }
		fprintf(stderr, "corona-win: no-copy: buffer %u %ux%u modifier 0x%llx planes %u\n", b.id, b.width, b.height, (unsigned long long)b.modifier, np);
	} else if (tag == PL_SHOW && n >= (ssize_t)sizeof(struct pl_show) && nc_have_tl) {
		struct pl_show s; memcpy(&s, m, sizeof s); nc_show(&s);
	} else if (tag == PL_DETACH) {
		/* Return all pending ring buffers immediately so Reims never escalates to unmap/Off::Forced, and allow a brief grace window for automatic recovery before telling the guest to restart ScreenCaptureKit. */
		nc_ready();
		for (int i = 0; i < 16; i++) if (npend[i].active) { nc_give_back(npend[i].buf, npend[i].release_point); npend[i].active = 0; }
		int any = 0; for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].nc_on && !wins[i].nc_leaving) any = 1;
		if (any && !nc_detach_ns) { nc_detach_ns = now_ns(); nc_detaches++; }
	} else if (tag == PL_FORGET && n >= (ssize_t)sizeof(struct pl_forget)) {
		struct pl_forget f; memcpy(&f, m, sizeof f); f.id %= NCB;
		if (nbuf[f.id]) { wl_buffer_destroy(nbuf[f.id]); nbuf[f.id] = 0; nbsz[f.id].w = nbsz[f.id].h = 0; }
		pmap[f.id] = 0; pstride[f.id] = 0;
		if (nc_last_buf == (int)f.id) nc_last_buf = -1;
		for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].nc_buf == (int)f.id) wins[i].nc_buf = -1;
	}
out:
	for (int i = 0; i < nfds; i++) close(fds[i]);
}
static void nc_read(void) {
	struct pl_show pending_show; int have_show = 0;
	for (;;) { char m[256]; char cb[CMSG_SPACE(sizeof(int) * 4)]; struct iovec iov = { m, sizeof m }; struct msghdr mh = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = cb, .msg_controllen = sizeof cb };
		ssize_t n = recvmsg(nc_fd, &mh, MSG_DONTWAIT | MSG_CMSG_CLOEXEC);
		if (n == 0) { if (have_show) nc_give_back((int)(pending_show.id % NCB), pending_show.release_point); nc_drop("closed"); return; }
		if (n < 0) { if (errno != EAGAIN) { if (have_show) nc_give_back((int)(pending_show.id % NCB), pending_show.release_point); nc_drop("recv"); return; } break; }
		int fds[4], nf = 0; for (struct cmsghdr *c = CMSG_FIRSTHDR(&mh); c; c = CMSG_NXTHDR(&mh, c)) if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS) { nf = (int)((c->cmsg_len - CMSG_LEN(0)) / sizeof(int)); if (nf > 4) nf = 4; memcpy(fds, CMSG_DATA(c), (size_t)nf * sizeof(int)); }
		uint32_t tag = 0; if (n >= 4) memcpy(&tag, m, 4);
		if (tag == PL_SHOW && n >= (ssize_t)sizeof(struct pl_show) && nc_have_tl) {
			for (int i = 0; i < nf; i++) close(fds[i]);
			if (have_show) nc_give_back((int)(pending_show.id % NCB), pending_show.release_point);
			memcpy(&pending_show, m, sizeof pending_show); have_show = 1; continue;
		}
		if (have_show) {
			if (tag == PL_DETACH || tag == PL_TIMELINE) { nc_give_back((int)(pending_show.id % NCB), pending_show.release_point); have_show = 0; }
			else { nc_show(&pending_show); have_show = 0; }
		}
		nc_message(m, n, fds, nf); wl_display_flush(dpy); if (nc_fd < 0) return; }
	if (have_show) { nc_show(&pending_show); wl_display_flush(dpy); }
}
/* CORONA_NOCOPY_OFFFILE: while this file exists the route is off (Reims is disconnected, every window gets frames); delete it and the route comes back.
 * For comparing the two routes in one session without restarting anything. */
static int nc_forced_off(void) { const char *f = getenv("CORONA_NOCOPY_OFFFILE"); return f && *f && access(f, F_OK) == 0; }
/* the watchdog: input went to a window on the ring and no picture came in 3 s: the route may have stopped (or the picture is still): that window goes back to frames at once, which are never stale */
static void nc_arm(struct win *w) { if (w && w->nc_on && !w->nc_wd) w->nc_wd = now_ns() + 3000000000ull; }
static void nc_watchdog(void) { uint64_t t = now_ns(); for (int i = 0; i < MAXWIN; i++) { struct win *w = &wins[i]; if (w->used && w->nc_on && !w->nc_leaving && w->nc_wd && t > w->nc_wd) { w->nc_wd = 0; fprintf(stderr, "corona-win: id=%u: no picture from the ring 3 s after input: back to frames\n", w->id); nc_tell_off(w, 3); nc_leave(w); } } }
static void nc_tick(void) {        /* connect (again) to Reims; the hello lists the formats this compositor takes */
	if (!nc_on_env) return;
	if (nc_forced_off()) { if (nc_fd >= 0) nc_drop("route switched off"); return; }
	nc_watchdog();
	uint64_t t = now_ns();
	for (int i = 0; i < MAXWIN; i++) {
		struct win *w = &wins[i];
		if (!w->used || w->kind != CW_KIND_TOPLEVEL) continue;
		if (w->nc_on && !w->nc_leaving && !w->nc_live && !w->shadow && w->configured) {
			if (!w->nc_wait_ns) {
				w->nc_wait_ns = t + 600000000ull;
			} else if (t > w->nc_wait_ns) {
				w->nc_wait_ns = 0;
				fprintf(stderr, "corona-win: id=%u: no ring show within 600 ms of configure: requesting 1 fallback frame\n", w->id);
				nc_tell_off(w, 3);
				nc_leave(w);
			}
		} else if (w->nc_wait_ns) {
			w->nc_wait_ns = 0;
		}
	}
	if (nc_detach_ns) {
		int any = 0; for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].nc_on && !wins[i].nc_leaving) any = 1;
		if (!any) nc_detach_ns = 0;
		else if (t - nc_detach_ns >= NC_DETACH_GRACE_NS) {
			nc_detach_ns = 0;
			for (int i = 0; i < MAXWIN; i++) if (wins[i].used && wins[i].nc_on && !wins[i].nc_leaving) {
				fprintf(stderr, "corona-win: id=%u: Reims detached plane: back to frames\n", wins[i].id);
				nc_tell_off(&wins[i], 4);
				if (wins[i].nc_live) wins[i].nc_leaving = 1; else nc_leave(&wins[i]);
			}
		}
	}
	if (nc_fd < 0 && t - nc_last_try > 200000000ull) { nc_last_try = t;
		int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0); struct sockaddr_un sa = { .sun_family = AF_UNIX }; strncpy(sa.sun_path, nc_path, sizeof sa.sun_path - 1);
		if (connect(fd, (void *)&sa, sizeof sa)) { close(fd); }
		else { nc_fd = fd; struct { struct pl_hello_hdr h; uint32_t pad; struct pl_format f[16]; } hm; memset(&hm, 0, sizeof hm); hm.h = (struct pl_hello_hdr){ PL_HELLO, 1, dev_major, dev_minor, xr24_n };
			for (uint32_t i = 0; i < xr24_n; i++) hm.f[i] = (struct pl_format){ 0x34325258, 0, xr24_mod[i] };
			nc_send(&hm, __builtin_offsetof(__typeof__(hm), f) + xr24_n * sizeof(struct pl_format)); fprintf(stderr, "corona-win: no-copy: connected to Reims\n"); } }
	nc_ready();
	if (!probe_on) {
		if (!nc_stat_t) nc_stat_t = t;
		else if (t - nc_stat_t >= 2000000000ull) {
			if (nc_shows != nc_stat_shows || nc_gaveback != nc_stat_back || nc_forced != nc_stat_forced) {
				double dt = (t - nc_stat_t) / 1e9;
				fprintf(stderr, "corona-win: no-copy: ring shows %.1f/s, given back %.1f/s, forced %llu\n",
					(nc_shows - nc_stat_shows) / dt, (nc_gaveback - nc_stat_back) / dt,
					(unsigned long long)(nc_forced - nc_stat_forced));
				nc_stat_shows = nc_shows; nc_stat_back = nc_gaveback; nc_stat_forced = nc_forced;
			}
			nc_stat_t = t;
		}
	}
}
static int nc_anybuf(void) {
	if (nc_last_buf >= 0 && nc_last_buf < NCB && nbuf[nc_last_buf]) return nc_last_buf;
	for (int i = NCB - 1; i >= 0; i--) if (nbuf[i]) return i;
	return -1;
}
/* the guest agent's rectangle for a window (or none) */
static void nc_rect(const uint8_t *b, size_t n) {
	struct cw_nc_rect r; if (n < sizeof r) return; memcpy(&r, b, sizeof r); struct win *w = find(r.id); if (!w || w->kind != CW_KIND_TOPLEVEL) return;
	if (!r.enable) { if (w->nc_on && !w->nc_leaving) fprintf(stderr, "corona-win: id=%u back to frames\n", w->id); if (w->nc_live) w->nc_leaving = 1; else nc_leave(w); return; }
	int ab = nc_anybuf(); int ok = nc_on_env && !nc_forced_off() && nc_fd >= 0 && nc_have_tl && r.w > 0 && r.h > 0 && r.x >= 0 && r.y >= 0 && ab >= 0 && r.dispw > 0 && r.disph > 0 && llabs((long long)nbsz[ab].w * r.disph - (long long)nbsz[ab].h * r.dispw) <= r.dispw;      /* the ring has the screen's shape (any size) */
	if (!ok) { fprintf(stderr, "corona-win: id=%u: no-copy not possible now (route %s, ring %ux%u, guest screen %dx%d)\n", w->id, nc_fd >= 0 ? "up" : "down", ab >= 0 ? nbsz[ab].w : 0, ab >= 0 ? nbsz[ab].h : 0, r.dispw, r.disph); nc_tell_off(w, nc_fd >= 0 ? 2 : 1); nc_leave(w); return; }
	if (!w->nc_on || w->nc_leaving) fprintf(stderr, "corona-win: id=%u takes its pixels from the ring: %d,%d %dx%d of %dx%d\n", w->id, r.x, r.y, r.w, r.h, r.dispw, r.disph);
	int changed = (w->nc_x != r.x || w->nc_y != r.y || w->nc_w != r.w || w->nc_h != r.h || w->nc_dw != r.dispw || w->nc_dh != r.disph);
	w->nc_x = r.x; w->nc_y = r.y; w->nc_w = r.w; w->nc_h = r.h; w->nc_dw = r.dispw; w->nc_dh = r.disph; w->nc_on = 1; w->nc_leaving = 0;
	if (changed && w->nc_live && w->configured && w->nc_buf >= 0 && nbuf[w->nc_buf]) {
		int sx, sy, sw, sh;
		if (nc_source(w, w->nc_buf, &sx, &sy, &sw, &sh)) {
			w->nc_sx = sx; w->nc_sy = sy; w->nc_sw = sw; w->nc_sh = sh;
			fit(w); nc_dmg_sync(w); wl_surface_commit(w->surf);
		}
	}
}
static void nc_win_gone(struct win *w) {      /* the window is destroyed: its release points will never be signalled by the compositor, so we do it */
	int idx = (int)(w - wins); nc_dmg_destroy(w);
	if (w->nc_ss) { wp_linux_drm_syncobj_surface_v1_destroy(w->nc_ss); w->nc_ss = NULL; }
	if (nc_on_env && wnext[idx]) { uint64_t pt = wnext[idx]; drmSyncobjTimelineSignal(drmfd, &wrel_h[idx], &pt, 1); }
}
static void nc_stats(void) { if (nc_on_env) fprintf(stderr, "corona-win: no-copy: %llu shows, %llu buffers given back, %llu forced\n", (unsigned long long)nc_shows, (unsigned long long)nc_gaveback, (unsigned long long)nc_forced); }
