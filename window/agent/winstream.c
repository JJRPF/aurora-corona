/* winstream: first real guest agent test. Finds one window (by owner name or id), captures it with
 * CGWindowListCreateImage (a public C API, still present in this macOS; ScreenCaptureKit replaces it later), and streams
 * it to the host (corona-win) with proto.h: WIN_ADD, then frames carrying one damage rectangle (the box that changed
 * since the previous capture). Own declarations only; every framework call is found with dlsym.
 * usage: winstream OWNER|#ID... [fps=5] [host=10.0.2.2] [port=7077] [secs=60]
 * Needs the Screen Recording permission for other apps' windows (the program asks once). */
typedef unsigned long size_t; typedef long ssize_t; typedef long CFIndex; typedef const void *CFTypeRef; typedef unsigned char Boolean;
#include "../proto.h"
extern int printf(const char *, ...); extern int strcmp(const char *, const char *); extern size_t strlen(const char *);
extern void *memcpy(void *, const void *, size_t); extern int memcmp(const void *, const void *, size_t);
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
#define MAXW 8
struct gw { struct target t; AXRef ax; int slot, added, dead; uint8_t *prev, *cur; int pw, ph; unsigned long long frames, bytes, skipped; };
static struct gw gws[MAXW]; static int ngw;
static struct CGRect nullrect = { __builtin_inf(), __builtin_inf(), 0, 0 };

/* capture one window and send what changed; returns 0 if the host is gone */
static int stream_one(struct gw *g) {
	struct target *t = &g->t;
	CFTypeRef img = CGWindowListCreateImage(nullrect, 8 /* only this window */, (unsigned)t->id, 1 | 16 /* ignore framing, nominal (1x) resolution */);
	for (int retry = 0; !img && retry < 20; retry++) { usleep(100000); img = CGWindowListCreateImage(nullrect, 8, (unsigned)t->id, 1 | 16); }   /* right after a move or resize the first image can be missing */
	if (!img) { printf("window %d: capture returned nothing (gone?)\n", t->id); send_msg(CW_WIN_REMOVE, &(struct cw_win_remove){ (unsigned)t->id }, sizeof(struct cw_win_remove), 0, 0); g->dead = 1; return 1; }
	int w = (int)CGImageGetWidth(img), h = (int)CGImageGetHeight(img), bpr = (int)CGImageGetBytesPerRow(img); unsigned bi = CGImageGetBitmapInfo(img), ok = 1;
	CFTypeRef data = CGDataProviderCopyData(CGImageGetDataProvider(img)); const unsigned char *src = data ? CFDataGetBytePtr(data) : 0;
	if (g->frames == 0 && !g->added) printf("window %d: first image %dx%d, %d bits per pixel, bytes per row %d, bitmap info 0x%x\n", t->id, w, h, (int)CGImageGetBitsPerPixel(img), bpr, bi);
	if (src && CGImageGetBitsPerPixel(img) == 32 && w > 0 && h > 0) {
		if (!g->cur || w != g->pw || h != g->ph) { free(g->cur); free(g->prev); g->cur = malloc((size_t)w * h * 4); g->prev = 0; g->pw = w; g->ph = h; }
		uint8_t *cur = g->cur, *prev = g->prev;
		for (int y = 0; y < h; y++) memcpy(cur + (size_t)y * w * 4, src + (size_t)y * bpr, (size_t)w * 4);
		if ((bi & 31) != 2) for (int i = 3; i < w * h * 4; i += 4) cur[i] = 255;       /* no premultiplied alpha: treat as opaque */
		if (!g->added) {
			struct cw_win_add a = { (unsigned)t->id, CW_KIND_TOPLEVEL, 0, w, h, 1000, 0, 0, 0, 0, 0, 0, (uint16_t)strlen(t->owner), (uint16_t)strlen(t->name) };
			char x[256]; memcpy(x, t->owner, a.applen); memcpy(x + a.applen, t->name, a.titlelen); send_msg(CW_WIN_ADD, &a, sizeof a, x, a.applen + a.titlelen); g->added = 1;
		}
		struct cw_rect r = { 0, 0, w, h }; int send = 1;
		if (prev) { int x0 = w, y0 = h, x1 = -1, y1 = -1;                  /* box of changed pixels since the last capture */
			for (int y = 0; y < h; y++) if (memcmp(cur + (size_t)y * w * 4, prev + (size_t)y * w * 4, (size_t)w * 4)) {
				int xa = 0, xb = w - 1; const uint32_t *c = (const void *)(cur + (size_t)y * w * 4), *p = (const void *)(prev + (size_t)y * w * 4);
				while (c[xa] == p[xa]) xa++; while (c[xb] == p[xb]) xb--; if (xa < x0) x0 = xa; if (xb > x1) x1 = xb; if (y < y0) y0 = y; y1 = y; }
			if (x1 < 0) { g->skipped++; send = 0; } else { r.x = x0; r.y = y0; r.w = x1 - x0 + 1; r.h = y1 - y0 + 1; } }
		if (send) {
			struct cw_win_frame f = { (unsigned)t->id, w, h, CW_FMT_ARGB8888, 1, 0, now_ns(), 0 };
			size_t pxb = (size_t)r.w * r.h * 4; uint8_t *pk = malloc(pxb);
			for (int y = 0; y < r.h; y++) memcpy(pk + (size_t)y * r.w * 4, cur + ((size_t)(r.y + y) * w + r.x) * 4, (size_t)r.w * 4);
			struct cw_hdr hd = { (uint32_t)(sizeof f + sizeof r + pxb), CW_WIN_FRAME };
			if (wr(&hd, sizeof hd) || wr(&f, sizeof f) || wr(&r, sizeof r) || wr(pk, pxb)) { printf("host gone\n"); ok = 0; }
			free(pk); g->frames++; g->bytes += sizeof f + sizeof r + pxb;
			if (!g->prev) g->prev = malloc((size_t)w * h * 4); memcpy(g->prev, cur, (size_t)w * h * 4);
		}
	} else if (g->frames == 0) printf("window %d: unusable image format\n", t->id);
	if (data) CFRelease(data); CFRelease(img); return ok;
}

