import bisect, collections, statistics as st
enc={}; walked={}; guest={}
done=[]
for l in open(__import__('sys').argv[1]):
    f=l.split(); 
    if len(f)<3: continue
    t=int(f[0]); k=f[2]
    if k=='cenc': enc[(f[3],f[4])]=(t,int(f[5]),*map(int,f[6:11]))
    elif k=='cbwalked': walked[(f[3],f[4])]=t
    elif k=='cbguest': guest[(f[3],f[4])]=list(map(int,f[5:]))
    elif k=='cbdone': done.append((int(f[5]),int(f[8]),int(f[9]),int(f[6]),int(f[3])))  # at, gs, ge, ks, id
iv=sorted((enc[k][0],walked.get(k,enc[k][0]),k) for k in enc)
starts=[i[0] for i in iv]
tot=0; groups=collections.defaultdict(lambda:[0,0.0,[]]); unm=0
for at,gs,ge,ks,i in done:
    d=(ge-gs)/1e6; tot+=d
    j=bisect.bisect_right(starts,at)-1
    k=None
    if j>=0 and iv[j][0]<=at<=iv[j][1]+2_000_000: k=iv[j][2]
    if k is None: unm+=1; key=('unmatched',); 
    else:
        e=enc[k]; key=(e[2],e[3],e[4])  # nops?,encoders,dispatches
        key=('ops%d'%(e[1]//1000*1000), 'enc%d'%e[3],'disp%d'%e[4])
    g=groups[key]; g[0]+=1; g[1]+=d; g[2].append(d)
print('total gpu ms',round(tot),'unmatched',unm,'of',len(done))
for key,g in sorted(groups.items(),key=lambda x:-x[1][1])[:14]:
    print(key,'n',g[0],'sum ms',round(g[1]),'mean',round(g[1]/g[0],2),'max',round(max(g[2]),1))
print('--- heavy group detail')
import itertools
heavy=[]
for at,gs,ge,ks,i in done:
    j=bisect.bisect_right(starts,at)-1
    if j>=0 and iv[j][0]<=at<=iv[j][1]+2_000_000:
        e=enc[iv[j][2]]
        if e[3]==31: heavy.append((gs,ge,e[1],iv[j][2]))
heavy.sort()
d=[(g[1]-g[0])/1e6 for g in heavy]
print('n',len(d),'p10/50/90/99',[round(sorted(d)[int(len(d)*q)],1) for q in (.1,.5,.9,.99)])
ops=[h[2] for h in heavy]; print('ops bytes min/max',min(ops),max(ops))
# do they overlap with other gpu work? sum of all done intervals overlapping
allr=sorted((gs,ge) for at,gs,ge,ks,i in done)
import bisect as b
# pairs of consecutive heavy: gap between end of one and start of next heavy
gaps=[(heavy[k+1][0]-heavy[k][1])/1e6 for k in range(len(heavy)-1)]
print('gap between heavy cbs p50/p90',round(sorted(gaps)[len(gaps)//2],1),round(sorted(gaps)[int(len(gaps)*.9)],1))
# per guest-queue
q=collections.Counter(k[0] for *_,k in heavy); print('queues of heavy',q)
# time between consecutive heavy cbs start: period
per=[(heavy[k+1][0]-heavy[k][0])/1e6 for k in range(len(heavy)-1)]
print('period p50',round(sorted(per)[len(per)//2],1))
# guest cbguest encode/held for heavy
