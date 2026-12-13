#!/usr/bin/env bash
# Round 4 "synced copy" bench (CHV 53.1, virtiofsd 1.13.3, 4 vCPU).
# Prints "<scenario> median_ms=<n> p90_ms=<n> runs=<n>" lines. Correctness and info lines start with "#".
#
# Usage: bench.sh [ingest] [latency] [checks] [build]     (default: all four parts)
# Env:
#   RUNS=5            VM boots per (source, mode) in the ingest part
#   N=20              edits per kind in the latency and conflict tests
#   SOURCES="flong flong-full mosey mosey-full"   (dirs under src/)
#   MODES="overlay sharecp tar tarblk initrd ext4 erofs"     (ingest part)
#   LMODES="tar initrd erofs ext4"                (latency part)
#   BUILD_REPS=3      repeats per build workload
#   KEEP_OUT=1        keep raw run outputs in out/bench-<time>/ (default on)
# Parts:
#   ingest   time until the guest copy is ready and the agent is connected:
#            ingest_<src>_<mode>_ready = host prep + CHV spawn to agent connect (host clock)
#            ingest_<src>_<mode>_guest_setup = in-guest copy/mount time
#            ingest_<src>_<mode>_host_prep = mkfs / tar on the host
#   latency  g2h_<kind>_<mode> (guest write -> host sees it), h2g_<kind>_<mode> (host write -> guest sees it)
#   checks   conflict policy, echo loops, exit flush, a 482-file host git checkout during a guest workload
#   build    guest untar of 3352 files (synced) and flong zig build (outputs on guest tmpfs), agent on/off
set -u
W=$(cd "$(dirname "$0")" && pwd)
S=$W/sync
RUNS=${RUNS:-5}; N=${N:-20}; BUILD_REPS=${BUILD_REPS:-3}
SOURCES=${SOURCES:-"flong flong-full mosey mosey-full"}
MODES=${MODES:-"overlay sharecp tar tarblk initrd ext4 erofs"}
LMODES=${LMODES:-"tar initrd erofs ext4"}
PARTS=${*:-"ingest latency checks build"}
OUT=$W/out/bench-$(date +%Y%m%d-%H%M%S); mkdir -p "$OUT"
echo "# start $(date -Is) load: $(cut -d' ' -f1-3 /proc/loadavg) out=$OUT"

agg() { # agg <scenario> <file with one number per line>
  python3 - "$1" "$2" <<'EOF'
import sys, statistics
v = sorted(float(x) for x in open(sys.argv[2]) if x.strip() and x.strip() != "nan")
if not v: print(f"{sys.argv[1]} median_ms=nan p90_ms=nan runs=0"); sys.exit()
p90 = v[min(len(v) - 1, int(round(0.9 * (len(v) - 1))))]
print(f"{sys.argv[1]} median_ms={statistics.median(v):.2f} p90_ms={p90:.2f} runs={len(v)}")
EOF
}
memfor() { case $1 in flong-full) echo 12288 ;; *) echo 4096 ;; esac; }

for part in $PARTS; do case $part in
ingest)
  for src in $SOURCES; do
    for m in $MODES; do
      : > "$OUT/r.tmp"; : > "$OUT/s.tmp"; : > "$OUT/p.tmp"
      for i in $(seq 1 "$RUNS"); do
        f=$OUT/ingest-$src-$m-$i.txt
        timeout 900 python3 "$S/syncrun.py" --src "$W/src/$src" --ws "$W/src/$src" --mode $m --tests ready \
          --mem "$(memfor $src)" --nocompare > "$f" 2>&1
        grep -q '@@FAIL' "$f" && echo "# FAIL $src $m run $i: $(grep -m1 '@@FAIL' "$f")"
        python3 - "$f" "$OUT" <<'EOF'