/* messages from the host: 0 = the host closed or asked to stop */
static int handle_host(void) {
	struct pollfd p = { fd, 1, 0 };
	while (poll(&p, 1, 0) > 0 && (p.revents & 1)) {
		struct cw_hdr hd; char buf[256]; if (read(fd, &hd, sizeof hd) != sizeof hd) { printf("host closed\n"); return 0; }
		if (hd.len > sizeof buf) return 0; if (hd.len) { size_t got = 0; while (got < hd.len) { ssize_t k = read(fd, buf + got, hd.len - got); if (k <= 0) return 0; got += (size_t)k; } }
		unsigned id = hd.len >= 4 ? *(unsigned *)buf : 0; struct gw *g = 0; for (int i = 0; i < ngw; i++) if ((unsigned)gws[i].t.id == id) g = &gws[i];
		if (hd.type == CW_CLOSE) { printf("host asked to close window %u\n", id); if (g) g->dead = 1; }
		else if (hd.type == CW_CONFIGURE && hd.len >= sizeof(struct cw_configure) && g) {
			struct cw_configure c; memcpy(&c, buf, sizeof c); int rw = 0, rh = 0, err = -1; unsigned long long a = now_ns();
			if (g->ax) err = ax_resize(g->ax, g->slot, c.w, c.h, &rw, &rh); else { rw = (int)g->t.w; rh = (int)g->t.h; }
			printf("window %u: configure %dx%d -> app has %dx%d (AX error %d, %llu ms)\n", id, c.w, c.h, rw, rh, err, (now_ns() - a) / 1000000);
			struct cw_win_geom ge = { id, rw, rh, 1000 }; send_msg(CW_WIN_GEOM, &ge, sizeof ge, 0, 0);
		} else printf("host message type %u (%u bytes), ignored\n", hd.type, hd.len);
	}
	return 1;
}

