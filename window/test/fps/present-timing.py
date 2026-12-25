#!/usr/bin/env python3
"""Summarise the 'present_timing' debug lines of a Reims qemu.log between two UTC times (HH:MM:SS): present-timing.py LOG FROM TO
(needs the VM's logs on at level info,reims_vgpu::graphics::present_timing=debug). Prints presents/s, the median and p90 of: take->show, take->answer (us), refreshes between take and answer."""
import re, sys, statistics as st
log, a, b = sys.argv[1:4]
rx = re.compile(r'^\S+T(\d\d:\d\d:\d\d)\.\d+Z .*a present taken (\d+) us after refresh (\d+): shown (\d+) us after its take, its draw scheduled (-?\d+) us after its show, answered at refresh (\d+) \((\d+) after its take\), (\d+) us after its take')
rows = []
for l in open(log, errors='replace'):
    m = rx.match(l)
    if m and a <= m.group(1) <= b: rows.append(tuple(int(x) for x in m.groups()[1:]))
if not rows: print("no lines"); sys.exit()
secs = (int(b[:2])*3600+int(b[3:5])*60+int(b[6:])) - (int(a[:2])*3600+int(a[3:5])*60+int(a[6:])) + 1
def q(i, p): v = sorted(r[i] for r in rows); return v[min(len(v)-1, int(len(v)*p))]
print(f"{len(rows)/secs:.1f} presents/s ({len(rows)} in {secs} s); take->show us p50 {q(2,.5)} p90 {q(2,.9)}; take->answer us p50 {q(6,.5)} p90 {q(6,.9)}; refreshes take->answer p50 {q(5,.5)} p90 {q(5,.9)}; draw scheduled after show us p50 {q(3,.5)}")
