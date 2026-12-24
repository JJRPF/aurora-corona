// SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
// Lists the compositor's globals and its default dma-buf feedback (tranches, formats, modifiers). Read only.
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#include <sys/sysmacros.h>
#include <wayland-client.h>
#include "linux-dmabuf-client-protocol.h"

static struct zwp_linux_dmabuf_v1 *dmabuf;
static struct { uint32_t fmt; uint32_t pad; uint64_t mod; } *table; static size_t ntable;
static int tranche_n, done;
static void reg(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t v) {
  (void)d; printf("global %-45s v%u\n", iface, v);
  if (!strcmp(iface, "zwp_linux_dmabuf_v1") && v >= 4) dmabuf = wl_registry_bind(r, name, &zwp_linux_dmabuf_v1_interface, 4);
}
static void rm(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener rl = { reg, rm };
static void fd_(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, int fd, uint32_t size) {
  (void)d; (void)f; table = mmap(0, size, PROT_READ, MAP_PRIVATE, fd, 0); ntable = size / 16; close(fd); }
static void main_dev(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) {
  (void)d; (void)f; dev_t dev; memcpy(&dev, a->data, sizeof dev); printf("main_device %x:%x\n", major(dev), minor(dev)); }
static unsigned cur_flags;
static void t_target(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) {
  (void)d; (void)f; dev_t dev; memcpy(&dev, a->data, sizeof dev); printf("tranche %d: device %x:%x\n", tranche_n, major(dev), minor(dev)); }
static void t_formats(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) {
  (void)d; (void)f; uint16_t *p; size_t n = a->size / 2, shown = 0;
  wl_array_for_each(p, a) { if (*p < ntable) { char c[5] = {table[*p].fmt, table[*p].fmt >> 8, table[*p].fmt >> 16, table[*p].fmt >> 24, 0};
      if (!strcmp(c, "XR24") || !strcmp(c, "AR24")) { printf("   %s mod 0x%llx\n", c, (unsigned long long)table[*p].mod); shown++; } } }
  printf("   (%zu formats in the tranche, %zu XR24/AR24 shown)\n", n, shown); }
static void t_flags(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, uint32_t fl) { (void)d; (void)f; cur_flags = fl; printf("   flags 0x%x%s\n", fl, fl & 1 ? " (scanout)" : ""); }
static void t_done(void *d, struct zwp_linux_dmabuf_feedback_v1 *f) { (void)d; (void)f; tranche_n++; }
static void fb_done(void *d, struct zwp_linux_dmabuf_feedback_v1 *f) { (void)d; (void)f; done = 1; }
static const struct zwp_linux_dmabuf_feedback_v1_listener fl = { fb_done, fd_, main_dev, t_done, t_target, t_formats, t_flags };
#include <sys/sysmacros.h>
int main(void) {
  struct wl_display *d = wl_display_connect(NULL); if (!d) { perror("connect"); return 1; }
  wl_registry_add_listener(wl_display_get_registry(d), &rl, NULL); wl_display_roundtrip(d);
  if (!dmabuf) { puts("no zwp_linux_dmabuf_v1 v4"); return 1; }
  struct zwp_linux_dmabuf_feedback_v1 *f = zwp_linux_dmabuf_v1_get_default_feedback(dmabuf);
  zwp_linux_dmabuf_feedback_v1_add_listener(f, &fl, NULL);
  while (!done && wl_display_dispatch(d) >= 0) ;
  return 0;
}
