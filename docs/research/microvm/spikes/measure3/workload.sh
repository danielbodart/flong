#!/usr/bin/env bash
M=/tmp/claude-1000/s/399488573919/scratchpad/microvm/measure3; S=/tmp/claude-1000/s/399488573919/scratchpad/microvm
run() { local tag=$1; shift; $M/waitload.sh >> $M/out/$tag.txt; echo "# cmd: $*" >> $M/out/$tag.txt; "$@" >> $M/out/$tag.txt 2>&1; echo "# end load: $(cut -d' ' -f1-3 /proc/loadavg) $(date +%T)" >> $M/out/$tag.txt; }
run zvfs-wl-quiet env RUNS=3 bash $S/zigkvm-vfs/bench-workload.sh
run zvfs-wl-load env RUNS=3 LOAD=1 bash $S/zigkvm-vfs/bench-workload.sh
run hy-wl-quiet bash $S/hybrid/bench-hybrid.sh
run hy-wl-load env LOAD=1 bash $S/hybrid/bench-hybrid.sh
echo DONE > $M/out/workload.done
