// SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
// GH-11 consumer: a Wayland client that shows crops of one shared dma-buf as one xdg_toplevel per window, with no copy.
// Per window: a wl_surface whose buffer is the producer's dma-buf (zwp_linux_dmabuf_v1), wp_viewport.set_source = the crop,
// set_destination = the toplevel's size, and explicit sync (wp_linux_drm_syncobj_v1: acquire point from the producer, release point
// for the window's slot). The producer is never waited for; it can die or come back (reconnect). See nocopy-proto.h.
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/mman.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include "linux-dmabuf-client-protocol.h"
#include "xdg-shell-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "syncobj-client-protocol.h"
#include "nocopy-proto.h"
#include "plane-proto.h"
#include <fcntl.h>
#include <dirent.h>
#include <sys/sysmacros.h>
#include <xf86drm.h>

static uint64_t now_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000000000ull + t.tv_nsec; }
static struct wl_display *dpy; static struct wl_compositor *comp; static struct xdg_wm_base *wm; static struct wp_viewporter *vpr;
static struct zwp_linux_dmabuf_v1 *dmabuf; static struct wp_linux_drm_syncobj_manager_v1 *smgr;

struct win { int used, id; struct wl_surface *s; struct xdg_surface *xs; struct xdg_toplevel *tl; struct wp_viewport *vp; struct wp_linux_drm_syncobj_surface_v1 *ss;
             int configured, cw, ch, shown; struct nc_crop crop; uint32_t buf; uint64_t acq; };
static struct win wins[NC_MAX_SLOTS];
static const char *SOCK = "/tmp/nocopy.sock"; static int sfd = -1;
static struct wl_buffer *wlbuf[NC_MAX_BUFS]; static struct wp_linux_drm_syncobj_timeline_v1 *acq_tl, *rel_tl[NC_MAX_SLOTS]; static int have_hello, nbufs_got;
static uint64_t n_frames, n_reconn; static int running = 1;
// ---- plane mode (--plane): Reims' protocol, whole buffers; crops are this client's own, as the guest agent's would be
static int PLANE, NWINDOWS = 3, drmfd = -1; static unsigned dev_major, dev_minor; static struct zwp_linux_dmabuf_feedback_v1 *fback;
static uint32_t xr24_n; static uint64_t xr24_mod[16];
static uint32_t wrel_h[NC_MAX_SLOTS]; static uint64_t wnext[NC_MAX_SLOTS]; static uint32_t bufrel_h[NC_MAX_BUFS];
struct pend { int active, buf, nuse, torn; uint64_t stamp; uint64_t release_point, t; uint32_t slot[NC_MAX_SLOTS]; uint64_t point[NC_MAX_SLOTS]; } pend[16];
static double rel_lat[100000]; static size_t n_rel_lat;
static struct { uint32_t fmt, pad; uint64_t mod; } *ftable; static size_t nftable;
static void fb_done(void *d, struct zwp_linux_dmabuf_feedback_v1 *f) { (void)d; (void)f; }
static void fb_table(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, int fd, uint32_t size) { (void)d; (void)f; ftable = mmap(0, size, PROT_READ, MAP_PRIVATE, fd, 0); nftable = size / 16; close(fd); }
static void fb_main(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) { (void)d; (void)f; dev_t dev; memcpy(&dev, a->data, sizeof dev); dev_major = major(dev); dev_minor = minor(dev); }
static void fb_tdone(void *d, struct zwp_linux_dmabuf_feedback_v1 *f) { (void)d; (void)f; }
static void fb_ttarget(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) { (void)d; (void)f; (void)a; }
static void fb_tformats(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) { (void)d; (void)f; uint16_t *p;
  wl_array_for_each(p, a) if (*p < nftable && ftable[*p].fmt == 0x34325258 && xr24_n < 16) { int dup = 0; for (uint32_t i = 0; i < xr24_n; i++) dup |= xr24_mod[i] == ftable[*p].mod; if (!dup) xr24_mod[xr24_n++] = ftable[*p].mod; } }
static void fb_tflags(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, uint32_t fl) { (void)d; (void)f; (void)fl; }
static const struct zwp_linux_dmabuf_feedback_v1_listener fbl = {fb_done, fb_table, fb_main, fb_tdone, fb_ttarget, fb_tformats, fb_tflags};


