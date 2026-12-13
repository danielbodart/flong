#!/usr/bin/env bash
# Runs each bench one at a time. Waits for 1-min load < 2 before each.
R=/tmp/claude-1000/s/399488573919/scratchpad/microvm/realbuild
O=$R/measure/out
waitload() {
  while :; do
    l=$(cut -d' ' -f1 /proc/loadavg)
    awk -v l="$l" 'BEGIN{exit !(l < 2)}' && return
    echo "$(date +%T) waiting load=$l" >> $O/wait.log
    sleep 30
  done
}
runb() { # name cmd...
  local name=$1; shift
  waitload
  local ts=$(date +%Y%m%d-%H%M%S) f=$O/$name-$ts.txt
  { echo "### $name start $(date -Is) load: $(cut -d' ' -f1-3 /proc/loadavg)"; echo "### cmd: $*"; } > "$f"
  "$@" >> "$f" 2>&1
  echo "### $name end $(date -Is) rc=$? load: $(cut -d' ' -f1-3 /proc/loadavg)" >> "$f"
  echo "$(date +%T) done $name -> $f" >> $O/wait.log
}
for b in ${BENCHES:-writeback flong mosey chase dragoman}; do
  ts=$(date +%Y%m%d-%H%M%S)
  case $b in
    writeback) runb writeback $R/writeback/bench.sh ;;
    flong)     runb flong $R/flong/bench.sh -o $O/flong-runs-$ts ;;
    mosey)     runb mosey $R/mosey/bench.sh -o $O/mosey-runs-$ts ;;
    chase)     runb chase $R/chase/bench.sh -o $O/chase-runs-$ts ;;
    dragoman)  OUT=$O/dragoman-runs-$ts runb dragoman $R/dragoman/bench.sh ;;
  esac
done
echo "$(date +%T) ALL DONE" >> $O/wait.log
