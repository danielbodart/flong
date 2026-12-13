#!/usr/bin/env bash
# Phase breakdown: median over N runs of each zigkvm phase (ms since tlaunch fork).
# Usage: phases.sh N [zigkvm args...]
set -euo pipefail
O=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm/out
n=$1; shift
for ((i = 0; i < n; i++)); do
  LAUNCH_VERBOSE=1 $O/tlaunch --phases -- $O/zigkvm --phases "$@" ${KERNEL:-$O/kernel/vmlinux.stripped} $O/initramfs.cpio 2>&1 >/dev/null |
    awk '/^phase/ {print $2, $3}'
  LAUNCH_VERBOSE=1 $O/tlaunch --phases -- $O/zigkvm "$@" ${KERNEL:-$O/kernel/vmlinux.stripped} $O/initramfs.cpio | awk '{print "tl-status", $1/1000; print "tl-exit", $2/1000}'
done | awk '{ v[$1] = v[$1] " " $2; if (!($1 in seen)) { seen[$1] = 1; order[++k] = $1 } }
  END { for (i = 1; i <= k; i++) { m = split(v[order[i]], a, " "); asort(a); printf "%-16s median %7.3f ms  (n=%d)\n", order[i], a[int((m+1)/2)], m } }'
