/* inject: test driver that moves/clicks/scrolls a virtual pointer in the headless compositor (zwlr_virtual_pointer_v1).
 * usage: inject move X Y | click X Y [button=272] | scroll X Y N      (X Y are layout pixels of a 1920x1080 output) */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include "virtual-pointer-client-protocol.h"
static struct zwlr_virtual_pointer_manager_v1 *mgr; static struct wl_seat *seat;
static void g(void *d, struct wl_registry *r, uint32_t n, const char *i, uint32_t v) {
	(void)d; (void)v;
	if (!strcmp(i, "zwlr_virtual_pointer_manager_v1")) mgr = wl_registry_bind(r, n, &zwlr_virtual_pointer_manager_v1_interface, 1);
	else if (!strcmp(i, "wl_seat") && !seat) seat = wl_registry_bind(r, n, &wl_seat_interface, 1);
}
static void gr(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener rl = { g, gr };
static uint32_t ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (uint32_t)(t.tv_sec * 1000 + t.tv_nsec / 1000000); }
int main(int argc, char **argv) {
	if (argc < 4) { fprintf(stderr, "usage: inject move|click|scroll X Y [arg]\n"); return 2; }
	struct wl_display *d = wl_display_connect(NULL); if (!d) { fprintf(stderr, "inject: no display\n"); return 1; }
	struct wl_registry *r = wl_display_get_registry(d); wl_registry_add_listener(r, &rl, NULL); wl_display_roundtrip(d);
	if (!mgr) { fprintf(stderr, "inject: no virtual pointer manager\n"); return 1; }
	struct zwlr_virtual_pointer_v1 *p = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(mgr, seat);
	unsigned x = (unsigned)atoi(argv[2]), y = (unsigned)atoi(argv[3]);
	zwlr_virtual_pointer_v1_motion_absolute(p, ms(), x, y, 1920, 1080); zwlr_virtual_pointer_v1_frame(p); wl_display_roundtrip(d); usleep(30000);
	if (!strcmp(argv[1], "click")) {
		unsigned b = argc > 4 ? (unsigned)atoi(argv[4]) : 272;
		zwlr_virtual_pointer_v1_button(p, ms(), b, 1); zwlr_virtual_pointer_v1_frame(p); wl_display_roundtrip(d); usleep(30000);
		zwlr_virtual_pointer_v1_button(p, ms(), b, 0); zwlr_virtual_pointer_v1_frame(p);
	} else if (!strcmp(argv[1], "scroll")) {
		zwlr_virtual_pointer_v1_axis(p, ms(), 0, wl_fixed_from_int(argc > 4 ? atoi(argv[4]) : 10)); zwlr_virtual_pointer_v1_frame(p);
	}
	wl_display_roundtrip(d); usleep(30000); zwlr_virtual_pointer_v1_destroy(p); wl_display_roundtrip(d); return 0;
}
