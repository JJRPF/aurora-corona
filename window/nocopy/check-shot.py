#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later
# check-shot.py SHOT.png CLIENTS.json: each nocopy window's top-left patch must be that window's own colour (so the crop is the right one),
# and its interior must be the window's dim colour (no neighbour's pixels). Prints one line a window and exits 1 on a mismatch.
import json, sys
PAL = [0xff2060c0, 0xffc04020, 0xff20a050, 0xffb0a020, 0xff8030b0, 0xff20a0a0, 0xffd06090, 0xff606060]
def read_ppm(path):   # grim -t ppm: P6, no comments
    d = open(path, "rb").read(); parts = d.split(None, 4); assert parts[0] == b"P6"; w, h = int(parts[1]), int(parts[2]); off = len(d) - w * h * 3
    class Img:
        def getpixel(self, p): i = off + (p[1] * w + p[0]) * 3; return tuple(d[i:i + 3])
    return Img()
img = read_ppm(sys.argv[1]); bad = 0
def near(p, argb, tol=6):
    want = ((argb >> 16) & 255, (argb >> 8) & 255, argb & 255)
    return all(abs(a - b) <= tol for a, b in zip(p, want))
for c in json.load(open(sys.argv[2])):
    if c["class"] != "corona.nocopy": continue
    n = int(c["title"].split()[1]); x, y = c["at"]; w, h = c["size"]; col = PAL[n % 8]; dim = ((col & 0xfefefe) >> 1) | 0xff000000
    patch = img.getpixel((x + 4, y + 4))
    # interior sample far from the moving bar: the bar is 8 px wide at most one position; sample 5 points, at least 3 must be dim
    pts = [(x + w * f // 10, y + h * g // 10) for f, g in ((3, 3), (5, 5), (7, 7), (4, 8), (8, 4))]
    ok_dim = sum(near(img.getpixel(p), dim) or near(img.getpixel(p), 0xffffffff) for p in pts)
    ok = near(patch, col) and ok_dim == 5
    print(f"window {n}: at {x},{y} size {w}x{h} patch {patch} {'ok' if near(patch, col) else 'WRONG'}, interior {ok_dim}/5 {'ok' if ok_dim == 5 else 'WRONG'}")
    bad += not ok
sys.exit(1 if bad else 0)
