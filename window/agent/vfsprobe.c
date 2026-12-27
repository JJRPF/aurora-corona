/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* vfsprobe: minimal guest-side virtiofs round-trip probe built on Linux with no
 * Apple SDK (clang arm64-apple-macos14 + ld64.lld + libSystem.tbd).
 *
 * Packaged inside TrackBVFSProbe.app so macOS TCC evaluates a signed user
 * application bundle (type 0, CFBundleIdentifier) rather than a platform binary
 * (/bin/sh or sshd-keygen-wrapper), allowing legitimate user-level
 * kTCCServiceSystemPolicyNetworkVolumes consent with SIP enabled.
 *
 * Usage:
 *   vfsprobe --nop          (prime code signing / syspolicy and exit 0)
 *   vfsprobe --windows      (print display point/pixel size and on-screen windows)
 *   vfsprobe [CONFIG_PATH]  (default: /tmp/trackb-vfs-probe.cfg)
 */

#ifdef HOST_SELFTEST
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/xattr.h>
#include <unistd.h>
typedef uint32_t u32;
typedef uint64_t u64;
typedef uint8_t u8;
#define VFS_O_RDONLY O_RDONLY
#define VFS_O_WRONLY O_WRONLY
#define VFS_O_CREAT  O_CREAT
#define VFS_O_TRUNC  O_TRUNC
static int vfs_errno(void) { return errno; }
static int vfs_setxattr(const char *p, const char *k, const void *v, size_t n) {
    char lk[256];
    snprintf(lk, sizeof(lk), "user.virtiofs.%s", k);
    return setxattr(p, lk, v, n, 0);
}
static ssize_t vfs_getxattr(const char *p, const char *k, void *v, size_t n) {
    char lk[256];
    snprintf(lk, sizeof(lk), "user.virtiofs.%s", k);
    return getxattr(p, lk, v, n);
}
static void *vfs_opendir(const char *p) { return opendir(p); }
static void *vfs_readdir(void *d) { return readdir((DIR *)d); }
static int vfs_closedir(void *d) { return closedir((DIR *)d); }
static int vfs_rename(const char *a, const char *b) { return rename(a, b); }
static int vfs_fsync(int fd) { return fsync(fd); }
static int vfs_init_syms(void) { return 0; }
static int cmd_windows(void) {
    printf("SCREEN 1920 1080 1920 1080\n");
    return 0;
}
#else
/* Freestanding Darwin arm64 declarations (no Apple headers). */
typedef unsigned long size_t;
typedef long ssize_t;
typedef long CFIndex;
typedef const void *CFTypeRef;
typedef unsigned char Boolean;
typedef unsigned int u32;
typedef unsigned long long u64;
typedef unsigned char u8;

#define VFS_O_RDONLY 0x0000
#define VFS_O_WRONLY 0x0001
#define VFS_O_CREAT  0x0200
#define VFS_O_TRUNC  0x0400

extern int open(const char *path, int oflag, ...);
extern ssize_t read(int fd, void *buf, size_t n);
extern ssize_t write(int fd, const void *buf, size_t n);
extern int close(int fd);
extern int getpid(void);
extern int *__error(void);
extern char *strerror(int errnum);
extern int printf(const char *fmt, ...);
extern int snprintf(char *str, size_t size, const char *fmt, ...);
extern size_t strlen(const char *s);
extern int strcmp(const char *a, const char *b);
extern void *memcpy(void *dst, const void *src, size_t n);
extern void *memset(void *dst, int c, size_t n);
extern void *dlopen(const char *path, int mode);
extern void *dlsym(void *handle, const char *sym);

static int (*fn_setxattr)(const char *, const char *, const void *, size_t, u32, int);
static ssize_t (*fn_getxattr)(const char *, const char *, void *, size_t, u32, int);
static void *(*fn_opendir)(const char *);
static void *(*fn_readdir)(void *);
static int (*fn_closedir)(void *);
static int (*fn_rename)(const char *, const char *);
static int (*fn_fsync)(int);

static int vfs_errno(void) { return *__error(); }

