#!/usr/bin/env python3
"""fps-summary.py OUTDIR: slices OUTDIR/trace by the legs' wall-clock windows (OUTDIR/legs.tsv: label, display_px_w, display_px_h, start_ns, end_ns, presents_line)
and prints one table: per leg the GPU time per presented frame, the heavy (31-encoder) command buffers, passes and barriers a second, and a fit
t = fixed + per_megapixel * display_area over the legs.  Works on a single trace too: fps-summary.py --trace FILE (one leg, whole file)."""
import sys, bisect, collections, re

def load(path):
    rows = []
    for l in open(path):
        f = l.split()
        if len(f) >= 3:
            rows.append((int(f[0]), f))
    return rows

def analyse(rows):
    enc = {}; walked = {}; done = []; counts = []
    for t, f in rows:
        k = f[2]
        if k == 'cenc': enc[(f[3], f[4])] = (t, int(f[5]), int(f[6]), int(f[7]), int(f[8]))      # t, op bytes, n ops, encoders, dispatches
        elif k == 'cbwalked': walked[(f[3], f[4])] = t
        elif k == 'cbdone': done.append((int(f[5]), int(f[8]), int(f[9])))
        elif k == 'rtcounts': counts.append((t, list(map(int, f[3:]))))
    iv = sorted((enc[k][0], walked.get(k, enc[k][0]), k) for k in enc); starts = [i[0] for i in iv]
    heavy = []; total = 0.0; groups = collections.defaultdict(lambda: [0, 0.0])
    for at, gs, ge in done:
        d = (ge - gs) / 1e6; total += d
        j = bisect.bisect_right(starts, at) - 1
        key = 'unmatched'
        if j >= 0 and iv[j][0] <= at <= iv[j][1] + 2_000_000:
            e = enc[iv[j][2]]; key = 'enc%d/disp%d' % (e[3], e[4])
            if e[3] >= 20 and e[4] == 0: heavy.append(d)
        g = groups[key]; g[0] += 1; g[1] += d
    span = None; passes = barriers = 0
    if len(counts) >= 2:
        span = (counts[-1][0] - counts[0][0]) / 1e9
        passes = (counts[-1][1][23] - counts[0][1][23]) / span; barriers = (counts[-1][1][22] - counts[0][1][22]) / span
    heavy.sort()
    med = heavy[len(heavy) // 2] if heavy else 0
    return dict(n=len(done), gpu_ms=total, heavy_n=len(heavy), heavy_med=med, heavy_sum=sum(heavy), span=span, passes=passes, barriers=barriers,
                groups=sorted(groups.items(), key=lambda x: -x[1][1])[:4])

def main():
    if sys.argv[1] == '--trace':
        r = analyse(load(sys.argv[2])); print(r); return
    out = sys.argv[1]
    legs = [l.rstrip('\n').split('\t') for l in open(out + '/legs.tsv') if l.strip()]
    rows = load(out + '/trace')
    off = None
    for t, f in rows:
        if f[2] == 'rtcounts': off = int(f[3]) - t; break          # wall = trace + off
    if off is None: sys.exit('no rtcounts line: no wall clock mapping')
    walls = [t + off for t, f in rows]
    res = []
    for label, w, h, s, e, pace in legs:
        a = bisect.bisect_left(walls, int(s)); b = bisect.bisect_right(walls, int(e))
        r = analyse(rows[a:b]); r.update(label=label, px=int(w) * int(h), pace=pace); res.append(r)
    print('%-26s %7s %8s %9s %8s %8s %9s %10s' % ('leg', 'Mpx', 'presents', 'gpu/frame', 'heavy n/s', 'heavy ms', 'passes/s', 'barriers/s'))
    pts = []
    for r in res:
        m = re.search(r'presents ([\d.]+)/s.*?gpu per frame p50 ([\d.]+) ms', r['pace'] or '')
        pres, gpf = (float(m.group(1)), float(m.group(2))) if m else (0, 0)
        hs = r['heavy_n'] / r['span'] if r['span'] else 0
        print('%-26s %7.2f %8.1f %9.1f %8.1f %8.1f %9.0f %10.0f' % (r['label'], r['px'] / 1e6, pres, gpf, hs, r['heavy_med'], r['passes'], r['barriers']))
        if gpf: pts.append((r['px'] / 1e6, gpf))
    if len(pts) >= 3:
        n = len(pts); sx = sum(p[0] for p in pts); sy = sum(p[1] for p in pts); sxx = sum(p[0] ** 2 for p in pts); sxy = sum(p[0] * p[1] for p in pts)
        b = (n * sxy - sx * sy) / (n * sxx - sx * sx); a = (sy - b * sx) / n
        print('fit gpu/frame = %.1f ms fixed + %.2f ms per display megapixel (%d legs)' % (a, b, n))
        print('=> %s' % ('mostly per-pixel (cause 1)' if b * pts[-1][0] > 2 * a else 'mostly fixed per pass/barrier (cause 2)' if a > 2 * b * pts[0][0] else 'both parts matter'))

if __name__ == '__main__': main()
