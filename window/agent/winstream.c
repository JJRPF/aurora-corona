/* winstream: first real guest agent test. Finds one window (by owner name or id), captures it with
 * CGWindowListCreateImage (a public C API, still present in this macOS; ScreenCaptureKit replaces it later), and streams
 * it to the host (corona-win) with proto.h: WIN_ADD, then frames carrying one damage rectangle (the box that changed
 * since the previous capture). Own declarations only; every framework call is found with dlsym.
 * usage: winstream OWNER|#ID... [fps=5] [host=10.0.2.2] [port=7077] [secs=60]
 * Needs the Screen Recording permission for other apps' windows (the program asks once). */
typedef unsigned long size_t; typedef long ssize_t; typedef long CFIndex; typedef const void *CFTypeRef; typedef unsigned char Boolean;
#include "../proto.h"
extern int printf(const char *, ...); extern int strcmp(const char *, const char *); extern size_t strlen(const char *);
extern void *memcpy(void *, const void *, size_t); extern int memcmp(const void *, const void *, size_t); extern void *memset(void *, int, size_t); extern int fflush(void *);
#define printf(...) (printf(__VA_ARGS__), fflush(0))
extern void *malloc(size_t); extern void free(void *); extern int atoi(const char *);
extern void *dlopen(const char *, int); extern void *dlsym(void *, const char *);
extern int socket(int, int, int); extern int connect(int, const void *, unsigned); extern ssize_t write(int, const void *, size_t);
extern ssize_t read(int, void *, size_t); extern int usleep(unsigned); extern int *__error(void); extern char *strerror(int); extern unsigned long long clock_gettime_nsec_np(int);
struct pollfd { int fd; short events, revents; }; extern int poll(struct pollfd *, unsigned long, int);
struct CGRect { double x, y, w, h; };
static void *cf, *cg, *ax;
/* Accessibility (public ApplicationServices C API) */
typedef const void *AXRef;
static AXRef (*AXUIElementCreateApplication)(int); static int (*AXUIElementCopyAttributeValue)(AXRef, CFTypeRef, CFTypeRef *);
static int (*AXUIElementSetAttributeValue)(AXRef, CFTypeRef, CFTypeRef); static CFTypeRef (*AXValueCreate)(int, const void *);
static Boolean (*AXValueGetValue)(CFTypeRef, int, void *); static unsigned char (*AXIsProcessTrusted)(void);
struct pt { double x, y; };
static CFTypeRef (*CGEventCreateMouseEvent)(CFTypeRef, unsigned, struct pt, unsigned); static CFTypeRef (*CGEventCreateKeyboardEvent)(CFTypeRef, unsigned short, unsigned char);
static CFTypeRef (*CGEventCreateScrollWheelEvent2)(CFTypeRef, unsigned, unsigned, int, int, int);
static void (*CGEventPost)(unsigned, CFTypeRef), (*CGEventSetFlags)(CFTypeRef, unsigned long long), (*CGEventSetIntegerValueField)(CFTypeRef, unsigned, long long);
static int (*AXUIElementPerformAction)(AXRef, CFTypeRef); static AXRef (*AXUIElementCreateSystemWide)(void); static int (*AXUIElementCopyElementAtPosition)(AXRef, float, float, AXRef *); static CFTypeRef kTrue;
static CFIndex (*CFArrayGetCount)(CFTypeRef); static CFTypeRef (*CFArrayGetValueAtIndex)(CFTypeRef, CFIndex);
static CFTypeRef (*CFDictionaryGetValue)(CFTypeRef, CFTypeRef); static Boolean (*CFStringGetCString)(CFTypeRef, char *, CFIndex, unsigned);
static Boolean (*CFNumberGetValue)(CFTypeRef, int, void *); static CFTypeRef (*CFStringCreateWithCString)(CFTypeRef, const char *, unsigned);
static void (*CFRelease)(CFTypeRef); static CFTypeRef (*CGWindowListCopyWindowInfo)(unsigned, unsigned);
static CFTypeRef (*CGWindowListCreateImage)(struct CGRect, unsigned, unsigned, unsigned);
static size_t (*CGImageGetWidth)(CFTypeRef), (*CGImageGetHeight)(CFTypeRef), (*CGImageGetBytesPerRow)(CFTypeRef), (*CGImageGetBitsPerPixel)(CFTypeRef);
static unsigned (*CGImageGetBitmapInfo)(CFTypeRef); static CFTypeRef (*CGImageGetDataProvider)(CFTypeRef), (*CGDataProviderCopyData)(CFTypeRef);
static const unsigned char *(*CFDataGetBytePtr)(CFTypeRef); static CFIndex (*CFDataGetLength)(CFTypeRef);
static unsigned char (*CGPreflightScreenCaptureAccess)(void), (*CGRequestScreenCaptureAccess)(void);
#define LOAD(h, n) (*(void **)&n = dlsym(h, #n))
static CFTypeRef key(const char *name) { CFTypeRef *p = dlsym(cg, name); return p ? *p : 0; }
static int num(CFTypeRef d, CFTypeRef k, double *out) { CFTypeRef v = CFDictionaryGetValue(d, k); return v ? CFNumberGetValue(v, 6, out) : 0; }
static void str(CFTypeRef d, CFTypeRef k, char *out, int n) { out[0] = 0; CFTypeRef v = CFDictionaryGetValue(d, k); if (v) CFStringGetCString(v, out, n, 0x08000100); }
static int fd = -1;
static unsigned long long now_ns(void) { return clock_gettime_nsec_np(6 /* CLOCK_MONOTONIC_RAW */); }
static int wr(const void *p, size_t n) { const char *c = p; while (n) { ssize_t k = write(fd, c, n); if (k <= 0) return -1; c += k; n -= (size_t)k; } return 0; }
static int send_msg(unsigned type, const void *b, size_t n, const void *x, size_t xn) { struct cw_hdr h = { (uint32_t)(n + xn), type }; return wr(&h, sizeof h) || wr(b, n) || (xn && wr(x, xn)); }
struct target { int id, pid; double x, y, w, h; char owner[96], name[160]; };
static int find_window(const char *want, struct target *t) {
	CFTypeRef kNum = key("kCGWindowNumber"), kOwner = key("kCGWindowOwnerName"), kName = key("kCGWindowName"), kPid = key("kCGWindowOwnerPID"), kLayer = key("kCGWindowLayer"), kBounds = key("kCGWindowBounds");
	CFTypeRef list = CGWindowListCopyWindowInfo(1 | 16, 0); if (!list) return 0; CFIndex n = CFArrayGetCount(list);
	CFTypeRef kx = CFStringCreateWithCString(0, "X", 0x08000100), ky = CFStringCreateWithCString(0, "Y", 0x08000100), kw = CFStringCreateWithCString(0, "Width", 0x08000100), kh = CFStringCreateWithCString(0, "Height", 0x08000100);
	int found = 0;
	for (CFIndex i = 0; i < n && !found; i++) {
		CFTypeRef d = CFArrayGetValueAtIndex(list, i); double id = 0, pid = 0, layer = 0, x = 0, y = 0, w = 0, h = 0; char owner[96], name[160];
		num(d, kNum, &id); num(d, kPid, &pid); num(d, kLayer, &layer); str(d, kOwner, owner, sizeof owner); str(d, kName, name, sizeof name);
		CFTypeRef b = CFDictionaryGetValue(d, kBounds); if (b) { num(b, kx, &x); num(b, ky, &y); num(b, kw, &w); num(b, kh, &h); }
		int ok = want[0] == '#' ? (int)id == atoi(want + 1) : (layer == 0 && !strcmp(owner, want) && w > 100 && h > 100);
		if (ok) { t->id = (int)id; t->pid = (int)pid; t->x = x; t->y = y; t->w = w; t->h = h; memcpy(t->owner, owner, sizeof owner); memcpy(t->name, name, sizeof name); found = 1; }
	}
	CFRelease(list); return found;
}

