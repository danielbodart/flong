#!/usr/bin/env bash
# bench-modes.sh: run one project command in each mode N times; print the
# median in-guest wall time per mode. Command output goes to <out>/log.
# Usage: bench-modes.sh [-n 5] [-m "host host-8cpu plain hybrid hybrid-nm hybrid-cache synced"]
#                       [-o <out dir>] --workspace <dir> [harness options] -- <command...>
# Each run gets --clean (output dirs deleted on the host first, not timed).
set -u
unset CDPATH
H=$(cd "$(dirname "$0")" && pwd)
N=5 MODES="host host-8cpu plain hybrid hybrid-nm hybrid-cache synced" OUT=
while [ $# -gt 0 ]; do
  case $1 in
    -n) N=$2; shift 2 ;;
    -m) MODES=$2; shift 2 ;;
    -o) OUT=$2; shift 2 ;;
    *) break ;;
  esac
done
[ -n "$OUT" ] || OUT=$(mktemp -d "${H%/harness}/runs/bench.XXXXXX")
mkdir -p "$OUT"
echo "bench: out=$OUT load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2
for m in $MODES; do
  for ((i = 1; i <= N; i++)); do
    "$H/run-in-vm.sh" --mode "$m" --clean --result-file "$OUT/results" "$@" >>"$OUT/log" 2>&1
  done
done
echo "bench: end load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2
awk '{ for (i = 2; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
       w[f["mode"]] = w[f["mode"]] " " f["wall_s"]; if (f["rc"] != 0) bad[f["mode"]]++ }
     END { for (m in w) print m, w[m], "fails=" (bad[m] + 0) }' "$OUT/results" > "$OUT/summary.raw"
for m in $MODES; do
  rest=$(awk -v m="$m" '$1 == m { $1 = ""; sub(/^ /, ""); print }' "$OUT/summary.raw")
  [ -n "$rest" ] || continue
  fails=${rest##* }; vals=${rest% *}
  med=$(tr ' ' '\n' <<< "$vals" | grep . | sort -g | awk '{a[NR]=$1} END {print (NR%2 ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2)}')
  printf '%-13s median_s=%-8s runs=%s %s\n' "$m" "$med" "$vals" "$fails"
done
