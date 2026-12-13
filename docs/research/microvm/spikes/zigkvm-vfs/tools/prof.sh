#!/usr/bin/env bash
# Guest RIP profile: prof.sh [zigkvm args...]. Samples every 20 us; symbolizes with System.map.
O=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm/out
LAUNCH_VERBOSE=1 $O/tlaunch -- $O/zigkvm --profile 20 "$@" $O/kernel/vmlinux.stripped $O/initramfs.cpio 2>&1 >/dev/null |
  awk '/^prof/ {print $2}' > /tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm/out/prof.raw
python3 -I - $O/kernel/System.map $O/prof.raw <<'PY'
import sys, bisect, collections
syms = []
for l in open(sys.argv[1]):
    a, t, n = l.split()[:3]
    if t.lower() in 'tw': syms.append((int(a, 16), n))
syms.sort(); addrs = [a for a, _ in syms]
c = collections.Counter()
raw = [int(x, 16) for x in open(sys.argv[2])]
for r in raw:
    i = bisect.bisect_right(addrs, r) - 1
    c[syms[i][1] if i >= 0 and r >= 0xffffffff80000000 else ('user' if r < 0x800000000000 else hex(r))] += 1
print(f"samples={len(raw)}")
for n, k in c.most_common(25): print(f"{k:5d} {n}")
PY