static AXRef find_ax_window(int pid, const struct target *t) {
	AXRef app = AXUIElementCreateApplication(pid); if (!app) return 0;
	CFTypeRef kw = CFStringCreateWithCString(0, "AXWindows", 0x08000100), kp = CFStringCreateWithCString(0, "AXPosition", 0x08000100), ks = CFStringCreateWithCString(0, "AXSize", 0x08000100);
	CFTypeRef arr = 0; if (AXUIElementCopyAttributeValue(app, kw, &arr) != 0 || !arr) return 0;
	CFIndex n = CFArrayGetCount(arr); AXRef best = 0;
	for (CFIndex i = 0; i < n; i++) {                       /* the AX window whose position and size equal the CG window's bounds */
		AXRef w = CFArrayGetValueAtIndex(arr, i); CFTypeRef pv = 0, sv = 0; struct pt p = { -1, -1 }, sz = { -1, -1 };
		if (AXUIElementCopyAttributeValue(w, kp, &pv) == 0 && pv) AXValueGetValue(pv, 1, &p);
		if (AXUIElementCopyAttributeValue(w, ks, &sv) == 0 && sv) AXValueGetValue(sv, 2, &sz);
		double dx = p.x - t->x, dy = p.y - t->y, dw = sz.x - t->w, dh = sz.y - t->h;
		if (dx < 3 && dx > -3 && dy < 3 && dy > -3 && dw < 3 && dw > -3 && dh < 3 && dh > -3) { best = w; break; }
		if (!best) best = w;
	}
	return best;
}
/* set the window to w x h points (position kept near the top left so it fits), return what the app really has */
static int ax_resize(AXRef win, int slot, int w, int h, int *rw, int *rh) {
	CFTypeRef kp = CFStringCreateWithCString(0, "AXPosition", 0x08000100), ks = CFStringCreateWithCString(0, "AXSize", 0x08000100);
	struct pt pos = { slot * 960.0, 30 }  /* slots side by side so no window is fully hidden: macOS gives no image of an occluded window */, sz = { (double)w, (double)h };
	int e1 = AXUIElementSetAttributeValue(win, kp, AXValueCreate(1, &pos)); int e2 = AXUIElementSetAttributeValue(win, ks, AXValueCreate(2, &sz));
	usleep(80000); CFTypeRef sv = 0; struct pt got = { (double)w, (double)h };
	if (AXUIElementCopyAttributeValue(win, ks, &sv) == 0 && sv) AXValueGetValue(sv, 2, &got);
	*rw = (int)got.x; *rh = (int)got.y; return e1 | e2;
}

/* One process streams all windows: two processes capturing at the same time stall each other in the system's capture proxy
 * (measured: the second one blocks inside CGWindowListCreateImage), so there is one capture loop for every window. */
#define MAXW 16
#define MAXTOP 8
struct gw { int ix, iy, trimmed; int is_popup, parent, parent_slot, px, py; int cw, ch, added_ok; void *stream, *sconf; volatile int slock, sfresh; unsigned long long seq, pub; int sw, sh, mw, mh; unsigned char *sbuf, *mbuf; size_t scap, mcap; struct target t; AXRef ax; int slot, ox, oy, pid_front, added, dead; unsigned long long input_ns, pos_ns; uint8_t *prev, *cur; int pw, ph; unsigned long long frames, bytes, skipped; };
static unsigned long long acc_cap, acc_copy, acc_send, acc_caps, acc_sent;   /* ns spent per stage, for the perf line */
static struct gw gws[MAXW]; static int ngw;
static struct CGRect nullrect = { __builtin_inf(), __builtin_inf(), 0, 0 };

/* capture one window and send what changed; returns 0 if the host is gone */
/* take a BGRA frame (w x h, rows bpr bytes apart), find what changed since the last one and send that */
static int emit(struct gw *g, const unsigned char *src, int w, int h, int bpr, unsigned bi, unsigned long long tb) {
	struct target *t = &g->t; int ok = 1; unsigned long long tc, td = 0;
		if (!g->cur || w != g->pw || h != g->ph) { free(g->cur); free(g->prev); g->cur = malloc((size_t)w * h * 4); g->prev = 0; g->pw = w; g->ph = h; }
		uint8_t *cur = g->cur, *prev = g->prev;
		for (int y = 0; y < h; y++) memcpy(cur + (size_t)y * w * 4, src + (size_t)y * bpr, (size_t)w * 4);
		if ((bi & 31) != 2) for (int i = 3; i < w * h * 4; i += 4) cur[i] = 255;       /* no premultiplied alpha: treat as opaque */
		if (!g->added) {
			struct cw_win_add a = { (unsigned)t->id, g->is_popup ? CW_KIND_POPUP : CW_KIND_TOPLEVEL, (unsigned)g->parent, w, h, 1000, 0, 0, 0, 0, g->px, g->py, (uint16_t)strlen(t->owner), (uint16_t)strlen(t->name) };
			char x[256]; memcpy(x, t->owner, a.applen); memcpy(x + a.applen, t->name, a.titlelen); send_msg(CW_WIN_ADD, &a, sizeof a, x, a.applen + a.titlelen); g->added = 1;
		}
		struct cw_rect r = { 0, 0, w, h }; int send = 1;
		if (prev) { int x0 = w, y0 = h, x1 = -1, y1 = -1;                  /* box of changed pixels since the last capture */
			for (int y = 0; y < h; y++) if (memcmp(cur + (size_t)y * w * 4, prev + (size_t)y * w * 4, (size_t)w * 4)) {
				int xa = 0, xb = w - 1; const uint32_t *c = (const void *)(cur + (size_t)y * w * 4), *p = (const void *)(prev + (size_t)y * w * 4);
				while (c[xa] == p[xa]) xa++; while (c[xb] == p[xb]) xb--; if (xa < x0) x0 = xa; if (xb > x1) x1 = xb; if (y < y0) y0 = y; y1 = y; }
			if (x1 < 0) { g->skipped++; send = 0; } else { r.x = x0; r.y = y0; r.w = x1 - x0 + 1; r.h = y1 - y0 + 1; } }
		tc = now_ns(); acc_copy += tc - tb;      /* copy out of the image and find the changed box */
		if (send) {
			struct cw_win_frame f = { (unsigned)t->id, w, h, CW_FMT_ARGB8888, 1, 0, now_ns(), g->input_ns }; g->input_ns = 0;
			size_t pxb = (size_t)r.w * r.h * 4; uint8_t *pk = malloc(pxb);
			for (int y = 0; y < r.h; y++) memcpy(pk + (size_t)y * r.w * 4, cur + ((size_t)(r.y + y) * w + r.x) * 4, (size_t)r.w * 4);
			struct cw_hdr hd = { (uint32_t)(sizeof f + sizeof r + pxb), CW_WIN_FRAME };
			if (wr(&hd, sizeof hd) || wr(&f, sizeof f) || wr(&r, sizeof r) || wr(pk, pxb)) { printf("host gone\n"); ok = 0; }
			td = now_ns(); acc_send += td - tc; acc_sent++;
			free(pk); g->frames++; g->bytes += sizeof f + sizeof r + pxb;
			if (!g->prev) g->prev = malloc((size_t)w * h * 4); memcpy(g->prev, cur, (size_t)w * h * 4);
		}
	return ok;
}
static int stream_one(struct gw *g) {
	struct target *t = &g->t; unsigned long long ta = now_ns(), tb;
	CFTypeRef img = CGWindowListCreateImage(nullrect, 8 /* only this window */, (unsigned)t->id, 1 | 16 /* ignore framing, nominal (1x) resolution */);
	for (int retry = 0; !img && retry < 20; retry++) { usleep(100000); img = CGWindowListCreateImage(nullrect, 8, (unsigned)t->id, 1 | 16); }   /* right after a move or resize the first image can be missing */
	if (!img) { printf("window %d: capture returned nothing (gone?)\n", t->id); send_msg(CW_WIN_REMOVE, &(struct cw_win_remove){ (unsigned)t->id }, sizeof(struct cw_win_remove), 0, 0); g->dead = 1; return 1; }
	int w = (int)CGImageGetWidth(img), h = (int)CGImageGetHeight(img), bpr = (int)CGImageGetBytesPerRow(img); unsigned bi = CGImageGetBitmapInfo(img), ok = 1;
	CFTypeRef data = CGDataProviderCopyData(CGImageGetDataProvider(img)); const unsigned char *src = data ? CFDataGetBytePtr(data) : 0;
	tb = now_ns(); acc_cap += tb - ta; acc_caps++;     /* capture = the system call plus getting at its bytes */
	if (g->frames == 0 && !g->added) printf("window %d: first image %dx%d, %d bits per pixel, bytes per row %d, bitmap info 0x%x\n", t->id, w, h, (int)CGImageGetBitsPerPixel(img), bpr, bi);
	if (src && CGImageGetBitsPerPixel(img) == 32 && w > 0 && h > 0) ok = emit(g, src, w, h, bpr, bi, tb);
	else if (g->frames == 0) printf("window %d: unusable image format\n", t->id);
	if (data) CFRelease(data); CFRelease(img); return ok;
}


