/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* corona wire protocol v1: guest agent <-> host window client. Little endian, natural alignment (all structs are
 * multiples of 4 bytes, 64-bit fields come first or are 8-aligned by padding). See DESIGN.md.
 * Every message: struct cw_hdr { len = body bytes, type }, then the body. Strings follow their struct, unterminated.
 * Coordinates are in points of the guest window's own content (top-left origin). Times are CLOCK_MONOTONIC
 * nanoseconds of the machine the sender runs on (guest and host differ: the host only compares a time to the same
 * sender's clock, or, in the fake-guest test where both run on one machine, to its own). */
#ifndef CORONA_PROTO_H
#define CORONA_PROTO_H
#include <stdint.h>
#define CW_VERSION 1
enum { CW_HELLO = 1, CW_WIN_ADD, CW_WIN_TITLE, CW_WIN_GEOM, CW_WIN_FRAME, CW_WIN_REMOVE, CW_WIN_FOCUS, CW_PONG, CW_CLIP, CW_FULLSCREEN, CW_MOVE, CW_MENUS, CW_NC_RECT,   /* guest -> host */
       CW_CAPS, CW_MENU_TREE,
       CW_CONFIGURE = 100, CW_CLOSE, CW_FOCUS, CW_POINTER, CW_KEY, CW_POPUP_DONE, CW_PING, CW_CLIP_SET, CW_MENU, CW_ACK, CW_NC_OFF,                                         /* host -> guest */
       CW_MENU_GET, CW_MENU_ACT };
enum { CW_KIND_TOPLEVEL = 0, CW_KIND_POPUP = 1 };
enum { CW_FMT_ARGB8888 = 0 };          /* premultiplied alpha, as wl_shm ARGB8888 and macOS's BGRA8 premultiplied */
enum { CW_PTR_ENTER = 0, CW_PTR_LEAVE, CW_PTR_MOTION, CW_PTR_BUTTON, CW_PTR_AXIS };
struct cw_hdr { uint32_t len, type; };
struct cw_hello { uint32_t version; char token[32]; };
/* popups: kind=CW_KIND_POPUP, parent = id of the window they belong to, (px,py) = top-left of the popup inside the
 * parent's content, w,h = popup size. Toplevels: parent 0, px py 0. */
struct cw_win_add { uint32_t id, kind, parent; int32_t w, h; uint32_t scale_milli; int32_t minw, minh, maxw, maxh;
                    int32_t px, py; uint16_t applen, titlelen; /* app bytes, title bytes follow */ };
struct cw_win_title { uint32_t id; uint16_t titlelen; uint16_t pad; };          /* title bytes follow */
struct cw_win_geom { uint32_t id; int32_t w, h; uint32_t scale_milli; };         /* the size the app really has, in points */
struct cw_rect { int32_t x, y, w, h; };
/* A frame carries only the changed rectangles: nrects x struct cw_rect, then for each rect its pixels, rows packed
 * (w*4 bytes per row, no stride). A size change must send one rect covering the whole window. nrects 0 = nothing new. */
struct cw_win_frame { uint32_t id; int32_t w, h; uint32_t format, nrects, scale;   /* scale: frame pixels per point (0 or 1 = the frame is in points; 2 = HiDPI). w, h and the rects are in pixels */
                      uint64_t sent_ns;       /* when the guest finished capturing this frame */
                      uint64_t input_ns; };   /* the host timestamp of the newest input this frame already shows, or 0 */
struct cw_win_remove { uint32_t id; };
struct cw_win_focus { uint32_t id, focused; };                                    /* the guest's own focus changed */
struct cw_configure { uint32_t id; int32_t w, h; };                               /* the compositor wants this size (points) */
struct cw_close { uint32_t id; };
struct cw_menus { uint32_t id, count, len; };                                     /* guest -> host: the names of the app's menus (File, Edit, ...; not the Apple menu), len bytes of UTF-8 after this struct, separated by newlines; menu number i here is item i + 1 of the menu bar for CW_MENU */
struct cw_menu { uint32_t id, index; };                                           /* open the app's menu bar item number index (0 = Apple menu, 1 = the app's own menu, ...) */
/* Host-drawn app menus (GH-14). Guest sends CW_CAPS right after CW_HELLO if it supports CW_MENU_GET/CW_MENU_ACT; an old guest never sends it, so the host falls back to CW_MENU.
 * An old host ignores CW_CAPS and sends CW_MENU, which a new guest still handles by opening the macOS menu. */
#define CW_CAP_MENU_TREE 1u
struct cw_caps { uint32_t caps; };
enum { CW_MI_ENABLED = 1u << 0, CW_MI_SEP = 1u << 1, CW_MI_SUBMENU = 1u << 2, CW_MI_TICKED = 1u << 3, CW_MI_MIXED = 1u << 4, CW_MI_HEADER = 1u << 5 };
enum { CW_MT_FALLBACK = 1u << 0, CW_MT_PARTIAL = 1u << 1 };
#define CW_MENU_MAX_ITEMS 512u
#define CW_MENU_MAX_STR   65535u
#define CW_MENU_MAX_DEPTH 6u
struct cw_menu_get { uint32_t id, index, seq, flags; };                           /* host -> guest: read menu bar item index (1 = app menu, 2 = File, ...) through AX without opening it */
struct cw_menu_item {
	int32_t parent;                                                           /* -1 for top-level item, else index (0..i-1) of parent submenu item */
	uint32_t ax_index;                                                        /* 0-based index in its AXMenu's AXChildren */
	uint32_t flags;                                                           /* CW_MI_* */
	uint16_t title_off, title_len;                                            /* UTF-8 title slice in string table */
	uint16_t key_off, key_len;                                                /* UTF-8 shortcut slice in string table */
};
struct cw_menu_tree { uint32_t id, index, seq, flags, count, str_len; };          /* guest -> host: count x cw_menu_item, then str_len bytes of UTF-8 strings */
struct cw_menu_act { uint32_t id, menu_index, depth, path[CW_MENU_MAX_DEPTH]; uint16_t title_len, pad; }; /* host -> guest: press item at path[0..depth-1] if its AXTitle still equals the title_len UTF-8 bytes that follow */
struct cw_ack { uint32_t id; };                                                   /* the host has taken (shown) a frame of this window: the guest sends the next one only after this (at most one frame in flight) */
struct cw_fullscreen { uint32_t id, on; };                                        /* guest -> host: the app asked for full screen (green button, Ctrl+Cmd+F); the guest has put its window back, the host shows the tile full screen (xdg_toplevel_set_fullscreen) or back (on = 0) */
struct cw_move { uint32_t id; };                                                  /* guest -> host: the user is dragging the window by its title or tab bar; the guest has put the window back in its slot, the host starts xdg_toplevel_move */
/* The no-copy route (GH-11), only when the agent runs with nocopy=1 and the host with CORONA_NOCOPY_SOCK. CW_NC_RECT (guest -> host): this window sits
 * at x,y with size w,h in pixels on the guest screen (dispw x disph pixels); the host may show that part of the screen buffer it gets from Reims
 * instead of frames. enable 0 = no more: frames follow. CW_NC_OFF (host -> guest): cannot use it (why 1: Reims not connected, 2: screen and buffer differ in size): send frames. */
struct cw_nc_rect { uint32_t id; int32_t x, y, w, h; uint32_t enable; int32_t dispw, disph; };
struct cw_nc_off { uint32_t id, why; };
struct cw_focus { uint32_t id, focused; };                                        /* keyboard focus of the host surface */
struct cw_pointer { uint32_t id, type; int32_t x, y; uint32_t button, state; int32_t dx256, dy256, pad; uint64_t ts_ns; };
struct cw_key { uint32_t id, code /* evdev */, state /* 1 down 0 up */, mods /* wl_keyboard mods_depressed */; uint64_t ts_ns; };
/* clock ping: the host sends CW_PING with its time; the guest answers CW_PONG with the same host_ns and its own clock.
 * The host takes offset = guest_ns - (host_ns + rtt/2) from the sample with the smallest round trip. */
struct cw_ping { uint64_t host_ns, guest_ns; };
struct cw_popup_done { uint32_t id; };                                            /* compositor dismissed the popup */
/* clipboard text, both directions, only when both sides were started with the clipboard option (off by default). Body: struct
 * cw_clip, then len bytes of UTF-8, no terminator. Never logged. CW_CLIP: the guest's pasteboard changed. CW_CLIP_SET: put this on it. */
struct cw_clip { uint32_t len; };
#define CW_CLIP_MAX (1u << 20)
#endif
