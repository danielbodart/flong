#!/usr/bin/env bash
# I/O measurements for the zigkvm-ctl control channel (not the start bench).
#  1. 100 MB stdout stream: guest `gen 100000000` -> host pipe (tlaunch drains it).
#     rate = bytes / (status - first byte). N runs per mode (default 5).
#  2. Ctrl-C latency in tty mode: ptydrive writes 0x03 after "ready"; time to the status
#     (guest 130). Also SIGINT to the VMM in pipe mode (signal frame path).
#  3. stdin 100 MB: host file -> guest cat -> host pipe.
# Env: N (5), MODES ("vhost novhost"). No sudo.
set -uo pipefail
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-ctl
O=$D/out
K=$O/kernel/vmlinux.stripped
N=${N:-5}
med() { sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
head -c 100000000 /dev/zero > $T/in100
echo "load: $(cut -d' ' -f1-3 /proc/loadavg)"
for M in ${MODES:-vhost novhost} vhost-direct novhost-direct; do
  mode=${M%-direct}; extra=""; [ "$M" != "$mode" ] && extra=--direct
  : > $T/r; : > $T/i
  for ((k = 0; k < N; k++)); do
    $O/tlaunch --stdout-pipe -- $O/zigkvm --irq nopit --ctl $mode $extra $K $O/ctl.cpio -- gen 100000000 |
      awk '{ if ($6 != 100000000) print "BAD", $0 > "/dev/stderr"; printf "%.0f\n", $6 / (($1 - $5) / 1e6) / 1e6 }' >> $T/r
    $O/tlaunch --stdout-pipe --stdin $T/in100 -- $O/zigkvm --irq nopit --ctl $mode $extra $K $O/ctl.cpio -- cat |
      awk '{ if ($6 != 100000000) print "BAD", $0 > "/dev/stderr"; printf "%.0f\n", $6 / (($1 - $5) / 1e6) / 1e6 }' >> $T/i
  done
  echo "$M stdout_100MB_MBps_median=$(med < $T/r) stdin_through_cat_100MB_MBps_median=$(med < $T/i) runs=$N"
done
# host reference: the same tbox gen into a pipe, on the host
for ((k = 0; k < N; k++)); do
  s=$(date +%s%N); $O/tbox gen 100000000 | cat > /dev/null; e=$(date +%s%N); echo $(( 100000000 * 1000 / (e - s) ))
done | med | sed 's/^/host-gen|cat stdout_100MB_MBps_median=/'
for M in ${MODES:-vhost novhost}; do
  V="$O/zigkvm --irq nopit --ctl $M $K $O/ctl.cpio"
  : > $T/c
  for ((k = 0; k < N * 2; k++)); do
    $O/ptydrive wait:ready mark:c send:03 -- $V -- sigwait | awk '/^mark c/ {c=$3} /^status_us/ {if ($6 != 130) print "BAD" > "/dev/stderr"; printf "%.3f\n", ($2 - c) / 1000}' >> $T/c
  done
  echo "$M ctrl_c_tty_to_status_ms_median=$(med < $T/c) runs=$((N * 2))"
done