/* ---- input: host events become public CoreGraphics events (needs the Accessibility grant) ---- */
static const short evdev_to_vk[128] = {
	[1] = 53, [2] = 18, [3] = 19, [4] = 20, [5] = 21, [6] = 23, [7] = 22, [8] = 26, [9] = 28, [10] = 25, [11] = 29, [12] = 27, [13] = 24, [14] = 51, [15] = 48,
	[16] = 12, [17] = 13, [18] = 14, [19] = 15, [20] = 17, [21] = 16, [22] = 32, [23] = 34, [24] = 31, [25] = 35, [26] = 33, [27] = 30, [28] = 36, [29] = 59,
	[30] = 0, [31] = 1, [32] = 2, [33] = 3, [34] = 5, [35] = 4, [36] = 38, [37] = 40, [38] = 37, [39] = 41, [40] = 39, [41] = 50, [42] = 56, [43] = 42,
	[44] = 6, [45] = 7, [46] = 8, [47] = 9, [48] = 11, [49] = 45, [50] = 46, [51] = 43, [52] = 47, [53] = 44, [54] = 60, [56] = 58, [57] = 49, [58] = 57,
	[59] = 122, [60] = 120, [61] = 99, [62] = 118, [63] = 96, [64] = 97, [65] = 98, [66] = 100, [67] = 101, [68] = 109, [87] = 103, [88] = 111,
	[97] = 62, [100] = 61, [102] = 115, [103] = 126, [104] = 116, [105] = 123, [106] = 124, [107] = 119, [108] = 125, [109] = 121, [111] = 117, [125] = 55, [126] = 54 };
static unsigned long long kflags;       /* modifier flags currently held */
static int buttons_down;                /* bit 0 left, 1 right, 2 other */
static int last_x, last_y, clicks; static unsigned long long last_click_ns; static int last_click_x, last_click_y, last_click_btn;
static void post(CFTypeRef ev) { if (ev) { CGEventPost(0 /* HID event tap */, ev); CFRelease(ev); } }
static void refresh_origin(struct gw *g) {      /* where the window really is: its own content (0,0) */
	if (!g->ax) return; CFTypeRef kp = CFStringCreateWithCString(0, "AXPosition", 0x08000100), pv = 0; struct pt p = { g->slot * 960.0, 30 };
	if (AXUIElementCopyAttributeValue(g->ax, kp, &pv) == 0 && pv) AXValueGetValue(pv, 1, &p); g->ox = (int)p.x; g->oy = (int)p.y; g->pos_ns = now_ns();
}
static void raise_window(struct gw *g) {
	if (!g->ax) return; CFTypeRef kf = CFStringCreateWithCString(0, "AXFrontmost", 0x08000100), kr = CFStringCreateWithCString(0, "AXRaise", 0x08000100);
	AXRef app = AXUIElementCreateApplication(g->t.pid); if (app && kTrue) AXUIElementSetAttributeValue(app, kf, kTrue); AXUIElementPerformAction(g->ax, kr); refresh_origin(g);
}
static void do_pointer(struct gw *g, const struct cw_pointer *m) {
	if ((!g->ax && !g->is_popup) || !CGEventCreateMouseEvent) return; if (now_ns() - g->pos_ns > 1000000000ull) refresh_origin(g);
	struct pt at = { g->ox + last_x, g->oy + last_y }; g->input_ns = m->ts_ns;
	if (m->type == CW_PTR_ENTER || m->type == CW_PTR_MOTION) {
		last_x = m->x; last_y = m->y; at.x = g->ox + last_x; at.y = g->oy + last_y;
		post(CGEventCreateMouseEvent(0, buttons_down & 1 ? 6 : buttons_down & 2 ? 7 : buttons_down & 4 ? 27 : 5, at, buttons_down & 2 ? 1 : buttons_down & 4 ? 2 : 0));
	} else if (m->type == CW_PTR_BUTTON) {      /* evdev: BTN_LEFT 0x110, BTN_RIGHT 0x111, BTN_MIDDLE 0x112 */
		int b = m->button == 0x110 ? 0 : m->button == 0x111 ? 1 : 2, down = m->state != 0; unsigned long long n = now_ns();
		if (down) { int dx = last_x - last_click_x, dy = last_y - last_click_y; clicks = (b == last_click_btn && n - last_click_ns < 400000000ull && dx < 5 && dx > -5 && dy < 5 && dy > -5) ? clicks + 1 : 1;
			last_click_ns = n; last_click_x = last_x; last_click_y = last_y; last_click_btn = b; buttons_down |= 1 << b; } else buttons_down &= ~(1 << b);
		CFTypeRef ev = CGEventCreateMouseEvent(0, b == 0 ? (down ? 1 : 2) : b == 1 ? (down ? 3 : 4) : (down ? 25 : 26), at, b == 0 ? 0 : b == 1 ? 1 : 2);
		if (ev) { CGEventSetIntegerValueField(ev, 1 /* click state */, clicks); post(ev); }
	} else if (m->type == CW_PTR_AXIS && CGEventCreateScrollWheelEvent2) {
		post(CGEventCreateMouseEvent(0, 5, at, 0));      /* the wheel acts where the pointer is */
		post(CGEventCreateScrollWheelEvent2(0, 0 /* pixels */, 2, -m->dy256 / 256, -m->dx256 / 256, 0));
	}
}
static void do_key(struct gw *g, const struct cw_key *m) {
	if (!CGEventCreateKeyboardEvent || m->code >= 128 || (evdev_to_vk[m->code] == 0 && m->code != 30)) return; g->input_ns = m->ts_ns; int vk = evdev_to_vk[m->code], down = m->state != 0;
	unsigned long long f = vk == 56 || vk == 60 ? 0x20000ull : vk == 59 || vk == 62 ? 0x40000ull : vk == 58 || vk == 61 ? 0x80000ull : vk == 55 || vk == 54 ? 0x100000ull : vk == 57 ? 0x10000ull : 0;
	if (f) { if (vk == 57) { if (down) kflags ^= f; } else if (down) kflags |= f; else kflags &= ~f; }
	CFTypeRef ev = CGEventCreateKeyboardEvent(0, (unsigned short)vk, (unsigned char)down); if (ev) { CGEventSetFlags(ev, kflags); post(ev); }
}