static int vfs_init_syms(void) {
    void *sys = dlopen("/usr/lib/libSystem.B.dylib", 2 /* RTLD_NOW */);
    if (!sys) return -1;
    *(void **)&fn_setxattr = dlsym(sys, "setxattr");
    *(void **)&fn_getxattr = dlsym(sys, "getxattr");
    *(void **)&fn_opendir  = dlsym(sys, "opendir");
    *(void **)&fn_readdir  = dlsym(sys, "readdir");
    *(void **)&fn_closedir = dlsym(sys, "closedir");
    *(void **)&fn_rename   = dlsym(sys, "rename");
    *(void **)&fn_fsync    = dlsym(sys, "fsync");
    if (!fn_setxattr || !fn_getxattr || !fn_opendir || !fn_readdir ||
        !fn_closedir || !fn_rename || !fn_fsync) {
        return -1;
    }
    return 0;
}

static int vfs_setxattr(const char *p, const char *k, const void *v, size_t n) {
    return fn_setxattr(p, k, v, n, 0, 0);
}
static ssize_t vfs_getxattr(const char *p, const char *k, void *v, size_t n) {
    return fn_getxattr(p, k, v, n, 0, 0);
}
static void *vfs_opendir(const char *p) { return fn_opendir(p); }
static void *vfs_readdir(void *d) { return fn_readdir(d); }
static int vfs_closedir(void *d) { return fn_closedir(d); }
static int vfs_rename(const char *a, const char *b) { return fn_rename ? fn_rename(a, b) : -1; }
static int vfs_fsync(int fd) { return fn_fsync ? fn_fsync(fd) : 0; }

/* List display logical/pixel dimensions and on-screen windows via CoreGraphics
 * + CoreFoundation (same dlopen/dlsym approach proven in window/agent/winlist.c
 * and winstream.c; works over SSH without JXA or Xcode CLT). */
