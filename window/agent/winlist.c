/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* winlist: first guest-side test. Lists on-screen windows with only C APIs found at run time (dlopen/dlsym):
 * CGWindowListCopyWindowInfo + CoreFoundation. No ObjC, no SDK headers (our own declarations from the public docs).
 * usage: winlist            (titles of other apps' windows need the Screen Recording permission; without it they are empty)
 *        winlist probe      (also checks which capture entry points exist in this macOS) */
typedef unsigned long size_t; typedef long CFIndex; typedef const void *CFTypeRef; typedef unsigned char Boolean;
extern int printf(const char *, ...); extern int strcmp(const char *, const char *);
extern void *dlopen(const char *, int); extern void *dlsym(void *, const char *);
static void *cf, *cg;
static CFIndex (*CFArrayGetCount)(CFTypeRef); static CFTypeRef (*CFArrayGetValueAtIndex)(CFTypeRef, CFIndex);
static CFTypeRef (*CFDictionaryGetValue)(CFTypeRef, CFTypeRef); static Boolean (*CFStringGetCString)(CFTypeRef, char *, CFIndex, unsigned);
static Boolean (*CFNumberGetValue)(CFTypeRef, int, void *); static CFTypeRef (*CFStringCreateWithCString)(CFTypeRef, const char *, unsigned);
static void (*CFRelease)(CFTypeRef); static CFTypeRef (*CGWindowListCopyWindowInfo)(unsigned, unsigned);
static CFTypeRef key(const char *name) { CFTypeRef *p = dlsym(cg, name); return p ? *p : 0; }
static int num(CFTypeRef d, CFTypeRef k, double *out) { CFTypeRef v = CFDictionaryGetValue(d, k); if (!v) return 0; return CFNumberGetValue(v, 6 /* kCFNumberFloat64Type */, out); }
static void str(CFTypeRef d, CFTypeRef k, char *out, int n) { out[0] = 0; CFTypeRef v = CFDictionaryGetValue(d, k); if (v) CFStringGetCString(v, out, n, 0x08000100); }
int main(int argc, char **argv) {
	cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", 2);
	cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", 2);
	if (!cf || !cg) { printf("cannot load CoreFoundation/CoreGraphics\n"); return 1; }
	*(void **)&CFArrayGetCount = dlsym(cf, "CFArrayGetCount"); *(void **)&CFArrayGetValueAtIndex = dlsym(cf, "CFArrayGetValueAtIndex");
	*(void **)&CFDictionaryGetValue = dlsym(cf, "CFDictionaryGetValue"); *(void **)&CFStringGetCString = dlsym(cf, "CFStringGetCString");
	*(void **)&CFNumberGetValue = dlsym(cf, "CFNumberGetValue"); *(void **)&CFStringCreateWithCString = dlsym(cf, "CFStringCreateWithCString");
	*(void **)&CFRelease = dlsym(cf, "CFRelease"); *(void **)&CGWindowListCopyWindowInfo = dlsym(cg, "CGWindowListCopyWindowInfo");
	if (argc > 1 && !strcmp(argv[1], "probe")) {
		const char *names[] = { "CGWindowListCreateImage", "CGWindowListCreateImageFromArray", "CGPreflightScreenCaptureAccess", "CGRequestScreenCaptureAccess", "CGMainDisplayID", 0 };
		for (int i = 0; names[i]; i++) printf("%-36s %s\n", names[i], dlsym(cg, names[i]) ? "present" : "absent");
		void *sck = dlopen("/System/Library/Frameworks/ScreenCaptureKit.framework/ScreenCaptureKit", 2); printf("ScreenCaptureKit %s\n", sck ? "loads" : "does not load");
	}
	if (!CGWindowListCopyWindowInfo) { printf("no CGWindowListCopyWindowInfo\n"); return 1; }
	CFTypeRef kNum = key("kCGWindowNumber"), kOwner = key("kCGWindowOwnerName"), kName = key("kCGWindowName"), kPid = key("kCGWindowOwnerPID"),
	          kLayer = key("kCGWindowLayer"), kBounds = key("kCGWindowBounds"), kOn = key("kCGWindowIsOnscreen");
	CFTypeRef list = CGWindowListCopyWindowInfo(1 | 16 /* on screen only, no desktop elements */, 0);
	if (!list) { printf("window list is empty/denied\n"); return 1; }
	CFIndex n = CFArrayGetCount(list); printf("%ld windows\n", (long)n);
	CFTypeRef kx = CFStringCreateWithCString(0, "X", 0x08000100), ky = CFStringCreateWithCString(0, "Y", 0x08000100),
	          kw = CFStringCreateWithCString(0, "Width", 0x08000100), kh = CFStringCreateWithCString(0, "Height", 0x08000100);
	for (CFIndex i = 0; i < n; i++) {
		CFTypeRef d = CFArrayGetValueAtIndex(list, i); double id = 0, pid = 0, layer = 0, x = 0, y = 0, w = 0, h = 0, on = 0; char owner[96], name[160];
		num(d, kNum, &id); num(d, kPid, &pid); num(d, kLayer, &layer); num(d, kOn, &on); str(d, kOwner, owner, sizeof owner); str(d, kName, name, sizeof name);
		CFTypeRef b = CFDictionaryGetValue(d, kBounds); if (b) { num(b, kx, &x); num(b, ky, &y); num(b, kw, &w); num(b, kh, &h); }
		printf("id=%d pid=%d layer=%d %dx%d+%d+%d owner=\"%s\" title=\"%s\"\n", (int)id, (int)pid, (int)layer, (int)w, (int)h, (int)x, (int)y, owner, name);
	}
	CFRelease(list); return 0;
}