/* ---- ScreenCaptureKit, public API reached through the Objective-C runtime (no SDK headers, no Objective-C compiler) ---- */
typedef void *id; typedef void *SEL;
static void *objc_lib; static void *objc_msgSend_p;
static id (*objc_getClass)(const char *); static SEL (*sel_registerName)(const char *); static void *(*objc_getProtocol)(const char *);
static id (*objc_allocateClassPair)(id, const char *, size_t); static int (*class_addMethod)(id, SEL, void *, const char *); static void (*objc_registerClassPair)(id); static int (*class_addProtocol)(id, void *);
static void *(*dispatch_queue_create)(const char *, void *); static void *(*dispatch_semaphore_create)(long); static long (*dispatch_semaphore_wait)(void *, unsigned long long); static long (*dispatch_semaphore_signal)(void *);
static CFTypeRef (*CMSampleBufferGetImageBuffer)(CFTypeRef); static int (*CVPixelBufferLockBaseAddress)(CFTypeRef, unsigned long long), (*CVPixelBufferUnlockBaseAddress)(CFTypeRef, unsigned long long);
static void *(*CVPixelBufferGetBaseAddress)(CFTypeRef); static size_t (*CVPixelBufferGetBytesPerRow)(CFTypeRef), (*CVPixelBufferGetWidth)(CFTypeRef), (*CVPixelBufferGetHeight)(CFTypeRef);
static int (*CFRunLoopRunInMode)(CFTypeRef, double, unsigned char); static CFTypeRef kRunLoopMode;
int pipe(int *);
static int use_display, count_only, use_sck, g_fps = 5, wake[2], wake_pending; static unsigned long long acc_cb_ns, acc_cb_n;
struct cmtime { long long value; int timescale; unsigned flags; long long epoch; };
struct blk { void *isa; int flags, reserved; void *invoke; void *desc; };
static struct { unsigned long reserved, size; } bdesc = { 0, sizeof(struct blk) };
static struct blk *mkblock(void *invoke) { struct blk *b = malloc(sizeof *b); void **isa = dlsym((void *)-2, "_NSConcreteGlobalBlock"); b->isa = isa; b->flags = 1 << 28; b->reserved = 0; b->invoke = invoke; b->desc = &bdesc; return b; }
static id m0(id o, const char *sel) { return ((id (*)(id, SEL))objc_msgSend_p)(o, sel_registerName(sel)); }
static id m1(id o, const char *sel, id a) { return ((id (*)(id, SEL, id))objc_msgSend_p)(o, sel_registerName(sel), a); }
static void mu(id o, const char *sel, unsigned long a) { ((void (*)(id, SEL, unsigned long))objc_msgSend_p)(o, sel_registerName(sel), a); }
static unsigned long mcount(id o, const char *sel) { return ((unsigned long (*)(id, SEL))objc_msgSend_p)(o, sel_registerName(sel)); }
static const char *errtext(id err) { return err ? (const char *)m0(m0(err, "localizedDescription"), "UTF8String") : "(no error)"; }
static void *sem_done; static id g_content, g_err;
static void content_done(struct blk *b, id content, id err) { (void)b; g_content = content ? m0(content, "retain") : 0; g_err = err ? m0(err, "retain") : 0; dispatch_semaphore_signal(sem_done); }
static void start_done(struct blk *b, id err) { (void)b; g_err = err ? m0(err, "retain") : 0; dispatch_semaphore_signal(sem_done); }
static id out_obj, out_queue;
/* hand a w x h piece of a captured frame (starting at x0,y0) to the main loop through the window's hand-over buffer */
static void publish(struct gw *g, const unsigned char *base, int bpr, int x0, int y0, int w, int h, unsigned long long my) {
	if (w <= 0 || h <= 0) return;
	while (__atomic_exchange_n(&g->slock, 1, __ATOMIC_ACQUIRE)) { }
	if (my < g->pub) { __atomic_store_n(&g->slock, 0, __ATOMIC_RELEASE); return; }   /* a newer frame is already out */
	g->pub = my;
	if (g->scap < (size_t)w * h * 4) { free(g->sbuf); g->scap = (size_t)w * h * 4; g->sbuf = malloc(g->scap); }
	for (int y = 0; y < h; y++) memcpy(g->sbuf + (size_t)y * w * 4, base + (size_t)(y0 + y) * bpr + (size_t)x0 * 4, (size_t)w * 4);
	g->sw = w; g->sh = h; g->sfresh = 1; __atomic_store_n(&g->slock, 0, __ATOMIC_RELEASE);
}
static unsigned long long disp_seq;
/* runs on SCK's queue: cut the new frame into the windows' hand-over buffers and wake the main loop */
static void out_cb(id self, SEL cmd, id stream, CFTypeRef sb, long type) {
	(void)self; (void)cmd; if (type != 0 || !sb) return; unsigned long long a = now_ns();
	struct gw *g = 0; for (int i = 0; i < ngw; i++) if (gws[i].stream == stream) g = &gws[i]; if (!g) return;
	unsigned long long my = use_display ? __atomic_add_fetch(&disp_seq, 1, __ATOMIC_RELAXED) : __atomic_add_fetch(&g->seq, 1, __ATOMIC_RELAXED);
	CFTypeRef pb = CMSampleBufferGetImageBuffer(sb); if (!pb) return;       /* idle frames carry no image */
	if (count_only) { __atomic_fetch_add(&acc_cb_n, 1, __ATOMIC_RELAXED); return; }       /* how fast does SCK deliver when nobody reads the pixels? */
	unsigned long long l0 = now_ns(); CVPixelBufferLockBaseAddress(pb, 1); unsigned long long l1 = now_ns();
	int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb), bpr = (int)CVPixelBufferGetBytesPerRow(pb); const unsigned char *base = CVPixelBufferGetBaseAddress(pb);
	if (base && w > 0 && h > 0) {
		if (use_display) { for (int i = 0; i < ngw; i++) { struct gw *k = &gws[i]; if (k->dead || !k->added_ok) continue;
				int x0 = k->ox < 0 ? 0 : k->ox, y0 = k->oy < 0 ? 0 : k->oy, cw = k->cw, ch = k->ch; if (x0 + cw > w) cw = w - x0; if (y0 + ch > h) ch = h - y0; publish(k, base, bpr, x0, y0, cw, ch, my); } }
		else publish(g, base, bpr, 0, 0, w, h, my);
		static int dbg; if (dbg++ % 40 == 5) printf("dbg: lock %.1f ms (%dx%d)\n", (l1 - l0) / 1e6, w, h);
		if (!__atomic_exchange_n(&wake_pending, 1, __ATOMIC_ACQ_REL)) write(wake[1], "x", 1);
	}
	CVPixelBufferUnlockBaseAddress(pb, 1); __atomic_fetch_add(&acc_cb_ns, now_ns() - a, __ATOMIC_RELAXED); __atomic_fetch_add(&acc_cb_n, 1, __ATOMIC_RELAXED);
}
static id make_config(int w, int h, int fps) {
	id conf = m0(m0(objc_getClass("SCStreamConfiguration"), "alloc"), "init");
	mu(conf, "setWidth:", (unsigned long)w); mu(conf, "setHeight:", (unsigned long)h); mu(conf, "setPixelFormat:", 0x42475241 /* 'BGRA' */); mu(conf, "setShowsCursor:", 0); mu(conf, "setQueueDepth:", 8);
	struct cmtime iv = { 1, fps, 1, 0 }; ((void (*)(id, SEL, struct cmtime))objc_msgSend_p)(conf, sel_registerName("setMinimumFrameInterval:"), iv);
	return conf;
}
static int sck_init(void) {
	void *sck = dlopen("/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit", 2), *cm = dlopen("/System/Library/Frameworks/CoreMedia.framework/CoreMedia", 2), *cv = dlopen("/System/Library/Frameworks/CoreVideo.framework/CoreVideo", 2);
	objc_lib = dlopen("/usr/lib/libobjc.A.dylib", 2); if (!sck || !cm || !cv || !objc_lib) { printf("sck: cannot load frameworks\n"); return 0; }
	objc_msgSend_p = dlsym(objc_lib, "objc_msgSend"); LOAD(objc_lib, objc_getClass); LOAD(objc_lib, sel_registerName); LOAD(objc_lib, objc_getProtocol); LOAD(objc_lib, objc_allocateClassPair); LOAD(objc_lib, class_addMethod); LOAD(objc_lib, objc_registerClassPair); LOAD(objc_lib, class_addProtocol);
	void *sys = (void *)-2; LOAD(sys, dispatch_queue_create); LOAD(sys, dispatch_semaphore_create); LOAD(sys, dispatch_semaphore_wait); LOAD(sys, dispatch_semaphore_signal);
	LOAD(cm, CMSampleBufferGetImageBuffer); LOAD(cv, CVPixelBufferLockBaseAddress); LOAD(cv, CVPixelBufferUnlockBaseAddress); LOAD(cv, CVPixelBufferGetBaseAddress); LOAD(cv, CVPixelBufferGetBytesPerRow); LOAD(cv, CVPixelBufferGetWidth); LOAD(cv, CVPixelBufferGetHeight);
	LOAD(cf, CFRunLoopRunInMode); { CFTypeRef *pm = dlsym(cf, "kCFRunLoopDefaultMode"); kRunLoopMode = pm ? *pm : 0; }
	if (!objc_msgSend_p || !objc_getClass("SCStream") || !dispatch_queue_create || !CMSampleBufferGetImageBuffer || !CVPixelBufferGetBaseAddress) { printf("sck: missing entry points\n"); return 0; }
	if (pipe(wake) != 0) return 0;
	id cls = objc_allocateClassPair(objc_getClass("NSObject"), "CoronaOut", 0); class_addMethod(cls, sel_registerName("stream:didOutputSampleBuffer:ofType:"), (void *)out_cb, "v@:@@q");
	void *proto = objc_getProtocol("SCStreamOutput"); if (proto) class_addProtocol(cls, proto); else printf("sck: protocol SCStreamOutput not found (continuing)\n");
	objc_registerClassPair(cls); out_obj = m0(m0(cls, "alloc"), "init"); { void *conc = dlsym((void *)-2, "_dispatch_queue_attr_concurrent"); out_queue = dispatch_queue_create("corona.sck", conc); printf("sck: callback queue is %s\n", conc ? "concurrent" : "serial"); }
	sem_done = dispatch_semaphore_create(0);
	((void (*)(id, SEL, char, char, void *))objc_msgSend_p)(objc_getClass("SCShareableContent"), sel_registerName("getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler:"), 0, 0, mkblock((void *)content_done));
	for (int i = 0; i < 200; i++) { CFRunLoopRunInMode(kRunLoopMode, 0.05, 0); if (dispatch_semaphore_wait(sem_done, 0) == 0) break; }   /* DISPATCH_TIME_NOW: just test it */
	if (!g_content) { printf("sck: no shareable content: %s\n", errtext(g_err)); return 0; }
	return 1;
}
static int sck_start(struct gw *g, int fps) {
	id wins = m0(g_content, "windows"); unsigned long n = mcount(wins, "count"); id win = 0;
	for (unsigned long i = 0; i < n; i++) { id w = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(wins, sel_registerName("objectAtIndex:"), i);
		if (((unsigned (*)(id, SEL))objc_msgSend_p)(w, sel_registerName("windowID")) == (unsigned)g->t.id) win = w; }
	if (!win) { printf("window %d: sck does not list it (%lu windows)\n", g->t.id, n); return 0; }
	id filter; int cw = (int)g->t.w, ch = (int)g->t.h;
	if (use_display) { id ds = m0(g_content, "displays"); id d0 = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(ds, sel_registerName("objectAtIndex:"), 0);
		cw = (int)mcount(d0, "width"); ch = (int)mcount(d0, "height"); printf("sck: capturing the whole display %dx%d\n", cw, ch);
		filter = ((id (*)(id, SEL, id, id))objc_msgSend_p)(m0(objc_getClass("SCContentFilter"), "alloc"), sel_registerName("initWithDisplay:excludingWindows:"), d0, m0(objc_getClass("NSArray"), "array")); }
	else filter = m1(m0(objc_getClass("SCContentFilter"), "alloc"), "initWithDesktopIndependentWindow:", win);
	g->sconf = make_config(cw, ch, fps);
	id stream = ((id (*)(id, SEL, id, id, id))objc_msgSend_p)(m0(objc_getClass("SCStream"), "alloc"), sel_registerName("initWithFilter:configuration:delegate:"), filter, g->sconf, 0);
	id err = 0; g->stream = stream;
	int ok = ((int (*)(id, SEL, id, long, id, id *))objc_msgSend_p)(stream, sel_registerName("addStreamOutput:type:sampleHandlerQueue:error:"), out_obj, 0, out_queue, &err);
	if (!ok) { printf("window %d: sck addStreamOutput failed: %s\n", g->t.id, errtext(err)); g->stream = 0; return 0; }
	g_err = 0; ((void (*)(id, SEL, void *))objc_msgSend_p)(stream, sel_registerName("startCaptureWithCompletionHandler:"), mkblock((void *)start_done));
	for (int i = 0; i < 100; i++) { CFRunLoopRunInMode(kRunLoopMode, 0.05, 0); if (dispatch_semaphore_wait(sem_done, 0) == 0) break; }
	if (g_err) { printf("window %d: sck start failed: %s\n", g->t.id, errtext(g_err)); g->stream = 0; return 0; }
	printf("window %d: ScreenCaptureKit stream started at up to %d fps\n", g->t.id, fps); return 1;
}
static void sck_resize(struct gw *g, int w, int h) { int fps = g_fps;          /* the window got a new size: tell the stream */
	if (!g->stream) return; id conf = make_config(w, h, fps); g->sconf = conf;
	((void (*)(id, SEL, id, void *))objc_msgSend_p)(g->stream, sel_registerName("updateConfiguration:completionHandler:"), conf, mkblock((void *)start_done));
}
static int stream_sck(struct gw *g) {
	int got = 0; while (__atomic_exchange_n(&g->slock, 1, __ATOMIC_ACQUIRE)) { }
	if (g->sfresh) { unsigned char *tb = g->sbuf; g->sbuf = g->mbuf; g->mbuf = tb; size_t tc = g->scap; g->scap = g->mcap; g->mcap = tc; g->mw = g->sw; g->mh = g->sh; g->sfresh = 0; got = 1; }
	__atomic_store_n(&g->slock, 0, __ATOMIC_RELEASE); if (!got) return 1;
	unsigned long long tb0 = now_ns(); acc_caps++; return emit(g, g->mbuf, g->mw, g->mh, g->mw * 4, 2, tb0);
}