int main(int argc, char **argv) {
	if (argc < 2) { printf("usage: winstream OWNER|#ID... [fps=5] [host=10.0.2.2] [port=7077] [secs=60]\n"); return 2; }
	int fps = 5, port = 7077, secs = 60; unsigned char ip[4] = { 10, 0, 2, 2 }; const char *want[MAXW]; int nwant = 0;
	for (int i = 1; i < argc; i++) {
		if (!memcmp(argv[i], "fps=", 4)) fps = atoi(argv[i] + 4); else if (!memcmp(argv[i], "port=", 5)) port = atoi(argv[i] + 5);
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
	LOAD(cg, CGPreflightScreenCaptureAccess); LOAD(cg, CGRequestScreenCaptureAccess);
	if (CGPreflightScreenCaptureAccess && !CGPreflightScreenCaptureAccess()) { printf("screen recording not granted yet: asking (grant it in System Settings, then run again)\n"); if (CGRequestScreenCaptureAccess) CGRequestScreenCaptureAccess(); }
	int trusted = AXIsProcessTrusted ? AXIsProcessTrusted() : 0;
	printf("accessibility: %s\n", trusted ? "trusted" : "NOT granted (resize and input will not work)");
	for (int i = 0; i < nwant; i++) {
		struct gw *g = &gws[ngw]; if (!find_window(want[i], &g->t)) { printf("no window found for \"%s\"\n", want[i]); continue; }
		g->slot = ngw; if (trusted) g->ax = find_ax_window(g->t.pid, &g->t);
		printf("window %d (slot %d): pid=%d %dx%d owner=\"%s\" title=\"%s\", accessibility element %s\n", g->t.id, g->slot, g->t.pid, (int)g->t.w, (int)g->t.h, g->t.owner, g->t.name, g->ax ? "found" : "not found");
		if (g->ax) { int rw, rh; ax_resize(g->ax, g->slot, (int)g->t.w, (int)g->t.h, &rw, &rh); }   /* each in its own screen slot: an occluded window gives no image */
		ngw++;
	}
	if (!ngw) return 1;
	usleep(300000);
	fd = socket(2, 1, 0); struct { unsigned char len, fam; unsigned short port; unsigned char ip[4]; char zero[8]; } sa = { 16, 2, (unsigned short)(((port & 255) << 8) | (port >> 8)), { ip[0], ip[1], ip[2], ip[3] }, { 0 } };
	if (connect(fd, &sa, sizeof sa) != 0) { printf("cannot connect to the host %d.%d.%d.%d:%d: %s\n", ip[0], ip[1], ip[2], ip[3], port, strerror(*__error())); return 1; }
	struct cw_hello hello = { CW_VERSION, "winstream" }; send_msg(CW_HELLO, &hello, sizeof hello, 0, 0);
	unsigned long long t0 = now_ns();
	while ((now_ns() - t0) / 1000000000ull < (unsigned long long)secs) {
		unsigned long long ts = now_ns(); int alive = 0;
		for (int i = 0; i < ngw; i++) { if (gws[i].dead) continue; alive++; if (!stream_one(&gws[i])) goto done; }
		if (!alive || !handle_host()) break;
		long long left = 1000000000ll / fps - (long long)(now_ns() - ts); if (left > 0) usleep((unsigned)(left / 1000));
	}
done:
	for (int i = 0; i < ngw; i++) printf("window %d: sent %llu frames (%llu unchanged skipped), %llu kB\n", gws[i].t.id, gws[i].frames, gws[i].skipped, gws[i].bytes / 1000);
	return 0;
}
