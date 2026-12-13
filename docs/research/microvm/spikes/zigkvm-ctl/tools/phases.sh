#!/usr/bin/env bash
# Phase breakdown: median over N runs of each zigkvm phase (ms since tlaunch fork).
# Usage: phases.sh N INITRD [zigkvm args...]   (stdin /dev/null; guest argv after --)
# Guest marks (port 0xf5): 1 agent start, 3 connects started, 4 payload forked,
#   5 streams up, 6 payload reaped, 7 output drained, 8 EXIT sent (2 = port status).
set -euo pipefail
O=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-ctl/out
n=$1; rd=$2; shift 2
pre=(); post=()
seen=0
for a in "$@"; do if [ "$a" = -- ]; then seen=1; fi; if [ $seen = 0 ]; then pre+=("$a"); else post+=("$a"); fi; done
for ((i = 0; i < n; i++)); do
  LAUNCH_VERBOSE=1 $O/tlaunch --phases -- $O/zigkvm --phases "${pre[@]}" ${KERNEL:-$O/kernel/vmlinux.stripped} $rd "${post[@]}" </dev/null 2>&1 >/dev/null |
    awk '/^phase/ {print $2, $3}'
done | awk '{ v[$1] = v[$1] " " $2; if (!($1 in seen)) { seen[$1] = 1; order[++k] = $1 } }
  END { for (i = 1; i <= k; i++) { m = split(v[order[i]], a, " "); asort(a); printf "%-20s median %7.3f ms  (n=%d)\n", order[i], a[int((m+1)/2)], m } }'
