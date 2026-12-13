#!/usr/bin/env bash
# Start benches, each script run alone, two full passes each.
M=/tmp/claude-1000/s/399488573919/scratchpad/microvm/measure3; S=/tmp/claude-1000/s/399488573919/scratchpad/microvm
run() { local tag=$1; shift; $M/waitload.sh >> $M/out/$tag.txt; echo "# cmd: $*" >> $M/out/$tag.txt; "$@" >> $M/out/$tag.txt 2>&1; echo "# end load: $(cut -d' ' -f1-3 /proc/loadavg) $(date +%T)" >> $M/out/$tag.txt; }
for p in 1 2; do
  run baseline-$p bash $S/baseline/bench.sh
  run zigkvm-$p env ONLY='^zigkvm-true(-nopit)?$' bash $S/zigkvm/bench.sh
  run remeasure-$p env ONLY='^chv-true-virtiofs-hugetmpfs-nocoresched$' bash $S/remeasure/bench.sh
  run zvfs-$p bash $S/zigkvm-vfs/bench.sh
  run zctl-$p bash $S/zigkvm-ctl/bench.sh
  run hybrid-$p bash $S/hybrid/bench.sh
done
echo DONE > $M/out/start.done