import sys, re
t = open(sys.argv[1]).read()
g = lambda pat: (re.search(pat, t) or [None, None])[1]
prep, boot, setup = g(r"host_prep_ms ([\d.]+)"), g(r"boot_to_agent_ms ([\d.]+)"), g(r"@@T setup_\w+?_ms ([\d.]+)")
o = sys.argv[2]
if prep and boot: open(f"{o}/r.tmp", "a").write(f"{float(prep) + float(boot)}\n")
if setup: open(f"{o}/s.tmp", "a").write(f"{setup}\n")
if prep: open(f"{o}/p.tmp", "a").write(f"{prep}\n")
EOF
      done
      agg "ingest_${src}_${m}_ready" "$OUT/r.tmp"
      agg "ingest_${src}_${m}_guest_setup" "$OUT/s.tmp"
      agg "ingest_${src}_${m}_host_prep" "$OUT/p.tmp"
    done
  done ;;
latency)
  for m in $LMODES; do
    f=$OUT/latency-$m.txt
    timeout 1800 python3 "$S/syncrun.py" --src "$W/src/flong" --mode $m --tests g2h,h2g --n "$N" --mem 4096 > "$f" 2>&1
    sed -n "s/^@@L \(g2h\|h2g\) \([a-z0-9_]*\) median_ms=\([^ ]*\) p90_ms=\([^ ]*\) ok=\([0-9]*\)\/\([0-9]*\)/\1_\2_$m median_ms=\3 p90_ms=\4 runs=\5 # ok=\5\/\6/p" "$f"
    grep -E '^@@C (h2g inotify|g2h writedel|tree_compare|h2g miss)' "$f" | sed "s/^@@C/# $m/"
  done ;;
checks)
  f=$OUT/checks-flong.txt
  timeout 1800 python3 "$S/syncrun.py" --src "$W/src/flong" --mode tar --tests conflict,echo,exitflush --n "$N" --mem 4096 > "$f" 2>&1
  grep -E '^@@C' "$f" | sed 's/^@@C/# checks/'
  grep -E 'SYNCHOST ACK' "$f" | head -1 | sed 's/^@@H/# checks/'
  f=$OUT/checks-checkout.txt
  CO_REV=HEAD~120 timeout 1800 python3 "$S/syncrun.py" --src "$W/src/mosey" --mode tar --tests checkout --mem 4096 > "$f" 2>&1
  sed -n 's/^@@L checkout \([a-z0-9_]*\) median_ms=\([^ ]*\) p90_ms=\([^ ]*\) ok=\(.*\)/checkout_\1 median_ms=\2 p90_ms=\3 runs=1 # ok=\4/p' "$f"
  grep -E '^@@C' "$f" | sed 's/^@@C/# checkout/'
  grep -E 'SYNCHOST ACK' "$f" | head -1 | sed 's/^@@H/# checkout/' ;;
build)
  for v in "agent:--local .zig-cache,zig-out" "noagent:--local .zig-cache,zig-out --noagent" "exclonly:--excl .zig-cache,zig-out"; do
    n=${v%%:*}; a=${v#*:}
    f=$OUT/build-$n.txt
    BUILD_REPS=$BUILD_REPS timeout 3600 python3 "$S/syncrun.py" --src "$W/src/flong" --mode tar \
      --tests build:b-untar.sh:untar:3352,build:b-zig.sh $a --mem 4096 > "$f" 2>&1
    grep -o 'untar_s=[0-9.]*' "$f" | cut -d= -f2 | awk '{print $1*1000}' > "$OUT/u.tmp"; agg "build_untar3352_guest_$n" "$OUT/u.tmp"
    grep -o 'zig_build_s=[0-9.]*' "$f" | cut -d= -f2 | awk '{print $1*1000}' > "$OUT/z.tmp"; agg "build_zig_guest_$n" "$OUT/z.tmp"
    grep -o 'host_lag_after_end_ms=[0-9.]*' "$f" | cut -d= -f2 > "$OUT/l.tmp"
    [ -s "$OUT/l.tmp" ] && agg "build_untar3352_host_lag_after_end_$n" "$OUT/l.tmp"
    grep -E '^@@C tree_compare|SYNCAGENT DONE' "$f" | sed "s/^@@[A-Z]*/# build $n/"
  done ;;
esac; done
rm -f "$OUT"/*.tmp
echo "# end $(date -Is) load: $(cut -d' ' -f1-3 /proc/loadavg)"
