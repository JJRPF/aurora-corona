/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* winstream: first real guest agent test. Finds one window (by owner name or id), captures it with
 * CGWindowListCreateImage (a public C API, still present in this macOS; ScreenCaptureKit replaces it later), and streams
 * it to the host (corona-win) with proto.h: WIN_ADD, then frames carrying one damage rectangle (the box that changed
 * since the previous capture). Own declarations only; every framework call is found with dlsym.
 * usage: winstream OWNER|#ID... [fps=5] [host=10.0.2.2] [port=7077] [secs=60]
 * Needs the Screen Recording permission for other apps' windows (the program asks once). */
#include <stddef.h>
typedef long ssize_t; typedef long CFIndex; typedef const void *CFTypeRef; typedef unsigned char Boolean;
#include "../proto.h"
extern int printf(const char *, ...); extern int snprintf(char *, size_t, const char *, ...); extern int strcmp(const char *, const char *); extern size_t strlen(const char *);
extern void *memcpy(void *, const void *, size_t); extern int memcmp(const void *, const void *, size_t); extern void *memset(void *, int, size_t); extern char *strncpy(char *, const char *, size_t); extern int fflush(void *);
extern char *getenv(const char *);
#define CORONA_FREESTANDING 1
#include "../agent-app/handoff-proto.h"
#include "relayout_pack.h"
#include "app_match.h"
#include "win_filter.h"
#define printf(...) (printf(__VA_ARGS__), fflush(0))
extern void *malloc(size_t); extern void free(void *); extern int atoi(const char *);
extern void *dlopen(const char *, int); extern void *dlsym(void *, const char *);
extern int setsockopt(int, int, int, const void *, unsigned); extern int socket(int, int, int); extern int connect(int, const void *, unsigned); extern ssize_t write(int, const void *, size_t);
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
static int (*AXUIElementPerformAction)(AXRef, CFTypeRef); static int (*AXUIElementCopyActionNames)(AXRef, CFTypeRef *); static AXRef (*AXUIElementCreateSystemWide)(void); static int (*AXUIElementCopyElementAtPosition)(AXRef, float, float, AXRef *); static CFTypeRef kTrue, kFalse;
static CFIndex (*CFArrayGetCount)(CFTypeRef); static CFTypeRef (*CFArrayGetValueAtIndex)(CFTypeRef, CFIndex);
static CFTypeRef (*CFDictionaryGetValue)(CFTypeRef, CFTypeRef); static Boolean (*CFStringGetCString)(CFTypeRef, char *, CFIndex, unsigned);
static Boolean (*CFNumberGetValue)(CFTypeRef, int, void *); static CFTypeRef (*CFStringCreateWithCString)(CFTypeRef, const char *, unsigned);
static void (*CFRelease)(CFTypeRef); static CFTypeRef (*CFRetain)(CFTypeRef); static CFTypeRef (*CGWindowListCopyWindowInfo)(unsigned, unsigned);
static CFTypeRef (*CGWindowListCreateImage)(struct CGRect, unsigned, unsigned, unsigned);
static size_t (*CGImageGetWidth)(CFTypeRef), (*CGImageGetHeight)(CFTypeRef), (*CGImageGetBytesPerRow)(CFTypeRef), (*CGImageGetBitsPerPixel)(CFTypeRef);
static unsigned (*CGImageGetBitmapInfo)(CFTypeRef); static CFTypeRef (*CGImageGetDataProvider)(CFTypeRef), (*CGDataProviderCopyData)(CFTypeRef);
static const unsigned char *(*CFDataGetBytePtr)(CFTypeRef); static CFIndex (*CFDataGetLength)(CFTypeRef);
static unsigned char (*CGPreflightScreenCaptureAccess)(void), (*CGRequestScreenCaptureAccess)(void);
#define LOAD(h, n) (*(void **)&n = dlsym(h, #n))
static CFTypeRef cfstr_once(CFTypeRef *slot, const char *s) {
	CFTypeRef v = __atomic_load_n(slot, __ATOMIC_ACQUIRE);
	if (v) return v;
	CFTypeRef n = CFStringCreateWithCString(0, s, 0x08000100);
	if (!n) return 0;
	CFTypeRef exp = 0;
	if (!__atomic_compare_exchange_n(slot, &exp, n, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) { CFRelease(n); return exp; }
	return n;
}
static CFTypeRef cs_X, cs_Y, cs_W, cs_H, cs_Role, cs_Subrole, cs_Windows, cs_Pos, cs_Size, cs_Frontmost, cs_Raise, cs_FullScreen, cs_Parent, cs_MenuBar, cs_Children, cs_Press, cs_CloseBtn, cs_MinBtn, cs_ZoomBtn, cs_FsBtn, cs_Modal, cs_Title, cs_Desc, cs_Utf8;
static CFTypeRef key(const char *name) { CFTypeRef *p = dlsym(cg, name); return p ? *p : 0; }
static int num(CFTypeRef d, CFTypeRef k, double *out) { CFTypeRef v = CFDictionaryGetValue(d, k); return v ? CFNumberGetValue(v, 6, out) : 0; }
static void str(CFTypeRef d, CFTypeRef k, char *out, int n) { out[0] = 0; CFTypeRef v = CFDictionaryGetValue(d, k); if (v) CFStringGetCString(v, out, n, 0x08000100); }
static int fd = -1; static int inflight, max_inflight = 1; static unsigned long long inflight_ns;   /* frames the host has not acknowledged yet: at most max_inflight, so nothing stale queues up in the pipe */
static unsigned long long now_ns(void) { return clock_gettime_nsec_np(6 /* CLOCK_MONOTONIC_RAW */); }
static int handle_host(void); static int svc_busy;
/* between the pieces of a big write look at the host socket: a pointer or key event is answered at once instead of after the whole frame has left (22 MB at scale 2 takes about 100 ms) */
static void service_input(void) { if (svc_busy) return; struct pollfd p = { fd, 1, 0 }; if (poll(&p, 1, 0) > 0 && (p.revents & 1)) { svc_busy = 1; handle_host(); svc_busy = 0; } }
static int wr(const void *p, size_t n) {
	const char *c = p; size_t since = 0;
	while (n) { size_t chunk = n > 262144 ? 262144 : n; ssize_t k = write(fd, c, chunk); if (k <= 0) return -1; c += k; n -= (size_t)k; since += (size_t)k; if (since >= 262144 && n) { since = 0; service_input(); } }
	return 0;
}
/* header and body leave in one write, and the socket has TCP_NODELAY (see the host: Nagle plus delayed ACK cost 40 ms per small message) */
static int framing; static unsigned char *defer_buf; static size_t defer_len, defer_cap;     /* while a frame is being written other messages must not land in the middle of it: they wait here and go out right after */
static int send_msg(unsigned type, const void *b, size_t n, const void *x, size_t xn) {
	struct cw_hdr h = { (uint32_t)(n + xn), type }; unsigned char sb[1024], *buf = n + xn + sizeof h <= sizeof sb ? sb : malloc(n + xn + sizeof h); if (!buf) return -1;
	memcpy(buf, &h, sizeof h); memcpy(buf + sizeof h, b, n); if (xn) memcpy(buf + sizeof h + n, x, xn);
	if (framing) { size_t t = n + xn + sizeof h; if (defer_len + t > defer_cap) { defer_cap = (defer_len + t) * 2; { unsigned char *nb = malloc(defer_cap); if (defer_len) memcpy(nb, defer_buf, defer_len); free(defer_buf); defer_buf = nb; } } memcpy(defer_buf + defer_len, buf, t); defer_len += t; if (buf != sb) free(buf); return 0; }
	int r = wr(buf, n + xn + sizeof h); if (buf != sb) free(buf); return r;
}
struct target { int id, pid; double x, y, w, h; char owner[96], name[160]; };
static AXRef find_ax_window(int pid, const struct target *t, int strict);
static int ax_window_kind(AXRef w, char *role, char *sub, int n);
static void ax_window_attrs(AXRef w, int *has_close, int *has_min, int *has_zoom, int *is_modal);
static int ensure_objc_appkit(void);
static int frontmost_app_pid(void);
static void get_pid_meta(int pid, char *bid, size_t bcap, char *bpath, size_t bpcap, char *epath, size_t epcap, int *is_regular);
static void snapshot_running_pids(void);
static int pid_is_new_since_launch(int pid);
static void resolve_and_track_spec(const char *spec);
static int match_app_cand_for_spec(const char *want, int pid, const char *owner, int front_pid);
static int ax_check;   /* ax_check: accessibility is granted, so a window of an app must be a real one (standard window, dialog, panel) to be chosen */
static int find_min = 100;      /* smallest window (points) that counts for an app by name; lowered after a while, see below */
static int find_window(const char *want, struct target *t) {
	CFTypeRef kNum = key("kCGWindowNumber"), kOwner = key("kCGWindowOwnerName"), kName = key("kCGWindowName"), kPid = key("kCGWindowOwnerPID"), kLayer = key("kCGWindowLayer"), kBounds = key("kCGWindowBounds");
	CFTypeRef list = CGWindowListCopyWindowInfo(1 | 16, 0); if (!list) return 0; CFIndex n = CFArrayGetCount(list);
	CFTypeRef kx = cfstr_once(&cs_X, "X"), ky = cfstr_once(&cs_Y, "Y"), kw = cfstr_once(&cs_W, "Width"), kh = cfstr_once(&cs_H, "Height");
	int front_pid = want[0] == '#' ? 0 : frontmost_app_pid();
	int found = 0, best_tier = 999, best_chrome = -1;
	double best_area = -1.0;
	struct target best_t; memset(&best_t, 0, sizeof best_t);
	for (CFIndex i = 0; i < n; i++) {
		CFTypeRef d = CFArrayGetValueAtIndex(list, i); double id = 0, pid = 0, layer = 0, x = 0, y = 0, w = 0, h = 0; char owner[96], name[160];
		num(d, kNum, &id); num(d, kPid, &pid); num(d, kLayer, &layer); str(d, kOwner, owner, sizeof owner); str(d, kName, name, sizeof name);
		CFTypeRef b = CFDictionaryGetValue(d, kBounds); if (b) { num(b, kx, &x); num(b, ky, &y); num(b, kw, &w); num(b, kh, &h); }
		if (want[0] == '#') {
			if ((int)id == atoi(want + 1)) {
				t->id = (int)id; t->pid = (int)pid; t->x = x; t->y = y; t->w = w; t->h = h;
				memcpy(t->owner, owner, sizeof owner); memcpy(t->name, name, sizeof name);
				found = 1; break;
			}
			continue;
		}
		if (layer != 0 || w <= find_min || h <= find_min) continue;
		int mk = match_app_cand_for_spec(want, (int)pid, owner, front_pid);
		if (mk == CORONA_MATCH_NONE) continue;
		int chrome = 0;
		if (ax_check) {
			struct target tt = { (int)id, (int)pid, x, y, w, h }; char r1[64], r2[64];
			AXRef aw = find_ax_window((int)pid, &tt, 1);
			int ok = ax_window_kind(aw, r1, r2, sizeof r1);
			if (ok) {
				int hc = 0, hm = 0, hz = 0, im = 0;
				ax_window_attrs(aw, &hc, &hm, &hz, &im);
				chrome = (hc || hm || hz) ? 1 : 0;
			}
			if (aw) CFRelease(aw);
			if (!ok) continue;
		}
		int tier = (mk <= CORONA_MATCH_EXACT_BUNDLE) ? 0 : (mk <= CORONA_MATCH_BRAND_COMPANION ? 1 : 2);
		double area = w * h;
		if (!found || tier < best_tier || (tier == best_tier && (chrome > best_chrome || (chrome == best_chrome && area > best_area)))) {
			best_t.id = (int)id; best_t.pid = (int)pid; best_t.x = x; best_t.y = y; best_t.w = w; best_t.h = h;
			memcpy(best_t.owner, owner, sizeof owner); memcpy(best_t.name, name, sizeof name);
			best_tier = tier; best_chrome = chrome; best_area = area; found = 1;
		}
	}
	if (found && want[0] != '#') *t = best_t;
	CFRelease(list); return found;
}

/* Only real windows become tiles. A window of an app we show is a tile only if its accessibility element exists and is a standard window, a dialog or a
 * floating panel (AXSubrole). Everything else (Safari's tab preview, the address bar's suggestions, a tooltip, a page's drop-down list) is a helper
 * window: it is already part of the tile's picture, or, if it reaches outside the tile, a popup. */
static int ax_window_kind(AXRef w, char *role, char *sub, int n) {
	role[0] = sub[0] = 0; if (!w) return 0; CFTypeRef kr = cfstr_once(&cs_Role, "AXRole"), ks = cfstr_once(&cs_Subrole, "AXSubrole"), v = 0;
	if (AXUIElementCopyAttributeValue(w, kr, &v) == 0 && v) { CFStringGetCString(v, role, n, 0x08000100); CFRelease(v); }
	v = 0;
	if (AXUIElementCopyAttributeValue(w, ks, &v) == 0 && v) { CFStringGetCString(v, sub, n, 0x08000100); CFRelease(v); }
	return !strcmp(sub, "AXStandardWindow") || !strcmp(sub, "AXDialog") || !strcmp(sub, "AXSystemDialog") || !strcmp(sub, "AXFloatingWindow");
}
static void ax_window_attrs(AXRef w, int *has_close, int *has_min, int *has_zoom, int *is_modal) {
	*has_close = *has_min = *has_zoom = *is_modal = 0;
	if (!w) return;
	CFTypeRef v = 0;
	if (AXUIElementCopyAttributeValue(w, cfstr_once(&cs_CloseBtn, "AXCloseButton"), &v) == 0 && v) { *has_close = 1; CFRelease(v); }
	v = 0;
	if (AXUIElementCopyAttributeValue(w, cfstr_once(&cs_MinBtn, "AXMinimizeButton"), &v) == 0 && v) { *has_min = 1; CFRelease(v); }
	v = 0;
	if (AXUIElementCopyAttributeValue(w, cfstr_once(&cs_FsBtn, "AXFullScreenButton"), &v) == 0 && v) { *has_zoom = 1; CFRelease(v); }
	else {
		v = 0;
		if (AXUIElementCopyAttributeValue(w, cfstr_once(&cs_ZoomBtn, "AXZoomButton"), &v) == 0 && v) { *has_zoom = 1; CFRelease(v); }
	}
	v = 0;
	if (AXUIElementCopyAttributeValue(w, cfstr_once(&cs_Modal, "AXModal"), &v) == 0 && v) {
		if (kTrue && v == kTrue) *is_modal = 1;
		CFRelease(v);
	}
}
static AXRef find_ax_window(int pid, const struct target *t, int strict) {
	AXRef app = AXUIElementCreateApplication(pid); if (!app) return 0;
	CFTypeRef kw = cfstr_once(&cs_Windows, "AXWindows"), kp = cfstr_once(&cs_Pos, "AXPosition"), ks = cfstr_once(&cs_Size, "AXSize");
	CFTypeRef arr = 0; if (AXUIElementCopyAttributeValue(app, kw, &arr) != 0 || !arr) { CFRelease(app); return 0; }
	CFIndex n = CFArrayGetCount(arr); AXRef best = 0;
	for (CFIndex i = 0; i < n; i++) {                       /* the AX window whose position and size equal the CG window's bounds */
		AXRef w = CFArrayGetValueAtIndex(arr, i); CFTypeRef pv = 0, sv = 0; struct pt p = { -1, -1 }, sz = { -1, -1 };
		if (AXUIElementCopyAttributeValue(w, kp, &pv) == 0 && pv) { AXValueGetValue(pv, 1, &p); CFRelease(pv); }
		if (AXUIElementCopyAttributeValue(w, ks, &sv) == 0 && sv) { AXValueGetValue(sv, 2, &sz); CFRelease(sv); }
		double dx = p.x - t->x, dy = p.y - t->y, dw = sz.x - t->w, dh = sz.y - t->h;
		if (dx < 3 && dx > -3 && dy < 3 && dy > -3 && dw < 3 && dw > -3 && dh < 3 && dh > -3) { best = w; break; }
		if (!best && !strict) best = w;
	}
	if (best) CFRetain(best);
	CFRelease(arr); CFRelease(app);
	return best;
}
/* set the window to w x h points (position kept near the top left so it fits), return what the app really has */
static int ax_resize(AXRef win, int lx, int ly, int w, int h, int *rw, int *rh) {
	CFTypeRef kp = cfstr_once(&cs_Pos, "AXPosition"), ks = cfstr_once(&cs_Size, "AXSize");
	struct pt pos = { (double)lx, (double)ly }  /* windows are laid out side by side (relayout): the capture of a window needs it unoccluded */, sz = { (double)w, (double)h };
	CFTypeRef vp = AXValueCreate(1, &pos), vs = AXValueCreate(2, &sz);
	int e1 = vp ? AXUIElementSetAttributeValue(win, kp, vp) : -1;
	int e2 = vs ? AXUIElementSetAttributeValue(win, ks, vs) : -1;
	if (vp) CFRelease(vp);
	if (vs) CFRelease(vs);
	struct pt got = { (double)w, (double)h };
	for (int i = 0; i < 8; i++) {
		usleep(10000); CFTypeRef sv = 0;
		if (AXUIElementCopyAttributeValue(win, ks, &sv) == 0 && sv) { AXValueGetValue(sv, 2, &got); CFRelease(sv); }
		if ((int)got.x == w && (int)got.y == h) break;
	}
	*rw = (int)got.x; *rh = (int)got.y; return e1 | e2;
}

/* One process streams all windows: two processes capturing at the same time stall each other in the system's capture proxy
 * (measured: the second one blocks inside CGWindowListCreateImage), so there is one capture loop for every window. */
#define MAXW 32
static int corner_r = 16; static int sc = 1;   /* backing scale of the guest display: frame pixels per point (2 on a HiDPI desktop) */
#define MAXTOP 16
static unsigned long long total_sent; static int ever_added, nosend_px;   /* nosend=1: measuring only, pixels are not sent */
static uint32_t g_focus_seq;
struct gw { char menus[1024]; unsigned long long menus_ns; int nc_en, nc_fast, nc_x, nc_y, nc_w, nc_h; unsigned long long nc_block, nc_back, nc_last_off, nc_stab_ns; int nc_sx, nc_sy, nc_sw, nc_sh; int want_w, want_h, cfg_retry, no_space; unsigned long long cfg_retry_ns; int fs_sent, drag_cand, drag_ignore, green_swallow; unsigned long long fs_ns, fix_ns; int rw, rh, lx, ly, ix, iy, trimmed; int is_popup, parent, parent_slot, px, py; int cw, ch, added_ok; void *stream, *sconf; volatile int slock, sfresh; unsigned long long seq, pub; int sw, sh, mw, mh; unsigned char *sbuf, *mbuf; size_t scap, mcap; struct target t; int fixw, fixh; AXRef ax; int slot, ox, oy, pid_front, added, dead, focused; uint32_t focus_seq; unsigned long long input_ns, pos_ns; uint8_t *prev, *cur; int pw, ph; unsigned long long frames, bytes, skipped; };
static unsigned long long acc_cap, acc_copy, acc_send, acc_caps, acc_sent;   /* ns spent per stage, for the perf line */
static struct gw gws[MAXW]; static int ngw;
static struct CGRect nullrect = { __builtin_inf(), __builtin_inf(), 0, 0 };

/* Multi-app tracking table: remembers initial app(s) plus any apps warm-launched via CW_LAUNCH_APP. */
#define MAXAPPS 32
struct tracked_app {
	int used;
	int pid;
	char name[96];
	char bundle_id[128];
	char app_path[256];
	unsigned long long added_ns;
};
static struct tracked_app tracked_apps[MAXAPPS];
static unsigned long long last_launch_ns, launch_grace_until_ns;

static int ci_eq(const char *a, const char *b) {
	if (!a || !b) return 0;
	while (*a && *b) {
		char ca = *a++, cb = *b++;
		if (ca >= 'A' && ca <= 'Z') ca = (char)(ca + ('a' - 'A'));
		if (cb >= 'A' && cb <= 'Z') cb = (char)(cb + ('a' - 'A'));
		if (ca != cb) return 0;
	}
	return *a == 0 && *b == 0;
}

static void track_app_ex(const char *name, const char *bundle_id, const char *app_path, int pid) {
	if ((!name || !name[0]) && (!bundle_id || !bundle_id[0]) && (!app_path || !app_path[0]) && pid <= 0) return;
	int match = -1, free_slot = -1;
	for (int i = 0; i < MAXAPPS; i++) {
		if (!tracked_apps[i].used) { if (free_slot < 0) free_slot = i; continue; }
		if (pid > 0 && tracked_apps[i].pid == pid) { match = i; break; }
		if (bundle_id && bundle_id[0] && tracked_apps[i].bundle_id[0] && ci_eq(tracked_apps[i].bundle_id, bundle_id)) { match = i; break; }
		if (name && name[0] && tracked_apps[i].name[0] && ci_eq(tracked_apps[i].name, name)) { match = i; break; }
	}
	int slot = match >= 0 ? match : free_slot;
	if (slot < 0) return;
	struct tracked_app *ta = &tracked_apps[slot];
	ta->used = 1;
	if (pid > 0) ta->pid = pid;
	if (name && name[0] && (!ta->name[0] || pid > 0)) { strncpy(ta->name, name, sizeof ta->name - 1); ta->name[sizeof ta->name - 1] = 0; }
	if (bundle_id && bundle_id[0] && (!ta->bundle_id[0] || pid > 0)) { strncpy(ta->bundle_id, bundle_id, sizeof ta->bundle_id - 1); ta->bundle_id[sizeof ta->bundle_id - 1] = 0; }
	if (app_path && app_path[0] && (!ta->app_path[0] || pid > 0)) { strncpy(ta->app_path, app_path, sizeof ta->app_path - 1); ta->app_path[sizeof ta->app_path - 1] = 0; }
	ta->added_ns = now_ns();
}

static void track_app(const char *name, const char *bundle_id, int pid) {
	track_app_ex(name, bundle_id, 0, pid);
}

static int match_app_cand_for_spec(const char *want, int pid, const char *owner, int front_pid) {
	if (!want || !want[0]) return CORONA_MATCH_NONE;
	if (owner && owner[0] && ci_eq(want, owner)) return CORONA_MATCH_EXACT_NAME;
	char bid[128] = "", bpath[256] = "", epath[256] = "";
	int is_reg = 0;
	get_pid_meta(pid, bid, sizeof bid, bpath, sizeof bpath, epath, sizeof epath, &is_reg);
	unsigned long long now_t = now_ns();
	struct corona_app_cand cand = {
		.pid = pid,
		.owner = owner,
		.bundle_id = bid,
		.bundle_path = bpath,
		.exec_path = epath,
		.is_regular = is_reg,
		.is_active = (front_pid > 0 && pid == front_pid),
		.is_new_since_launch = pid_is_new_since_launch(pid),
		.in_launch_grace = (launch_grace_until_ns && now_t < launch_grace_until_ns)
	};
	struct corona_app_spec direct = { 0, want, want, want[0] == '/' ? want : 0 };
	int best = corona_app_match(&direct, &cand);
	if (best != CORONA_MATCH_NONE && best <= CORONA_MATCH_EXACT_BUNDLE) return best;
	for (int i = 0; i < MAXAPPS; i++) {
		if (!tracked_apps[i].used) continue;
		struct corona_app_spec sp = {
			tracked_apps[i].pid,
			tracked_apps[i].name,
			tracked_apps[i].bundle_id,
			tracked_apps[i].app_path
		};
		int mk = corona_app_match(&sp, &cand);
		if (mk != CORONA_MATCH_NONE && (best == CORONA_MATCH_NONE || mk < best)) best = mk;
	}
	return best;
}

static int is_tracked_app(int pid, const char *owner, int front_pid) {
	/* Fast path: exact PID or exact tracked owner name (zero ObjC overhead). */
	for (int i = 0; i < MAXAPPS; i++) {
		if (!tracked_apps[i].used) continue;
		if (pid > 0 && tracked_apps[i].pid == pid) return 1;
		if (owner && owner[0] && tracked_apps[i].name[0] && ci_eq(tracked_apps[i].name, owner)) {
			if (pid > 0 && tracked_apps[i].pid == 0) tracked_apps[i].pid = pid;
			return 1;
		}
	}
	char bid[128] = "", bpath[256] = "", epath[256] = "";
	int is_reg = 0;
	get_pid_meta(pid, bid, sizeof bid, bpath, sizeof bpath, epath, sizeof epath, &is_reg);
	unsigned long long now_t = now_ns();
	struct corona_app_cand cand = {
		.pid = pid,
		.owner = owner,
		.bundle_id = bid,
		.bundle_path = bpath,
		.exec_path = epath,
		.is_regular = is_reg,
		.is_active = (front_pid > 0 && pid == front_pid),
		.is_new_since_launch = pid_is_new_since_launch(pid),
		.in_launch_grace = (launch_grace_until_ns && now_t < launch_grace_until_ns)
	};
	for (int i = 0; i < MAXAPPS; i++) {
		if (!tracked_apps[i].used) continue;
		struct corona_app_spec sp = {
			tracked_apps[i].pid,
			tracked_apps[i].name,
			tracked_apps[i].bundle_id,
			tracked_apps[i].app_path
		};
		int mk = corona_app_match(&sp, &cand);
		if (mk != CORONA_MATCH_NONE) {
			printf("app match: pid=%d \"%s\" (%s) matched \"%s\" (rule %d)\n",
			       pid, owner ? owner : "", bid[0] ? bid : "-",
			       tracked_apps[i].name[0] ? tracked_apps[i].name : tracked_apps[i].bundle_id, mk);
			track_app_ex(owner, bid, bpath, pid);
			return 1;
		}
	}
	return 0;
}

static void send_win_add(struct gw *g, int w_pts, int h_pts) {
	struct target *t = &g->t;
	struct cw_win_add a = { (unsigned)t->id, g->is_popup ? CW_KIND_POPUP : CW_KIND_TOPLEVEL, (unsigned)g->parent, w_pts, h_pts, (unsigned)sc * 1000, g->fixw, g->fixh, g->fixw, g->fixh, g->px, g->py, (uint16_t)strlen(t->owner), (uint16_t)strlen(t->name) };
	char x[256]; memcpy(x, t->owner, a.applen); memcpy(x + a.applen, t->name, a.titlelen);
	send_msg(CW_WIN_ADD, &a, sizeof a, x, a.applen + a.titlelen);
	g->added = 1; ever_added = 1;
}

/* capture one window and send what changed; returns 0 if the host is gone */
/* take a BGRA frame (w x h, rows bpr bytes apart), find what changed since the last one and send that */
static int emit(struct gw *g, const unsigned char *src, int w, int h, int bpr, unsigned bi, unsigned long long tb) {
	struct target *t = &g->t; int ok = 1; unsigned long long tc, td = 0;
		if (!g->cur || w != g->pw || h != g->ph) { free(g->cur); free(g->prev); g->cur = malloc((size_t)w * h * 4); g->prev = 0; g->pw = w; g->ph = h; }
		uint8_t *cur = g->cur, *prev = g->prev;
		for (int y = 0; y < h; y++) memcpy(cur + (size_t)y * w * 4, src + (size_t)y * bpr, (size_t)w * 4);
		if ((bi & 31) != 2) for (int i = 3; i < w * h * 4; i += 4) cur[i] = 255;       /* no premultiplied alpha: treat as opaque */
		{ int R = (g->is_popup ? (corner_r * 3 / 4) : corner_r) * sc; if (R > 0 && w > 2 * R && h > 2 * R)         /* round the corners: the capture holds the desktop there, the window itself is transparent */
			for (int cy = 0; cy < R; cy++) for (int cx = 0; cx < R; cx++) {
				float dx = R - cx - 0.5f, dy = R - cy - 0.5f, d = __builtin_sqrtf(dx * dx + dy * dy), a = (float)R - d + 0.5f; if (a >= 1.0f) continue; if (a < 0) a = 0;
				int xs[2] = { cx, w - 1 - cx }, ys[2] = { cy, h - 1 - cy };
				for (int q = 0; q < 4; q++) { uint8_t *p = cur + ((size_t)ys[q >> 1] * w + xs[q & 1]) * 4; for (int c = 0; c < 4; c++) p[c] = (uint8_t)(p[c] * a); } } }
		if (!g->added) send_win_add(g, w / sc, h / sc);
		struct cw_rect r = { 0, 0, w, h }; int send = 1;
		if (prev) { int x0 = w, y0 = h, x1 = -1, y1 = -1;                  /* box of changed pixels since the last capture */
			for (int y = 0; y < h; y++) if (memcmp(cur + (size_t)y * w * 4, prev + (size_t)y * w * 4, (size_t)w * 4)) {
				int xa = 0, xb = w - 1; const uint32_t *c = (const void *)(cur + (size_t)y * w * 4), *p = (const void *)(prev + (size_t)y * w * 4);
				while (c[xa] == p[xa]) xa++; while (c[xb] == p[xb]) xb--; if (xa < x0) x0 = xa; if (xb > x1) x1 = xb; if (y < y0) y0 = y; y1 = y; }
			if (x1 < 0) { g->skipped++; send = 0; } else { r.x = x0; r.y = y0; r.w = x1 - x0 + 1; r.h = y1 - y0 + 1; } }
		tc = now_ns(); acc_copy += tc - tb;      /* copy out of the image and find the changed box */
		if (send) {
			struct cw_win_frame f = { (unsigned)t->id, w, h, CW_FMT_ARGB8888, 1, (unsigned)sc, now_ns(), g->input_ns }; g->input_ns = 0;
			size_t pxb = (size_t)r.w * r.h * 4; uint8_t *pk = malloc(pxb);
			for (int y = 0; y < r.h; y++) memcpy(pk + (size_t)y * r.w * 4, cur + ((size_t)(r.y + y) * w + r.x) * 4, (size_t)r.w * 4);
			struct cw_hdr hd = { (uint32_t)(sizeof f + sizeof r + pxb), CW_WIN_FRAME };
			unsigned char head[sizeof hd + sizeof f + sizeof r]; memcpy(head, &hd, sizeof hd); memcpy(head + sizeof hd, &f, sizeof f); memcpy(head + sizeof hd + sizeof f, &r, sizeof r);
			framing = 1; int wrc = !nosend_px && (wr(head, sizeof head) || wr(pk, pxb)); framing = 0; if (defer_len) { size_t dl = defer_len; defer_len = 0; wr(defer_buf, dl); }
			if (wrc) { printf("host gone\n"); ok = 0; } else if (!nosend_px) { if (!inflight) inflight_ns = now_ns(); inflight++; }
			td = now_ns(); acc_send += td - tc; acc_sent++;
			free(pk); g->frames++; total_sent++; g->bytes += sizeof f + sizeof r + pxb;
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
	if (!g->ax) return; CFTypeRef kp = cfstr_once(&cs_Pos, "AXPosition"), pv = 0; struct pt p = { (double)g->lx, (double)g->ly };
	if (AXUIElementCopyAttributeValue(g->ax, kp, &pv) == 0 && pv) { AXValueGetValue(pv, 1, &p); CFRelease(pv); }
	g->ox = (int)p.x; g->oy = (int)p.y; g->pos_ns = now_ns();
}
static void raise_window(struct gw *g) {
	if (!g->ax) return; CFTypeRef kf = cfstr_once(&cs_Frontmost, "AXFrontmost"), kr = cfstr_once(&cs_Raise, "AXRaise");
	AXRef app = AXUIElementCreateApplication(g->t.pid); if (app) { if (kTrue) AXUIElementSetAttributeValue(app, kf, kTrue); CFRelease(app); }
	AXUIElementPerformAction(g->ax, kr); refresh_origin(g);
}
/* Full screen. The green button and Ctrl+Cmd+F put a macOS window in a Space of its own, which the host cannot see or leave. The window is put back at once
 * (AXFullScreen = false, public accessibility API) and the host is told, which shows the TILE full screen (xdg_toplevel_set_fullscreen), the way every
 * Wayland client does it; the compositor then owns leaving it. Periodic polling runs on the background AX worker thread so busy apps never stall input. */
static void watch_fullscreen(void);
static void check_fullscreen_now(struct gw *g) {
	if (!g->ax || g->is_popup || !kTrue || !kFalse || !g->added) return;
	CFTypeRef kfs = cfstr_once(&cs_FullScreen, "AXFullScreen"), v = 0;
	if (!kfs || AXUIElementCopyAttributeValue(g->ax, kfs, &v) != 0 || !v) return;
	if (v == kTrue) { g->fs_ns = now_ns(); AXUIElementSetAttributeValue(g->ax, kfs, kFalse);
		if (!g->fs_sent) { g->fs_sent = 1; struct cw_fullscreen f = { (unsigned)g->t.id, 1 }; send_msg(CW_FULLSCREEN, &f, sizeof f, 0, 0); printf("window %d: the app went full screen; put back, the host shows the tile full screen\n", g->t.id); } }
	else if (g->fs_sent && now_ns() - g->fs_ns > 1500000000ull) g->fs_sent = 0;
	CFRelease(v);
}
/* Dragging the window by its title or tab bar: the pointer events of the host are relative to the tile, so a window that moves under the pointer shows
 * the wrong pixels and takes wrong clicks. The moment it moves, end the drag in the guest, put the window back in its slot and tell the host to start
 * its own move of the tile (xdg_toplevel_move). */
static void drag_away(struct gw *g, int cx, int cy) {
	struct pt at = { cx, cy }; post(CGEventCreateMouseEvent(0, 2 /* left up */, at, 0)); buttons_down &= ~1; g->drag_cand = 0; g->drag_ignore = 1;
	if (g->ax) { CFTypeRef kp = cfstr_once(&cs_Pos, "AXPosition"); struct pt pos = { (double)g->lx, (double)g->ly }; CFTypeRef vp = AXValueCreate(1, &pos); if (vp) { AXUIElementSetAttributeValue(g->ax, kp, vp); CFRelease(vp); } usleep(30000); refresh_origin(g); }
	struct cw_move m = { (unsigned)g->t.id }; send_msg(CW_MOVE, &m, sizeof m, 0, 0); printf("window %d: dragged by its title: put back in its slot, the host moves the tile\n", g->t.id);
}
/* Is the pointer on the window's green button (full screen / zoom)? A click there would send the app into its own full-screen space, which hides its
 * other windows and breaks the tiles: the click is never given to the app, the host is asked to toggle the tile's full screen instead. */
static int ax_is_green(double x, double y) {
	if (!AXUIElementCreateSystemWide || !AXUIElementCopyElementAtPosition) return 0;
	AXRef sys = AXUIElementCreateSystemWide(), el = 0; if (!sys) return 0;
	if (AXUIElementCopyElementAtPosition(sys, (float)x, (float)y, &el) != 0 || !el) { CFRelease(sys); return 0; }
	CFRelease(sys);
	CFTypeRef ksub = cfstr_once(&cs_Subrole, "AXSubrole"), v = 0; char sb[64] = "";
	if (ksub && AXUIElementCopyAttributeValue(el, ksub, &v) == 0 && v) { CFStringGetCString(v, sb, sizeof sb, 0x08000100); CFRelease(v); }
	CFRelease(el);
	return !strcmp(sb, "AXFullScreenButton") || !strcmp(sb, "AXZoomButton");
}
static void do_pointer(struct gw *g, const struct cw_pointer *m) {
	if ((!g->ax && !g->is_popup) || !CGEventCreateMouseEvent) return;
	struct pt at = { g->ox + last_x, g->oy + last_y }; g->input_ns = m->ts_ns;
	if (g->drag_ignore) { if (m->type == CW_PTR_BUTTON && m->state == 0) g->drag_ignore = 0; return; }      /* the host is moving the tile: nothing more for the guest until the button is up */
	if (m->type == CW_PTR_ENTER || m->type == CW_PTR_MOTION) {
		last_x = m->x; last_y = m->y; at.x = g->ox + last_x; at.y = g->oy + last_y;
		if (g->drag_cand && (buttons_down & 1) && !g->is_popup) {
			if (now_ns() - g->pos_ns >= 100000000ull) refresh_origin(g);
			int dx = g->ox - g->lx, dy = g->oy - g->ly;
			if (dx > 6 || dx < -6 || dy > 6 || dy < -6) { drag_away(g, (int)at.x, (int)at.y); return; }
			at.x = g->ox + last_x; at.y = g->oy + last_y;
		}
		post(CGEventCreateMouseEvent(0, buttons_down & 1 ? 6 : buttons_down & 2 ? 7 : buttons_down & 4 ? 27 : 5, at, buttons_down & 2 ? 1 : buttons_down & 4 ? 2 : 0));
	} else if (m->type == CW_PTR_BUTTON) {      /* evdev: BTN_LEFT 0x110, BTN_RIGHT 0x111, BTN_MIDDLE 0x112 */
		int b = m->button == 0x110 ? 0 : m->button == 0x111 ? 1 : 2, down = m->state != 0; unsigned long long n = now_ns();
		if (b == 0 && !g->is_popup) {
			if (down && last_x >= 0 && last_x < 90 && last_y >= 0 && last_y < 38 && ax_is_green(at.x, at.y)) { g->green_swallow = 1; struct cw_fullscreen f = { (unsigned)g->t.id, 1 }; send_msg(CW_FULLSCREEN, &f, sizeof f, 0, 0);
				printf("window %d: green button clicked: not given to the app, the host toggles the tile's full screen\n", g->t.id);
				post(CGEventCreateMouseEvent(0, 5, (struct pt){ at.x + 120, at.y + 60 }, 0));      /* off the button: no hover menu */
				return; }
			if (!down && g->green_swallow) { g->green_swallow = 0; return; } }
		if (down) { int dx = last_x - last_click_x, dy = last_y - last_click_y; clicks = (b == last_click_btn && n - last_click_ns < 400000000ull && dx < 5 && dx > -5 && dy < 5 && dy > -5) ? clicks + 1 : 1;
			last_click_ns = n; last_click_x = last_x; last_click_y = last_y; last_click_btn = b; buttons_down |= 1 << b; if (b == 0) g->drag_cand = last_y < 90; } else { buttons_down &= ~(1 << b); if (b == 0) { g->drag_cand = 0; if (last_y < 90) watch_fullscreen(); } }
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
	if ((kflags & 0x100000ull) && (kflags & 0x40000ull)) watch_fullscreen();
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
static const char *app_name; static int use_sck = 1, g_fps = 5, wake[2], wake_pending; static unsigned long long acc_cb_ns, acc_cb_n, acc_lock_ns, acc_pub_ns;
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
static int excl_mode = 1, noshadow, noexcl = 1, sck_idle, sck_throttled; static id top_stream, pop_stream; static unsigned long long disp_seq[2];
static int disp_w = 1920, disp_h = 1080; static int nocopy_on;
/* runs on SCK's queue: cut the new frame into the windows' hand-over buffers and wake the main loop.
 * Two streams of the whole display, each with a filter that INCLUDES only certain windows: the top-level windows (and their sheets),
 * and the popups. So other windows (notification banners, other apps) never show, areas outside a window's shape are transparent
 * (rounded corners), and a menu keeps its own alpha instead of showing the window it covers. */
static void process_frame(int which, CFTypeRef sb, unsigned long long my) {
	unsigned long long a = now_ns();
	if (nocopy_on && sck_idle > 0) {
		int need = 0;
		for (int i = 0; i < MAXW; i++) { struct gw *k = &gws[i]; if (k->dead || !k->added_ok || (!excl_mode && k->is_popup != which)) continue; if (!k->nc_en) { need = 1; break; } }
		if (!need) return;
	}
	CFTypeRef pb = CMSampleBufferGetImageBuffer(sb); if (!pb) return;       /* idle frames carry no image */
	unsigned long long l0 = now_ns(); CVPixelBufferLockBaseAddress(pb, 1); unsigned long long l1 = now_ns(); __atomic_fetch_add(&acc_lock_ns, l1 - l0, __ATOMIC_RELAXED);
	int w = (int)CVPixelBufferGetWidth(pb), h = (int)CVPixelBufferGetHeight(pb), bpr = (int)CVPixelBufferGetBytesPerRow(pb); const unsigned char *base = CVPixelBufferGetBaseAddress(pb);
	if (base && w > 0 && h > 0) {
		for (int i = 0; i < MAXW; i++) { struct gw *k = &gws[i]; if (k->dead || !k->added_ok || (nocopy_on && sck_idle > 0 && k->nc_en) || (!excl_mode && k->is_popup != which)) continue;
			int x0 = (k->ox < 0 ? 0 : k->ox) * sc, y0 = (k->oy < 0 ? 0 : k->oy) * sc, cw = k->cw * sc, ch = k->ch * sc; if (x0 + cw > w) cw = w - x0; if (y0 + ch > h) ch = h - y0; publish(k, base, bpr, x0, y0, cw, ch, my); }
		__atomic_fetch_add(&acc_pub_ns, now_ns() - l1, __ATOMIC_RELAXED);
		static int dbg; if (dbg++ % 200 == 5) printf("dbg: stream %d lock %.1f ms (%dx%d)\n", which, (l1 - l0) / 1e6, w, h);
		if (!__atomic_exchange_n(&wake_pending, 1, __ATOMIC_ACQ_REL)) write(wake[1], "x", 1);
	}
	CVPixelBufferUnlockBaseAddress(pb, 1); __atomic_fetch_add(&acc_cb_ns, now_ns() - a, __ATOMIC_RELAXED); __atomic_fetch_add(&acc_cb_n, 1, __ATOMIC_RELAXED);
}
/* CVPixelBufferLockBaseAddress is where the time goes (measured: 34 ms of a 36 ms callback; the copy itself is 1.5 ms): the pixels of a
 * frame that changed everywhere come to the CPU through the virtual GPU. ScreenCaptureKit calls the callback one frame at a time, so the
 * callback only queues the frame and a few worker threads lock and copy several frames at once. */
#define NWORK 1       /* measured: more workers do not help (see RESUME), the lock is throughput-bound */
#define RING 8
extern int pthread_create(unsigned long *, const void *, void *(*)(void *), void *);
static struct { CFTypeRef sb; int which; unsigned long long my; } ring[RING]; static int ring_n, ring_head; static volatile int ring_lock; static void *work_sem; static int nwork = NWORK, workers_up;
static void *worker(void *arg) {
	(void)arg;
	for (;;) {
		dispatch_semaphore_wait(work_sem, ~0ull);
		while (__atomic_exchange_n(&ring_lock, 1, __ATOMIC_ACQUIRE)) { }
		if (!ring_n) { __atomic_store_n(&ring_lock, 0, __ATOMIC_RELEASE); continue; }
		CFTypeRef sb = ring[ring_head].sb; int which = ring[ring_head].which; unsigned long long my = ring[ring_head].my; ring_head = (ring_head + 1) % RING; ring_n--;
		__atomic_store_n(&ring_lock, 0, __ATOMIC_RELEASE);
		process_frame(which, sb, my); CFRelease(sb);
	}
	return 0;
}
static void out_cb(id self, SEL cmd, id stream, CFTypeRef sb, long type) {
	(void)self; (void)cmd; if (type != 0 || !sb) return;
	int which = stream == pop_stream ? 1 : stream == top_stream ? 0 : -1; if (which < 0) return;
	unsigned long long my = __atomic_add_fetch(&disp_seq[which], 1, __ATOMIC_RELAXED);
	if (nwork <= 1) { process_frame(which, sb, my); return; }
	if (!workers_up) { workers_up = 1; work_sem = dispatch_semaphore_create(0); for (int i = 0; i < nwork; i++) { unsigned long t; pthread_create(&t, 0, worker, 0); } }
	while (__atomic_exchange_n(&ring_lock, 1, __ATOMIC_ACQUIRE)) { }
	if (ring_n == RING) { __atomic_store_n(&ring_lock, 0, __ATOMIC_RELEASE); return; }       /* the workers are behind: this frame is dropped */
	int at = (ring_head + ring_n) % RING; ring[at].sb = CFRetain(sb); ring[at].which = which; ring[at].my = my; ring_n++;
	__atomic_store_n(&ring_lock, 0, __ATOMIC_RELEASE); dispatch_semaphore_signal(work_sem);
}
static id make_config(int fps) {
	id conf = m0(m0(objc_getClass("SCStreamConfiguration"), "alloc"), "init");
	mu(conf, "setWidth:", (unsigned long)disp_w * sc); mu(conf, "setHeight:", (unsigned long)disp_h * sc); mu(conf, "setPixelFormat:", 0x42475241 /* 'BGRA' */); mu(conf, "setShowsCursor:", 0); mu(conf, "setQueueDepth:", 8);
	if (noshadow && ((char (*)(id, SEL, SEL))objc_msgSend_p)(conf, sel_registerName("respondsToSelector:"), sel_registerName("setIgnoreShadowsDisplay:"))) mu(conf, "setIgnoreShadowsDisplay:", 1);
	struct cmtime iv = { 1, fps, 1, 0 }; ((void (*)(id, SEL, struct cmtime))objc_msgSend_p)(conf, sel_registerName("setMinimumFrameInterval:"), iv);
	return conf;
}
static id make_idle_config(void) {
	id conf = m0(m0(objc_getClass("SCStreamConfiguration"), "alloc"), "init");
	mu(conf, "setWidth:", 16); mu(conf, "setHeight:", 16); mu(conf, "setPixelFormat:", 0x42475241 /* 'BGRA' */); mu(conf, "setShowsCursor:", 0); mu(conf, "setQueueDepth:", 3);
	struct cmtime iv = { 60, 1, 1, 0 }; ((void (*)(id, SEL, struct cmtime))objc_msgSend_p)(conf, sel_registerName("setMinimumFrameInterval:"), iv);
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
	void *proto = objc_getProtocol("SCStreamOutput"); if (proto) class_addProtocol(cls, proto);
	objc_registerClassPair(cls); out_obj = m0(m0(cls, "alloc"), "init"); { void *conc = dlsym((void *)-2, "_dispatch_queue_attr_concurrent"); out_queue = dispatch_queue_create("corona.sck", conc); }
	sem_done = dispatch_semaphore_create(0); return 1;
}
static int wait_sem(int ms) { for (int i = 0; i < ms / 20; i++) { CFRunLoopRunInMode(kRunLoopMode, 0.02, 0); if (dispatch_semaphore_wait(sem_done, 0) == 0) return 1; } return 0; }
static int fetch_content(void) {        /* the system's current list of windows and displays (needed to name windows to the filter) */
	g_content = 0; g_err = 0; while (dispatch_semaphore_wait(sem_done, 0) == 0) { }
	((void (*)(id, SEL, char, char, void *))objc_msgSend_p)(objc_getClass("SCShareableContent"), sel_registerName("getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler:"), 0, 1, mkblock((void *)content_done));
	if (!wait_sem(4000) || !g_content) { printf("sck: no shareable content: %s\n", errtext(g_err)); return 0; } return 1;
}
static id filter_for(const int *ids, int n) {
	if (excl_mode) {        /* everything on the display except windows that are not ours: a display capture, which is the fast path */
		id arr = m0(m0(objc_getClass("NSMutableArray"), "alloc"), "init"), wins = m0(g_content, "windows"); unsigned long cnt = mcount(wins, "count");
		for (unsigned long i = 0; i < cnt; i++) { id w = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(wins, sel_registerName("objectAtIndex:"), i); unsigned wid = ((unsigned (*)(id, SEL))objc_msgSend_p)(w, sel_registerName("windowID")); int ours = 0; for (int k = 0; k < n; k++) if ((unsigned)ids[k] == wid) ours = 1;
			if (!noexcl && !ours && ((long (*)(id, SEL))objc_msgSend_p)(w, sel_registerName("windowLayer")) > 0) m1(arr, "addObject:", w); }
		id ds = m0(g_content, "displays"), d0 = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(ds, sel_registerName("objectAtIndex:"), 0); disp_w = (int)mcount(d0, "width"); disp_h = (int)mcount(d0, "height");
		return ((id (*)(id, SEL, id, id))objc_msgSend_p)(m0(objc_getClass("SCContentFilter"), "alloc"), sel_registerName("initWithDisplay:excludingWindows:"), d0, arr); }
	id arr = m0(m0(objc_getClass("NSMutableArray"), "alloc"), "init"), wins = m0(g_content, "windows"); unsigned long cnt = mcount(wins, "count");
	for (int k = 0; k < n; k++) for (unsigned long i = 0; i < cnt; i++) { id w = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(wins, sel_registerName("objectAtIndex:"), i);
		if (((unsigned (*)(id, SEL))objc_msgSend_p)(w, sel_registerName("windowID")) == (unsigned)ids[k]) { m1(arr, "addObject:", w); break; } }
	if (!mcount(arr, "count")) return 0;
	id ds = m0(g_content, "displays"), d0 = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(ds, sel_registerName("objectAtIndex:"), 0);
	disp_w = (int)mcount(d0, "width"); disp_h = (int)mcount(d0, "height");
	return ((id (*)(id, SEL, id, id))objc_msgSend_p)(m0(objc_getClass("SCContentFilter"), "alloc"), sel_registerName("initWithDisplay:includingWindows:"), d0, arr);
}
static void stop_stream(id *st) { if (!*st) return; id old = *st; *st = 0; if (st == &top_stream) sck_throttled = 0; g_err = 0; ((void (*)(id, SEL, void *))objc_msgSend_p)(old, sel_registerName("stopCaptureWithCompletionHandler:"), mkblock((void *)start_done)); wait_sem(2000); }
static int update_stream_config(id st, id conf) {
	if (!st) return 0; g_err = 0; while (dispatch_semaphore_wait(sem_done, 0) == 0) { }
	((void (*)(id, SEL, id, void *))objc_msgSend_p)(st, sel_registerName("updateConfiguration:completionHandler:"), conf, mkblock((void *)start_done));
	if (!wait_sem(2000) || g_err) { printf("sck: config update failed: %s\n", errtext(g_err)); return 0; }
	return 1;
}
/* make the stream show exactly these windows: start it, or change its filter */
static int apply_filter(id *st, const int *ids, int n) {
	if (n == 0) { stop_stream(st); return 1; }
	if (!fetch_content()) return 0; id f = filter_for(ids, n); if (!f) { printf("sck: none of the %d windows is known to ScreenCaptureKit yet\n", n); return 0; }
	if (*st) { g_err = 0; ((void (*)(id, SEL, id, void *))objc_msgSend_p)(*st, sel_registerName("updateContentFilter:completionHandler:"), f, mkblock((void *)start_done)); wait_sem(2000); if (g_err) { printf("sck: filter update failed: %s\n", errtext(g_err)); return 0; } return 1; }
	id stream = ((id (*)(id, SEL, id, id, id))objc_msgSend_p)(m0(objc_getClass("SCStream"), "alloc"), sel_registerName("initWithFilter:configuration:delegate:"), f, make_config(g_fps), 0), err = 0;
	if (!((int (*)(id, SEL, id, long, id, id *))objc_msgSend_p)(stream, sel_registerName("addStreamOutput:type:sampleHandlerQueue:error:"), out_obj, 0, out_queue, &err)) { printf("sck: addStreamOutput failed: %s\n", errtext(err)); return 0; }
	*st = stream; g_err = 0; ((void (*)(id, SEL, void *))objc_msgSend_p)(stream, sel_registerName("startCaptureWithCompletionHandler:"), mkblock((void *)start_done)); wait_sem(4000);
	if (g_err) { printf("sck: start failed: %s\n", errtext(g_err)); *st = 0; return 0; } return 1;
}
static unsigned long long sig_applied[2] = { 0, 0 }, next_try[2];
static unsigned long long sig_of(const int *ids, int n) { unsigned long long h = 1469598103934665603ull ^ (unsigned)n; for (int i = 0; i < n; i++) h = (h ^ (unsigned)ids[i]) * 1099511628211ull; return h ? h : 1; }
static int sheet_id[8], nsheet;
/* when the set of windows we show changed (a window or a popup came or went), tell both streams */
static void sck_sync(void) {
	if (noexcl) {           /* default: one plain display stream (any window filter halves the frame rate, measured) */
		if (nocopy_on) {       /* every window on the no-copy route: nothing is captured, and the capture costs the guest a copy per frame (measured in the guest log: 20 to 50 ms each); the stream comes back when a window needs frames */
			static unsigned long long idle_since; int need = 0, any = 0;
			for (int i = 0; i < MAXW; i++) { struct gw *g = &gws[i]; if (g->dead) continue; any = 1; if (!g->nc_en) need = 1; }
			if (any && !need) {
				if (!idle_since) idle_since = now_ns();
				if (top_stream && now_ns() - idle_since > 1000000000ull) {
					if (sck_idle == 2 && !sck_throttled) { unsigned long long a = now_ns(); if (update_stream_config(top_stream, make_idle_config())) { sck_throttled = 1; printf("sck: display stream throttled (%llu ms)\n", (now_ns() - a) / 1000000); } }
					else if (sck_idle == 3) { unsigned long long a = now_ns(); stop_stream(&top_stream); printf("sck: display stream stopped (%llu ms)\n", (now_ns() - a) / 1000000); }
				}
				return;
			}
			idle_since = 0;
			if (top_stream && sck_throttled) { unsigned long long a = now_ns(); if (update_stream_config(top_stream, make_config(g_fps))) { sck_throttled = 0; printf("sck: display stream resumed (%llu ms)\n", (now_ns() - a) / 1000000); } }
		}
		if (!top_stream && now_ns() >= next_try[0]) { int dummy = 0; unsigned long long a = now_ns(); if (apply_filter(&top_stream, &dummy, 1)) printf("sck: display stream started (%llu ms)\n", (now_ns() - a) / 1000000); else next_try[0] = now_ns() + 1000000000ull; }
		return; }
	int tid[MAXTOP + 8], nt = 0, pid[MAXW], np = 0;
	for (int i = 0; i < MAXW; i++) { struct gw *g = &gws[i]; if (g->dead || !g->added_ok) continue; if (g->is_popup) pid[np++] = g->t.id; else if (nt < MAXTOP) tid[nt++] = g->t.id; }
	for (int i = 0; i < nsheet && nt < MAXTOP + 8; i++) tid[nt++] = sheet_id[i];
	if (excl_mode) { for (int i = 0; i < np && nt < MAXTOP + 8; i++) tid[nt++] = pid[i]; np = 0; }
	unsigned long long st = nt ? sig_of(tid, nt) : 0, sp = np ? sig_of(pid, np) : 0;
	if (st != sig_applied[0] && now_ns() >= next_try[0]) { unsigned long long a = now_ns(); if (apply_filter(&top_stream, tid, nt)) sig_applied[0] = st; else { sig_applied[0] = 0; next_try[0] = now_ns() + 1000000000ull; } printf("sck: window stream now shows %d windows (%llu ms)\n", nt, (now_ns() - a) / 1000000); }
	if (sp != sig_applied[1] && now_ns() >= next_try[1]) { unsigned long long a = now_ns(); if (apply_filter(&pop_stream, pid, np)) sig_applied[1] = sp; else { sig_applied[1] = 0; next_try[1] = now_ns() + 500000000ull; } printf("sck: popup stream now shows %d windows (%llu ms)\n", np, (now_ns() - a) / 1000000); }
}
static int stream_sck(struct gw *g) {
	if (max_inflight > 0 && inflight >= max_inflight) { if (now_ns() - inflight_ns < 500000000ull) return 1; inflight = 0; }      /* the host is still busy with the last frame: keep the newest one in the hand-over buffer (older ones are overwritten, never sent) */
	int got = 0; while (__atomic_exchange_n(&g->slock, 1, __ATOMIC_ACQUIRE)) { }
	if (g->sfresh) { unsigned char *tb = g->sbuf; g->sbuf = g->mbuf; g->mbuf = tb; size_t tc = g->scap; g->scap = g->mcap; g->mcap = tc; g->mw = g->sw; g->mh = g->sh; g->sfresh = 0; got = 1; }
	__atomic_store_n(&g->slock, 0, __ATOMIC_RELEASE); if (!got) return 1;
	unsigned long long tb0 = now_ns(); acc_caps++; return emit(g, g->mbuf, g->mw, g->mh, g->mw * 4, 2, tb0);
}


/* Where each window sits on the guest screen. A window's capture needs it unoccluded and on the screen, so the windows are packed
 * side by side using MaxRects Best-Short-Side-Fit (packer.c) into [0, disp_w] x [menu_y, disp_h]: the host's tiles together cover
 * at most the output, which is as big as the guest screen, so tiles normally fit. If they do not, a window overlaps another and
 * its capture is partly wrong. */
static int menu_y = 30;
static void relayout(void) {
	int slots[MAXTOP], n = 0;
	struct relayout_item items[MAXTOP];
	int avail_h = disp_h > menu_y ? disp_h - menu_y : disp_h;
	for (int i = 0; i < MAXTOP; i++) {
		if (!gws[i].dead && !gws[i].is_popup && gws[i].cw > 0 && gws[i].ch > 0) {
			slots[n] = i;
			int fits = gws[i].cw <= disp_w && gws[i].ch <= avail_h;
			items[n] = (struct relayout_item){
				.id = (uint32_t)gws[i].t.id,
				.pid = (uint32_t)gws[i].t.pid,
				.w = gws[i].cw,
				.h = gws[i].ch,
				.focused = (gws[i].focused && fits) ? 1u : 0u,
				.order_hint = gws[i].focus_seq
			};
			n++;
		}
	}
	if (n == 0) return;
	for (int pass = 0; pass < 2; pass++) {
		if (relayout_pack_toplevels(disp_w, disp_h, menu_y, items, (size_t)n) < 0) return;
		int re_pack = 0;
		for (int k = 0; k < n; k++) {
			struct gw *g = &gws[slots[k]];
			int x = items[k].lx, y = items[k].ly, prev_ns = g->no_space;
			g->no_space = items[k].no_space;
			if (g->no_space && !prev_ns)
				printf("window %d (%dx%d): no free space on the guest screen, it overlaps another window\n", g->t.id, g->cw, g->ch);
			g->lx = x; g->ly = y;
			if (g->ax && (g->ox != x || g->oy != y)) {
				CFTypeRef kp = cfstr_once(&cs_Pos, "AXPosition"); struct pt pos = { (double)x, (double)y };
				CFTypeRef vp = AXValueCreate(1, &pos);
				int pe = vp ? AXUIElementSetAttributeValue(g->ax, kp, vp) : -1;
				if (vp) CFRelease(vp);
				usleep(40000); refresh_origin(g);
				if (pe == 0 && y == menu_y && g->oy > menu_y && g->oy <= 48) {
					menu_y = g->oy; g->ly = menu_y;
					printf("display: menu bar top is %d points (adopted from window %d)\n", menu_y, g->t.id);
					if (pass == 0 && n > 1) { re_pack = 1; break; }
				}
			}
			else if (!g->ax) { g->ox = x; g->oy = y; }
		}
		if (!re_pack) break;
	}
}
static void cfg_poll(void) {
	unsigned long long t = now_ns();
	for (int i = 0; i < MAXTOP; i++) {
		struct gw *g = &gws[i];
		if (g->dead || g->is_popup || !g->ax || g->cfg_retry <= 0 || t < g->cfg_retry_ns) continue;
		int rw = 0, rh = 0, ty = g->ly > 0 ? g->ly : menu_y;
		int err = ax_resize(g->ax, g->lx, ty, g->want_w, g->want_h, &rw, &rh);
		refresh_origin(g); g->cw = rw; g->ch = rh;
		int still_fs = g->fs_ns && t - g->fs_ns < 4000000000ull && rh >= disp_h - 4 && g->want_h < disp_h - 4;
		if ((err == 0 && !still_fs) || --g->cfg_retry <= 0) {
			g->cfg_retry = 0;
			printf("window %d: configure retry %dx%d -> app has %dx%d (AX error %d)\n", g->t.id, g->want_w, g->want_h, rw, rh, err);
			relayout();
			if (err == 0) { struct cw_win_geom ge = { (unsigned)g->t.id, rw, rh, 1000 }; send_msg(CW_WIN_GEOM, &ge, sizeof ge, 0, 0); }
		} else g->cfg_retry_ns = now_ns() + 250000000ull;
	}
}
/* is the window whose centre is (cx,cy) a sheet (a save panel, an alert) hanging off another window? Then it is drawn inside that window. */
static int ax_is_sheet(double cx, double cy) {
	if (!AXUIElementCreateSystemWide || !AXUIElementCopyElementAtPosition) return 0;
	AXRef sys = AXUIElementCreateSystemWide(), el = 0; if (!sys) return 0;
	if (AXUIElementCopyElementAtPosition(sys, (float)cx, (float)cy, &el) != 0 || !el) { CFRelease(sys); return 0; }
	CFRelease(sys);
	CFTypeRef krole = cfstr_once(&cs_Role, "AXRole"), kpar = cfstr_once(&cs_Parent, "AXParent");
	int is_sh = 0;
	for (int depth = 0; depth < 10 && el; depth++) {
		CFTypeRef role = 0; char rs[64] = "";
		if (AXUIElementCopyAttributeValue(el, krole, &role) == 0 && role) { CFStringGetCString(role, rs, sizeof rs, 0x08000100); CFRelease(role); }
		if (!strcmp(rs, "AXSheet")) { is_sh = 1; break; }
		CFTypeRef par = 0; if (AXUIElementCopyAttributeValue(el, kpar, &par) != 0) break;
		CFRelease(el); el = par;
	}
	if (el) CFRelease(el);
	return is_sh;
}
/* Is the window fixed in size (Calculator)? Try to make it bigger; if it stays, the host is told min = max in the add message, so the
 * compositor floats the tile at that size instead of tiling a mostly black rectangle. The size is put back if it did change. */
static void probe_fixed(struct gw *g) {
	if (!g->ax) return; int x = (int)g->t.x, y = (int)g->t.y, w = (int)g->t.w, h = (int)g->t.h, rw = 0, rh = 0, r2, r3;
	/* fixed = it refuses to grow AND refuses to shrink. A window that only stops growing at the screen edge (Safari at full size) is not fixed. */
	ax_resize(g->ax, x, y, w + 80, h + 80, &rw, &rh);
	int grew = rw >= w + 40 || rh >= h + 40; int shrank = 0;
	if (!grew) { ax_resize(g->ax, x, y, w - 80, h - 80, &r2, &r3); shrank = (r2 > 0 && r2 <= w - 40) || (r3 > 0 && r3 <= h - 40); }
	if (!grew && !shrank && rw > 0) { g->fixw = rw < r2 ? rw : r2; g->fixh = rh < r3 ? rh : r3; if (!g->fixw) g->fixw = rw; if (!g->fixh) g->fixh = rh;
		printf("window %d is fixed size %dx%d: the host will float it\n", (int)g->t.id, g->fixw, g->fixh); }
	ax_resize(g->ax, x, y, w, h, &r2, &r3);
}
static int add_toplevel(int id, int pid, const char *owner, const char *name, double x, double y, double w, double h) {
	for (int i = 0; i < MAXTOP; i++) if (gws[i].dead && !gws[i].is_popup) { struct gw *g = &gws[i]; if (g->ax) CFRelease(g->ax); free(g->cur); free(g->prev); free(g->sbuf); free(g->mbuf); memset(g, 0, sizeof *g);
		g->t.id = id; g->t.pid = pid; g->t.x = x; g->t.y = y; g->t.w = w; g->t.h = h; strncpy(g->t.owner, owner, sizeof g->t.owner - 1); strncpy(g->t.name, name, sizeof g->t.name - 1);
		g->ax = find_ax_window(pid, &g->t, 1); if (!g->ax) { g->dead = 1; return 0; }
		probe_fixed(g);
		g->slot = i; g->cw = (int)w; g->ch = (int)h; g->ox = (int)x; g->oy = (int)y; g->added_ok = 1;
		g->focus_seq = ++g_focus_seq;
		track_app(owner, 0, pid);
		printf("window %d appeared: %s %dx%d, it gets its own tile\n", id, owner, (int)w, (int)h); relayout();
		if (fd >= 0 && nocopy_on && g->added_ok && !g->added && g->cw > 0 && g->ch > 0) { send_win_add(g, g->cw, g->ch); g->nc_fast = 1; }
		return 1; }
	return 0;
}

/* ---- windows coming and going: popups (menus, popovers, context menus), closing, quitting ---- */
static void key_tap(int vk) { CFTypeRef d = CGEventCreateKeyboardEvent(0, (unsigned short)vk, 1), u = CGEventCreateKeyboardEvent(0, (unsigned short)vk, 0); post(d); usleep(20000); post(u); }

/* A menu's window is bigger than the menu: it includes the shadow (measured: 75 points each side). The visible menu is the AXMenu
 * the app exposes; use its frame so the popup surface is just the menu. Returns 0 if the app shows none inside these bounds. */
static int ax_menu_frame(int pid, double bx, double by, double bw, double bh, double *mx, double *my, double *mw, double *mh) {
	(void)pid; if (!AXUIElementCreateSystemWide || !AXUIElementCopyElementAtPosition) return 0;
	AXRef sys = AXUIElementCreateSystemWide(), el = 0; if (!sys) return 0;
	if (AXUIElementCopyElementAtPosition(sys, (float)(bx + bw / 2), (float)(by + bh / 2), &el) != 0 || !el) { CFRelease(sys); return 0; }
	CFRelease(sys);
	CFTypeRef krole = cfstr_once(&cs_Role, "AXRole"), kpar = cfstr_once(&cs_Parent, "AXParent"), kpos = cfstr_once(&cs_Pos, "AXPosition"), ksz = cfstr_once(&cs_Size, "AXSize");
	int found = 0;
	for (int depth = 0; depth < 6 && el; depth++) {         /* from the item under the window's centre up to its menu */
		CFTypeRef role = 0, pv = 0, sv = 0; char rs[64] = ""; struct pt p = { 0, 0 }, z = { 0, 0 };
		if (AXUIElementCopyAttributeValue(el, krole, &role) == 0 && role) { CFStringGetCString(role, rs, sizeof rs, 0x08000100); CFRelease(role); }
		if (!strcmp(rs, "AXMenu")) {
			int okp = AXUIElementCopyAttributeValue(el, kpos, &pv) == 0 && pv && AXValueGetValue(pv, 1, &p);
			int oks = AXUIElementCopyAttributeValue(el, ksz, &sv) == 0 && sv && AXValueGetValue(sv, 2, &z);
			if (pv) CFRelease(pv);
			if (sv) CFRelease(sv);
			if (okp && oks && p.x >= bx - 2 && p.y >= by - 2 && p.x + z.x <= bx + bw + 2 && p.y + z.y <= by + bh + 2) { *mx = p.x; *my = p.y; *mw = z.x; *mh = z.y; found = 1; break; }
		}
		CFTypeRef par = 0; if (AXUIElementCopyAttributeValue(el, kpar, &par) != 0) break;
		CFRelease(el); el = par;
	}
	if (el) CFRelease(el);
	return found;
}
static void remove_win(struct gw *g, const char *why) {
	if (g->added) { unsigned id = (unsigned)g->t.id; send_msg(CW_WIN_REMOVE, &id, sizeof id, 0, 0); }
	printf("%s %d (%s): removed\n", g->is_popup ? "popup" : "window", g->t.id, why); g->dead = 1; g->added_ok = 0; if (g->ax) { CFRelease(g->ax); g->ax = 0; } if (!g->is_popup) relayout();
}
/* the app's menu bar is not part of any window: press its menu bar item (public accessibility API) and the menu shows up as a popup of the app,
 * which the host already knows how to show; macOS's own keyboard handling then moves between menus with Left/Right */
static void open_menu(struct gw *g, unsigned index) {
	raise_window(g); AXRef app = AXUIElementCreateApplication(g->t.pid); if (!app) return;
	CFTypeRef kb = cfstr_once(&cs_MenuBar, "AXMenuBar"), kc = cfstr_once(&cs_Children, "AXChildren"), ka = cfstr_once(&cs_Press, "AXPress"), mb = 0, kids = 0;
	if (AXUIElementCopyAttributeValue(app, kb, &mb) != 0 || !mb) { printf("menu: %s has no menu bar\n", g->t.owner); CFRelease(app); return; }
	if (AXUIElementCopyAttributeValue(mb, kc, &kids) != 0 || !kids) { CFRelease(mb); CFRelease(app); return; }
	CFIndex n = CFArrayGetCount(kids);
	if (n > 0) { if ((CFIndex)index >= n) index = (unsigned)n - 1; int e = AXUIElementPerformAction(CFArrayGetValueAtIndex(kids, (CFIndex)index), ka); printf("menu: item %u of %ld pressed (error %d)\n", index, (long)n, e); }
	CFRelease(kids); CFRelease(mb); CFRelease(app);
}
static void close_window(struct gw *g) {        /* the compositor's close button: press the window's own close button, as a click would */
	if (!g->ax) { printf("window %d: no accessibility element, cannot close it\n", g->t.id); return; }
	CFTypeRef kc = cfstr_once(&cs_CloseBtn, "AXCloseButton"), ka = cfstr_once(&cs_Press, "AXPress"), b = 0;
	int e = AXUIElementCopyAttributeValue(g->ax, kc, &b); int e2 = b ? AXUIElementPerformAction(b, ka) : -1;
	if (b) CFRelease(b);
	printf("window %d: close requested by the host, close button: copy %d, press %d\n", g->t.id, e, e2);
	if (e2 != 0) { raise_window(g); unsigned long long sf = kflags; CFTypeRef d = CGEventCreateKeyboardEvent(0, 13 /* W */, 1), u = CGEventCreateKeyboardEvent(0, 13, 0); if (d && u) { CGEventSetFlags(d, 0x100000); CGEventSetFlags(u, 0x100000); post(d); post(u); } kflags = sf; printf("window %d: no close button (full screen, or a window without one): sent Cmd+W instead\n", g->t.id); }
}
static struct gw *new_popup(void) {
	for (int i = MAXTOP; i < MAXW; i++) if (gws[i].dead) { struct gw *g = &gws[i]; free(g->cur); free(g->prev); free(g->sbuf); free(g->mbuf); memset(g, 0, sizeof *g); g->is_popup = 1; return g; }
	return 0;
}
static unsigned long long last_scan; static int ign_id[64], nign;
/* macOS draws banners (for example "winstream can run in the background") over whatever is on the display, and the display stream
 * captures them. A filter that leaves them out costs half the speed, so press the banner stack's own Clear All / Close button instead. */
static int has(const char *h, const char *n) { size_t m = strlen(n); for (; *h; h++) if (!memcmp(h, n, m)) return 1; return 0; }
static int dumpnc;
static int press_clear(AXRef el, int depth, int *seen_any) {
	if (!el || depth > 9) return 0; CFTypeRef kr = cfstr_once(&cs_Role, "AXRole"), kt = cfstr_once(&cs_Title, "AXTitle"),
		kd = cfstr_once(&cs_Desc, "AXDescription"), kc = cfstr_once(&cs_Children, "AXChildren"), kp = cfstr_once(&cs_Press, "AXPress");
	CFTypeRef v = 0; char role[64] = "", tt[128] = "", dd[128] = "";
	if (AXUIElementCopyAttributeValue(el, kr, &v) == 0 && v) { CFStringGetCString(v, role, sizeof role, 0x08000100); CFRelease(v); }
	v = 0; if (AXUIElementCopyAttributeValue(el, kt, &v) == 0 && v) { CFStringGetCString(v, tt, sizeof tt, 0x08000100); CFRelease(v); }
	v = 0; if (AXUIElementCopyAttributeValue(el, kd, &v) == 0 && v) { CFStringGetCString(v, dd, sizeof dd, 0x08000100); CFRelease(v); }
	if (dumpnc) printf("nc: %*s%s \"%s\" \"%s\"\n", depth * 2, "", role, tt, dd);
	if (!strcmp(role, "AXGroup") && AXUIElementCopyActionNames) {       /* a banner offers its actions ("Close", "Clear All") by name */
		CFTypeRef acts = 0; if (AXUIElementCopyActionNames(el, &acts) == 0 && acts) { CFIndex na = CFArrayGetCount(acts);
			for (CFIndex k = 0; k < na; k++) { CFTypeRef a = CFArrayGetValueAtIndex(acts, k); char an[160] = ""; CFStringGetCString(a, an, sizeof an, 0x08000100);
				if (dumpnc > 1) { for (char *c = an; *c; c++) if (*c == '\n') *c = '|'; printf("nc: %*s  action %s\n", depth * 2, "", an); }
				if (has(an, "Clear All")) { *seen_any = 1; int ok = AXUIElementPerformAction(el, a) == 0; CFRelease(acts); return ok; }
				if (has(an, "Name:Close")) { AXUIElementPerformAction(el, a); ++*seen_any; CFRelease(acts); return 0; } }
			CFRelease(acts); } }
	if (!strcmp(role, "AXButton") && (has(tt, "Clear") || has(dd, "Clear"))) { *seen_any = 1; return AXUIElementPerformAction(el, kp) == 0; }
	CFTypeRef ch = 0; if (AXUIElementCopyAttributeValue(el, kc, &ch) != 0 || !ch) return 0;
	CFIndex n = CFArrayGetCount(ch); int done = 0;
	for (CFIndex i = 0; i < n; i++) if (press_clear((AXRef)CFArrayGetValueAtIndex(ch, i), depth + 1, seen_any)) { done = 1; break; }
	CFRelease(ch);
	return done;
}
static unsigned long long empty_since, last_clear; static int cleared_total;
static void clear_banners(int pid) {
	unsigned long long t = now_ns(); if (t - last_clear < 700000000ull) return; last_clear = t;
	int any = 0; AXRef app = AXUIElementCreateApplication(pid); if (!app) return;
	press_clear(app, 0, &any); CFRelease(app); if (any && ++cleared_total <= 3) printf("notification banners closed: %d\n", any);
}
static void scan_windows(void) {
	if (now_ns() - last_scan < 150000000ull) return; last_scan = now_ns();
	CFTypeRef kNum = key("kCGWindowNumber"), kOwner = key("kCGWindowOwnerName"), kName = key("kCGWindowName"), kPid = key("kCGWindowOwnerPID"), kLayer = key("kCGWindowLayer"), kBounds = key("kCGWindowBounds");
	CFTypeRef list = CGWindowListCopyWindowInfo(1 | 16, 0); if (!list) return; CFIndex n = CFArrayGetCount(list);
	CFTypeRef kx = cfstr_once(&cs_X, "X"), ky = cfstr_once(&cs_Y, "Y"), kw = cfstr_once(&cs_W, "Width"), kh = cfstr_once(&cs_H, "Height");
	char seen[MAXW] = { 0 }, sheet_seen[8] = { 0 }; int nc_pid = 0, need_relayout = 0;
	int front_pid = (launch_grace_until_ns && now_ns() < launch_grace_until_ns) ? frontmost_app_pid() : 0;
	for (CFIndex i = 0; i < n; i++) {
		CFTypeRef d = CFArrayGetValueAtIndex(list, i); double id = 0, pid = 0, layer = 0, x = 0, y = 0, w = 0, h = 0; char owner[96], name[160];
		num(d, kNum, &id); num(d, kPid, &pid); num(d, kLayer, &layer); str(d, kOwner, owner, sizeof owner); str(d, kName, name, sizeof name);
		CFTypeRef b = CFDictionaryGetValue(d, kBounds); if (b) { num(b, kx, &x); num(b, ky, &y); num(b, kw, &w); num(b, kh, &h); }
		if (layer > 0 && !strcmp(owner, "Notification Center")) nc_pid = (int)pid;
		int is_sh = 0; for (int q = 0; q < nsheet; q++) if (sheet_id[q] == (int)id) { sheet_seen[q] = 1; is_sh = 1; } if (is_sh) continue;
		struct gw *known = 0; for (int k = 0; k < ngw; k++) if (!gws[k].dead && gws[k].t.id == (int)id) known = &gws[k];
		if (known && known->is_popup && known->rw && (known->rw != (int)w || known->rh != (int)h)) { remove_win(known, "its size changed (the next menu of the menu bar)"); known = 0; }   /* a popup cannot be resized: close it, the scan below opens the new one */
		if (known && !known->is_popup && known->added) {
			int moved = 0;
			if (known->ax && !known->drag_ignore && now_ns() - known->fix_ns > 800000000ull && (x - known->lx > 6 || known->lx - x > 6 || y - known->ly > 6 || known->ly - y > 6) && !(buttons_down & 1)) {      /* the app (or a drag we missed) moved the window out of its slot: the crop would show other pixels */
				CFTypeRef kp = cfstr_once(&cs_Pos, "AXPosition"); struct pt pos = { (double)known->lx, (double)known->ly };
				CFTypeRef vp = AXValueCreate(1, &pos);
				if (vp && AXUIElementSetAttributeValue(known->ax, kp, vp) == 0) {
					known->fix_ns = now_ns(); known->ox = known->lx; known->oy = known->ly; known->pos_ns = known->fix_ns; moved = 1;
					printf("window %d: found out of its slot at (%d,%d), put back\n", known->t.id, (int)x, (int)y);
				}
				if (vp) CFRelease(vp);
			}
			if (!moved) { known->ox = (int)x; known->oy = (int)y; known->pos_ns = now_ns(); }
			if ((int)w > 0 && (int)h > 0 && (known->cw != (int)w || known->ch != (int)h)) {
				known->cw = (int)w; known->ch = (int)h;
				if (!known->cfg_retry) need_relayout = 1;
			}
		}
		if (known) { seen[known - gws] = 1; if (!known->is_popup && strcmp(name, known->t.name)) { strncpy(known->t.name, name, sizeof known->t.name - 1); if (known->added) { struct cw_win_title tt = { (unsigned)known->t.id, (uint16_t)strlen(name), 0 }; send_msg(CW_WIN_TITLE, &tt, sizeof tt, name, tt.titlelen); } }
			if (known->is_popup) { known->ox = (int)x + known->ix; known->oy = (int)y + known->iy; if (!known->trimmed) { known->cw = (int)w; known->ch = (int)h; } known->px = known->ox - gws[known->parent_slot].ox; known->py = known->oy - gws[known->parent_slot].oy; } continue; }
		int helper_pop = 0;
		struct gw *pw = 0;
		struct corona_win_rect parents[MAXTOP];
		size_t nparents = 0;
		for (int k = 0; k < MAXTOP; k++) {
			if (!gws[k].dead && !gws[k].is_popup && gws[k].t.pid == (int)pid && gws[k].added) {
				if (!pw) pw = &gws[k];
				parents[nparents++] = (struct corona_win_rect){ gws[k].ox, gws[k].oy, gws[k].cw, gws[k].ch };
			}
		}
		if (pw && (layer == 0 || layer == 3) && w >= 24 && h >= 16) {
			if (w > 100 && h > 100 && ax_is_sheet(x + w / 2, y + h / 2)) {
				if (nsheet < 8) { sheet_id[nsheet] = (int)id; sheet_seen[nsheet++] = 1; printf("sheet %d appeared (%dx%d): drawn inside its window\n", (int)id, (int)w, (int)h); }
				continue;
			}
			struct target tt = { (int)id, (int)pid, x, y, w, h };
			AXRef aw = find_ax_window((int)pid, &tt, 1);
			char role[64], sub[64];
			int has_close = 0, has_min = 0, has_zoom = 0, is_modal = 0;
			ax_window_kind(aw, role, sub, sizeof role);
			ax_window_attrs(aw, &has_close, &has_min, &has_zoom, &is_modal);
			int is_menu = 0;
			if (layer > 0) {
				double mx, my, mw, mh;
				is_menu = ax_menu_frame((int)pid, x, y, w, h, &mx, &my, &mw, &mh);
			}
			struct corona_win_cand wc = {
				.id = (int)id, .pid = (int)pid, .layer = (int)layer,
				.rect = { (int)x, (int)y, (int)w, (int)h },
				.role = role, .subrole = sub, .title = name,
				.has_ax = aw != 0,
				.has_close_btn = has_close, .has_min_btn = has_min, .has_zoom_btn = has_zoom,
				.is_modal = is_modal, .is_menu = is_menu
			};
			enum corona_win_class cls = corona_classify_child_window(&wc, parents, nparents, disp_w, disp_h);
			if (aw) CFRelease(aw);
			if (cls == CORONA_WIN_TOPLEVEL) {
				int ok = add_toplevel((int)id, (int)pid, owner, name, x, y, w, h);
				if (ok) for (int k = 0; k < MAXTOP; k++) if (gws[k].t.id == (int)id) seen[k] = 1;
				continue;
			}
			int ig = 0; for (int q = 0; q < nign; q++) if (ign_id[q] == (int)id) ig = 1;
			if (cls == CORONA_WIN_IN_PARENT_OVERLAY) {
				if (!ig && nign < 64) {
					ign_id[nign++] = (int)id;
					printf("window %d (%s \"%s\"): in-window child overlay (role \"%s\" subrole \"%s\", layer %d, %dx%d at %d,%d, chrome=%d%d%d): kept inside parent crop\n",
					       (int)id, owner, name, role, sub, (int)layer, (int)w, (int)h, (int)x, (int)y, has_close, has_min, has_zoom);
				}
				continue;
			}
			if (cls == CORONA_WIN_IGNORE) {
				int parked = layer == 0 && w > 300 && h > 300 && !wc.has_ax && (x < -50 || y < -50 || x + w > disp_w + 50 || y + h > disp_h + 50);
				if (!ig && nign < 64 && !parked) {
					ign_id[nign++] = (int)id;
					printf("window %d (%s \"%s\"): ignored (role \"%s\" subrole \"%s\", layer %d, %dx%d at %d,%d)\n",
					       (int)id, owner, name, role, sub, (int)layer, (int)w, (int)h, (int)x, (int)y);
				}
				continue;
			}
			/* CORONA_WIN_POPUP */
			if (!ig && nign < 64) {
				ign_id[nign++] = (int)id;
				printf("window %d (%s \"%s\"): helper reaches outside parent (role \"%s\" subrole \"%s\", layer %d, %dx%d at %d,%d): shown as a popup\n",
				       (int)id, owner, name, role, sub, (int)layer, (int)w, (int)h, (int)x, (int)y);
			}
			helper_pop = 1;
		} else if (!pw && (layer == 0 || layer == 3) && w > 100 && h > 100) {
			if (is_tracked_app((int)pid, owner, front_pid)) {
				struct target tt = { (int)id, (int)pid, x, y, w, h };
				AXRef aw = ax_check ? find_ax_window((int)pid, &tt, 1) : 0;
				char role[64], sub[64];
				int real = !ax_check || ax_window_kind(aw, role, sub, sizeof role);
				if (aw) CFRelease(aw);
				if (real) {
					int ok = add_toplevel((int)id, (int)pid, owner, name, x, y, w, h);
					if (ok) for (int k = 0; k < MAXTOP; k++) if (gws[k].t.id == (int)id) seen[k] = 1;
				}
			}
			continue;
		}
		if ((layer <= 0 && !helper_pop) || w < 24 || h < 16) continue;          /* a popup belongs to a window we stream: same process, above the normal layer */
		struct gw *par = 0; for (int k = 0; k < MAXTOP; k++) if (!gws[k].dead && gws[k].t.pid == (int)pid) par = &gws[k];
		if (!par || !par->added) continue;
		struct gw *g = new_popup(); if (!g) continue;
		g->t.id = (int)id; g->t.pid = (int)pid; g->t.x = x; g->t.y = y; g->t.w = w; g->t.h = h; memcpy(g->t.owner, owner, sizeof owner); memcpy(g->t.name, name, sizeof name);
		g->parent = par->t.id; g->parent_slot = (int)(par - gws); g->slot = par->slot; g->rw = (int)w; g->rh = (int)h; g->ox = (int)x; g->oy = (int)y; g->cw = (int)w; g->ch = (int)h;
		{ double mx, my, mw, mh; if (ax_menu_frame((int)pid, x, y, w, h, &mx, &my, &mw, &mh)) { g->ix = (int)(mx - x); g->iy = (int)(my - y); g->ox = (int)mx; g->oy = (int)my; g->cw = (int)mw; g->ch = (int)mh; g->trimmed = 1; printf("popup %d: the menu itself is %dx%d at (%d,%d), the rest of the window is shadow\n", (int)id, g->cw, g->ch, g->ox, g->oy); } else printf("popup %d: no AXMenu found, using the whole window with its shadow\n", (int)id); }
		g->px = g->ox - par->ox; g->py = g->oy - par->oy;
		printf("popup %d appeared: layer %d, window %dx%d at (%d,%d), inside window %d at (%d,%d)\n", (int)id, (int)layer, (int)w, (int)h, (int)x, (int)y, g->parent, g->px, g->py);
		seen[g - gws] = 1; g->added_ok = 1;
	}
	CFRelease(list); if (nc_pid) clear_banners(nc_pid);
	if (need_relayout && !(buttons_down & 1)) relayout();
	for (int q = 0; q < nsheet; ) if (!sheet_seen[q]) { printf("sheet %d went away\n", sheet_id[q]); for (int r = q; r < nsheet - 1; r++) sheet_id[r] = sheet_id[r + 1]; nsheet--; for (int r = q; r < nsheet; r++) sheet_seen[r] = sheet_seen[r + 1]; } else q++;
	for (int k = 0; k < ngw; k++) if (!gws[k].dead && !seen[k] && gws[k].added_ok && !gws[k].is_popup) check_fullscreen_now(&gws[k]);      /* a window that left the screen list may have gone full screen (its own Space): put it back instead of removing its tile */
	for (int k = 0; k < ngw; k++) if (!gws[k].dead && !seen[k] && gws[k].added_ok && !(gws[k].fs_ns && !gws[k].is_popup && now_ns() - gws[k].fs_ns < 4000000000ull)) remove_win(&gws[k], gws[k].is_popup ? "it went away" : "the window closed or the app quit");
}

/* ---- clipboard (text only, opt in with clip=1; contents are never logged, not even their length) ---- */
static int clip_on; static id clip_pb; static long clip_cc; static unsigned long long clip_last_ns;
static void clip_init(void) {
	void *appkit = dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", 2);
	if (!appkit || !objc_msgSend_p || !objc_getClass("NSPasteboard")) { printf("clipboard: AppKit pasteboard not available, clipboard off\n"); clip_on = 0; return; }
	clip_pb = m0(objc_getClass("NSPasteboard"), "generalPasteboard"); clip_cc = ((long (*)(id, SEL))objc_msgSend_p)(clip_pb, sel_registerName("changeCount"));
	printf("clipboard: sharing text with the host is ON\n");
}
static CFTypeRef clip_type(void) { return cfstr_once(&cs_Utf8, "public.utf8-plain-text"); }
static void clip_poll(void) {            /* the guest's pasteboard changed: send the text to the host */
	if (!clip_on || !clip_pb) return; unsigned long long n = now_ns(); if (n - clip_last_ns < 200000000ull) return; clip_last_ns = n;
	long cc = ((long (*)(id, SEL))objc_msgSend_p)(clip_pb, sel_registerName("changeCount")); if (cc == clip_cc) return; clip_cc = cc;
	id s = m1(clip_pb, "stringForType:", (id)clip_type()); if (!s) return;
	const char *u = ((const char *(*)(id, SEL))objc_msgSend_p)(s, sel_registerName("UTF8String")); if (!u) return;
	size_t len = strlen(u); if (!len || len > CW_CLIP_MAX) return;
	struct cw_clip c = { (uint32_t)len }; send_msg(CW_CLIP, &c, sizeof c, u, len); printf("clipboard: guest -> host\n");
}
static void clip_set(const char *t, size_t len) {   /* the host copied: put its text on the guest's pasteboard */
	if (!clip_on || !clip_pb || !len || len > CW_CLIP_MAX) return; char *z = malloc(len + 1); if (!z) return; memcpy(z, t, len); z[len] = 0;
	CFTypeRef str = CFStringCreateWithCString(0, z, 0x08000100); free(z); if (!str) return;
	((long (*)(id, SEL))objc_msgSend_p)(clip_pb, sel_registerName("clearContents"));
	((char (*)(id, SEL, id, id))objc_msgSend_p)(clip_pb, sel_registerName("setString:forType:"), (id)str, (id)clip_type());
	CFRelease(str);
	clip_cc = ((long (*)(id, SEL))objc_msgSend_p)(clip_pb, sel_registerName("changeCount")); printf("clipboard: host -> guest\n");
}
/* ---- the no-copy route (GH-11): with nocopy=1 the host may take a window's pixels from the guest screen as Reims shows it, so for such a window no
 * frames are captured or sent; the host is told where the window sits on the screen (CW_NC_RECT, in screen pixels). A window gets its rectangle only
 * when it is where relayout put it, wholly on the screen, with no other window of this agent (a popup, a sheet, another tile) over or under it: those
 * would show in its crop. It goes back to frames the moment one of that stops being true, or when the host says it cannot use the rectangle. */
static int nc_overlap(struct gw *g, int x, int y, int w, int h) {
	for (int i = 0; i < ngw; i++) { struct gw *o = &gws[i]; if (o == g || o->dead || (!o->added && !o->added_ok)) continue;
		int ox = o->ox * sc, oy = o->oy * sc, ow = o->cw * sc, oh = o->ch * sc; if (o->is_popup) { ow = (o->cw > 0 ? o->cw : (int)o->t.w) * sc; oh = (o->ch > 0 ? o->ch : (int)o->t.h) * sc; }
		if (x < ox + ow && ox < x + w && y < oy + oh && oy < y + h) return 1; }
	return 0;
}
static int nc_top_overlap(struct gw *g, int x, int y, int w, int h) {
	for (int i = 0; i < MAXTOP; i++) { struct gw *o = &gws[i]; if (o == g || o->dead || o->is_popup || (!o->added && !o->added_ok)) continue;
		int ox = o->ox * sc, oy = o->oy * sc, ow = o->cw * sc, oh = o->ch * sc;
		if (x < ox + ow && ox < x + w && y < oy + oh && oy < y + h) return 1; }
	return 0;
}
static unsigned long long nc_recheck_ns;
static void nc_update(void) {
	if (!nocopy_on) return; int dw = disp_w * sc, dh = disp_h * sc; unsigned long long t = now_ns();
	/* periodic recovery (~2 s): if any top-level window is on frames while overlapping, off-slot, unplaced or stuck at fullscreen height, re-place / retry */
	if (t - nc_recheck_ns >= 2000000000ull) {
		nc_recheck_ns = t; int fix = 0;
		for (int i = 0; i < MAXTOP; i++) { struct gw *g = &gws[i]; if (g->dead || g->is_popup || !g->added || g->nc_en || g->cfg_retry > 0 || g->drag_ignore) continue;
			int x = g->ox * sc, y = g->oy * sc, w = g->cw * sc, h = g->ch * sc;
			int in_slot = g->ox - g->lx <= 6 && g->lx - g->ox <= 6 && g->oy - g->ly <= 6 && g->ly - g->oy <= 6;
			if (g->ax && g->want_w > 0 && g->want_h > 0 && g->ch >= disp_h - 4 && g->want_h < disp_h - 4) { g->cfg_retry = 1; g->cfg_retry_ns = t; continue; }
			if (g->no_space || !in_slot || x < 0 || y < 0 || x + w > dw || y + h > dh || nc_top_overlap(g, x, y, w, h)) fix = 1; }
		if (fix && !(buttons_down & 1)) relayout();
	}
	for (int i = 0; i < ngw; i++) { struct gw *g = &gws[i]; if (g->dead || g->is_popup || !g->added) continue;
		int x = g->ox * sc, y = g->oy * sc, w = g->cw * sc, h = g->ch * sc;
		if (g->nc_sx != x || g->nc_sy != y || g->nc_sw != w || g->nc_sh != h) { g->nc_sx = x; g->nc_sy = y; g->nc_sw = w; g->nc_sh = h; g->nc_stab_ns = t; }
		int settled = g->nc_en || g->nc_fast || (t - g->nc_stab_ns > 700000000ull);      /* a new window is shown from the ring only once its place has not changed for 0.7 s, except on its first instant no-copy pass */
		g->nc_fast = 0;
		int in_slot = g->ox - g->lx <= 6 && g->lx - g->ox <= 6 && g->oy - g->ly <= 6 && g->ly - g->oy <= 6;
		int want = settled && t >= g->nc_block && g->cw > 0 && g->ch > 0 && in_slot && x >= 0 && y >= 0 && x + w <= dw && y + h <= dh && !nc_overlap(g, x, y, w, h);
		if (want && (!g->nc_en || g->nc_x != x || g->nc_y != y || g->nc_w != w || g->nc_h != h)) {
			struct cw_nc_rect r = { (unsigned)g->t.id, x, y, w, h, 1, dw, dh }; send_msg(CW_NC_RECT, &r, sizeof r, 0, 0);
			if (!g->nc_en) printf("window %d: no-copy, %d,%d %dx%d of the %dx%d screen\n", g->t.id, x, y, w, h, dw, dh);
			g->nc_en = 1; g->nc_x = x; g->nc_y = y; g->nc_w = w; g->nc_h = h; }
		else if (!want && g->nc_en) {
			struct cw_nc_rect r = { (unsigned)g->t.id, 0, 0, 0, 0, 0, dw, dh }; send_msg(CW_NC_RECT, &r, sizeof r, 0, 0);
			printf("window %d: back to frames (%s)\n", g->t.id, nc_overlap(g, x, y, w, h) ? "another window of ours is over or under it" : "moved, resized or off the screen"); g->nc_en = 0; free(g->prev); g->prev = 0; }
	}
}
static char hostbuf[CW_CLIP_MAX + 64];
#include "axmenu.inc"

/* ---- background AX poller: periodic menu-bar titles (1.2 s) and fullscreen guard (40 / 300 ms) off the input thread ---- */
static volatile int axbg_lock;
static int axbg_started, axbg_wake[2] = { -1, -1 }, axbg_wake_pend;
static unsigned long long axbg_fs_watch_until;

struct axbg_slot {
	int active, pid;
	uint32_t win_id;
	AXRef ax;
	int menus_dirty;
	uint32_t menus_win_id, menus_cnt, menus_len;
	char menus[1024];
	int fs_dirty;
	uint32_t fs_win_id;
	unsigned long long fs_ns;
};
static struct axbg_slot axbg_slots[MAXTOP];

static void axbg_spin_lock(void) { while (__atomic_exchange_n(&axbg_lock, 1, __ATOMIC_ACQUIRE)) { } }
static void axbg_spin_unlock(void) { __atomic_store_n(&axbg_lock, 0, __ATOMIC_RELEASE); }

static void watch_fullscreen(void) {
	unsigned long long until = now_ns() + 2000000000ull;
	unsigned long long cur = __atomic_load_n(&axbg_fs_watch_until, __ATOMIC_RELAXED);
	if (until > cur) __atomic_store_n(&axbg_fs_watch_until, until, __ATOMIC_RELEASE);
	if (axbg_wake[1] >= 0 && !__atomic_exchange_n(&axbg_wake_pend, 1, __ATOMIC_ACQ_REL)) {
		ssize_t r = write(axbg_wake[1], "w", 1); (void)r;
	}
}

static void *axbg_worker(void *arg) {
	(void)arg;
	static char last_menus[MAXTOP][1024];
	static uint32_t last_menus_id[MAXTOP];
	static unsigned long long menus_ns[MAXTOP];
	unsigned long long fs_last = 0;
	CFTypeRef kfs = cfstr_once(&cs_FullScreen, "AXFullScreen");

	for (;;) {
		int active[MAXTOP], pid[MAXTOP];
		uint32_t win_id[MAXTOP];
		AXRef ax_ref[MAXTOP];
		axbg_spin_lock();
		for (int i = 0; i < MAXTOP; i++) {
			active[i] = axbg_slots[i].active;
			pid[i] = axbg_slots[i].pid;
			win_id[i] = axbg_slots[i].win_id;
			ax_ref[i] = (active[i] && axbg_slots[i].ax) ? CFRetain(axbg_slots[i].ax) : 0;
		}
		axbg_spin_unlock();

		unsigned long long t = now_ns();
		unsigned long long watch = __atomic_load_n(&axbg_fs_watch_until, __ATOMIC_ACQUIRE);
		int wake_main = 0;

		if (t - fs_last >= (t < watch ? 40000000ull : 300000000ull)) {
			fs_last = t;
			for (int i = 0; i < MAXTOP; i++) {
				if (!active[i] || !ax_ref[i] || !kTrue || !kFalse || !kfs) continue;
				if (AXUIElementSetMessagingTimeout) AXUIElementSetMessagingTimeout(ax_ref[i], 0.15f);
				CFTypeRef v = 0;
				if (AXUIElementCopyAttributeValue(ax_ref[i], kfs, &v) == 0 && v) {
					if (v == kTrue) {
						unsigned long long fns = now_ns();
						AXUIElementSetAttributeValue(ax_ref[i], kfs, kFalse);
						axbg_spin_lock();
						if (axbg_slots[i].active && axbg_slots[i].win_id == win_id[i]) {
							axbg_slots[i].fs_dirty = 1;
							axbg_slots[i].fs_win_id = win_id[i];
							axbg_slots[i].fs_ns = fns;
						}
						axbg_spin_unlock();
						wake_main = 1;
					}
					CFRelease(v);
				}
			}
		}

		for (int i = 0; i < MAXTOP; i++) {
			if (!active[i] || pid[i] <= 0) { last_menus_id[i] = 0; last_menus[i][0] = 0; menus_ns[i] = 0; continue; }
			if (last_menus_id[i] != win_id[i]) { last_menus_id[i] = win_id[i]; last_menus[i][0] = 0; menus_ns[i] = 0; }
			if (now_ns() - menus_ns[i] < 1200000000ull) continue;
			menus_ns[i] = now_ns();
			AXRef app = AXUIElementCreateApplication(pid[i]);
			if (!app) continue;
			if (AXUIElementSetMessagingTimeout) AXUIElementSetMessagingTimeout(app, 0.2f);
			CFTypeRef mb = 0, kids = 0;
			char buf[1024]; int len = 0, cnt = 0; buf[0] = 0;
			if (AXUIElementCopyAttributeValue(app, kAXMenuBar, &mb) == 0 && mb) {
				if (AXUIElementCopyAttributeValue(mb, kAXChildren, &kids) == 0 && axm_is_array(kids)) {
					CFIndex n = CFArrayGetCount(kids);
					for (CFIndex j = 1; j < n && cnt < 24; j++) {
						char mt[96]; mt[0] = 0;
						int tl = axm_get_str(CFArrayGetValueAtIndex(kids, j), kAXTitle, mt, sizeof mt);
						if (!tl || len + tl + 2 >= (int)sizeof buf) continue;
						memcpy(buf + len, mt, (size_t)tl); len += tl; buf[len++] = '\n'; cnt++;
					}
				}
				if (kids) CFRelease(kids);
				CFRelease(mb);
			}
			CFRelease(app);
			buf[len] = 0;
			if (strcmp(buf, last_menus[i]) != 0) {
				memcpy(last_menus[i], buf, (size_t)len + 1);
				axbg_spin_lock();
				if (axbg_slots[i].active && axbg_slots[i].win_id == win_id[i]) {
					memcpy(axbg_slots[i].menus, buf, (size_t)len + 1);
					axbg_slots[i].menus_len = (uint32_t)len;
					axbg_slots[i].menus_cnt = (uint32_t)cnt;
					axbg_slots[i].menus_win_id = win_id[i];
					axbg_slots[i].menus_dirty = 1;
				}
				axbg_spin_unlock();
				wake_main = 1;
			}
		}

		for (int i = 0; i < MAXTOP; i++) if (ax_ref[i]) CFRelease(ax_ref[i]);
		if (wake_main && use_sck && !__atomic_exchange_n(&wake_pending, 1, __ATOMIC_ACQ_REL)) {
			ssize_t r = write(wake[1], "x", 1); (void)r;
		}

		int tmo = now_ns() < __atomic_load_n(&axbg_fs_watch_until, __ATOMIC_ACQUIRE) ? 40 : 300;
		struct pollfd p = { axbg_wake[0], 1, 0 };
		if (poll(&p, 1, tmo) > 0 && (p.revents & 1)) {
			char c[16]; ssize_t r = read(axbg_wake[0], c, sizeof c); (void)r;
			__atomic_store_n(&axbg_wake_pend, 0, __ATOMIC_RELEASE);
		}
	}
	return 0;
}

static void axbg_init(void) {
	if (axbg_started) return;
	axmenu_load_syms();
	if (pipe(axbg_wake) != 0) return;
	unsigned long tid = 0;
	if (pthread_create(&tid, 0, axbg_worker, 0) != 0) return;
	axbg_started = 1;
}

static void axbg_poll(void) {
	if (!axbg_started) return;
	AXRef drop_ax[MAXTOP]; int ndrop = 0, wake_bg = 0;
	struct { int have; uint32_t win_id, cnt, len; char menus[1024]; } mres[MAXTOP];
	struct { int have; uint32_t win_id; unsigned long long fs_ns; } fres[MAXTOP];
	memset(mres, 0, sizeof mres); memset(fres, 0, sizeof fres);

	axbg_spin_lock();
	for (int i = 0; i < MAXTOP; i++) {
		struct gw *g = &gws[i];
		struct axbg_slot *s = &axbg_slots[i];
		int want_active = !g->dead && !g->is_popup && g->added;
		uint32_t want_id = want_active ? (uint32_t)g->t.id : 0;
		int want_pid = want_active ? g->t.pid : 0;
		AXRef want_ax = want_active ? g->ax : 0;
		if (want_active && (!s->active || s->win_id != want_id)) wake_bg = 1;
		if (s->ax != want_ax || s->win_id != want_id) {
			if (s->ax && ndrop < MAXTOP) drop_ax[ndrop++] = s->ax;
			s->ax = want_ax ? CFRetain(want_ax) : 0;
		}
		s->active = want_active;
		s->win_id = want_id;
		s->pid = want_pid;
		if (s->menus_dirty) {
			mres[i].have = 1; mres[i].win_id = s->menus_win_id; mres[i].cnt = s->menus_cnt; mres[i].len = s->menus_len;
			memcpy(mres[i].menus, s->menus, s->menus_len + 1);
			s->menus_dirty = 0;
		}
		if (s->fs_dirty) {
			fres[i].have = 1; fres[i].win_id = s->fs_win_id; fres[i].fs_ns = s->fs_ns;
			s->fs_dirty = 0;
		}
	}
	axbg_spin_unlock();

	for (int i = 0; i < ndrop; i++) CFRelease(drop_ax[i]);
	if (wake_bg && axbg_wake[1] >= 0 && !__atomic_exchange_n(&axbg_wake_pend, 1, __ATOMIC_ACQ_REL)) {
		ssize_t r = write(axbg_wake[1], "n", 1); (void)r;
	}

	unsigned long long t = now_ns();
	for (int i = 0; i < MAXTOP; i++) {
		struct gw *g = &gws[i];
		if (g->dead || g->is_popup || !g->added) continue;
		if (mres[i].have && (uint32_t)g->t.id == mres[i].win_id && strcmp(mres[i].menus, g->menus) != 0) {
			memcpy(g->menus, mres[i].menus, mres[i].len + 1);
			struct cw_menus m = { (unsigned)g->t.id, mres[i].cnt, mres[i].len };
			send_msg(CW_MENUS, &m, sizeof m, g->menus, mres[i].len);
			printf("menus of window %d (%s): %u (%s)\n", g->t.id, g->t.owner, mres[i].cnt, mres[i].len ? g->menus : "none");
		}
		if (fres[i].have && (uint32_t)g->t.id == fres[i].win_id) {
			g->fs_ns = fres[i].fs_ns;
			if (!g->fs_sent) {
				g->fs_sent = 1;
				struct cw_fullscreen f = { (unsigned)g->t.id, 1 };
				send_msg(CW_FULLSCREEN, &f, sizeof f, 0, 0);
				printf("window %d: the app went full screen; put back, the host shows the tile full screen\n", g->t.id);
			}
		} else if (g->fs_sent && t - g->fs_ns > 1500000000ull) {
			g->fs_sent = 0;
		}
	}
}

/* ---- winstream set-rt 1|0: toggle Accessibility -> Display -> Reduce transparency via AX ---- */
static int has_ci(const char *h, const char *n) {
	size_t m = strlen(n); if (!m) return 1;
	for (; *h; h++) {
		size_t k = 0;
		while (k < m && h[k]) {
			char a = h[k], b = n[k];
			if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
			if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
			if (a != b) break;
			k++;
		}
		if (k == m) return 1;
	}
	return 0;
}

static int rt_match_text(const char *s) {
	return s && s[0] && (has_ci(s, "reduce transparency") || has_ci(s, "reducetransparency"));
}

static int rt_el_matches(AXRef el, CFTypeRef kLabel, CFTypeRef kHelp, CFTypeRef kIdent, CFTypeRef kVal, CFTypeRef kTUE) {
	char s[256];
	if (axm_get_str(el, kAXTitle, s, sizeof s) && rt_match_text(s)) return 1;
	if (axm_get_str(el, cfstr_once(&cs_Desc, "AXDescription"), s, sizeof s) && rt_match_text(s)) return 1;
	if (kLabel && axm_get_str(el, kLabel, s, sizeof s) && rt_match_text(s)) return 1;
	if (kHelp && axm_get_str(el, kHelp, s, sizeof s) && rt_match_text(s)) return 1;
	if (kIdent && axm_get_str(el, kIdent, s, sizeof s) && rt_match_text(s)) return 1;
	if (kTUE) {
		CFTypeRef tue = 0;
		if (AXUIElementCopyAttributeValue(el, kTUE, &tue) == 0 && tue) {
			int hit = 0;
			if (axm_is_ax(tue)) {
				if (kVal && axm_get_str(tue, kVal, s, sizeof s) && rt_match_text(s)) hit = 1;
				else if (axm_get_str(tue, kAXTitle, s, sizeof s) && rt_match_text(s)) hit = 1;
				else if (axm_get_str(tue, cfstr_once(&cs_Desc, "AXDescription"), s, sizeof s) && rt_match_text(s)) hit = 1;
			}
			CFRelease(tue);
			if (hit) return 1;
		}
	}
	return 0;
}

static AXRef rt_find_toggle(AXRef el, int depth, int *budget, CFTypeRef kLabel, CFTypeRef kHelp, CFTypeRef kIdent, CFTypeRef kVal, CFTypeRef kTUE) {
	if (!el || depth > 24 || *budget <= 0) return 0;
	(*budget)--;
	char role[64], sub[64];
	axm_get_str(el, kAXRole, role, sizeof role);
	axm_get_str(el, kAXSubrole, sub, sizeof sub);
	int is_toggle = !strcmp(role, "AXCheckBox") || !strcmp(role, "AXSwitch") || !strcmp(sub, "AXSwitch");
	if (is_toggle && rt_el_matches(el, kLabel, kHelp, kIdent, kVal, kTUE)) return CFRetain(el);

	CFTypeRef kids = 0;
	if (AXUIElementCopyAttributeValue(el, kAXChildren, &kids) != 0 || !axm_is_array(kids)) {
		if (kids) CFRelease(kids);
		return 0;
	}
	CFIndex n = CFArrayGetCount(kids);
	int saw_label = 0; AXRef sibling_toggle = 0, found = 0;
	for (CFIndex i = 0; i < n && *budget > 0; i++) {
		AXRef c = CFArrayGetValueAtIndex(kids, i);
		char cr[64], cs[64], txt[256];
		axm_get_str(c, kAXRole, cr, sizeof cr);
		axm_get_str(c, kAXSubrole, cs, sizeof cs);
		int c_toggle = !strcmp(cr, "AXCheckBox") || !strcmp(cr, "AXSwitch") || !strcmp(cs, "AXSwitch");
		if (c_toggle) {
			if (rt_el_matches(c, kLabel, kHelp, kIdent, kVal, kTUE)) { found = CFRetain(c); break; }
			if (!sibling_toggle) sibling_toggle = c;
		} else if (!strcmp(cr, "AXStaticText")) {
			if ((kVal && axm_get_str(c, kVal, txt, sizeof txt) && rt_match_text(txt)) ||
			    (axm_get_str(c, kAXTitle, txt, sizeof txt) && rt_match_text(txt)))
				saw_label = 1;
		}
		found = rt_find_toggle(c, depth + 1, budget, kLabel, kHelp, kIdent, kVal, kTUE);
		if (found) break;
	}
	if (!found && saw_label && sibling_toggle) found = CFRetain(sibling_toggle);
	CFRelease(kids);
	return found;
}

static int rt_current(id ws) {
	return ((unsigned char (*)(id, SEL))objc_msgSend_p)(ws, sel_registerName("accessibilityDisplayShouldReduceTransparency")) ? 1 : 0;
}

static id rt_find_sysprefs_app(void) {
	id ra_cls = objc_getClass("NSRunningApplication"), ns_str_cls = objc_getClass("NSString");
	if (!ra_cls || !ns_str_cls) return 0;
	id bid = ((id (*)(id, SEL, const char *))objc_msgSend_p)(ns_str_cls, sel_registerName("stringWithUTF8String:"), "com.apple.systempreferences");
	if (!bid) return 0;
	id arr = m1(ra_cls, "runningApplicationsWithBundleIdentifier:", bid);
	if (!arr || mcount(arr, "count") == 0) return 0;
	return ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(arr, sel_registerName("objectAtIndex:"), 0);
}

static int set_rt_main(int argc, char **argv) {
	if (argc < 3 || (strcmp(argv[2], "0") != 0 && strcmp(argv[2], "1") != 0)) {
		printf("usage: winstream set-rt 1|0\n");
		return 2;
	}
	int want = argv[2][0] == '1';
	axmenu_load_syms();
	if (!objc_lib) objc_lib = dlopen("/usr/lib/libobjc.A.dylib", 2);
	dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", 2);
	dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", 2);
	if (objc_lib) {
		if (!objc_msgSend_p) objc_msgSend_p = dlsym(objc_lib, "objc_msgSend");
		if (!objc_getClass) LOAD(objc_lib, objc_getClass);
		if (!sel_registerName) LOAD(objc_lib, sel_registerName);
	}
	if (!CFRunLoopRunInMode) LOAD(cf, CFRunLoopRunInMode);
	if (!kRunLoopMode) { CFTypeRef *pm = dlsym(cf, "kCFRunLoopDefaultMode"); kRunLoopMode = pm ? *pm : 0; }
	if (!objc_msgSend_p || !objc_getClass || !sel_registerName) { printf("set-rt: objc runtime unavailable\n"); return 1; }

	id ws_cls = objc_getClass("NSWorkspace"), ws = ws_cls ? m0(ws_cls, "sharedWorkspace") : 0;
	if (!ws) { printf("set-rt: NSWorkspace unavailable\n"); return 1; }
	int cur = rt_current(ws);
	printf("set-rt: accessibilityDisplayShouldReduceTransparency=%d want=%d\n", cur, want);
	if (cur == want) return 0;

	if (!AXIsProcessTrusted || !AXIsProcessTrusted()) {
		printf("set-rt: accessibility NOT granted\n");
		return 1;
	}
	id ns_url_cls = objc_getClass("NSURL"), ns_str_cls = objc_getClass("NSString");
	if (!ns_url_cls || !ns_str_cls) { printf("set-rt: NSURL/NSString unavailable\n"); return 1; }
	id url_str = ((id (*)(id, SEL, const char *))objc_msgSend_p)(ns_str_cls, sel_registerName("stringWithUTF8String:"),
		"x-apple.systempreferences:com.apple.Accessibility-Settings.extension?Display");
	id url = url_str ? m1(ns_url_cls, "URLWithString:", url_str) : 0;
	if (!url || !((unsigned char (*)(id, SEL, id))objc_msgSend_p)(ws, sel_registerName("openURL:"), url)) {
		printf("set-rt: failed to open Accessibility Display pane\n");
		return 1;
	}

	CFTypeRef kLabel = CFStringCreateWithCString(0, "AXLabel", 0x08000100);
	CFTypeRef kHelp = CFStringCreateWithCString(0, "AXHelp", 0x08000100);
	CFTypeRef kIdent = CFStringCreateWithCString(0, "AXIdentifier", 0x08000100);
	CFTypeRef kVal = CFStringCreateWithCString(0, "AXValue", 0x08000100);
	CFTypeRef kTUE = CFStringCreateWithCString(0, "AXTitleUIElement", 0x08000100);
	CFTypeRef kWins = cfstr_once(&cs_Windows, "AXWindows");

	id sysprefs = 0;
	int pressed = 0;
	for (int attempt = 0; attempt < 35 && !pressed; attempt++) {
		if (CFRunLoopRunInMode && kRunLoopMode) CFRunLoopRunInMode(kRunLoopMode, 0.2, 0); else usleep(200000);
		if (rt_current(ws) == want) { pressed = 1; break; }
		sysprefs = rt_find_sysprefs_app();
		if (!sysprefs) continue;
		int pid = ((int (*)(id, SEL))objc_msgSend_p)(sysprefs, sel_registerName("processIdentifier"));
		if (pid <= 0) continue;
		AXRef app = AXUIElementCreateApplication(pid);
		if (!app) continue;
		if (AXUIElementSetMessagingTimeout) AXUIElementSetMessagingTimeout(app, 0.5f);
		AXRef toggle = 0;
		CFTypeRef wins_arr = 0;
		if (kWins && AXUIElementCopyAttributeValue(app, kWins, &wins_arr) == 0 && axm_is_array(wins_arr)) {
			CFIndex nw = CFArrayGetCount(wins_arr);
			for (CFIndex wi = 0; wi < nw && !toggle; wi++) {
				int budget = 2500;
				toggle = rt_find_toggle(CFArrayGetValueAtIndex(wins_arr, wi), 0, &budget, kLabel, kHelp, kIdent, kVal, kTUE);
			}
			CFRelease(wins_arr);
		}
		if (!toggle) {
			int budget = 2500;
			toggle = rt_find_toggle(app, 0, &budget, kLabel, kHelp, kIdent, kVal, kTUE);
		}
		if (toggle) {
			int perr = AXUIElementPerformAction(toggle, kAXPress);
			printf("set-rt: pressed Reduce transparency toggle (err=%d)\n", perr);
			CFRelease(toggle);
			pressed = (perr == 0);
		}
		CFRelease(app);
	}

	if (pressed) {
		for (int i = 0; i < 30; i++) {
			if (rt_current(ws) == want) break;
			if (CFRunLoopRunInMode && kRunLoopMode) CFRunLoopRunInMode(kRunLoopMode, 0.1, 0); else usleep(100000);
		}
	}
	if (!sysprefs) sysprefs = rt_find_sysprefs_app();
	if (sysprefs) {
		((unsigned char (*)(id, SEL))objc_msgSend_p)(sysprefs, sel_registerName("terminate"));
		if (CFRunLoopRunInMode && kRunLoopMode) CFRunLoopRunInMode(kRunLoopMode, 0.1, 0); else usleep(100000);
	}
	if (kLabel) CFRelease(kLabel);
	if (kHelp) CFRelease(kHelp);
	if (kIdent) CFRelease(kIdent);
	if (kVal) CFRelease(kVal);
	if (kTUE) CFRelease(kTUE);

	cur = rt_current(ws);
	printf("set-rt: done accessibilityDisplayShouldReduceTransparency=%d want=%d\n", cur, want);
	return cur == want ? 0 : 1;
}

/* ---- Multi-app warm launch (CW_LAUNCH_APP) & application catalog (CW_CATALOG_REQ -> CW_APP_CATALOG) ---- */
static void *(*objc_arp_push)(void);
static void (*objc_arp_pop)(void *);
static void *launch_sem;
static struct blk launch_blk;
static int launch_blk_ready;
static int launch_res_pid;
static char launch_res_err[192], launch_res_locname[96];

static int ensure_objc_appkit(void) {
	if (!objc_lib) objc_lib = dlopen("/usr/lib/libobjc.A.dylib", 2);
	dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", 2);
	dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", 2);
	if (objc_lib) {
		if (!objc_msgSend_p) objc_msgSend_p = dlsym(objc_lib, "objc_msgSend");
		if (!objc_getClass) LOAD(objc_lib, objc_getClass);
		if (!sel_registerName) LOAD(objc_lib, sel_registerName);
		if (!objc_arp_push) *(void **)&objc_arp_push = dlsym(objc_lib, "objc_autoreleasePoolPush");
		if (!objc_arp_pop) *(void **)&objc_arp_pop = dlsym(objc_lib, "objc_autoreleasePoolPop");
	}
	void *sys = (void *)-2;
	if (!dispatch_semaphore_create) LOAD(sys, dispatch_semaphore_create);
	if (!dispatch_semaphore_wait) LOAD(sys, dispatch_semaphore_wait);
	if (!dispatch_semaphore_signal) LOAD(sys, dispatch_semaphore_signal);
	if (!CFRunLoopRunInMode && cf) LOAD(cf, CFRunLoopRunInMode);
	if (!kRunLoopMode && cf) { CFTypeRef *pm = dlsym(cf, "kCFRunLoopDefaultMode"); kRunLoopMode = pm ? *pm : 0; }
	return objc_msgSend_p && objc_getClass && sel_registerName;
}

static id nsstr(const char *s) {
	if (!s) return 0;
	id cls = objc_getClass("NSString");
	if (!cls) return 0;
	return ((id (*)(id, SEL, const char *))objc_msgSend_p)(cls, sel_registerName("stringWithUTF8String:"), s);
}

static const char *nsstr_utf8(id s) {
	if (!s) return 0;
	return ((const char *(*)(id, SEL))objc_msgSend_p)(s, sel_registerName("UTF8String"));
}

/* Cached NSRunningApplication metadata per PID (bundle id, bundle path, executable path, activation policy). */
#define PID_META_CAP 64
struct pid_meta_entry {
	int pid;
	int is_regular;
	char bundle_id[128];
	char bundle_path[256];
	char exec_path[256];
};
static struct pid_meta_entry pid_meta_cache[PID_META_CAP];
static int pid_meta_rr;
static int pre_launch_pids[256];
static int n_pre_launch_pids;

static int frontmost_app_pid(void) {
	if (!ensure_objc_appkit()) return 0;
	void *pool = objc_arp_push ? objc_arp_push() : 0;
	id ws_cls = objc_getClass("NSWorkspace");
	id ws = ws_cls ? m0(ws_cls, "sharedWorkspace") : 0;
	id fa = ws ? m0(ws, "frontmostApplication") : 0;
	int fpid = fa ? ((int (*)(id, SEL))objc_msgSend_p)(fa, sel_registerName("processIdentifier")) : 0;
	if (pool) objc_arp_pop(pool);
	return fpid;
}

static void get_pid_meta(int pid, char *bid, size_t bcap, char *bpath, size_t bpcap, char *epath, size_t epcap, int *is_regular) {
	if (bid && bcap) bid[0] = 0;
	if (bpath && bpcap) bpath[0] = 0;
	if (epath && epcap) epath[0] = 0;
	if (is_regular) *is_regular = 0;
	if (pid <= 0) return;
	for (int i = 0; i < PID_META_CAP; i++) {
		if (pid_meta_cache[i].pid == pid) {
			if (bid && bcap) { strncpy(bid, pid_meta_cache[i].bundle_id, bcap - 1); bid[bcap - 1] = 0; }
			if (bpath && bpcap) { strncpy(bpath, pid_meta_cache[i].bundle_path, bpcap - 1); bpath[bpcap - 1] = 0; }
			if (epath && epcap) { strncpy(epath, pid_meta_cache[i].exec_path, epcap - 1); epath[epcap - 1] = 0; }
			if (is_regular) *is_regular = pid_meta_cache[i].is_regular;
			return;
		}
	}
	if (!ensure_objc_appkit()) return;
	void *pool = objc_arp_push ? objc_arp_push() : 0;
	id ra_cls = objc_getClass("NSRunningApplication");
	id ra = ra_cls ? ((id (*)(id, SEL, int))objc_msgSend_p)(ra_cls, sel_registerName("runningApplicationWithProcessIdentifier:"), pid) : 0;
	struct pid_meta_entry *e = &pid_meta_cache[pid_meta_rr++ % PID_META_CAP];
	memset(e, 0, sizeof *e);
	e->pid = pid;
	if (ra) {
		const char *u = nsstr_utf8(m0(ra, "bundleIdentifier"));
		if (u) { strncpy(e->bundle_id, u, sizeof e->bundle_id - 1); e->bundle_id[sizeof e->bundle_id - 1] = 0; }
		id bu = m0(ra, "bundleURL");
		const char *bp = bu ? nsstr_utf8(m0(bu, "path")) : 0;
		if (bp) { strncpy(e->bundle_path, bp, sizeof e->bundle_path - 1); e->bundle_path[sizeof e->bundle_path - 1] = 0; }
		id eu = m0(ra, "executableURL");
		const char *ep = eu ? nsstr_utf8(m0(eu, "path")) : 0;
		if (ep) { strncpy(e->exec_path, ep, sizeof e->exec_path - 1); e->exec_path[sizeof e->exec_path - 1] = 0; }
		long pol = ((long (*)(id, SEL))objc_msgSend_p)(ra, sel_registerName("activationPolicy"));
		e->is_regular = (pol == 0);
	}
	if (pool) objc_arp_pop(pool);
	if (bid && bcap) { strncpy(bid, e->bundle_id, bcap - 1); bid[bcap - 1] = 0; }
	if (bpath && bpcap) { strncpy(bpath, e->bundle_path, bpcap - 1); bpath[bpcap - 1] = 0; }
	if (epath && epcap) { strncpy(epath, e->exec_path, epcap - 1); epath[epcap - 1] = 0; }
	if (is_regular) *is_regular = e->is_regular;
}

static void snapshot_running_pids(void) {
	n_pre_launch_pids = 0;
	if (!ensure_objc_appkit()) return;
	void *pool = objc_arp_push ? objc_arp_push() : 0;
	id ws_cls = objc_getClass("NSWorkspace");
	id ws = ws_cls ? m0(ws_cls, "sharedWorkspace") : 0;
	id apps = ws ? m0(ws, "runningApplications") : 0;
	if (apps) {
		unsigned long cnt = mcount(apps, "count");
		for (unsigned long i = 0; i < cnt && n_pre_launch_pids < 256; i++) {
			id ra = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(apps, sel_registerName("objectAtIndex:"), i);
			int p = ra ? ((int (*)(id, SEL))objc_msgSend_p)(ra, sel_registerName("processIdentifier")) : 0;
			if (p > 0) pre_launch_pids[n_pre_launch_pids++] = p;
		}
	}
	if (pool) objc_arp_pop(pool);
}

static int pid_is_new_since_launch(int pid) {
	if (pid <= 0 || n_pre_launch_pids == 0) return 0;
	for (int i = 0; i < n_pre_launch_pids; i++)
		if (pre_launch_pids[i] == pid) return 0;
	return 1;
}

static void launch_done_cb(struct blk *b, id app, id err) {
	(void)b;
	launch_res_pid = 0;
	launch_res_err[0] = 0;
	launch_res_locname[0] = 0;
	if (app) {
		launch_res_pid = ((int (*)(id, SEL))objc_msgSend_p)(app, sel_registerName("processIdentifier"));
		id ln = m0(app, "localizedName");
		const char *u = nsstr_utf8(ln);
		if (u) { strncpy(launch_res_locname, u, sizeof launch_res_locname - 1); launch_res_locname[sizeof launch_res_locname - 1] = 0; }
	}
	if (err) {
		const char *e = errtext(err);
		if (e) { strncpy(launch_res_err, e, sizeof launch_res_err - 1); launch_res_err[sizeof launch_res_err - 1] = 0; }
	}
	if (launch_sem) dispatch_semaphore_signal(launch_sem);
}

static void send_launch_status(uint32_t req_id, uint32_t status, int32_t pid, const char *detail) {
	size_t dlen = detail ? strlen(detail) : 0;
	if (dlen > 512) dlen = 512;
	struct cw_handoff_status st = { req_id, status, pid, (uint16_t)dlen, 0 };
	send_msg(CW_LAUNCH_STATUS, &st, sizeof st, detail, dlen);
}

static id resolve_app_url(id ws, id fm, const char *spec) {
	id ns_url_cls = objc_getClass("NSURL");
	if (!ns_url_cls || !spec || !spec[0]) return 0;
	if (spec[0] == '/') {
		id p = nsstr(spec);
		if (p && ((unsigned char (*)(id, SEL, id))objc_msgSend_p)(fm, sel_registerName("fileExistsAtPath:"), p))
			return m1(ns_url_cls, "fileURLWithPath:", p);
		return 0;
	}
	id s = nsstr(spec);
	if (!s) return 0;
	id u = m1(ws, "URLForApplicationWithBundleIdentifier:", s);
	if (u) return u;
	id full = m1(ws, "fullPathForApplication:", s);
	if (full) return m1(ns_url_cls, "fileURLWithPath:", full);
	const char *home = getenv("HOME");
	char cand[512];
	const char *dirs[4] = { "/Applications", "/System/Applications", "/System/Applications/Utilities", 0 };
	for (int i = 0; i < 4; i++) {
		char hdir[256];
		const char *dir = dirs[i];
		if (!dir) {
			if (!home || !home[0]) continue;
			snprintf(hdir, sizeof hdir, "%s/Applications", home);
			dir = hdir;
		}
		size_t sl = strlen(spec);
		int has_ext = sl > 4 && ci_eq(spec + sl - 4, ".app");
		snprintf(cand, sizeof cand, has_ext ? "%s/%s" : "%s/%s.app", dir, spec);
		id cp = nsstr(cand);
		if (cp && ((unsigned char (*)(id, SEL, id))objc_msgSend_p)(fm, sel_registerName("fileExistsAtPath:"), cp))
			return m1(ns_url_cls, "fileURLWithPath:", cp);
	}
	return 0;
}

static void resolve_and_track_spec(const char *spec) {
	if (!spec || !spec[0] || spec[0] == '#') return;
	track_app(spec, 0, 0);
	if (!ensure_objc_appkit()) return;
	void *pool = objc_arp_push ? objc_arp_push() : 0;
	id ws_cls = objc_getClass("NSWorkspace"), fm_cls = objc_getClass("NSFileManager");
	id ws = ws_cls ? m0(ws_cls, "sharedWorkspace") : 0;
	id fm = fm_cls ? m0(fm_cls, "defaultManager") : 0;
	id app_url = (ws && fm) ? resolve_app_url(ws, fm, spec) : 0;
	if (app_url) {
		char bid[128] = "", dname[96] = "", apath[256] = "";
		const char *ap = nsstr_utf8(m0(app_url, "path"));
		if (ap) { strncpy(apath, ap, sizeof apath - 1); apath[sizeof apath - 1] = 0; }
		id b_cls = objc_getClass("NSBundle");
		id bnd = b_cls ? m1(b_cls, "bundleWithURL:", app_url) : 0;
		if (bnd) {
			const char *bu = nsstr_utf8(m0(bnd, "bundleIdentifier"));
			if (bu) { strncpy(bid, bu, sizeof bid - 1); bid[sizeof bid - 1] = 0; }
			id info = m0(bnd, "infoDictionary");
			if (info) {
				const char *dn = nsstr_utf8(m1(info, "objectForKey:", nsstr("CFBundleDisplayName")));
				if (!dn || !dn[0]) dn = nsstr_utf8(m1(info, "objectForKey:", nsstr("CFBundleName")));
				if (dn && dn[0]) { strncpy(dname, dn, sizeof dname - 1); dname[sizeof dname - 1] = 0; }
			}
		}
		track_app_ex(dname[0] ? dname : spec, bid, apath, 0);
		if (dname[0] && !ci_eq(spec, dname) && spec[0] != '/')
			track_app_ex(spec, bid, apath, 0);
	}
	if (pool) objc_arp_pop(pool);
}

static void handle_launch_app(const char *buf, uint32_t len) {
	if (len < sizeof(struct cw_launch_app)) return;
	struct cw_launch_app la;
	memcpy(&la, buf, sizeof la);
	if (la.bundle_id_len == 0 || la.bundle_id_len > CW_HANDOFF_BUNDLE_MAX ||
	    la.target_len > CW_HANDOFF_URL_MAX ||
	    len < sizeof la + (size_t)la.bundle_id_len + (size_t)la.target_len + (size_t)la.arg_len) {
		send_launch_status(la.req_id, CW_STATUS_FAILED, 0, "invalid launch payload");
		return;
	}
	char spec[CW_HANDOFF_BUNDLE_MAX + 1];
	memcpy(spec, buf + sizeof la, la.bundle_id_len);
	spec[la.bundle_id_len] = 0;
	char target[CW_HANDOFF_PATH_MAX + 1];
	size_t tlen = la.target_len;
	if (tlen > CW_HANDOFF_PATH_MAX) tlen = CW_HANDOFF_PATH_MAX;
	if (tlen) memcpy(target, buf + sizeof la + la.bundle_id_len, tlen);
	target[tlen] = 0;

	if (!ensure_objc_appkit() || !dispatch_semaphore_create || !dispatch_semaphore_wait || !dispatch_semaphore_signal) {
		send_launch_status(la.req_id, CW_STATUS_UNSUPPORTED, 0, "AppKit runtime unavailable");
		return;
	}
	void *pool = objc_arp_push ? objc_arp_push() : 0;
	id ws_cls = objc_getClass("NSWorkspace"), fm_cls = objc_getClass("NSFileManager");
	id ws = ws_cls ? m0(ws_cls, "sharedWorkspace") : 0;
	id fm = fm_cls ? m0(fm_cls, "defaultManager") : 0;
	if (!ws || !fm) {
		if (pool) objc_arp_pop(pool);
		send_launch_status(la.req_id, CW_STATUS_UNSUPPORTED, 0, "NSWorkspace unavailable");
		return;
	}

	id app_url = resolve_app_url(ws, fm, spec);
	if (!app_url) {
		printf("launch req=%u: app \"%s\" not found\n", la.req_id, spec);
		if (pool) objc_arp_pop(pool);
		send_launch_status(la.req_id, CW_STATUS_NOT_FOUND, 0, "application not found");
		return;
	}

	char bid[128] = "", dname[96] = "", apath[256] = "";
	const char *ap = nsstr_utf8(m0(app_url, "path"));
	if (ap) { strncpy(apath, ap, sizeof apath - 1); apath[sizeof apath - 1] = 0; }
	id b_cls = objc_getClass("NSBundle");
	id bnd = b_cls ? m1(b_cls, "bundleWithURL:", app_url) : 0;
	if (bnd) {
		const char *bu = nsstr_utf8(m0(bnd, "bundleIdentifier"));
		if (bu) { strncpy(bid, bu, sizeof bid - 1); bid[sizeof bid - 1] = 0; }
		id info = m0(bnd, "infoDictionary");
		if (info) {
			const char *dn = nsstr_utf8(m1(info, "objectForKey:", nsstr("CFBundleDisplayName")));
			if (!dn || !dn[0]) dn = nsstr_utf8(m1(info, "objectForKey:", nsstr("CFBundleName")));
			if (dn && dn[0]) { strncpy(dname, dn, sizeof dname - 1); dname[sizeof dname - 1] = 0; }
		}
	}
	if (!dname[0]) {
		const char *p = nsstr_utf8(m0(app_url, "lastPathComponent"));
		if (p) {
			strncpy(dname, p, sizeof dname - 1); dname[sizeof dname - 1] = 0;
			size_t dl = strlen(dname);
			if (dl > 4 && ci_eq(dname + dl - 4, ".app")) dname[dl - 4] = 0;
		} else {
			strncpy(dname, spec, sizeof dname - 1); dname[sizeof dname - 1] = 0;
		}
	}
	snapshot_running_pids();
	track_app_ex(dname, bid, apath, 0);
	if (spec[0] != '/' && !ci_eq(spec, dname) && !ci_eq(spec, bid))
		track_app_ex(spec, bid, apath, 0);
	last_launch_ns = now_ns();
	launch_grace_until_ns = last_launch_ns + 25000000000ull;

	id cfg_cls = objc_getClass("NSWorkspaceOpenConfiguration");
	id cfg = cfg_cls ? m0(cfg_cls, "configuration") : 0;
	if (cfg) {
		((void (*)(id, SEL, char))objc_msgSend_p)(cfg, sel_registerName("setActivates:"), (la.flags & CW_LAUNCH_BACKGROUND) ? 0 : 1);
		((void (*)(id, SEL, char))objc_msgSend_p)(cfg, sel_registerName("setCreatesNewApplicationInstance:"), (la.flags & CW_LAUNCH_NEW_INSTANCE) ? 1 : 0);
	}
	if (!launch_sem) launch_sem = dispatch_semaphore_create(0);
	while (dispatch_semaphore_wait(launch_sem, 0) == 0) { }
	if (!launch_blk_ready) {
		launch_blk.isa = dlsym((void *)-2, "_NSConcreteGlobalBlock");
		launch_blk.flags = 1 << 28;
		launch_blk.reserved = 0;
		launch_blk.invoke = (void *)launch_done_cb;
		launch_blk.desc = &bdesc;
		launch_blk_ready = 1;
	}
	launch_res_pid = 0; launch_res_err[0] = 0; launch_res_locname[0] = 0;

	if (tlen > 0) {
		id ns_url_cls = objc_getClass("NSURL"), arr_cls = objc_getClass("NSArray");
		id turl = (la.flags & CW_LAUNCH_WITH_URL)
			? m1(ns_url_cls, "URLWithString:", nsstr(target))
			: m1(ns_url_cls, "fileURLWithPath:", nsstr(target));
		id urls = (turl && arr_cls) ? m1(arr_cls, "arrayWithObject:", turl) : 0;
		if (!urls) {
			if (pool) objc_arp_pop(pool);
			send_launch_status(la.req_id, CW_STATUS_FAILED, 0, "invalid target path or URL");
			return;
		}
		((void (*)(id, SEL, id, id, id, void *))objc_msgSend_p)(
			ws, sel_registerName("openURLs:withApplicationAtURL:configuration:completionHandler:"),
			urls, app_url, cfg, &launch_blk);
	} else {
		((void (*)(id, SEL, id, id, void *))objc_msgSend_p)(
			ws, sel_registerName("openApplicationAtURL:configuration:completionHandler:"),
			app_url, cfg, &launch_blk);
	}

	int got = 0;
	for (int i = 0; i < 250; i++) {
		if (CFRunLoopRunInMode && kRunLoopMode) CFRunLoopRunInMode(kRunLoopMode, 0.02, 0);
		else usleep(20000);
		if (dispatch_semaphore_wait(launch_sem, 0) == 0) { got = 1; break; }
	}
	if (!got && bid[0]) {
		id ra_cls = objc_getClass("NSRunningApplication");
		id arr = ra_cls ? m1(ra_cls, "runningApplicationsWithBundleIdentifier:", nsstr(bid)) : 0;
		if (arr && mcount(arr, "count") > 0) {
			id ra = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(arr, sel_registerName("objectAtIndex:"), 0);
			launch_res_pid = ((int (*)(id, SEL))objc_msgSend_p)(ra, sel_registerName("processIdentifier"));
			got = launch_res_pid > 0;
		}
	}

	if (got && launch_res_pid > 0 && !launch_res_err[0]) {
		const char *owner = launch_res_locname[0] ? launch_res_locname : dname;
		track_app_ex(owner, bid, apath, launch_res_pid);
		last_launch_ns = now_ns();
		launch_grace_until_ns = last_launch_ns + 25000000000ull;
		last_scan = 0;
		printf("launch req=%u: started \"%s\" (bundle=%s pid=%d)\n", la.req_id, owner, bid[0] ? bid : "-", launch_res_pid);
		send_launch_status(la.req_id, CW_STATUS_OK, launch_res_pid, owner);
	} else {
		const char *err = launch_res_err[0] ? launch_res_err : "launch timed out";
		printf("launch req=%u: failed \"%s\": %s\n", la.req_id, spec, err);
		send_launch_status(la.req_id, CW_STATUS_FAILED, 0, err);
	}
	if (pool) objc_arp_pop(pool);
}

struct cat_buf {
	uint8_t *data;
	size_t len, cap;
	uint32_t count;
	char seen_bids[256][128];
	int nseen;
};

static int cat_seen(struct cat_buf *cb, const char *bid) {
	for (int i = 0; i < cb->nseen; i++)
		if (ci_eq(cb->seen_bids[i], bid)) return 1;
	if (cb->nseen < 256) {
		strncpy(cb->seen_bids[cb->nseen], bid, sizeof cb->seen_bids[0] - 1);
		cb->seen_bids[cb->nseen][sizeof cb->seen_bids[0] - 1] = 0;
		cb->nseen++;
	}
	return 0;
}

static void cat_append_app(struct cat_buf *cb, id fm, const char *app_path, uint32_t base_flags, uint32_t req_flags) {
	char plist[512];
	snprintf(plist, sizeof plist, "%s/Contents/Info.plist", app_path);
	id dict_cls = objc_getClass("NSDictionary");
	id info = dict_cls ? m1(dict_cls, "dictionaryWithContentsOfFile:", nsstr(plist)) : 0;
	if (!info) return;
	const char *bid = nsstr_utf8(m1(info, "objectForKey:", nsstr("CFBundleIdentifier")));
	if (!bid || !bid[0] || cat_seen(cb, bid)) return;
	const char *name = nsstr_utf8(m1(info, "objectForKey:", nsstr("CFBundleDisplayName")));
	if (!name || !name[0]) name = nsstr_utf8(m1(info, "objectForKey:", nsstr("CFBundleName")));
	char fallback_name[128];
	if (!name || !name[0]) {
		const char *slash = app_path;
		for (const char *p = app_path; *p; p++) if (*p == '/') slash = p + 1;
		strncpy(fallback_name, slash, sizeof fallback_name - 1); fallback_name[sizeof fallback_name - 1] = 0;
		size_t nl = strlen(fallback_name);
		if (nl > 4 && ci_eq(fallback_name + nl - 4, ".app")) fallback_name[nl - 4] = 0;
		name = fallback_name;
	}
	uint32_t eflags = base_flags;
	id ui = m1(info, "objectForKey:", nsstr("LSUIElement"));
	id bg = m1(info, "objectForKey:", nsstr("LSBackgroundOnly"));
	if ((ui && ((unsigned char (*)(id, SEL))objc_msgSend_p)(ui, sel_registerName("boolValue"))) ||
	    (bg && ((unsigned char (*)(id, SEL))objc_msgSend_p)(bg, sel_registerName("boolValue"))))
		eflags |= CW_APP_ENTRY_HIDDEN;

	char icon_path[512] = "";
	if (req_flags & CW_CAT_FLAG_INCLUDE_ICONS) {
		const char *ic = nsstr_utf8(m1(info, "objectForKey:", nsstr("CFBundleIconFile")));
		if (ic && ic[0]) {
			size_t il = strlen(ic);
			int has_icns = il > 5 && ci_eq(ic + il - 5, ".icns");
			snprintf(icon_path, sizeof icon_path, has_icns ? "%s/Contents/Resources/%s" : "%s/Contents/Resources/%s.icns", app_path, ic);
			if (!((unsigned char (*)(id, SEL, id))objc_msgSend_p)(fm, sel_registerName("fileExistsAtPath:"), nsstr(icon_path)))
				icon_path[0] = 0;
		}
	}

	size_t bl = strlen(bid), nl = strlen(name), pl = strlen(app_path), il = strlen(icon_path);
	if (bl > CW_HANDOFF_BUNDLE_MAX || nl > 256 || pl > CW_HANDOFF_PATH_MAX || il > CW_HANDOFF_PATH_MAX) return;
	struct cw_app_entry e = { eflags, (uint16_t)bl, (uint16_t)nl, (uint16_t)pl, (uint16_t)il };
	size_t wsz = cw_app_entry_wire_size(&e);
	if (cb->len + wsz > CW_HANDOFF_CATALOG_MAX) return;
	if (cb->len + wsz > cb->cap) {
		size_t ncap = cb->cap ? cb->cap * 2 : 16384;
		while (ncap < cb->len + wsz) ncap *= 2;
		uint8_t *nd = malloc(ncap);
		if (!nd) return;
		if (cb->len) memcpy(nd, cb->data, cb->len);
		free(cb->data); cb->data = nd; cb->cap = ncap;
	}
	uint8_t *dst = cb->data + cb->len;
	memset(dst, 0, wsz);
	memcpy(dst, &e, sizeof e);
	size_t off = sizeof e;
	memcpy(dst + off, bid, bl); off += bl;
	memcpy(dst + off, name, nl); off += nl;
	memcpy(dst + off, app_path, pl); off += pl;
	if (il) memcpy(dst + off, icon_path, il);
	cb->len += wsz;
	cb->count++;
}

static void cat_scan_dir(struct cat_buf *cb, id fm, const char *dir, uint32_t base_flags, uint32_t req_flags) {
	if (!dir || !dir[0]) return;
	id err = 0;
	id list = ((id (*)(id, SEL, id, id *))objc_msgSend_p)(fm, sel_registerName("contentsOfDirectoryAtPath:error:"), nsstr(dir), &err);
	if (!list) return;
	unsigned long n = mcount(list, "count");
	for (unsigned long i = 0; i < n; i++) {
		id item = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(list, sel_registerName("objectAtIndex:"), i);
		const char *fn = nsstr_utf8(item);
		if (!fn) continue;
		size_t fl = strlen(fn);
		if (fl <= 4 || !ci_eq(fn + fl - 4, ".app")) continue;
		char full[512];
		snprintf(full, sizeof full, "%s/%s", dir, fn);
		cat_append_app(cb, fm, full, base_flags, req_flags);
	}
}

static void handle_catalog_req(const char *buf, uint32_t len) {
	if (len < sizeof(struct cw_catalog_req)) return;
	struct cw_catalog_req req;
	memcpy(&req, buf, sizeof req);
	struct cw_app_catalog hdr = { req.seq, 0, 0, CW_CAT_FLAG_FULL | (req.flags & CW_CAT_FLAG_INCLUDE_ICONS) };
	if (!ensure_objc_appkit()) {
		send_msg(CW_APP_CATALOG, &hdr, sizeof hdr, 0, 0);
		return;
	}
	void *pool = objc_arp_push ? objc_arp_push() : 0;
	id fm_cls = objc_getClass("NSFileManager");
	id fm = fm_cls ? m0(fm_cls, "defaultManager") : 0;
	struct cat_buf *cb = malloc(sizeof *cb);
	if (!fm || !cb) {
		free(cb);
		if (pool) objc_arp_pop(pool);
		send_msg(CW_APP_CATALOG, &hdr, sizeof hdr, 0, 0);
		return;
	}
	memset(cb, 0, sizeof *cb);
	const char *home = getenv("HOME");
	char happs[256] = "";
	if (home && home[0]) snprintf(happs, sizeof happs, "%s/Applications", home);
	cat_scan_dir(cb, fm, "/Applications", 0, req.flags);
	if (happs[0]) cat_scan_dir(cb, fm, happs, 0, req.flags);
	cat_scan_dir(cb, fm, "/System/Applications", CW_APP_ENTRY_SYSTEM, req.flags);
	cat_scan_dir(cb, fm, "/System/Applications/Utilities", CW_APP_ENTRY_SYSTEM, req.flags);
	hdr.count = cb->count;
	hdr.total_bytes = (uint32_t)cb->len;
	printf("catalog req seq=%u: %u apps (%u bytes)\n", req.seq, hdr.count, hdr.total_bytes);
	send_msg(CW_APP_CATALOG, &hdr, sizeof hdr, cb->data, cb->len);
	free(cb->data);
	free(cb);
	if (pool) objc_arp_pop(pool);
}

/* messages from the host: 0 = the host closed or asked to stop */
static int handle_host(void) {
	struct pollfd p = { fd, 1, 0 };
	while (poll(&p, 1, 0) > 0 && (p.revents & 1)) {
		struct cw_hdr hd; char *buf = hostbuf; if (read(fd, &hd, sizeof hd) != sizeof hd) { printf("host closed\n"); return 0; }
		if (hd.len > sizeof hostbuf) return 0; if (hd.len) { size_t got = 0; while (got < hd.len) { ssize_t k = read(fd, buf + got, hd.len - got); if (k <= 0) return 0; got += (size_t)k; } }
		unsigned id = hd.len >= 4 ? *(unsigned *)buf : 0; struct gw *g = 0; for (int i = 0; i < ngw; i++) if ((unsigned)gws[i].t.id == id) g = &gws[i];
		if (hd.type == CW_CLIP_SET && hd.len > sizeof(struct cw_clip)) { struct cw_clip c; memcpy(&c, buf, sizeof c); if (c.len <= hd.len - sizeof c) clip_set(buf + sizeof c, c.len); continue; }
		if (hd.type == CW_PING && hd.len >= sizeof(struct cw_ping)) { struct cw_ping pg; memcpy(&pg, buf, sizeof pg); pg.guest_ns = now_ns(); send_msg(CW_PONG, &pg, sizeof pg, 0, 0); continue; }
		if (hd.type == CW_NC_OFF && g) {
			unsigned why = ((unsigned *)buf)[1]; int was_on = g->nc_en;
			printf("window %u: the host cannot use the no-copy rectangle (reason %u): frames again\n", id, why);
			g->nc_en = 0;
			{ unsigned long long t = now_ns();
			  /* first refusal (or a transient detach / watchdog): retry in 1 s; repeated refusals retry every 2 s while on frames and uncovered */
			  g->nc_back = (!was_on || why == 3 || why == 4 || !g->nc_last_off || t - g->nc_last_off >= 3000000000ull) ? 1000000000ull : 2000000000ull;
			  g->nc_last_off = t;
			  if (t + g->nc_back > g->nc_block) g->nc_block = t + g->nc_back; }
			free(g->prev); g->prev = 0; continue;
		}
		if (hd.type == CW_ACK) { if (inflight > 0) inflight--; inflight_ns = now_ns(); continue; }
		if (hd.type == CW_HANDOFF_CAPS && hd.len >= sizeof(struct cw_handoff_caps)) {
			struct cw_handoff_caps hc; memcpy(&hc, buf, sizeof hc);
			printf("handoff: host advertised v%u caps=0x%x\n", hc.ext_version, hc.features);
			continue;
		}
		if (hd.type == CW_LAUNCH_APP) { handle_launch_app(buf, hd.len); continue; }
		if (hd.type == CW_CATALOG_REQ) { handle_catalog_req(buf, hd.len); continue; }
		if (hd.type == CW_MENU && hd.len >= sizeof(struct cw_menu) && g) { open_menu(g, ((const struct cw_menu *)buf)->index); continue; }
		if (hd.type == CW_MENU_GET && hd.len >= sizeof(struct cw_menu_get) && g) { axmenu_enqueue_get(g, (const struct cw_menu_get *)buf); continue; }
		if (hd.type == CW_MENU_ACT && hd.len >= sizeof(struct cw_menu_act) && g) { axmenu_enqueue_act(g, (const struct cw_menu_act *)buf, buf + sizeof(struct cw_menu_act), hd.len - (uint32_t)sizeof(struct cw_menu_act)); continue; }
		if (hd.type == CW_CLOSE) { if (g && !g->is_popup) close_window(g); }
		else if (hd.type == CW_POPUP_DONE) { if (g && g->is_popup) { printf("popup %u: dismissed by the host, sending Escape\n", id); key_tap(53); } }
		else if (hd.type == CW_POINTER && hd.len >= sizeof(struct cw_pointer) && g) do_pointer(g, (const void *)buf);
		else if (hd.type == CW_KEY && hd.len >= sizeof(struct cw_key) && g) do_key(g, (const void *)buf);
		else if (hd.type == CW_FOCUS && hd.len >= sizeof(struct cw_focus) && g) {
			int foc = ((struct cw_focus *)buf)->focused != 0;
			g->focused = foc;
			if (foc) {
				for (int k = 0; k < MAXTOP; k++) if (&gws[k] != g) gws[k].focused = 0;
				g->focus_seq = ++g_focus_seq;
				if (g->no_space && !g->is_popup) relayout();
				int pop = 0; for (int k = 0; k < ngw; k++) if (gws[k].is_popup && !gws[k].dead && gws[k].parent == (int)id) pop = 1;
				if (pop) printf("window %u: keyboard focus, not raising: it has a popup open (raising would close the menu)\n", id);
				else { printf("window %u: keyboard focus, raising\n", id); raise_window(g); }
			}
		}
		else if (hd.type == CW_CONFIGURE && hd.len >= sizeof(struct cw_configure) && g) {
			struct cw_configure c; memcpy(&c, buf, sizeof c); int rw = 0, rh = 0, err = -1; unsigned long long a = now_ns();
			g->want_w = c.w; g->want_h = c.h;
			int tx = g->lx, ty = g->ly > 0 ? g->ly : menu_y;
			if (disp_w > 0 && tx + c.w > disp_w) { tx = disp_w - c.w; if (tx < 0) tx = 0; }
			if (disp_h > 0 && ty + c.h > disp_h) { ty = disp_h - c.h; if (ty < menu_y) ty = menu_y; }
			if (g->ax) err = ax_resize(g->ax, tx, ty, c.w, c.h, &rw, &rh); else { rw = (int)g->t.w; rh = (int)g->t.h; err = 0; }
			printf("window %u: configure %dx%d -> app has %dx%d (AX error %d, %llu ms)\n", id, c.w, c.h, rw, rh, err, (now_ns() - a) / 1000000);
			refresh_origin(g); g->cw = rw; g->ch = rh;
			int fs_busy = g->fs_ns && now_ns() - g->fs_ns < 4000000000ull && (rw != c.w || rh != c.h);
			if (g->ax && (err != 0 || (fs_busy && rh >= disp_h - 4 && c.h < disp_h - 4))) {
				g->cfg_retry = 16; g->cfg_retry_ns = now_ns() + 250000000ull;
				struct cw_win_geom ge = { id, c.w, c.h, 1000 }; send_msg(CW_WIN_GEOM, &ge, sizeof ge, 0, 0);
			} else {
				g->cfg_retry = 0; relayout();
				struct cw_win_geom ge = { id, rw, rh, 1000 }; send_msg(CW_WIN_GEOM, &ge, sizeof ge, 0, 0);
				nc_update();
			}
		} else printf("host message type %u (%u bytes), ignored\n", hd.type, hd.len);
	}
	return 1;
}

int open(const char *, int, ...);
static char argbuf[2048], *argvv[64];

/* the display's modes (public CoreGraphics): points and pixels. display=WxH@S picks the mode of S pixels per point whose point size is nearest
 * to W x H (the host tile's logical size), and makes it the mode of this login session (or permanently when perm!=0); the capture then runs at pixel size. */
static int display_setup_opts(const char *want, int list, int perm, int retry_ms) {
	unsigned (*MainID)(void) = dlsym(cg, "CGMainDisplayID"); CFTypeRef (*CopyAll)(unsigned, CFTypeRef) = dlsym(cg, "CGDisplayCopyAllDisplayModes"), (*CopyCur)(unsigned) = dlsym(cg, "CGDisplayCopyDisplayMode");
	unsigned long (*mw)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetWidth"), (*mh)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetHeight"), (*pw)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetPixelWidth"), (*ph)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetPixelHeight");
	if (!MainID || !CopyAll || !CopyCur || !mw || !mh || !pw || !ph) return 0; unsigned id = MainID();
	CFTypeRef opt = 0; { CFTypeRef *k = dlsym(cg, "kCGDisplayShowDuplicateLowResolutionModes"), *t = dlsym(cf, "kCFBooleanTrue"); void *kc = dlsym(cf, "kCFTypeDictionaryKeyCallBacks"), *vc = dlsym(cf, "kCFTypeDictionaryValueCallBacks");
		CFTypeRef (*mk)(void *, const void **, const void **, CFIndex, const void *, const void *) = dlsym(cf, "CFDictionaryCreate"); if (k && t && mk) { const void *ks[1] = { *k }, *vs[1] = { *t }; opt = mk(0, ks, vs, 1, kc, vc); } }
	double (*rr)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetRefreshRate");
	int W = 0, H = 0, S = 0; if (want) { const char *q = want; W = atoi(q); while (*q && *q != 'x') q++; if (*q) H = atoi(++q); while (*q && *q != '@') q++; if (*q) S = atoi(q + 1); }
	if (perm && (W <= 0 || H <= 0 || S < 1)) {
		printf("display: invalid mode spec \"%s\" (expected WxH@S)\n", want ? want : "");
		if (opt) CFRelease(opt);
		return 0;
	}
	CFTypeRef all = 0, best = 0; double best_hz = -1.0; int waited = 0;
	for (;;) {
		if (all) CFRelease(all);
		all = CopyAll(id, opt); CFIndex n = all ? CFArrayGetCount(all) : 0;
		best = 0; long bd = 1L << 40; best_hz = -1.0; int close_match = 0;
		if (W > 0 && H > 0 && S >= 1) {
			for (CFIndex i = 0; i < n; i++) {
				CFTypeRef m = CFArrayGetValueAtIndex(all, i);
				unsigned long w = mw(m), h = mh(m);
				if (w == 0 || h == 0 || (int)(pw(m) / w) != S) continue;
				long dx = (long)w - W, dy = (long)h - H;
				long adx = dx < 0 ? -dx : dx, ady = dy < 0 ? -dy : dy, d = adx + ady;
				double hz = rr ? rr(m) : 0.0;
				if (d < bd || (d == bd && hz > best_hz)) { bd = d; best_hz = hz; best = m; close_match = (adx <= 16 && ady <= 16); }
			}
		}
		if (retry_ms <= 0 || close_match || waited >= retry_ms) break;
		usleep(250000);
		waited += 250;
	}
	if (list && all) {
		CFIndex n = CFArrayGetCount(all);
		for (CFIndex i = 0; i < n; i++) { CFTypeRef m = CFArrayGetValueAtIndex(all, i); printf("mode: %lux%lu points, %lux%lu pixels, %.1f Hz\n", mw(m), mh(m), pw(m), ph(m), rr ? rr(m) : -1.0); }
	}
	int ok = 1;
	if (W > 0 && H > 0 && S >= 1) {
		CFTypeRef cur = CopyCur(id);
		double cur_hz = (cur && rr) ? rr(cur) : 0.0;
		int same_hz = !rr || (cur_hz > 0.0 && best_hz > 0.0 ? (cur_hz - best_hz < 0.5 && best_hz - cur_hz < 0.5) : cur_hz == best_hz);
		if (best && !(cur && mw(cur) == mw(best) && mh(cur) == mh(best) && pw(cur) == pw(best) && ph(cur) == ph(best) && same_hz)) {
			int (*Begin)(void **) = dlsym(cg, "CGBeginDisplayConfiguration"), (*Conf)(void *, unsigned, CFTypeRef, CFTypeRef) = dlsym(cg, "CGConfigureDisplayWithDisplayMode"), (*Done)(void *, int) = dlsym(cg, "CGCompleteDisplayConfiguration"); void *cfg = 0;
			int e = Begin ? Begin(&cfg) : -1; if (!e) e = Conf(cfg, id, best, 0); if (!e) e = Done(cfg, perm ? 2 /* kCGConfigurePermanently */ : 1 /* for this session */);
			printf("display: mode %lux%lu points at %dx %.1f Hz -> %s (error %d)\n", mw(best), mh(best), S, best_hz, e ? "FAILED" : "set", e);
			if (e) { if (perm) ok = 0; }
			else usleep(perm ? 500000 : 1500000);
		} else if (!best) {
			printf("display: no mode with %d pixels per point\n", S);
			if (perm) ok = 0;
		}
		if (cur) CFRelease(cur);
	}
	CFTypeRef cur = CopyCur(id); if (cur && mw(cur) > 0) { if (mw(cur) > 0 && mh(cur) > 0) { disp_w = (int)mw(cur); disp_h = (int)mh(cur); } sc = (int)((pw(cur) + mw(cur) / 2) / mw(cur)); if (sc < 1) sc = 1; if (sc > 3) sc = 3; printf("display: %lux%lu points, %lux%lu pixels, scale %d, refresh %.1f Hz\n", mw(cur), mh(cur), pw(cur), ph(cur), sc, rr ? rr(cur) : -1.0); }
	if (cur) CFRelease(cur);
	if (all) CFRelease(all);
	if (opt) CFRelease(opt);
	return ok;
}
static int display_setup(const char *want, int list) { return display_setup_opts(want, list, 0, 0); }
static int ns_screen_bounds(struct CGRect *fr, struct CGRect *vf) {
	if (!objc_msgSend_p || !objc_getClass || !sel_registerName) return 0;
	id cls = objc_getClass("NSScreen"); if (!cls) return 0;
	id s = m0(cls, "mainScreen");
	if (!s) { id arr = m0(cls, "screens"); if (arr && mcount(arr, "count") > 0) s = ((id (*)(id, SEL, unsigned long))objc_msgSend_p)(arr, sel_registerName("objectAtIndex:"), 0); }
	if (!s) return 0;
	*fr = ((struct CGRect (*)(id, SEL))objc_msgSend_p)(s, sel_registerName("frame"));
	*vf = ((struct CGRect (*)(id, SEL))objc_msgSend_p)(s, sel_registerName("visibleFrame"));
	return fr->w > 0 && fr->h > 0;
}
/* Ensure Dock auto-hide is active inside the Aqua login session via CoreDock so WindowServer clears its Dock visibleFrame
 * margin (defaults write + killall Dock over SSH visually hides the Dock but can leave WindowServer's visibleFrame reserving
 * the Dock height, which causes Safari to clamp its window height short of the bottom of the tile). Zero TCC prompts. */
static void dock_ensure_autohide(void) {
	Boolean (*get_ah)(void) = dlsym(ax, "CoreDockGetAutoHideEnabled");
	void (*set_ah)(Boolean) = dlsym(ax, "CoreDockSetAutoHideEnabled");
	if (!get_ah || !set_ah) {
		void *hi = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", 2);
		if (hi) { if (!get_ah) get_ah = dlsym(hi, "CoreDockGetAutoHideEnabled"); if (!set_ah) set_ah = dlsym(hi, "CoreDockSetAutoHideEnabled"); }
	}
	if (!get_ah || !set_ah) { printf("dock: CoreDock auto-hide symbols not available\n"); return; }
	if (!objc_lib) objc_lib = dlopen("/usr/lib/libobjc.A.dylib", 2);
	if (objc_lib) {
		if (!objc_msgSend_p) objc_msgSend_p = dlsym(objc_lib, "objc_msgSend");
		if (!objc_getClass) LOAD(objc_lib, objc_getClass);
		if (!sel_registerName) LOAD(objc_lib, sel_registerName);
	}
	dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", 2);
	if (!CFRunLoopRunInMode) LOAD(cf, CFRunLoopRunInMode);
	if (!kRunLoopMode) { CFTypeRef *pm = dlsym(cf, "kCFRunLoopDefaultMode"); kRunLoopMode = pm ? *pm : 0; }
	struct CGRect fr = { 0, 0, 0, 0 }, vf = { 0, 0, 0, 0 };
	int before = get_ah() ? 1 : 0, have_vf = ns_screen_bounds(&fr, &vf);
	int inset = have_vf && (vf.y > 4.0 || vf.x > 4.0 || vf.w < fr.w - 4.0);
	printf("dock: autohide=%d frame=%.0fx%.0f visible=%.0f,%.0f %.0fx%.0f\n", before, fr.w, fr.h, vf.x, vf.y, vf.w, vf.h);
	if (!before || inset) {
		if (before && inset) { set_ah(0); usleep(200000); }   /* force CoreDock to recompute visibleFrame when autohide already read 1 */
		set_ah(1);
		for (int i = 0; i < 30; i++) {
			if (CFRunLoopRunInMode && kRunLoopMode) CFRunLoopRunInMode(kRunLoopMode, 0.05, 0); else usleep(50000);
			have_vf = ns_screen_bounds(&fr, &vf);
			if (get_ah() && (!have_vf || (vf.y <= 4.0 && vf.x <= 4.0 && vf.w >= fr.w - 4.0))) break;
		}
		printf("dock: after autohide=%d visible=%.0f,%.0f %.0fx%.0f\n", get_ah() ? 1 : 0, vf.x, vf.y, vf.w, vf.h);
	}
}
int main(int argc, char **argv) {
	if (argc == 2 && argv[1][0] == '@') {      /* arguments from a file, one line: lets a fixed LaunchAgent plist run with changing arguments */
		int f = open(argv[1] + 1, 0); long n = f >= 0 ? read(f, argbuf, sizeof argbuf - 1) : 0; if (n < 0) n = 0; argbuf[n] = 0; argc = 1; argvv[0] = argv[0];
		for (char *p = argbuf; *p && argc < 63; ) { while (*p == ' ' || *p == '\n') *p++ = 0; if (!*p) break; argvv[argc++] = p; char *o = p;       /* a backslash keeps a space in the word (app=System\ Settings) */
			while (*p && *p != ' ' && *p != '\n') { if (*p == '\\' && p[1]) p++; *o++ = *p++; } if (*p) p++; *o = 0; }
		argv = argvv; }
	if (argc < 2) { printf("usage: winstream OWNER|#ID... [fps=5] [host=10.0.2.2] [port=7077] [secs=60]\n"); return 2; }
	int fps = 5, port = 7077, secs = 60; unsigned char ip[4] = { 10, 0, 2, 2 }; const char *want[MAXW]; int nwant = 0;
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "nocopy=1")) nocopy_on = 1; else if (!strcmp(argv[i], "hostmenus=0")) host_menus = 0; else if (!strcmp(argv[i], "menudbg=1")) menu_dbg = 1; else if (!strcmp(argv[i], "sckidle=old")) sck_idle = 0; else if (!strcmp(argv[i], "sckidle=skip")) sck_idle = 1; else if (!strcmp(argv[i], "sckidle=throttle")) sck_idle = 2; else if (!strcmp(argv[i], "sckidle=stop")) sck_idle = 3; else if (!strcmp(argv[i], "nosend=1")) nosend_px = 1; else if (!memcmp(argv[i], "workers=", 8)) nwork = atoi(argv[i] + 8); else if (!memcmp(argv[i], "inflight=", 9)) max_inflight = atoi(argv[i] + 9); else if (!strcmp(argv[i], "dumpnc=1")) dumpnc = 1; else if (!strcmp(argv[i], "clip=1")) clip_on = 1; else if (!strcmp(argv[i], "filt=exclude")) { excl_mode = 1; noexcl = 0; } else if (!strcmp(argv[i], "filt=include")) { excl_mode = 0; noexcl = 0; } else if (!memcmp(argv[i], "radius=", 7)) corner_r = atoi(argv[i] + 7); else if (!strcmp(argv[i], "filt=none")) { excl_mode = 1; noexcl = 1; } else if (!strcmp(argv[i], "noshadow=1")) noshadow = 1; else if (!memcmp(argv[i], "sck=", 4)) use_sck = argv[i][4] != '0'; else if (!memcmp(argv[i], "app=", 4)) app_name = argv[i] + 4; else if (!memcmp(argv[i], "fps=", 4)) fps = atoi(argv[i] + 4); else if (!memcmp(argv[i], "port=", 5)) port = atoi(argv[i] + 5);
		else if (!memcmp(argv[i], "secs=", 5)) secs = atoi(argv[i] + 5);
		else if (!memcmp(argv[i], "display=", 8)) { }
		else if (!memcmp(argv[i], "host=", 5)) { const char *s = argv[i] + 5; for (int k = 0; k < 4; k++) { ip[k] = (unsigned char)atoi(s); while (*s && *s != '.') s++; if (*s) s++; } }
		else if (nwant < MAXW) want[nwant++] = argv[i];
	}
	cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", 2); cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", 2);
	ax = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", 2);
	if (!cf || !cg || !ax) { printf("cannot load frameworks\n"); return 1; }

	LOAD(ax, AXUIElementCreateApplication); LOAD(ax, AXUIElementCopyAttributeValue); LOAD(ax, AXUIElementSetAttributeValue); LOAD(ax, AXValueCreate); LOAD(ax, AXValueGetValue); LOAD(ax, AXIsProcessTrusted);
	LOAD(cf, CFArrayGetCount); LOAD(cf, CFArrayGetValueAtIndex); LOAD(cf, CFDictionaryGetValue); LOAD(cf, CFStringGetCString); LOAD(cf, CFNumberGetValue);
	LOAD(cf, CFStringCreateWithCString); LOAD(cf, CFRelease); LOAD(cf, CFRetain); LOAD(cf, CFDataGetBytePtr); LOAD(cf, CFDataGetLength);
	if (argc > 1 && !strcmp(argv[1], "modes=1")) { display_setup(0, 1); return 0; }
	if (argc > 1 && !strcmp(argv[1], "set-display")) {
		if (argc < 3) { printf("usage: winstream set-display WxH@S\n"); return 2; }
		return display_setup_opts(argv[2], 0, 1, 2500) ? 0 : 1;
	}
	if (argc > 2 && !strcmp(argv[1], "menudump")) {
		LOAD(cg, CGWindowListCopyWindowInfo);
		{ CFTypeRef *pt = dlsym(cf, "kCFBooleanTrue"), *pf = dlsym(cf, "kCFBooleanFalse"); kTrue = pt ? *pt : 0; kFalse = pf ? *pf : 0; }
		int tr = AXIsProcessTrusted ? AXIsProcessTrusted() : 0;
		printf("accessibility: %s\n", tr ? "trusted" : "NOT granted");
		return axmenu_dump_main(argc, argv);
	}
	if (argc > 1 && !strcmp(argv[1], "set-rt")) {
		LOAD(cg, CGWindowListCopyWindowInfo);
		LOAD(ax, AXUIElementPerformAction);
		{ CFTypeRef *pt = dlsym(cf, "kCFBooleanTrue"), *pf = dlsym(cf, "kCFBooleanFalse"); kTrue = pt ? *pt : 0; kFalse = pf ? *pf : 0; }
		return set_rt_main(argc, argv);
	}
	{ const char *dw = 0; for (int i = 1; i < argc; i++) if (!memcmp(argv[i], "display=", 8)) dw = argv[i] + 8; display_setup(dw, 0); }
	dock_ensure_autohide();
	LOAD(ax, AXUIElementCreateApplication); LOAD(ax, AXUIElementCopyAttributeValue); LOAD(ax, AXUIElementSetAttributeValue); LOAD(ax, AXValueCreate); LOAD(ax, AXValueGetValue); LOAD(ax, AXIsProcessTrusted);
	LOAD(cf, CFArrayGetCount); LOAD(cf, CFArrayGetValueAtIndex); LOAD(cf, CFDictionaryGetValue); LOAD(cf, CFStringGetCString); LOAD(cf, CFNumberGetValue);
	LOAD(cf, CFStringCreateWithCString); LOAD(cf, CFRelease); LOAD(cf, CFRetain); LOAD(cf, CFDataGetBytePtr); LOAD(cf, CFDataGetLength);
	if (argc > 1 && !strcmp(argv[1], "modes=1")) {   /* list the display's modes (public CoreGraphics): point size, pixel size */
		unsigned (*CGMainDisplayID)(void) = dlsym(cg, "CGMainDisplayID"); CFTypeRef (*CopyAll)(unsigned, CFTypeRef) = dlsym(cg, "CGDisplayCopyAllDisplayModes");
		unsigned long (*mw)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetWidth"), (*mh)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetHeight"), (*pw)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetPixelWidth"), (*ph)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetPixelHeight");
		double (*hz)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetRefreshRate");
		CFTypeRef opt = 0; { CFTypeRef *k = dlsym(cg, "kCGDisplayShowDuplicateLowResolutionModes"), *t = dlsym(cf, "kCFBooleanTrue"); void *kc = dlsym(cf, "kCFTypeDictionaryKeyCallBacks"), *vc = dlsym(cf, "kCFTypeDictionaryValueCallBacks");
			CFTypeRef (*mk)(void *, const void **, const void **, CFIndex, const void *, const void *) = dlsym(cf, "CFDictionaryCreate"); if (k && t && mk) { const void *ks[1] = { *k }, *vs[1] = { *t }; opt = mk(0, ks, vs, 1, kc, vc); } }
		CFTypeRef all = CopyAll(CGMainDisplayID(), opt); CFIndex n = all ? CFArrayGetCount(all) : 0; printf("modes: %ld\n", (long)n);
		for (CFIndex i = 0; i < n; i++) { CFTypeRef m = CFArrayGetValueAtIndex(all, i); printf("mode: %lux%lu points, %lux%lu pixels, %.0f Hz\n", mw(m), mh(m), pw(m), ph(m), hz(m)); }
		return 0;
	}
	LOAD(cg, CGWindowListCopyWindowInfo); LOAD(cg, CGWindowListCreateImage); LOAD(cg, CGImageGetWidth); LOAD(cg, CGImageGetHeight); LOAD(cg, CGImageGetBytesPerRow);
	LOAD(cg, CGImageGetBitsPerPixel); LOAD(cg, CGImageGetBitmapInfo); LOAD(cg, CGImageGetDataProvider); LOAD(cg, CGDataProviderCopyData);
	LOAD(cg, CGEventCreateMouseEvent); LOAD(cg, CGEventCreateKeyboardEvent); LOAD(cg, CGEventCreateScrollWheelEvent2); LOAD(cg, CGEventPost); LOAD(cg, CGEventSetFlags); LOAD(cg, CGEventSetIntegerValueField);
	LOAD(ax, AXUIElementPerformAction); LOAD(ax, AXUIElementCopyActionNames); LOAD(ax, AXUIElementCreateSystemWide); LOAD(ax, AXUIElementCopyElementAtPosition); { CFTypeRef *pt = dlsym(cf, "kCFBooleanTrue"), *pf = dlsym(cf, "kCFBooleanFalse"); kTrue = pt ? *pt : 0; kFalse = pf ? *pf : 0; }
	LOAD(cg, CGPreflightScreenCaptureAccess); LOAD(cg, CGRequestScreenCaptureAccess);
	if (CGPreflightScreenCaptureAccess && !CGPreflightScreenCaptureAccess()) { printf("screen recording not granted yet: asking (grant it in System Settings, then run again)\n"); if (CGRequestScreenCaptureAccess) CGRequestScreenCaptureAccess(); }
	int trusted = AXIsProcessTrusted ? AXIsProcessTrusted() : 0;
	ax_check = trusted; printf("accessibility: %s\n", trusted ? "trusted" : "NOT granted (resize and input will not work)");
	if (app_name && !nwant) want[nwant++] = app_name;
	if (nwant > 0) {
		ensure_objc_appkit();
		for (int i = 0; i < nwant; i++)
			if (want[i][0] != '#') resolve_and_track_spec(want[i]);
	}
	for (int i = 0; i < nwant; i++) {
		struct gw *g = &gws[ngw]; int tries = 0; while (!find_window(want[i], &g->t) && app_name && tries++ < 120) { usleep(500000); if (tries == 24 && trusted) { find_min = 20; printf("no window of \"%s\" bigger than 100 points after 12 s: accepting a small real window too (some apps start with a tiny first window)\n", want[i]); } }
		if (!g->t.id) { printf("no window found for \"%s\"\n", want[i]); continue; }
		g->slot = ngw; if (trusted) g->ax = find_ax_window(g->t.pid, &g->t, 0);
		/* an app that has just started shows a start-up window first (small, no accessibility element yet) and replaces it: look again until the real one has an element */
		for (int k = 0; app_name && trusted && !g->ax && k < 120; k++) { usleep(500000); memset(&g->t, 0, sizeof g->t); if (!find_window(want[i], &g->t)) continue; g->ax = find_ax_window(g->t.pid, &g->t, 0); }
		if (!g->t.id) { printf("no window found for \"%s\"\n", want[i]); continue; }
		printf("window %d (slot %d): pid=%d %dx%d owner=\"%s\" title=\"%s\", accessibility element %s\n", g->t.id, g->slot, g->t.pid, (int)g->t.w, (int)g->t.h, g->t.owner, g->t.name, g->ax ? "found" : "not found");
		probe_fixed(g); g->ox = (int)g->t.x; g->oy = (int)g->t.y; g->cw = (int)g->t.w; g->ch = (int)g->t.h; g->added_ok = 1;
		g->focus_seq = ++g_focus_seq;
		{ char sbid[128] = "", sbpath[256] = "", sepath[256] = ""; int sreg = 0; get_pid_meta(g->t.pid, sbid, sizeof sbid, sbpath, sizeof sbpath, sepath, sizeof sepath, &sreg); track_app_ex(g->t.owner, sbid, sbpath, g->t.pid); }
		ngw++;
	}
	if (!ngw) { printf("no window to show\n"); return 1; }
	for (int i = ngw; i < MAXW; i++) { gws[i].dead = 1; gws[i].is_popup = i >= MAXTOP; }       /* the rest of the table is for popups, as they appear */
	int ntop = ngw; ngw = MAXW; for (int i = ntop; i < MAXTOP; i++) gws[i].is_popup = 0; relayout();
	usleep(50000); g_fps = fps;
	if (use_sck) { if (!sck_init()) return 1; }
	if (clip_on) clip_init();
	if (trusted) axbg_init();
	if (trusted && host_menus) axmenu_init();
	fd = socket(2, 1, 0); struct { unsigned char len, fam; unsigned short port; unsigned char ip[4]; char zero[8]; } sa = { 16, 2, (unsigned short)(((port & 255) << 8) | (port >> 8)), { ip[0], ip[1], ip[2], ip[3] }, { 0 } };
	if (connect(fd, &sa, sizeof sa) != 0) { printf("cannot connect to the host %d.%d.%d.%d:%d: %s\n", ip[0], ip[1], ip[2], ip[3], port, strerror(*__error())); return 1; }
	{ int one = 1; setsockopt(fd, 6 /* IPPROTO_TCP */, 1 /* TCP_NODELAY */, &one, sizeof one); }
	struct cw_hello hello = { CW_VERSION, "winstream" }; send_msg(CW_HELLO, &hello, sizeof hello, 0, 0);
	if (axm_started && host_menus) { struct cw_caps caps = { CW_CAP_MENU_TREE }; send_msg(CW_CAPS, &caps, sizeof caps, 0, 0); }
	{
		struct cw_handoff_caps hcaps = {
			CW_HANDOFF_PROTO_VERSION,
			CW_CAP_MULTI_APP | CW_CAP_APP_CATALOG | CW_CAP_NON_OVERLAP
		};
		send_msg(CW_HANDOFF_CAPS, &hcaps, sizeof hcaps, 0, 0);
	}
	if (nocopy_on) {
		for (int i = 0; i < MAXTOP; i++) {
			struct gw *g = &gws[i];
			if (!g->dead && !g->is_popup && g->added_ok && !g->added && g->cw > 0 && g->ch > 0) {
				send_win_add(g, g->cw, g->ch);
				g->nc_fast = 1;
			}
		}
	}
	unsigned long long t0 = now_ns(), last_perf = t0;
	int stream_rr = 0;
	while ((now_ns() - t0) / 1000000000ull < (unsigned long long)secs) {
		unsigned long long ts = now_ns(); int alive = 0;
		axbg_poll(); scan_windows(); cfg_poll(); if (sck_idle >= 2) { nc_update(); if (use_sck) sck_sync(); } else { if (use_sck) sck_sync(); nc_update(); } clip_poll(); axmenu_poll();
		for (int i = 0; i < ngw; i++) { if (!gws[i].dead && !gws[i].is_popup) alive++; }
		/* Pass 1: give any newly-appeared unmapped window (frames == 0) first claim on the inflight slot so it maps immediately. */
		for (int i = 0; i < ngw; i++) {
			if (gws[i].dead || (nocopy_on && gws[i].nc_en) || gws[i].frames > 0) continue;
			if (!(use_sck ? stream_sck(&gws[i]) : stream_one(&gws[i]))) goto done;
		}
		/* Pass 2: fair round-robin across remaining windows so lower slots can never starve higher slots when max_inflight == 1. */
		for (int k = 0; k < ngw; k++) {
			int i = (stream_rr + k) % ngw;
			if (gws[i].dead || (nocopy_on && gws[i].nc_en)) continue;
			unsigned long long before = gws[i].frames;
			if (!(use_sck ? stream_sck(&gws[i]) : stream_one(&gws[i]))) goto done;
			if (gws[i].frames != before) stream_rr = (i + 1) % ngw;
		}
		if (!alive && app_name) {      /* an app can close a start-up window and open the real one: wait a little before ending */
			unsigned long long now_t = now_ns();
			int launching = last_launch_ns && (now_t - last_launch_ns < 10000000000ull);
			if (!empty_since) empty_since = now_t;
			if (!launching && now_t - empty_since > ((total_sent || ever_added) ? 4000000000ull : 60000000000ull)) { printf("every streamed window is gone\n"); break; }
		} else if (!alive) { printf("every streamed window is gone\n"); break; } else empty_since = 0; if (!handle_host()) break;
		if (now_ns() - last_perf >= 2000000000ull) { double s = (now_ns() - last_perf) / 1e9; last_perf = now_ns();
			printf("perf: %.1f captures/s, %.1f frames sent/s | per capture: grab %.1f ms, copy+diff %.1f ms | per frame sent: write %.1f ms\n", acc_caps / s, acc_sent / s,
				acc_caps ? acc_cap / 1e6 / acc_caps : 0.0, acc_caps ? acc_copy / 1e6 / acc_caps : 0.0, acc_sent ? acc_send / 1e6 / acc_sent : 0.0); acc_cap = acc_copy = acc_send = acc_caps = acc_sent = 0;
			if (use_sck) { unsigned long long n = __atomic_exchange_n(&acc_cb_n, 0, __ATOMIC_RELAXED), ns = __atomic_exchange_n(&acc_cb_ns, 0, __ATOMIC_RELAXED); { unsigned long long lk = __atomic_exchange_n(&acc_lock_ns, 0, __ATOMIC_RELAXED), pb = __atomic_exchange_n(&acc_pub_ns, 0, __ATOMIC_RELAXED); printf("perf: callback split: lock %.1f ms, crop+copy %.1f ms each\n", n ? lk / 1e6 / n : 0.0, n ? pb / 1e6 / n : 0.0); } printf("perf: ScreenCaptureKit delivered %.1f frames/s, copy inside its callback %.1f ms each\n", n / s, n ? ns / 1e6 / n : 0.0); } }
		if (use_sck) { CFRunLoopRunInMode(kRunLoopMode, 0, 0);       /* SCK frames arrive by themselves: sleep until one does, or the host speaks */
			struct pollfd pf[2] = { { fd, 1, 0 }, { wake[0], 1, 0 } }; int r = poll(pf, 2, 10);
			if (r > 0 && (pf[1].revents & 1)) { char c[16]; read(wake[0], c, sizeof c); __atomic_store_n(&wake_pending, 0, __ATOMIC_RELEASE); }
			continue; }
		for (;;) {      /* wait for the next frame time, but answer the host at once, and capture soon after input */
			axmenu_poll();
			long long left = 1000000000ll / fps - (long long)(now_ns() - ts); if (left <= 0) break;
			struct pollfd pf = { fd, 1, 0 }; int r = poll(&pf, 1, (int)(left / 1000000) + 1);
			if (r > 0) { if (!handle_host()) goto done; usleep(30000); break; }
		}
	}
done:
	for (int i = 0; i < ngw; i++) if (gws[i].t.id) printf("window %d: sent %llu frames (%llu unchanged skipped), %llu kB\n", gws[i].t.id, gws[i].frames, gws[i].skipped, gws[i].bytes / 1000);
	return 0;
}
