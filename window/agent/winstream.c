/* winstream: first real guest agent test. Finds one window (by owner name or id), captures it with
 * CGWindowListCreateImage (a public C API, still present in this macOS; ScreenCaptureKit replaces it later), and streams
 * it to the host (corona-win) with proto.h: WIN_ADD, then frames carrying one damage rectangle (the box that changed
 * since the previous capture). Own declarations only; every framework call is found with dlsym.
 * usage: winstream OWNER|#ID [fps=5] [host=10.0.2.2] [port=7077] [secs=60]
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
static void *cf, *cg;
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
int main(int argc, char **argv) {
	if (argc < 2) { printf("usage: winstream OWNER|#ID [fps=5] [host=10.0.2.2] [port=7077] [secs=60]\n"); return 2; }
	int fps = 5, port = 7077, secs = 60; unsigned char ip[4] = { 10, 0, 2, 2 };
	for (int i = 2; i < argc; i++) {
		if (!memcmp(argv[i], "fps=", 4)) fps = atoi(argv[i] + 4); else if (!memcmp(argv[i], "port=", 5)) port = atoi(argv[i] + 5);
		else if (!memcmp(argv[i], "secs=", 5)) secs = atoi(argv[i] + 5);
		else if (!memcmp(argv[i], "host=", 5)) { const char *s = argv[i] + 5; for (int k = 0; k < 4; k++) { ip[k] = (unsigned char)atoi(s); while (*s && *s != '.') s++; if (*s) s++; } }
	}
	cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", 2); cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", 2);
	if (!cf || !cg) { printf("cannot load frameworks\n"); return 1; }
	LOAD(cf, CFArrayGetCount); LOAD(cf, CFArrayGetValueAtIndex); LOAD(cf, CFDictionaryGetValue); LOAD(cf, CFStringGetCString); LOAD(cf, CFNumberGetValue);
	LOAD(cf, CFStringCreateWithCString); LOAD(cf, CFRelease); LOAD(cf, CFDataGetBytePtr); LOAD(cf, CFDataGetLength);
	LOAD(cg, CGWindowListCopyWindowInfo); LOAD(cg, CGWindowListCreateImage); LOAD(cg, CGImageGetWidth); LOAD(cg, CGImageGetHeight); LOAD(cg, CGImageGetBytesPerRow);
	LOAD(cg, CGImageGetBitsPerPixel); LOAD(cg, CGImageGetBitmapInfo); LOAD(cg, CGImageGetDataProvider); LOAD(cg, CGDataProviderCopyData);
	LOAD(cg, CGPreflightScreenCaptureAccess); LOAD(cg, CGRequestScreenCaptureAccess);
	if (CGPreflightScreenCaptureAccess && !CGPreflightScreenCaptureAccess()) { printf("screen recording not granted yet: asking (grant it in System Settings, then run again)\n"); if (CGRequestScreenCaptureAccess) CGRequestScreenCaptureAccess(); }
	struct target t = { 0 }; if (!find_window(argv[1], &t)) { printf("no window found for \"%s\"\n", argv[1]); return 1; }
	printf("streaming window id=%d pid=%d %dx%d owner=\"%s\" title=\"%s\" at %d fps\n", t.id, t.pid, (int)t.w, (int)t.h, t.owner, t.name, fps);
	fd = socket(2, 1, 0); struct { unsigned char len, fam; unsigned short port; unsigned char ip[4]; char zero[8]; } sa = { 16, 2, (unsigned short)(((port & 255) << 8) | (port >> 8)), { ip[0], ip[1], ip[2], ip[3] }, { 0 } };
	if (connect(fd, &sa, sizeof sa) != 0) { printf("cannot connect to the host %d.%d.%d.%d:%d: %s\n", ip[0], ip[1], ip[2], ip[3], port, strerror(*__error())); return 1; }
	struct cw_hello hello = { CW_VERSION, "winstream" }; send_msg(CW_HELLO, &hello, sizeof hello, 0, 0);
	struct CGRect null = { __builtin_inf(), __builtin_inf(), 0, 0 };
	uint8_t *prev = 0, *cur = 0; int pw = 0, ph = 0, added = 0; unsigned long long t0 = now_ns(), frames = 0, bytes = 0, skipped = 0;
	while ((now_ns() - t0) / 1000000000ull < (unsigned long long)secs) {
		unsigned long long ts = now_ns();
		CFTypeRef img = CGWindowListCreateImage(null, 8 /* only this window */, (unsigned)t.id, 1 | 16 /* ignore framing, nominal (1x) resolution */);
		if (!img) { printf("capture returned nothing (window gone?)\n"); send_msg(CW_WIN_REMOVE, &(struct cw_win_remove){ (unsigned)t.id }, sizeof(struct cw_win_remove), 0, 0); break; }
		int w = (int)CGImageGetWidth(img), h = (int)CGImageGetHeight(img), bpr = (int)CGImageGetBytesPerRow(img); unsigned bi = CGImageGetBitmapInfo(img);
		CFTypeRef data = CGDataProviderCopyData(CGImageGetDataProvider(img)); const unsigned char *src = data ? CFDataGetBytePtr(data) : 0;
		if (frames == 0) printf("first image %dx%d, %d bits per pixel, bytes per row %d, bitmap info 0x%x (alpha %u, byte order 0x%x)\n", w, h, (int)CGImageGetBitsPerPixel(img), bpr, bi, bi & 31, bi & 0x7000);
		if (src && CGImageGetBitsPerPixel(img) == 32 && w > 0 && h > 0) {
			if (!cur || w != pw || h != ph) { free(cur); free(prev); cur = malloc((size_t)w * h * 4); prev = 0; pw = w; ph = h; }
			for (int y = 0; y < h; y++) memcpy(cur + (size_t)y * w * 4, src + (size_t)y * bpr, (size_t)w * 4);
			if ((bi & 31) != 2) for (int i = 3; i < w * h * 4; i += 4) cur[i] = 255;       /* no premultiplied alpha: treat as opaque */
			if (!added) {
				const char *app = t.owner; struct cw_win_add a = { (unsigned)t.id, CW_KIND_TOPLEVEL, 0, w, h, 1000, 0, 0, 0, 0, 0, 0, (uint16_t)strlen(app), (uint16_t)strlen(t.name) };
				char x[256]; memcpy(x, app, a.applen); memcpy(x + a.applen, t.name, a.titlelen); send_msg(CW_WIN_ADD, &a, sizeof a, x, a.applen + a.titlelen); added = 1;
			}
			struct cw_rect r = { 0, 0, w, h };
			if (prev) { int x0 = w, y0 = h, x1 = -1, y1 = -1;                  /* box of changed pixels since the last capture */
				for (int y = 0; y < h; y++) if (memcmp(cur + (size_t)y * w * 4, prev + (size_t)y * w * 4, (size_t)w * 4)) {
					int xa = 0, xb = w - 1; const uint32_t *c = (const void *)(cur + (size_t)y * w * 4), *p = (const void *)(prev + (size_t)y * w * 4);
					while (c[xa] == p[xa]) xa++; while (c[xb] == p[xb]) xb--; if (xa < x0) x0 = xa; if (xb > x1) x1 = xb; if (y < y0) y0 = y; y1 = y; }
				if (x1 < 0) { skipped++; goto next; } r.x = x0; r.y = y0; r.w = x1 - x0 + 1; r.h = y1 - y0 + 1; }
			struct cw_win_frame f = { (unsigned)t.id, w, h, CW_FMT_ARGB8888, 1, 0, now_ns(), 0 };
			size_t pxb = (size_t)r.w * r.h * 4; uint8_t *pk = malloc(pxb);
			for (int y = 0; y < r.h; y++) memcpy(pk + (size_t)y * r.w * 4, cur + ((size_t)(r.y + y) * w + r.x) * 4, (size_t)r.w * 4);
			struct cw_hdr hd = { (uint32_t)(sizeof f + sizeof r + pxb), CW_WIN_FRAME };
			if (wr(&hd, sizeof hd) || wr(&f, sizeof f) || wr(&r, sizeof r) || wr(pk, pxb)) { printf("host gone\n"); free(pk); break; }
			free(pk); frames++; bytes += sizeof f + sizeof r + pxb;
			if (!prev) prev = malloc((size_t)w * h * 4); memcpy(prev, cur, (size_t)w * h * 4);
		} else if (frames == 0) printf("unusable image format\n");
next:
		if (data) CFRelease(data); CFRelease(img);
		struct pollfd p = { fd, 1, 0 };                                         /* host messages: log only in this first test */
		while (poll(&p, 1, 0) > 0 && (p.revents & 1)) { struct cw_hdr hd; char buf[256]; if (read(fd, &hd, sizeof hd) != sizeof hd) { printf("host closed\n"); goto done; }
			if (hd.len > sizeof buf) goto done; if (hd.len && read(fd, buf, hd.len) != (ssize_t)hd.len) goto done;
			printf("host message type %u (%u bytes)%s\n", hd.type, hd.len, hd.type == CW_CLOSE ? ": close, leaving" : ""); if (hd.type == CW_CLOSE) goto done; }
		long long left = 1000000000ll / fps - (long long)(now_ns() - ts); if (left > 0) usleep((unsigned)(left / 1000));
	}
done:
	printf("sent %llu frames (%llu unchanged skipped), %llu kB\n", frames, skipped, bytes / 1000); return 0;
}