static int cmd_windows(void) {
    void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", 2);
    void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", 2);
    if (!cf || !cg) return 1;

    CFIndex (*CFArrayGetCount)(CFTypeRef) = dlsym(cf, "CFArrayGetCount");
    CFTypeRef (*CFArrayGetValueAtIndex)(CFTypeRef, CFIndex) = dlsym(cf, "CFArrayGetValueAtIndex");
    CFTypeRef (*CFDictionaryGetValue)(CFTypeRef, CFTypeRef) = dlsym(cf, "CFDictionaryGetValue");
    Boolean (*CFStringGetCString)(CFTypeRef, char *, CFIndex, unsigned) = dlsym(cf, "CFStringGetCString");
    Boolean (*CFNumberGetValue)(CFTypeRef, int, void *) = dlsym(cf, "CFNumberGetValue");
    CFTypeRef (*CFStringCreateWithCString)(CFTypeRef, const char *, unsigned) = dlsym(cf, "CFStringCreateWithCString");
    void (*CFRelease)(CFTypeRef) = dlsym(cf, "CFRelease");
    CFTypeRef (*CGWindowListCopyWindowInfo)(unsigned, unsigned) = dlsym(cg, "CGWindowListCopyWindowInfo");
    unsigned (*CGMainDisplayID)(void) = dlsym(cg, "CGMainDisplayID");
    CFTypeRef (*CGDisplayCopyDisplayMode)(unsigned) = dlsym(cg, "CGDisplayCopyDisplayMode");
    unsigned long (*CGDisplayModeGetWidth)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetWidth");
    unsigned long (*CGDisplayModeGetHeight)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetHeight");
    unsigned long (*CGDisplayModeGetPixelWidth)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetPixelWidth");
    unsigned long (*CGDisplayModeGetPixelHeight)(CFTypeRef) = dlsym(cg, "CGDisplayModeGetPixelHeight");

    if (!CFArrayGetCount || !CFArrayGetValueAtIndex || !CFDictionaryGetValue ||
        !CFStringGetCString || !CFNumberGetValue || !CFStringCreateWithCString ||
        !CFRelease || !CGWindowListCopyWindowInfo) {
        return 1;
    }

    unsigned long pt_w = 1920, pt_h = 1080, px_w = 1920, px_h = 1080;
    if (CGMainDisplayID && CGDisplayCopyDisplayMode && CGDisplayModeGetWidth && CGDisplayModeGetHeight) {
        CFTypeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
        if (mode) {
            unsigned long mw = CGDisplayModeGetWidth(mode);
            unsigned long mh = CGDisplayModeGetHeight(mode);
            if (mw > 0 && mh > 0) {
                pt_w = mw;
                pt_h = mh;
                px_w = CGDisplayModeGetPixelWidth ? CGDisplayModeGetPixelWidth(mode) : mw;
                px_h = CGDisplayModeGetPixelHeight ? CGDisplayModeGetPixelHeight(mode) : mh;
            }
            CFRelease(mode);
        }
    }
    printf("SCREEN %lu %lu %lu %lu\n", pt_w, pt_h, px_w, px_h);

    CFTypeRef *pOwner = dlsym(cg, "kCGWindowOwnerName");
    CFTypeRef *pLayer = dlsym(cg, "kCGWindowLayer");
    CFTypeRef *pBounds = dlsym(cg, "kCGWindowBounds");
    if (!pOwner || !pLayer || !pBounds) return 1;
    CFTypeRef kOwner = *pOwner, kLayer = *pLayer, kBounds = *pBounds;

    CFTypeRef list = CGWindowListCopyWindowInfo(1 | 16 /* on screen only, exclude desktop */, 0);
    if (!list) return 1;

    CFTypeRef kx = CFStringCreateWithCString(0, "X", 0x08000100);
    CFTypeRef ky = CFStringCreateWithCString(0, "Y", 0x08000100);
    CFTypeRef kw = CFStringCreateWithCString(0, "Width", 0x08000100);
    CFTypeRef kh = CFStringCreateWithCString(0, "Height", 0x08000100);

    CFIndex n = CFArrayGetCount(list);
    for (CFIndex i = 0; i < n; i++) {
        CFTypeRef d = CFArrayGetValueAtIndex(list, i);
        double layer = 0, x = 0, y = 0, w = 0, h = 0;
        char owner[128];
        owner[0] = '\0';

        CFTypeRef v = CFDictionaryGetValue(d, kLayer);
        if (v) CFNumberGetValue(v, 6 /* kCFNumberFloat64Type */, &layer);
        v = CFDictionaryGetValue(d, kOwner);
        if (v) CFStringGetCString(v, owner, (CFIndex)sizeof(owner), 0x08000100);
        CFTypeRef b = CFDictionaryGetValue(d, kBounds);
        if (b) {
            v = CFDictionaryGetValue(b, kx); if (v) CFNumberGetValue(v, 6, &x);
            v = CFDictionaryGetValue(b, ky); if (v) CFNumberGetValue(v, 6, &y);
            v = CFDictionaryGetValue(b, kw); if (v) CFNumberGetValue(v, 6, &w);
            v = CFDictionaryGetValue(b, kh); if (v) CFNumberGetValue(v, 6, &h);
        }
        printf("WIN %d %.1f %.1f %.1f %.1f %s\n", (int)layer, x, y, w, h, owner);
    }

    if (kx) CFRelease(kx);
    if (ky) CFRelease(ky);
    if (kw) CFRelease(kw);
    if (kh) CFRelease(kh);
    CFRelease(list);
    return 0;
}
#endif

/* ------------------------------------------------------------------------- */
/* Minimal FIPS 180-4 SHA-256                                                */
/* ------------------------------------------------------------------------- */
typedef struct {
    u32 h[8];
    u64 total;
    u8 buf[64];
    size_t used;
} sha256_ctx;