/* ---- windows coming and going: popups (menus, popovers, context menus), closing, quitting ---- */
static void key_tap(int vk) { CFTypeRef d = CGEventCreateKeyboardEvent(0, (unsigned short)vk, 1), u = CGEventCreateKeyboardEvent(0, (unsigned short)vk, 0); post(d); usleep(20000); post(u); }

/* A menu's window is bigger than the menu: it includes the shadow (measured: 75 points each side). The visible menu is the AXMenu
 * the app exposes; use its frame so the popup surface is just the menu. Returns 0 if the app shows none inside these bounds. */
static int ax_menu_frame(int pid, double bx, double by, double bw, double bh, double *mx, double *my, double *mw, double *mh) {
	(void)pid; if (!AXUIElementCreateSystemWide || !AXUIElementCopyElementAtPosition) return 0;
	AXRef sys = AXUIElementCreateSystemWide(), el = 0; if (!sys || AXUIElementCopyElementAtPosition(sys, (float)(bx + bw / 2), (float)(by + bh / 2), &el) != 0 || !el) return 0;
	CFTypeRef krole = CFStringCreateWithCString(0, "AXRole", 0x08000100), kpar = CFStringCreateWithCString(0, "AXParent", 0x08000100), kpos = CFStringCreateWithCString(0, "AXPosition", 0x08000100), ksz = CFStringCreateWithCString(0, "AXSize", 0x08000100);
	for (int depth = 0; depth < 6 && el; depth++) {         /* from the item under the window's centre up to its menu */
		CFTypeRef role = 0, pv = 0, sv = 0; char rs[64] = ""; struct pt p = { 0, 0 }, z = { 0, 0 };
		if (AXUIElementCopyAttributeValue(el, krole, &role) == 0 && role) CFStringGetCString(role, rs, sizeof rs, 0x08000100);
		if (!strcmp(rs, "AXMenu") && AXUIElementCopyAttributeValue(el, kpos, &pv) == 0 && pv && AXValueGetValue(pv, 1, &p) && AXUIElementCopyAttributeValue(el, ksz, &sv) == 0 && sv && AXValueGetValue(sv, 2, &z)
		    && p.x >= bx - 2 && p.y >= by - 2 && p.x + z.x <= bx + bw + 2 && p.y + z.y <= by + bh + 2) { *mx = p.x; *my = p.y; *mw = z.x; *mh = z.y; return 1; }
		CFTypeRef par = 0; if (AXUIElementCopyAttributeValue(el, kpar, &par) != 0) break; el = par;
	}
	return 0;
}
static void remove_win(struct gw *g, const char *why) {
	if (g->added) { unsigned id = (unsigned)g->t.id; send_msg(CW_WIN_REMOVE, &id, sizeof id, 0, 0); }
	printf("%s %d (%s): removed\n", g->is_popup ? "popup" : "window", g->t.id, why); g->dead = 1; g->added_ok = 0;
}
static void close_window(struct gw *g) {        /* the compositor's close button: press the window's own close button, as a click would */
	if (!g->ax) { printf("window %d: no accessibility element, cannot close it\n", g->t.id); return; }
	CFTypeRef kc = CFStringCreateWithCString(0, "AXCloseButton", 0x08000100), ka = CFStringCreateWithCString(0, "AXPress", 0x08000100), b = 0;
	int e = AXUIElementCopyAttributeValue(g->ax, kc, &b); int e2 = b ? AXUIElementPerformAction(b, ka) : -1;
	printf("window %d: close requested by the host, close button: copy %d, press %d\n", g->t.id, e, e2);
}
static struct gw *new_popup(void) {
	for (int i = 0; i < MAXW; i++) if (gws[i].is_popup && gws[i].dead) { struct gw *g = &gws[i]; free(g->cur); free(g->prev); free(g->sbuf); free(g->mbuf); memset(g, 0, sizeof *g); g->is_popup = 1; return g; }
	return 0;
}
static unsigned long long last_scan;
static void scan_windows(void) {
	if (now_ns() - last_scan < 150000000ull) return; last_scan = now_ns();
	CFTypeRef kNum = key("kCGWindowNumber"), kOwner = key("kCGWindowOwnerName"), kName = key("kCGWindowName"), kPid = key("kCGWindowOwnerPID"), kLayer = key("kCGWindowLayer"), kBounds = key("kCGWindowBounds");
	CFTypeRef list = CGWindowListCopyWindowInfo(1 | 16, 0); if (!list) return; CFIndex n = CFArrayGetCount(list);
	CFTypeRef kx = CFStringCreateWithCString(0, "X", 0x08000100), ky = CFStringCreateWithCString(0, "Y", 0x08000100), kw = CFStringCreateWithCString(0, "Width", 0x08000100), kh = CFStringCreateWithCString(0, "Height", 0x08000100);
	char seen[MAXW] = { 0 };
	for (CFIndex i = 0; i < n; i++) {
		CFTypeRef d = CFArrayGetValueAtIndex(list, i); double id = 0, pid = 0, layer = 0, x = 0, y = 0, w = 0, h = 0; char owner[96], name[160];
		num(d, kNum, &id); num(d, kPid, &pid); num(d, kLayer, &layer); str(d, kOwner, owner, sizeof owner); str(d, kName, name, sizeof name);
		CFTypeRef b = CFDictionaryGetValue(d, kBounds); if (b) { num(b, kx, &x); num(b, ky, &y); num(b, kw, &w); num(b, kh, &h); }
		struct gw *known = 0; for (int k = 0; k < ngw; k++) if (!gws[k].dead && gws[k].t.id == (int)id) known = &gws[k];
		if (known) { seen[known - gws] = 1; if (known->is_popup) { known->ox = (int)x + known->ix; known->oy = (int)y + known->iy; if (!known->trimmed) { known->cw = (int)w; known->ch = (int)h; } known->px = known->ox - gws[known->parent_slot].ox; known->py = known->oy - gws[known->parent_slot].oy; } continue; }
		if (layer <= 0 || w < 24 || h < 16) continue;          /* a popup belongs to a window we stream: same process, above the normal layer */
		struct gw *par = 0; for (int k = 0; k < MAXTOP; k++) if (!gws[k].dead && gws[k].t.pid == (int)pid) par = &gws[k];
		if (!par || !par->added) continue;
		struct gw *g = new_popup(); if (!g) continue;
		g->t.id = (int)id; g->t.pid = (int)pid; g->t.x = x; g->t.y = y; g->t.w = w; g->t.h = h; memcpy(g->t.owner, owner, sizeof owner); memcpy(g->t.name, name, sizeof name);
		g->parent = par->t.id; g->parent_slot = (int)(par - gws); g->slot = par->slot; g->ox = (int)x; g->oy = (int)y; g->cw = (int)w; g->ch = (int)h;
		{ double mx, my, mw, mh; if (ax_menu_frame((int)pid, x, y, w, h, &mx, &my, &mw, &mh)) { g->ix = (int)(mx - x); g->iy = (int)(my - y); g->ox = (int)mx; g->oy = (int)my; g->cw = (int)mw; g->ch = (int)mh; g->trimmed = 1; printf("popup %d: the menu itself is %dx%d at (%d,%d), the rest of the window is shadow\n", (int)id, g->cw, g->ch, g->ox, g->oy); } else printf("popup %d: no AXMenu found, using the whole window with its shadow\n", (int)id); }
		g->px = g->ox - par->ox; g->py = g->oy - par->oy;
		printf("popup %d appeared: layer %d, window %dx%d at (%d,%d), inside window %d at (%d,%d)\n", (int)id, (int)layer, (int)w, (int)h, (int)x, (int)y, g->parent, g->px, g->py);
		seen[g - gws] = 1; g->added_ok = 1;
	}
	CFRelease(list);
	for (int k = 0; k < ngw; k++) if (!gws[k].dead && !seen[k] && gws[k].added_ok) remove_win(&gws[k], gws[k].is_popup ? "it went away" : "the window closed or the app quit");
}

