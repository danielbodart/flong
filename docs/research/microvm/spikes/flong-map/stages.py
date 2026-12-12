import sys,statistics as st,collections
runs=[];cur=[]
for line in open(sys.argv[1]):
    p=line.split()
    if p[0]=="T": cur.append((int(p[1]),p[2]))
    elif p[0]=="END": runs.append(cur);cur=[]
d=collections.defaultdict(list);order=[]
for r in runs:
    for (t0,a),(t1,b) in zip(r,r[1:]):
        k=f"{a} -> {b}"
        if k not in order: order.append(k)
        d[k].append((t1-t0)/1000)
    d["TOTAL prologue-start -> released"].append((r[-1][0]-r[0][0])/1000)
for k in order+["TOTAL prologue-start -> released"]:
    v=sorted(d[k]); print(f"{k:40s} n={len(v):2d} median={st.median(v):7.2f} ms  p10={v[int(len(v)*.1)]:6.2f} p90={v[int(len(v)*.9)-1]:6.2f}")
