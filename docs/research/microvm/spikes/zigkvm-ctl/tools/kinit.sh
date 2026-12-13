#!/usr/bin/env bash
# Median guest printk time of "Run /init" (ms) over N runs. Usage: kinit.sh N [zigkvm args...]
O=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm/out
n=$1; shift
extra=""
for ((i = 0; i < n; i++)); do
  LAUNCH_VERBOSE=1 $O/tlaunch -- $O/zigkvm --wait-shutdown "$@" --cmdline "zk_dmesg=1 $KCMD" $O/kernel/vmlinux.stripped $O/initramfs.cpio 2>&1 >/dev/null |
    sed 's/^<[0-9]>//' | awk -F'[][]' '/Run \/init/{printf "%.3f\n", $2*1000}'
done | sort -n | awk '{a[NR]=$1} END {printf "kernel-to-init median %.2f ms (min %.2f, n=%d)\n", a[int((NR+1)/2)], a[1], NR}'
