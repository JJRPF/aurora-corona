/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* no Apple headers: our own declarations; everything else is found at run time with dlopen/dlsym */
typedef unsigned long size_t; typedef long ssize_t;
extern ssize_t write(int, const void *, size_t);
extern void *dlopen(const char *, int);
extern void *dlsym(void *, const char *);
static size_t len(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
int main(void) {
  const char *a = "hello from a binary built on Linux with no SDK\n"; write(1, a, len(a));
  void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", 2);
  void *f = cg ? dlsym(cg, "CGMainDisplayID") : 0;
  const char *b = f ? "CoreGraphics found at run time\n" : "CoreGraphics NOT found\n"; write(1, b, len(b));
  return 0;
}
