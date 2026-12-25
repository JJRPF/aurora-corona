#!/usr/bin/env python3
"""From a Reims qemu.log with present_timing debug lines and a beacon log: per window (name start end epoch s): refresh rate, presents/s, page rAF, and how often a present was
taken while an earlier one was still unanswered (in flight): inflight.py QEMULOG REPLOG MARKS"""
import re,datetime,sys
rx=re.compile(r'^(\S+)Z .*a present taken (\d+) us after refresh (\d+): shown (\d+) us after its take, .*answered at refresh (\d+) \((\d+) after its take\), (\d+) us after its take')
rows=[]
for l in open(sys.argv[1],errors='replace'):
    m=rx.match(l)
    if m:
        t=datetime.datetime.fromisoformat(m.group(1)+'+00:00').timestamp()
        rows.append((t,int(m.group(3)),int(m.group(4)),int(m.group(5)),int(m.group(6)),int(m.group(7))))
rows.sort()
beac=[(int(l.split()[0])/1e9,float(re.search(r'fps=([\d.]+)',l).group(1))) for l in open(sys.argv[2]) if 'fps=' in l]
marks={}
for l in open(sys.argv[3]):
    n,t=l.split(); k,_,se=n.rpartition('-'); marks.setdefault(k,{})[se]=int(t)
for k,d in marks.items():
    a,b=d['start'],d['end']; s=[r for r in rows if a<=r[0]<=b]
    if len(s)<3: print(k,"no presents logged"); continue
    hz=(s[-1][1]-s[0][1])/(s[-1][0]-s[0][0])
    ev=sorted((r[0]-r[5]/1e6,r[0],r[2]) for r in s)   # (take, answer, answered refresh)
    inflight=[sum(1 for (t2,a2,_) in ev[max(0,i-8):i] if a2>tk) for i,(tk,_,_) in enumerate(ev)]
    two=sum(1 for x in inflight if x>=1)
    ans=sorted(r[4] for r in s); show=sorted(r[2] for r in s)
    pg=[f for (t,f) in beac if a<=t<=b]
    print(f"{k}: refresh {hz:.1f} Hz, presents {len(s)/(b-a):.1f}/s, page rAF {sum(pg)/max(1,len(pg)):.1f}; taken with an earlier one unanswered {two}/{len(s)}; refreshes take->answer p50 {ans[len(ans)//2]} max {ans[-1]}; take->show p50 {show[len(show)//2]/1000:.1f} ms")
