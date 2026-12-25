#!/usr/bin/env python3
"""tear-check.py PPM...: (grim -t ppm) tear.html fills the page with ONE pure color per frame (red green blue yellow cyan magenta). A screenshot where two pure colors each cover more than 2% of the pixels sampled is torn. Prints the torn count."""
import sys
PURE={(255,0,0),(0,255,0),(0,0,255),(255,255,0),(0,255,255),(255,0,255)}
torn=n=0; empty=0
for p in sys.argv[1:]:
    d=open(p,'rb').read(); parts=d.split(b'\n',3); w,h=map(int,parts[1].split()); px=parts[3]
    cnt={}; tot=0
    for y in range(0,h,2):
        for x in range(0,w,2):
            o=(y*w+x)*3; c=(px[o],px[o+1],px[o+2]); tot+=1
            if c in PURE: cnt[c]=cnt.get(c,0)+1
    big=[c for c,k in cnt.items() if k>0.02*tot]
    n+=1
    if not big: empty+=1
    if len(big)>1: torn+=1; print("torn:",p,big)
print(f"{torn} torn of {n} ({empty} with no page color found)")