static void xdg_ping(void *d, struct xdg_wm_base *w, uint32_t s) { (void)d; xdg_wm_base_pong(w, s); }
static const struct xdg_wm_base_listener wml = {xdg_ping};
static void reg(void *d, struct wl_registry *r, uint32_t n, const char *i, uint32_t v) { (void)d; (void)v;
  if (!strcmp(i, "wl_compositor")) comp = wl_registry_bind(r, n, &wl_compositor_interface, 4);
  else if (!strcmp(i, "xdg_wm_base")) { wm = wl_registry_bind(r, n, &xdg_wm_base_interface, 2); xdg_wm_base_add_listener(wm, &wml, 0); }
  else if (!strcmp(i, "wp_viewporter")) vpr = wl_registry_bind(r, n, &wp_viewporter_interface, 1);
  else if (!strcmp(i, "zwp_linux_dmabuf_v1")) dmabuf = wl_registry_bind(r, n, &zwp_linux_dmabuf_v1_interface, v < 4 ? v : 4);
  else if (!strcmp(i, "wp_linux_drm_syncobj_manager_v1")) smgr = wl_registry_bind(r, n, &wp_linux_drm_syncobj_manager_v1_interface, 1); }
static void rmv(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener rl = {reg, rmv};

static void send_small(const void *m, size_t n) { if (sfd >= 0) send(sfd, m, n, MSG_DONTWAIT | MSG_NOSIGNAL); }
static void commit_win(struct win *w);
static void xs_conf(void *d, struct xdg_surface *xs, uint32_t serial) { struct win *w = d; xdg_surface_ack_configure(xs, serial); w->configured = 1; commit_win(w); }
static const struct xdg_surface_listener xsl = {xs_conf};
static void tl_conf(void *d, struct xdg_toplevel *t, int32_t cw, int32_t ch, struct wl_array *st) { (void)t; (void)st; struct win *w = d;
  if (cw > 0 && ch > 0 && (cw != w->cw || ch != w->ch)) { w->cw = cw; w->ch = ch; struct nc_size m = {NC_SIZE, w->id, cw, ch}; send_small(&m, sizeof m); } }
static void tl_close(void *d, struct xdg_toplevel *t) { (void)t; struct win *w = d; struct nc_closed m = {NC_CLOSED, w->id}; send_small(&m, sizeof m); }
static const struct xdg_toplevel_listener tll = {tl_conf, tl_close, 0, 0};


static struct { uint32_t w, h; } bsz[NC_MAX_BUFS];
// the stamp check (Reims' REIMS_VGPU_WINDOW_EXPORT_STAMP): each frame's number in the slot's first 8 bytes; a stamp that changes while the frame is shown is a tear, one that goes backwards is stale
static volatile uint64_t *stampmap[NC_MAX_BUFS]; static uint64_t last_stamp, n_stamped, n_torn, n_stale, n_repeat, n_unstamped;
static uint64_t read_stamp(int id) { return stampmap[id] ? *stampmap[id] : 0; }
static void win_open(int id) {
  struct win *w = &wins[id]; if (w->used) return; memset(w, 0, sizeof *w); w->used = 1; w->id = id;
  w->s = wl_compositor_create_surface(comp); w->vp = wp_viewporter_get_viewport(vpr, w->s);
  if (smgr) w->ss = wp_linux_drm_syncobj_manager_v1_get_surface(smgr, w->s);
  w->xs = xdg_wm_base_get_xdg_surface(wm, w->s); xdg_surface_add_listener(w->xs, &xsl, w);
  w->tl = xdg_surface_get_toplevel(w->xs); xdg_toplevel_add_listener(w->tl, &tll, w);
  char t[32]; snprintf(t, sizeof t, "nocopy %d", id); xdg_toplevel_set_title(w->tl, t); xdg_toplevel_set_app_id(w->tl, "corona.nocopy");
  wl_surface_commit(w->s);
}
static void win_close(struct win *w) {
  if (!w->used) return;
  if (w->ss) wp_linux_drm_syncobj_surface_v1_destroy(w->ss);
  wp_viewport_destroy(w->vp); xdg_toplevel_destroy(w->tl); xdg_surface_destroy(w->xs); wl_surface_destroy(w->s); w->used = 0;
}
// newframe: attach the buffer with its acquire and release points; otherwise only the destination size changed
static void unmap_all(void);
static int commit_win_(struct win *w, int newframe) {
  if (getenv("NC_DEBUG")) fprintf(stderr, "commit win %d new %d configured %d shown %d ss %p acq_tl %p slot %d\n", w->id, newframe, w->configured, w->shown, (void*)w->ss, (void*)acq_tl, w->crop.slot);
  if (!w->configured || !w->shown) return 0;
  struct nc_crop *c = &w->crop;
  if (c->sx < 0 || c->sy < 0 || c->sw <= 0 || c->sh <= 0 || w->buf >= NC_MAX_BUFS || !wlbuf[w->buf] || (uint32_t)(c->sx + c->sw) > bsz[w->buf].w || (uint32_t)(c->sy + c->sh) > bsz[w->buf].h) return 0;
  if (newframe && !(w->ss && acq_tl && c->slot < NC_MAX_SLOTS && rel_tl[c->slot])) return 0;   // a buffer without its points is a protocol error
  wp_viewport_set_source(w->vp, wl_fixed_from_int(c->sx), wl_fixed_from_int(c->sy), wl_fixed_from_int(c->sw), wl_fixed_from_int(c->sh));
  wp_viewport_set_destination(w->vp, w->cw > 0 ? w->cw : c->sw, w->ch > 0 ? w->ch : c->sh);
  if (newframe) {
    wl_surface_attach(w->s, wlbuf[w->buf], 0, 0); wl_surface_damage_buffer(w->s, 0, 0, INT32_MAX, INT32_MAX);
    if (w->ss && acq_tl && c->slot < NC_MAX_SLOTS && rel_tl[c->slot]) {
      wp_linux_drm_syncobj_surface_v1_set_acquire_point(w->ss, acq_tl, w->acq >> 32, (uint32_t)w->acq);
      wp_linux_drm_syncobj_surface_v1_set_release_point(w->ss, rel_tl[c->slot], c->rel_point >> 32, (uint32_t)c->rel_point); }
  }
  wl_surface_commit(w->s);
  return newframe && w->ss && acq_tl && c->slot < NC_MAX_SLOTS && rel_tl[c->slot];
}
static void commit_win(struct win *w) { commit_win_(w, 0); }
// (the configure handler asks for a commit of the last frame's crop at the new size; the first configure shows the pending frame)
static void unmap_all(void) { for (int i = 0; i < NC_MAX_SLOTS; i++) if (wins[i].used) { win_close(&wins[i]); } }
static void drop_producer(const char *why) {
  if (sfd < 0) return;
  fprintf(stderr, "producer gone: %s\n", why); close(sfd); sfd = -1; have_hello = 0; nbufs_got = 0; memset(pend, 0, sizeof pend);
  unmap_all();
  for (int i = 0; i < NC_MAX_BUFS; i++) if (wlbuf[i]) { wl_buffer_destroy(wlbuf[i]); wlbuf[i] = 0; }
  if (acq_tl) { wp_linux_drm_syncobj_timeline_v1_destroy(acq_tl); acq_tl = 0; }
  if (!PLANE) for (int i = 0; i < NC_MAX_SLOTS; i++) if (rel_tl[i]) { wp_linux_drm_syncobj_timeline_v1_destroy(rel_tl[i]); rel_tl[i] = 0; }   // in plane mode they are ours, not the producer's
  wl_display_flush(dpy);
}
static void plane_signal_ready(void) {
  uint64_t t = now_ns();
  for (int i = 0; i < 16; i++) { struct pend *p = &pend[i]; if (!p->active) continue; int all = 1;
    if (stampmap[p->buf] && !p->torn && read_stamp(p->buf) != p->stamp) { p->torn = 1; n_torn++; fprintf(stderr, "TORN: buffer %d stamp %llu became %llu while shown\n", p->buf, (unsigned long long)p->stamp, (unsigned long long)read_stamp(p->buf)); }
    for (int k = 0; k < p->nuse; k++) { uint64_t v = 0; if (drmSyncobjQuery(drmfd, &wrel_h[p->slot[k]], &v, 1) || v < p->point[k]) { all = 0; break; } }
    if (all) { uint64_t pt = p->release_point; drmSyncobjTimelineSignal(drmfd, &bufrel_h[p->buf], &pt, 1); p->active = 0; if (n_rel_lat < 100000) rel_lat[n_rel_lat++] = (t - p->t) / 1e6; } }
}
static int plane_pending(void) { for (int i = 0; i < 16; i++) if (pend[i].active) return 1; return 0; }
static void on_plane_msg(char *m, ssize_t n, int *fds, int nfds) {
  uint32_t tag; if (n < 4) return; memcpy(&tag, m, 4);
  if (tag == PL_TIMELINE && nfds == 1) { acq_tl = wp_linux_drm_syncobj_manager_v1_import_timeline(smgr, fds[0]); have_hello = 1; fprintf(stderr, "acquire timeline\n"); }
  else if (tag == PL_BUFFER && nfds == 2 && n >= (ssize_t)sizeof(struct pl_buffer)) {
    struct pl_buffer b; memcpy(&b, m, sizeof b); if (b.id >= NC_MAX_BUFS) goto out;
    struct zwp_linux_buffer_params_v1 *p = zwp_linux_dmabuf_v1_create_params(dmabuf);
    zwp_linux_buffer_params_v1_add(p, fds[0], 0, b.parts[0], b.parts[1], b.modifier >> 32, (uint32_t)b.modifier);
    wlbuf[b.id] = zwp_linux_buffer_params_v1_create_immed(p, b.width, b.height, b.fourcc, 0); zwp_linux_buffer_params_v1_destroy(p);
    bsz[b.id].w = b.width; bsz[b.id].h = b.height; drmSyncobjFDToHandle(drmfd, fds[1], &bufrel_h[b.id]);
    if (getenv("NC_STAMP")) { void *mp = mmap(0, (size_t)b.parts[1] * b.height + b.parts[0], PROT_READ, MAP_SHARED, fds[0], 0); stampmap[b.id] = mp == MAP_FAILED ? 0 : (volatile uint64_t *)((char *)mp + b.parts[0]); }
    fprintf(stderr, "buffer %u: %ux%u modifier 0x%llx imported (plane mode)\n", b.id, b.width, b.height, (unsigned long long)b.modifier);
  } else if (tag == PL_SHOW && n >= (ssize_t)sizeof(struct pl_show)) {
    struct pl_show s; memcpy(&s, m, sizeof s); if (getenv("NC_DEBUG")) fprintf(stderr, "show: id %u %ux%u acq %llu rel %llu hello %d buf %p\n", s.id, s.width, s.height, (unsigned long long)s.acquire_point, (unsigned long long)s.release_point, have_hello, (void*)(s.id < NC_MAX_BUFS ? wlbuf[s.id] : 0)); if (!have_hello || s.id >= NC_MAX_BUFS || !wlbuf[s.id]) goto out;
    struct pend *pp = 0; for (int i = 0; i < 16; i++) if (!pend[i].active) { pp = &pend[i]; break; }
    if (!pp) { uint64_t pt = s.release_point; drmSyncobjTimelineSignal(drmfd, &bufrel_h[s.id], &pt, 1); goto out; }   // too many: give it back, never hold the window
    memset(pp, 0, sizeof *pp); pp->buf = s.id;
    if (stampmap[s.id]) { uint64_t st = read_stamp(s.id); pp->stamp = st; if (!st) n_unstamped++; else { n_stamped++; if (st < last_stamp) { n_stale++; fprintf(stderr, "STALE: stamp %llu after %llu\n", (unsigned long long)st, (unsigned long long)last_stamp); } else if (st == last_stamp) n_repeat++; last_stamp = st > last_stamp ? st : last_stamp; } } pp->release_point = s.release_point; pp->t = now_ns();
    int cw = (bsz[s.id].w - 45) / 2, ch = (bsz[s.id].h - 45) / 2;
    for (int i = 0; i < NWINDOWS && i < 4; i++) { struct win *w = &wins[i]; if (!w->used) win_open(i);
      int tw = w->cw > 0 ? w->cw : 800, th = w->ch > 0 ? w->ch : 600; if (tw > cw) tw = cw; if (th > ch) th = ch;
      struct nc_crop c = {i, i, wnext[i] + 1, 15 + (i % 2) * (cw + 15), 15 + (i / 2) * (ch + 15), tw, th, 0};
      w->crop = c; w->buf = s.id; w->acq = s.acquire_point; w->shown = 1;
      if (commit_win_(w, 1)) { wnext[i]++; pp->slot[pp->nuse] = i; pp->point[pp->nuse++] = c.rel_point; } }
    if (!pp->nuse) { uint64_t pt = s.release_point; drmSyncobjTimelineSignal(drmfd, &bufrel_h[s.id], &pt, 1); goto out; }   // no window took it (not configured yet): give it back at once
    pp->active = 1; n_frames++; plane_signal_ready();
  } else if (tag == PL_DETACH) { unmap_all(); }
  else if (tag == PL_FORGET && n >= (ssize_t)sizeof(struct pl_forget)) { struct pl_forget f; memcpy(&f, m, sizeof f); if (f.id < NC_MAX_BUFS && wlbuf[f.id]) { wl_buffer_destroy(wlbuf[f.id]); wlbuf[f.id] = 0; } }
out:
  for (int i = 0; i < nfds; i++) close(fds[i]);
}
static void on_msg(char *m, ssize_t n, int *fds, int nfds) {
  if (PLANE) { on_plane_msg(m, n, fds, nfds); return; }
  uint32_t type; if (n < 4) return; memcpy(&type, m, 4);
  if (type == NC_HELLO && nfds >= 2 && smgr) {
    acq_tl = wp_linux_drm_syncobj_manager_v1_import_timeline(smgr, fds[0]);
    for (int i = 0; i < nfds - 1 && i < NC_MAX_SLOTS; i++) rel_tl[i] = wp_linux_drm_syncobj_manager_v1_import_timeline(smgr, fds[1 + i]);
    have_hello = 1; fprintf(stderr, "hello: %d release timelines\n", nfds - 1);
  } else if (type == NC_BUFFER && nfds == 1 && n >= (ssize_t)sizeof(struct nc_buffer)) {
    struct nc_buffer b; memcpy(&b, m, sizeof b); if (b.id >= NC_MAX_BUFS) return;
    struct zwp_linux_buffer_params_v1 *p = zwp_linux_dmabuf_v1_create_params(dmabuf);
    zwp_linux_buffer_params_v1_add(p, fds[0], 0, b.offset, b.stride, b.modifier >> 32, (uint32_t)b.modifier);
    wlbuf[b.id] = zwp_linux_buffer_params_v1_create_immed(p, b.width, b.height, b.fourcc, 0); zwp_linux_buffer_params_v1_destroy(p);
    bsz[b.id].w = b.width; bsz[b.id].h = b.height; nbufs_got++;
    fprintf(stderr, "buffer %u: %ux%u fourcc %08x modifier 0x%llx imported\n", b.id, b.width, b.height, b.fourcc, (unsigned long long)b.modifier);
  } else if (type == NC_SHOW && n >= (ssize_t)offsetof(struct nc_show, crops)) {
    struct nc_show s; memset(&s, 0, sizeof s); memcpy(&s, m, (size_t)n < sizeof s ? (size_t)n : sizeof s);
    if (!have_hello || s.ncrops > NC_MAX_SLOTS || s.buf >= NC_MAX_BUFS || !wlbuf[s.buf]) return;
    int seen[NC_MAX_SLOTS] = {0};
    for (uint32_t i = 0; i < s.ncrops; i++) { struct nc_crop *c = &s.crops[i]; if (c->win >= NC_MAX_SLOTS) continue; seen[c->win] = 1;
      struct win *w = &wins[c->win]; if (!w->used) win_open(c->win);
      w->crop = *c; w->buf = s.buf; w->acq = s.acq_point; w->shown = 1; commit_win_(w, 1); }
    for (int i = 0; i < NC_MAX_SLOTS; i++) if (!seen[i] && wins[i].used) win_close(&wins[i]);
    n_frames++;
  }
  for (int i = 0; i < nfds; i++) close(fds[i]);
}
static void read_producer(void) {
  for (;;) { char m[sizeof(struct nc_show) + 16]; char cb[CMSG_SPACE(sizeof(int) * (NC_MAX_SLOTS + 1))];
    struct iovec iov = {m, sizeof m}; struct msghdr mh = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = cb, .msg_controllen = sizeof cb};
    ssize_t n = recvmsg(sfd, &mh, MSG_DONTWAIT | MSG_CMSG_CLOEXEC); if (n == 0) { drop_producer("closed"); return; }
    if (n < 0) { if (errno != EAGAIN) drop_producer("recv"); return; }
    int fds[NC_MAX_SLOTS + 1], nf = 0; for (struct cmsghdr *c = CMSG_FIRSTHDR(&mh); c; c = CMSG_NXTHDR(&mh, c)) if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS) {
      nf = (c->cmsg_len - CMSG_LEN(0)) / sizeof(int); if (nf > NC_MAX_SLOTS + 1) nf = NC_MAX_SLOTS + 1; memcpy(fds, CMSG_DATA(c), nf * sizeof(int)); }
    on_msg(m, n, fds, nf); wl_display_flush(dpy); }
}
static int connect_producer(void) {
  int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0); struct sockaddr_un sa = {.sun_family = AF_UNIX}; strncpy(sa.sun_path, SOCK, sizeof sa.sun_path - 1);
  if (connect(fd, (void *)&sa, sizeof sa)) { close(fd); return -1; } return fd;
}
static void onsig(int s) { (void)s; running = 0; }
int main(int argc, char **argv) {
  int seconds = 0;
  for (int i = 1; i < argc; i++) { if (!strcmp(argv[i], "--sock") && i + 1 < argc) SOCK = argv[++i]; else if (!strcmp(argv[i], "--seconds") && i + 1 < argc) seconds = atoi(argv[++i]); else if (!strcmp(argv[i], "--plane")) PLANE = 1; else if (!strcmp(argv[i], "--windows") && i + 1 < argc) NWINDOWS = atoi(argv[++i]);
    else { fprintf(stderr, "usage: %s [--sock PATH] [--seconds N]\n", argv[0]); return 1; } }
  signal(SIGINT, onsig); signal(SIGTERM, onsig); signal(SIGPIPE, SIG_IGN);
  dpy = wl_display_connect(NULL); if (!dpy) { fprintf(stderr, "no wayland display\n"); return 1; }
  wl_registry_add_listener(wl_display_get_registry(dpy), &rl, 0); wl_display_roundtrip(dpy);
  if (!comp || !wm || !vpr || !dmabuf) { fprintf(stderr, "compositor lacks wl_compositor / xdg_wm_base / wp_viewporter / zwp_linux_dmabuf_v1\n"); return 1; }
  if (!smgr) fprintf(stderr, "warning: no wp_linux_drm_syncobj_manager_v1: no explicit sync (the producer's releases will not come)\n");
  if (PLANE) {
    if (!smgr) { fprintf(stderr, "plane mode needs wp_linux_drm_syncobj_manager_v1\n"); return 1; }
    fback = zwp_linux_dmabuf_v1_get_default_feedback(dmabuf); zwp_linux_dmabuf_feedback_v1_add_listener(fback, &fbl, 0); wl_display_roundtrip(dpy);
    char dirp[96]; snprintf(dirp, sizeof dirp, "/sys/dev/char/%u:%u/device/drm", dev_major, dev_minor); DIR *dd = opendir(dirp); struct dirent *de;
    while (dd && (de = readdir(dd))) if (!strncmp(de->d_name, "renderD", 7)) { char np[64]; snprintf(np, sizeof np, "/dev/dri/%s", de->d_name); drmfd = open(np, O_RDWR | O_CLOEXEC); break; }
    if (dd) closedir(dd);
    if (drmfd < 0) { fprintf(stderr, "no render node for %u:%u\n", dev_major, dev_minor); return 1; }
    fprintf(stderr, "compositor device %u:%u, %u XR24 modifiers\n", dev_major, dev_minor, xr24_n); for (uint32_t i = 0; i < xr24_n; i++) fprintf(stderr, "  XR24 modifier 0x%llx\n", (unsigned long long)xr24_mod[i]);
    for (int i = 0; i < NC_MAX_SLOTS; i++) { int fd; if (drmSyncobjCreate(drmfd, 0, &wrel_h[i]) || drmSyncobjHandleToFD(drmfd, wrel_h[i], &fd)) return 1; rel_tl[i] = wp_linux_drm_syncobj_manager_v1_import_timeline(smgr, fd); close(fd); }
  }
  uint64_t t0 = now_ns(), last_try = 0; struct rusage r0; getrusage(RUSAGE_SELF, &r0);
  while (running && (!seconds || now_ns() < t0 + (uint64_t)seconds * 1000000000ull)) {
    if (sfd < 0 && now_ns() - last_try > 200000000ull) { last_try = now_ns(); sfd = connect_producer(); if (sfd >= 0) { n_reconn++; fprintf(stderr, "connected\n"); if (PLANE) { struct { struct pl_hello_hdr h; struct pl_format f[16]; } hm; memset(&hm, 0, sizeof hm); hm.h = (struct pl_hello_hdr){PL_HELLO, 1, dev_major, dev_minor, xr24_n};
        for (uint32_t i = 0; i < xr24_n; i++) hm.f[i] = (struct pl_format){0x34325258, 0, xr24_mod[i]}; send_small(&hm, __builtin_offsetof(__typeof__(hm), f) + xr24_n * sizeof(struct pl_format)); } } }
    while (wl_display_prepare_read(dpy) != 0) wl_display_dispatch_pending(dpy);
    wl_display_flush(dpy);
    struct pollfd p[2] = {{wl_display_get_fd(dpy), POLLIN, 0}, {sfd, POLLIN, 0}};
    poll(p, sfd >= 0 ? 2 : 1, PLANE && plane_pending() ? 1 : 100);
    if (PLANE) plane_signal_ready();
    if (p[0].revents & POLLIN) wl_display_read_events(dpy); else wl_display_cancel_read(dpy);
    if (wl_display_dispatch_pending(dpy) < 0) { fprintf(stderr, "wayland error %d\n", wl_display_get_error(dpy)); break; }
    if (sfd >= 0 && (p[1].revents & (POLLIN | POLLHUP))) read_producer();
    wl_display_flush(dpy);
  }
  struct rusage r1; getrusage(RUSAGE_SELF, &r1); double el = (now_ns() - t0) / 1e9;
  double cpu = (r1.ru_utime.tv_sec - r0.ru_utime.tv_sec + r1.ru_stime.tv_sec - r0.ru_stime.tv_sec) + (r1.ru_utime.tv_usec - r0.ru_utime.tv_usec + r1.ru_stime.tv_usec - r0.ru_stime.tv_usec) / 1e6;
  printf("RESULT consumer frames=%llu (%.1f/s) connections=%llu cpu=%.1f%%\n", (unsigned long long)n_frames, n_frames / el, (unsigned long long)n_reconn, 100 * cpu / el);
  if (getenv("NC_STAMP")) printf("STAMP shows stamped=%llu unstamped=%llu torn=%llu stale=%llu repeats=%llu\n", (unsigned long long)n_stamped, (unsigned long long)n_unstamped, (unsigned long long)n_torn, (unsigned long long)n_stale, (unsigned long long)n_repeat);
  if (n_rel_lat) { for (size_t i = 1; i < n_rel_lat; i++) for (size_t j = i; j > 0 && rel_lat[j - 1] > rel_lat[j]; j--) { double t = rel_lat[j]; rel_lat[j] = rel_lat[j - 1]; rel_lat[j - 1] = t; }
    printf("plane mode: buffers given back=%zu, show to give-back ms p50=%.1f p95=%.1f max=%.1f\n", n_rel_lat, rel_lat[n_rel_lat / 2], rel_lat[(size_t)(n_rel_lat * 0.95)], rel_lat[n_rel_lat - 1]); }
  return 0;
}