static const u32 SHA256_K[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u,
    0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
    0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
    0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
    0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
    0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u,
    0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
    0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
    0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u,
    0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u,
    0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
    0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

static u32 rotr32(u32 x, u32 n) { return (x >> n) | (x << (32u - n)); }

static void sha256_init(sha256_ctx *c) {
    c->h[0] = 0x6a09e667u; c->h[1] = 0xbb67ae85u;
    c->h[2] = 0x3c6ef372u; c->h[3] = 0xa54ff53au;
    c->h[4] = 0x510e527fu; c->h[5] = 0x9b05688cu;
    c->h[6] = 0x1f83d9abu; c->h[7] = 0x5be0cd19u;
    c->total = 0;
    c->used = 0;
}

static void sha256_block(sha256_ctx *c, const u8 b[64]) {
    u32 w[64];
    for (int i = 0; i < 16; i++) {
        w[i] = ((u32)b[4 * i] << 24) | ((u32)b[4 * i + 1] << 16) |
               ((u32)b[4 * i + 2] << 8) | (u32)b[4 * i + 3];
    }
    for (int i = 16; i < 64; i++) {
        u32 s0 = rotr32(w[i - 15], 7) ^ rotr32(w[i - 15], 18) ^ (w[i - 15] >> 3);
        u32 s1 = rotr32(w[i - 2], 17) ^ rotr32(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    u32 a = c->h[0], bb = c->h[1], cc = c->h[2], d = c->h[3];
    u32 e = c->h[4], f = c->h[5], g = c->h[6], hh = c->h[7];
    for (int i = 0; i < 64; i++) {
        u32 S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        u32 ch = (e & f) ^ ((~e) & g);
        u32 t1 = hh + S1 + ch + SHA256_K[i] + w[i];
        u32 S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        u32 maj = (a & bb) ^ (a & cc) ^ (bb & cc);
        u32 t2 = S0 + maj;
        hh = g; g = f; f = e; e = d + t1;
        d = cc; cc = bb; bb = a; a = t1 + t2;
    }
    c->h[0] += a; c->h[1] += bb; c->h[2] += cc; c->h[3] += d;
    c->h[4] += e; c->h[5] += f; c->h[6] += g; c->h[7] += hh;
}

static void sha256_update(sha256_ctx *c, const u8 *data, size_t len) {
    c->total += (u64)len;
    while (len > 0) {
        size_t take = 64 - c->used;
        if (take > len) take = len;
        memcpy(c->buf + c->used, data, take);
        c->used += take;
        data += take;
        len -= take;
        if (c->used == 64) {
            sha256_block(c, c->buf);
            c->used = 0;
        }
    }
}

static void sha256_final_hex(sha256_ctx *c, char out[65]) {
    static const char hex[] = "0123456789abcdef";
    u64 bits = c->total * 8u;
    u8 pad = 0x80;
    sha256_update(c, &pad, 1);
    u8 zero = 0;
    while (c->used != 56) sha256_update(c, &zero, 1);
    u8 lenbuf[8];
    for (int i = 0; i < 8; i++) lenbuf[i] = (u8)((bits >> (56 - 8 * i)) & 0xffu);
    sha256_update(c, lenbuf, 8);
    for (int i = 0; i < 8; i++) {
        for (int j = 7; j >= 0; j--) {
            out[i * 8 + (7 - j)] = hex[(c->h[i] >> (j * 4)) & 0xfu];
        }
    }
    out[64] = '\0';
}

/* ------------------------------------------------------------------------- */
/* Helpers                                                                   */
/* ------------------------------------------------------------------------- */
static void write_all(int fd, const char *buf, size_t len) {
    while (len > 0) {
        ssize_t n = write(fd, buf, len);
        if (n <= 0) break;
        buf += n;
        len -= (size_t)n;
    }
}

static void log_str(int fd, const char *s) {
    write_all(fd, s, strlen(s));
}

static void copy_str(char *dst, size_t cap, const char *src, size_t len) {
    if (cap == 0) return;
    if (len >= cap) len = cap - 1;
    memcpy(dst, src, len);
    dst[len] = '\0';
}

typedef struct {
    char mnt[256];
    char payload[256];
    char xattr_key[128];
    char xattr_val[128];
    char out_path[256];
    char rc_path[256];
} probe_cfg;

static int load_cfg(const char *path, probe_cfg *cfg) {
    memset(cfg, 0, sizeof(*cfg));
    copy_str(cfg->mnt, sizeof(cfg->mnt), "/tmp/trackb-vfs-mnt", 19);
    copy_str(cfg->out_path, sizeof(cfg->out_path), "/tmp/trackb-vfs-probe.out", 25);
    copy_str(cfg->rc_path, sizeof(cfg->rc_path), "/tmp/trackb-vfs-probe.rc", 24);

    int fd = open(path, VFS_O_RDONLY);
    if (fd < 0) return -1;
    char buf[4096];
    size_t total = 0;
    while (total + 1 < sizeof(buf)) {
        ssize_t n = read(fd, buf + total, sizeof(buf) - 1 - total);
        if (n <= 0) break;
        total += (size_t)n;
    }
    close(fd);
    buf[total] = '\0';

    size_t i = 0;
    while (i < total) {
        size_t line_start = i;
        while (i < total && buf[i] != '\n') i++;
        size_t line_end = i;
        if (line_end > line_start && buf[line_end - 1] == '\r') line_end--;
        if (i < total && buf[i] == '\n') i++;

        size_t eq = line_start;
        while (eq < line_end && buf[eq] != '=') eq++;
        if (eq == line_end) continue;

        char k[64];
        copy_str(k, sizeof(k), buf + line_start, eq - line_start);
        const char *v = buf + eq + 1;
        size_t vlen = line_end - (eq + 1);

        if (!strcmp(k, "MNT")) copy_str(cfg->mnt, sizeof(cfg->mnt), v, vlen);
        else if (!strcmp(k, "GUEST_PAYLOAD")) copy_str(cfg->payload, sizeof(cfg->payload), v, vlen);
        else if (!strcmp(k, "XATTR_KEY")) copy_str(cfg->xattr_key, sizeof(cfg->xattr_key), v, vlen);
        else if (!strcmp(k, "XATTR_VAL")) copy_str(cfg->xattr_val, sizeof(cfg->xattr_val), v, vlen);
        else if (!strcmp(k, "OUT")) copy_str(cfg->out_path, sizeof(cfg->out_path), v, vlen);
        else if (!strcmp(k, "RC")) copy_str(cfg->rc_path, sizeof(cfg->rc_path), v, vlen);
    }
    return 0;
}

static void write_rc_atomic(const char *rc_path, int rc) {
    char tmp[300];
    char line[32];
    snprintf(line, sizeof(line), "%d\n", rc);
    snprintf(tmp, sizeof(tmp), "%s.tmp", rc_path);
    int fd = open(tmp, VFS_O_WRONLY | VFS_O_CREAT | VFS_O_TRUNC, 0644);
    if (fd >= 0) {
        log_str(fd, line);
        close(fd);
        if (vfs_rename(tmp, rc_path) == 0) return;
    }
    fd = open(rc_path, VFS_O_WRONLY | VFS_O_CREAT | VFS_O_TRUNC, 0644);
    if (fd >= 0) {
        log_str(fd, line);
        close(fd);
    }
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "--nop")) {
        const char *msg = "vfsprobe nop ok\n";
        write_all(1, msg, strlen(msg));
        return 0;
    }
    if (argc > 1 && !strcmp(argv[1], "--windows")) {
        return cmd_windows();
    }

    const char *cfg_path = (argc > 1 && argv[1][0] != '\0') ? argv[1] : "/tmp/trackb-vfs-probe.cfg";
    probe_cfg cfg;
    int cfg_ok = (load_cfg(cfg_path, &cfg) == 0);

    int out_fd = open(cfg.out_path, VFS_O_WRONLY | VFS_O_CREAT | VFS_O_TRUNC, 0644);
    if (out_fd < 0) out_fd = 1;

    char line[512];
    snprintf(line, sizeof(line), "PROBE_STARTED pid=%d\n", getpid());
    log_str(out_fd, line);

    int fail = 0;
    if (vfs_init_syms() != 0) {
        log_str(out_fd, "SYMS_INIT_ERR=1\n");
        fail = 1;
    }
    if (!cfg_ok) {
        snprintf(line, sizeof(line), "CFG_OPEN_ERR=%s\n", cfg_path);
        log_str(out_fd, line);
        fail = 1;
    }

    if (!fail) {
        /* 1. Enumerate mount root (first file-read-data on AppleVirtIOFS). */
        void *dir = vfs_opendir(cfg.mnt);
        if (!dir) {
            int e = vfs_errno();
            snprintf(line, sizeof(line), "DIR_OPEN_ERR=%d (%s)\n", e, strerror(e));
            log_str(out_fd, line);
            fail = 1;
        } else {
            int count = 0;
            while (vfs_readdir(dir) != 0) count++;
            vfs_closedir(dir);
            snprintf(line, sizeof(line), "DIR_ENTRIES=%d\n", count);
            log_str(out_fd, line);
        }

        /* 2. Read host-to-guest.txt and compute SHA-256. */
        char h2g[320];
        snprintf(h2g, sizeof(h2g), "%s/host-to-guest.txt", cfg.mnt);
        int rfd = open(h2g, VFS_O_RDONLY);
        if (rfd < 0) {
            int e = vfs_errno();
            snprintf(line, sizeof(line), "READ_OPEN_ERR=%d (%s)\n", e, strerror(e));
            log_str(out_fd, line);
            fail = 1;
        } else {
            sha256_ctx ctx;
            sha256_init(&ctx);
            u8 rbuf[4096];
            size_t total = 0;
            int rerr = 0;
            for (;;) {
                ssize_t n = read(rfd, rbuf, sizeof(rbuf));
                if (n < 0) {
                    rerr = vfs_errno();
                    break;
                }
                if (n == 0) break;
                sha256_update(&ctx, rbuf, (size_t)n);
                total += (size_t)n;
            }
            close(rfd);
            if (rerr != 0) {
                snprintf(line, sizeof(line), "READ_IO_ERR=%d (%s)\n", rerr, strerror(rerr));
                log_str(out_fd, line);
                fail = 1;
            } else {
                char hex[65];
                sha256_final_hex(&ctx, hex);
                snprintf(line, sizeof(line), "GUEST_READ_BYTES=%lu\nGUEST_READ_SHA=%s\n",
                         (unsigned long)total, hex);
                log_str(out_fd, line);
            }
        }

        /* 3. Write guest-to-host.txt. */
        char g2h[320];
        snprintf(g2h, sizeof(g2h), "%s/guest-to-host.txt", cfg.mnt);
        int wfd = open(g2h, VFS_O_WRONLY | VFS_O_CREAT | VFS_O_TRUNC, 0644);
        if (wfd < 0) {
            int e = vfs_errno();
            snprintf(line, sizeof(line), "WRITE_OPEN_ERR=%d (%s)\n", e, strerror(e));
            log_str(out_fd, line);
            fail = 1;
        } else {
            char wbuf[300];
            int wlen = snprintf(wbuf, sizeof(wbuf), "%s\n", cfg.payload);
            ssize_t wn = (wlen > 0) ? write(wfd, wbuf, (size_t)wlen) : -1;
            if (wn != (ssize_t)wlen) {
                int e = vfs_errno();
                snprintf(line, sizeof(line), "WRITE_IO_ERR=%d (%s)\n", e, strerror(e));
                log_str(out_fd, line);
                fail = 1;
            } else {
                (void)vfs_fsync(wfd);
                snprintf(line, sizeof(line), "GUEST_WRITE_BYTES=%ld\n", (long)wn);
                log_str(out_fd, line);
            }
            close(wfd);
        }

        /* 4. Set and read back extended attribute on guest-to-host.txt. */
        if (!fail && cfg.xattr_key[0] != '\0') {
            if (vfs_setxattr(g2h, cfg.xattr_key, cfg.xattr_val, strlen(cfg.xattr_val)) != 0) {
                int e = vfs_errno();
                snprintf(line, sizeof(line), "XATTR_SET_ERR=%d (%s)\n", e, strerror(e));
                log_str(out_fd, line);
                fail = 1;
            } else {
                char xbuf[256];
                ssize_t xn = vfs_getxattr(g2h, cfg.xattr_key, xbuf, sizeof(xbuf) - 1);
                if (xn < 0) {
                    int e = vfs_errno();
                    snprintf(line, sizeof(line), "XATTR_GET_ERR=%d (%s)\n", e, strerror(e));
                    log_str(out_fd, line);
                    fail = 1;
                } else {
                    xbuf[xn] = '\0';
                    snprintf(line, sizeof(line), "GUEST_XATTR=%s\n", xbuf);
                    log_str(out_fd, line);
                }
            }
        }
    }

    snprintf(line, sizeof(line), "PROBE_DONE rc=%d\n", fail);
    log_str(out_fd, line);
    if (out_fd != 1) close(out_fd);

    write_rc_atomic(cfg.rc_path, fail);
    return fail;
}