/* messages from the host: 0 = the host closed or asked to stop */
static int handle_host(void) {
	struct pollfd p = { fd, 1, 0 };
	while (poll(&p, 1, 0) > 0 && (p.revents & 1)) {
		struct cw_hdr hd; char buf[256]; if (read(fd, &hd, sizeof hd) != sizeof hd) { printf("host closed\n"); return 0; }
		if (hd.len > sizeof buf) return 0; if (hd.len) { size_t got = 0; while (got < hd.len) { ssize_t k = read(fd, buf + got, hd.len - got); if (k <= 0) return 0; got += (size_t)k; } }
		unsigned id = hd.len >= 4 ? *(unsigned *)buf : 0; struct gw *g = 0; for (int i = 0; i < ngw; i++) if ((unsigned)gws[i].t.id == id) g = &gws[i];
		if (hd.type == CW_PING && hd.len >= sizeof(struct cw_ping)) { struct cw_ping pg; memcpy(&pg, buf, sizeof pg); pg.guest_ns = now_ns(); send_msg(CW_PONG, &pg, sizeof pg, 0, 0); continue; }
		if (hd.type == CW_CLOSE) { if (g && !g->is_popup) close_window(g); }
		else if (hd.type == CW_POPUP_DONE) { if (g && g->is_popup) { printf("popup %u: dismissed by the host, sending Escape\n", id); key_tap(53); } }
		else if (hd.type == CW_POINTER && hd.len >= sizeof(struct cw_pointer) && g) do_pointer(g, (const void *)buf);
		else if (hd.type == CW_KEY && hd.len >= sizeof(struct cw_key) && g) do_key(g, (const void *)buf);
		else if (hd.type == CW_FOCUS && hd.len >= sizeof(struct cw_focus) && g) { if (((struct cw_focus *)buf)->focused) { int pop = 0; for (int k = 0; k < ngw; k++) if (gws[k].is_popup && !gws[k].dead && gws[k].parent == (int)id) pop = 1;
			if (pop) printf("window %u: keyboard focus, not raising: it has a popup open (raising would close the menu)\n", id); else { printf("window %u: keyboard focus, raising\n", id); raise_window(g); } } }
		else if (hd.type == CW_CONFIGURE && hd.len >= sizeof(struct cw_configure) && g) {
			struct cw_configure c; memcpy(&c, buf, sizeof c); int rw = 0, rh = 0, err = -1; unsigned long long a = now_ns();
			if (g->ax) err = ax_resize(g->ax, g->slot, c.w, c.h, &rw, &rh); else { rw = (int)g->t.w; rh = (int)g->t.h; }
			printf("window %u: configure %dx%d -> app has %dx%d (AX error %d, %llu ms)\n", id, c.w, c.h, rw, rh, err, (now_ns() - a) / 1000000); refresh_origin(g); g->cw = rw; g->ch = rh; if (use_sck && !use_display && err == 0) sck_resize(g, rw, rh);
			struct cw_win_geom ge = { id, rw, rh, 1000 }; send_msg(CW_WIN_GEOM, &ge, sizeof ge, 0, 0);
		} else printf("host message type %u (%u bytes), ignored\n", hd.type, hd.len);
	}
	return 1;
}

