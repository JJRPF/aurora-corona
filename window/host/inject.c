/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* inject: test driver that moves/clicks/scrolls a virtual pointer in the headless compositor (zwlr_virtual_pointer_v1).
 * inject key TOKENS: evdev codes from a standard US keymap: N = press and release, +N down, -N up, mN = set held modifier mask
 *   (1 shift, 4 ctrl, 8 alt, 64 super), e.g. inject key m4 46 m0 types ctrl+c. Keys go to the focused window.
 * inject key hold: keep a virtual keyboard on the seat until killed (no keyboard, no keyboard focus)
 * usage: inject move X Y | click X Y [button=272] | scroll X Y N [COUNT [GAP_MS]]      (X Y are layout pixels of a 1920x1080 output, or of INJECT_W x INJECT_H: the logical size, e.g. 1512x982 for 3024x1964 at scale 2) */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <sys/mman.h>
#include <xkbcommon/xkbcommon.h>
#include "virtual-pointer-client-protocol.h"
#include "virtual-keyboard-client-protocol.h"
static struct zwp_virtual_keyboard_manager_v1 *kmgr;
static struct zwlr_virtual_pointer_manager_v1 *mgr; static struct wl_seat *seat;
static void g(void *d, struct wl_registry *r, uint32_t n, const char *i, uint32_t v) {
	(void)d; (void)v;
	if (!strcmp(i, "zwlr_virtual_pointer_manager_v1")) mgr = wl_registry_bind(r, n, &zwlr_virtual_pointer_manager_v1_interface, 1);
	else if (!strcmp(i, "zwp_virtual_keyboard_manager_v1")) kmgr = wl_registry_bind(r, n, &zwp_virtual_keyboard_manager_v1_interface, 1);
	else if (!strcmp(i, "wl_seat") && !seat) seat = wl_registry_bind(r, n, &wl_seat_interface, 1);
}
static void gr(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener rl = { g, gr };
static uint32_t ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (uint32_t)(t.tv_sec * 1000 + t.tv_nsec / 1000000); }
int main(int argc, char **argv) {
	if (argc >= 3 && !strcmp(argv[1], "key")) {
		struct wl_display *d = wl_display_connect(NULL); if (!d) { fprintf(stderr, "inject: no display\n"); return 1; }
		struct wl_registry *r = wl_display_get_registry(d); wl_registry_add_listener(r, &rl, NULL); wl_display_roundtrip(d);
		if (!kmgr) { fprintf(stderr, "inject: no virtual keyboard manager\n"); return 1; }
		struct zwp_virtual_keyboard_v1 *k = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(kmgr, seat);
		struct xkb_context *xc = xkb_context_new(XKB_CONTEXT_NO_FLAGS); struct xkb_rule_names rn = { 0, 0, "us", 0, 0 };
		struct xkb_keymap *km = xkb_keymap_new_from_names(xc, &rn, XKB_KEYMAP_COMPILE_NO_FLAGS); char *str = xkb_keymap_get_as_string(km, XKB_KEYMAP_FORMAT_TEXT_V1);
		size_t n = strlen(str) + 1; int fd = memfd_create("km", 0); if (ftruncate(fd, (off_t)n) || write(fd, str, n) != (ssize_t)n) return 1;
		zwp_virtual_keyboard_v1_keymap(k, 1, fd, (uint32_t)n); wl_display_roundtrip(d); usleep(400000);   /* the compositor then gives the new keyboard focus to the client under the pointer */
		if (!strcmp(argv[2], "hold")) { for (;;) pause(); }   /* keep the keyboard on the seat so that clicks give keyboard focus */
		for (int i = 2; i < argc; i++) { const char *t = argv[i];
			if (t[0] == 'm') { zwp_virtual_keyboard_v1_modifiers(k, (uint32_t)atoi(t + 1), 0, 0, 0); }
			else if (t[0] == '+' || t[0] == '-') zwp_virtual_keyboard_v1_key(k, ms(), (uint32_t)atoi(t + 1), t[0] == '+');
			else { zwp_virtual_keyboard_v1_key(k, ms(), (uint32_t)atoi(t), 1); wl_display_roundtrip(d); usleep(20000); zwp_virtual_keyboard_v1_key(k, ms(), (uint32_t)atoi(t), 0); }
			wl_display_roundtrip(d); usleep(40000); }
		return 0; }
	if (argc < 4) { fprintf(stderr, "usage: inject move|click|scroll X Y [arg]\n"); return 2; }
	struct wl_display *d = wl_display_connect(NULL); if (!d) { fprintf(stderr, "inject: no display\n"); return 1; }
	struct wl_registry *r = wl_display_get_registry(d); wl_registry_add_listener(r, &rl, NULL); wl_display_roundtrip(d);
	if (!mgr) { fprintf(stderr, "inject: no virtual pointer manager\n"); return 1; }
	if (!strcmp(argv[1], "pointer") && !strcmp(argv[2], "hold")) { zwlr_virtual_pointer_manager_v1_create_virtual_pointer(mgr, seat); wl_display_roundtrip(d); for (;;) pause(); }   /* keep a pointer on the seat: the seat loses its pointer capability when the last pointer device goes, and a client that asks again is too late for the next short-lived inject call */
	struct zwlr_virtual_pointer_v1 *p = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(mgr, seat);
	unsigned x = (unsigned)atoi(argv[2]), y = (unsigned)atoi(argv[3]);
	zwlr_virtual_pointer_v1_motion_absolute(p, ms(), x, y, getenv("INJECT_W") ? atoi(getenv("INJECT_W")) : 1920, getenv("INJECT_H") ? atoi(getenv("INJECT_H")) : 1080); zwlr_virtual_pointer_v1_frame(p); wl_display_roundtrip(d); usleep(120000);
	if (!strcmp(argv[1], "click")) {
		unsigned b = argc > 4 ? (unsigned)atoi(argv[4]) : 272;
		zwlr_virtual_pointer_v1_button(p, ms(), b, 1); zwlr_virtual_pointer_v1_frame(p); wl_display_roundtrip(d); usleep(30000);
		zwlr_virtual_pointer_v1_button(p, ms(), b, 0); zwlr_virtual_pointer_v1_frame(p);
	} else if (!strcmp(argv[1], "drag")) {      /* drag X1 Y1 X2 Y2 [STEPS]: press at the first point, move in steps (20 ms apart), release */
		int x2 = argc > 4 ? atoi(argv[4]) : (int)x, y2 = argc > 5 ? atoi(argv[5]) : (int)y, steps = argc > 6 ? atoi(argv[6]) : 20; unsigned W = getenv("INJECT_W") ? (unsigned)atoi(getenv("INJECT_W")) : 1920, H = getenv("INJECT_H") ? (unsigned)atoi(getenv("INJECT_H")) : 1080;
		zwlr_virtual_pointer_v1_button(p, ms(), 272, 1); zwlr_virtual_pointer_v1_frame(p); wl_display_roundtrip(d); usleep(150000);
		for (int i = 1; i <= steps; i++) { zwlr_virtual_pointer_v1_motion_absolute(p, ms(), (unsigned)((int)x + (x2 - (int)x) * i / steps), (unsigned)((int)y + (y2 - (int)y) * i / steps), W, H); zwlr_virtual_pointer_v1_frame(p); wl_display_roundtrip(d); usleep(20000); }
		usleep(200000); zwlr_virtual_pointer_v1_button(p, ms(), 272, 0); zwlr_virtual_pointer_v1_frame(p);
	} else if (!strcmp(argv[1], "scroll")) {
		int cnt = argc > 5 ? atoi(argv[5]) : 1, gap = argc > 6 ? atoi(argv[6]) : 16;      /* scroll X Y N [COUNT [GAP_MS]] [COUNT [GAP_MS]]: COUNT events of N, GAP_MS apart (a steady wheel or trackpad flick) */
		for (int i = 0; i < cnt; i++) { zwlr_virtual_pointer_v1_axis(p, ms(), 0, wl_fixed_from_int(argc > 4 ? atoi(argv[4]) : 10)); zwlr_virtual_pointer_v1_frame(p); wl_display_flush(d); if (i + 1 < cnt) usleep((unsigned)gap * 1000); }
	}
	wl_display_roundtrip(d); usleep(30000); zwlr_virtual_pointer_v1_destroy(p); wl_display_roundtrip(d); return 0;
}