int main(int argc, char **argv) {
	if (argc < 2) { printf("usage: winstream OWNER|#ID... [fps=5] [host=10.0.2.2] [port=7077] [secs=60]\n"); return 2; }
	int fps = 5, port = 7077, secs = 60; unsigned char ip[4] = { 10, 0, 2, 2 }; const char *want[MAXW]; int nwant = 0;
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "sck=1")) use_sck = 1; else if (!strcmp(argv[i], "sck=display")) { use_sck = 1; use_display = 1; } else if (!strcmp(argv[i], "sck=displaycount")) { use_sck = 1; count_only = 1; use_display = 1; } else if (!strcmp(argv[i], "sck=count")) { use_sck = 1; count_only = 1; } else if (!memcmp(argv[i], "fps=", 4)) fps = atoi(argv[i] + 4); else if (!memcmp(argv[i], "port=", 5)) port = atoi(argv[i] + 5);
		else if (!memcmp(argv[i], "secs=", 5)) secs = atoi(argv[i] + 5);
		else if (!memcmp(argv[i], "host=", 5)) { const char *s = argv[i] + 5; for (int k = 0; k < 4; k++) { ip[k] = (unsigned char)atoi(s); while (*s && *s != '.') s++; if (*s) s++; } }
		else if (nwant < MAXW) want[nwant++] = argv[i];
	}
	cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", 2); cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", 2);
	ax = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", 2);
	if (!cf || !cg || !ax) { printf("cannot load frameworks\n"); return 1; }
	LOAD(ax, AXUIElementCreateApplication); LOAD(ax, AXUIElementCopyAttributeValue); LOAD(ax, AXUIElementSetAttributeValue); LOAD(ax, AXValueCreate); LOAD(ax, AXValueGetValue); LOAD(ax, AXIsProcessTrusted);
	LOAD(cf, CFArrayGetCount); LOAD(cf, CFArrayGetValueAtIndex); LOAD(cf, CFDictionaryGetValue); LOAD(cf, CFStringGetCString); LOAD(cf, CFNumberGetValue);
	LOAD(cf, CFStringCreateWithCString); LOAD(cf, CFRelease); LOAD(cf, CFDataGetBytePtr); LOAD(cf, CFDataGetLength);
	LOAD(cg, CGWindowListCopyWindowInfo); LOAD(cg, CGWindowListCreateImage); LOAD(cg, CGImageGetWidth); LOAD(cg, CGImageGetHeight); LOAD(cg, CGImageGetBytesPerRow);
	LOAD(cg, CGImageGetBitsPerPixel); LOAD(cg, CGImageGetBitmapInfo); LOAD(cg, CGImageGetDataProvider); LOAD(cg, CGDataProviderCopyData);
	LOAD(cg, CGEventCreateMouseEvent); LOAD(cg, CGEventCreateKeyboardEvent); LOAD(cg, CGEventCreateScrollWheelEvent2); LOAD(cg, CGEventPost); LOAD(cg, CGEventSetFlags); LOAD(cg, CGEventSetIntegerValueField);
	LOAD(ax, AXUIElementPerformAction); LOAD(ax, AXUIElementCreateSystemWide); LOAD(ax, AXUIElementCopyElementAtPosition); { CFTypeRef *pt = dlsym(cf, "kCFBooleanTrue"); kTrue = pt ? *pt : 0; }
	LOAD(cg, CGPreflightScreenCaptureAccess); LOAD(cg, CGRequestScreenCaptureAccess);
	if (CGPreflightScreenCaptureAccess && !CGPreflightScreenCaptureAccess()) { printf("screen recording not granted yet: asking (grant it in System Settings, then run again)\n"); if (CGRequestScreenCaptureAccess) CGRequestScreenCaptureAccess(); }
	int trusted = AXIsProcessTrusted ? AXIsProcessTrusted() : 0;
	printf("accessibility: %s\n", trusted ? "trusted" : "NOT granted (resize and input will not work)");
	for (int i = 0; i < nwant; i++) {
		struct gw *g = &gws[ngw]; if (!find_window(want[i], &g->t)) { printf("no window found for \"%s\"\n", want[i]); continue; }
		g->slot = ngw; if (trusted) g->ax = find_ax_window(g->t.pid, &g->t);
		printf("window %d (slot %d): pid=%d %dx%d owner=\"%s\" title=\"%s\", accessibility element %s\n", g->t.id, g->slot, g->t.pid, (int)g->t.w, (int)g->t.h, g->t.owner, g->t.name, g->ax ? "found" : "not found");
		g->cw = (int)g->t.w; g->ch = (int)g->t.h;
		if (g->ax) { int rw, rh; ax_resize(g->ax, g->slot, (int)g->t.w, (int)g->t.h, &rw, &rh); g->cw = rw; g->ch = rh; refresh_origin(g); } g->added_ok = 1;   /* each in its own screen slot: an occluded window gives no image */
		ngw++;
	}
	if (!ngw) return 1;
	for (int i = ngw; i < MAXW; i++) gws[i].dead = gws[i].is_popup = 1;       /* the rest of the table is for popups, as they appear */
	int ntop = ngw; ngw = MAXW; (void)ntop;
	usleep(300000); g_fps = fps;
	if (use_sck) { if (!sck_init()) return 1; if (use_display) { if (!sck_start(&gws[0], fps)) return 1; for (int i = 1; i < ntop; i++) gws[i].stream = gws[0].stream; } else for (int i = 0; i < ntop; i++) if (!sck_start(&gws[i], fps)) gws[i].dead = 1; }
	fd = socket(2, 1, 0); struct { unsigned char len, fam; unsigned short port; unsigned char ip[4]; char zero[8]; } sa = { 16, 2, (unsigned short)(((port & 255) << 8) | (port >> 8)), { ip[0], ip[1], ip[2], ip[3] }, { 0 } };
	if (connect(fd, &sa, sizeof sa) != 0) { printf("cannot connect to the host %d.%d.%d.%d:%d: %s\n", ip[0], ip[1], ip[2], ip[3], port, strerror(*__error())); return 1; }
	struct cw_hello hello = { CW_VERSION, "winstream" }; send_msg(CW_HELLO, &hello, sizeof hello, 0, 0);
	unsigned long long t0 = now_ns(), last_perf = t0;
	while ((now_ns() - t0) / 1000000000ull < (unsigned long long)secs) {
		unsigned long long ts = now_ns(); int alive = 0;
		scan_windows();
		for (int i = 0; i < ngw; i++) { if (gws[i].dead) continue; if (!gws[i].is_popup) alive++; if (!(use_sck ? stream_sck(&gws[i]) : stream_one(&gws[i]))) goto done; }
		if (!alive) { printf("every streamed window is gone\n"); break; } if (!handle_host()) break;
		if (now_ns() - last_perf >= 2000000000ull) { double s = (now_ns() - last_perf) / 1e9; last_perf = now_ns();
			printf("perf: %.1f captures/s, %.1f frames sent/s | per capture: grab %.1f ms, copy+diff %.1f ms | per frame sent: write %.1f ms\n", acc_caps / s, acc_sent / s,
				acc_caps ? acc_cap / 1e6 / acc_caps : 0.0, acc_caps ? acc_copy / 1e6 / acc_caps : 0.0, acc_sent ? acc_send / 1e6 / acc_sent : 0.0); acc_cap = acc_copy = acc_send = acc_caps = acc_sent = 0;
			if (use_sck) { unsigned long long n = __atomic_exchange_n(&acc_cb_n, 0, __ATOMIC_RELAXED), ns = __atomic_exchange_n(&acc_cb_ns, 0, __ATOMIC_RELAXED); printf("perf: ScreenCaptureKit delivered %.1f frames/s, copy inside its callback %.1f ms each\n", n / s, n ? ns / 1e6 / n : 0.0); } }
		if (use_sck) { CFRunLoopRunInMode(kRunLoopMode, 0, 0);       /* SCK frames arrive by themselves: sleep until one does, or the host speaks */
			struct pollfd pf[2] = { { fd, 1, 0 }, { wake[0], 1, 0 } }; int r = poll(pf, 2, 10);
			if (r > 0 && (pf[1].revents & 1)) { char c[16]; read(wake[0], c, sizeof c); __atomic_store_n(&wake_pending, 0, __ATOMIC_RELEASE); }
			continue; }
		for (;;) {      /* wait for the next frame time, but answer the host at once, and capture soon after input */
			long long left = 1000000000ll / fps - (long long)(now_ns() - ts); if (left <= 0) break;
			struct pollfd pf = { fd, 1, 0 }; int r = poll(&pf, 1, (int)(left / 1000000) + 1);
			if (r > 0) { if (!handle_host()) goto done; usleep(30000); break; }
		}
	}
done:
	for (int i = 0; i < ngw; i++) if (gws[i].t.id) printf("window %d: sent %llu frames (%llu unchanged skipped), %llu kB\n", gws[i].t.id, gws[i].frames, gws[i].skipped, gws[i].bytes / 1000);
	return 0;
}
