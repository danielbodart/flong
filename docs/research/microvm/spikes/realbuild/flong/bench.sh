#!/usr/bin/env bash
# bench.sh: real-build benchmark of flong's `mise run check` in each workspace mode.
#
# Usage: bench.sh [-m "<modes>"] [-s "<states>"] [-w <warm runs>] [-c <cold runs>] [-o <out dir>]
#                 [-- <extra harness options, e.g. --pin --vcpus 8>]
#   modes  default: host host-8cpu plain hybrid hybrid-cache synced
#          (no hybrid-nm: flong has no node_modules)
#   states default: cold warm. Also: rerun.
#
# The command: `mise run check` = `zig build test lint compile-fail fmt -Ddev=true`.
# Nothing is dropped: check needs no network, Docker or Nix build once the
# cache dir holds the zig packages (zwanzig 0.18.0 was fetched once on the host
# into cache/zig-p.seed). libseccomp comes from flong's dev shell, as
# `nix develop` gives it: NIX_LDFLAGS and NIX_CFLAGS_COMPILE (store paths below).
# mise.toml's check task has no sources/outputs, so mise never skips it.
#
# States (each run resets what it needs):
#   cold   No build outputs: .zig-cache and zig-out deleted on the host. The
#          global zig cache (<img>.d/xdg/zig) holds only the packages (p/, a fresh
#          copy of cache/zig-p.seed). The cache image is made again from that dir.
#          One fresh VM (or host process) per run. Time = the harness wall_s.
#   warm   The dev loop. One VM (or host process) per mode runs check once
#          (warm-up, not timed), then <warm runs> times: append a unique comment
#          line to src/launch.zig, run check, time it in the guest. The guest
#          must live through the loop, because hybrid modes keep .zig-cache on
#          guest tmpfs, which a new VM starts empty. Runs after the cold runs,
#          so the global cache and the image are warm too.
#   rerun  A new VM for each run, no --clean: the same edit from the host, then
#          check. Outputs on the host (host, plain) persist; outputs on guest
#          tmpfs (hybrid*, synced) start empty; the cache dir/image persists.
# src/launch.zig is put back after each run and at exit.
#
# Output: "flong <mode> <state> median_s=<n> min_s=<n> runs=<n>" for each mode and state.
# Raw results and the full command output go to <out dir>/results and <out dir>/log.
set -u
unset CDPATH
B=$(cd "$(dirname "$0")" && pwd)
H=$B/../harness
W=$B/ws/flong
IMG=$B/cache/flong.img
SEEDP=$B/cache/zig-p.seed
EDIT=src/launch.zig
MODES="host host-8cpu plain hybrid hybrid-cache synced"
STATES="cold warm"
WARM_N=3 COLD_N=2 OUT=
while [ $# -gt 0 ]; do
  case $1 in
    -m) MODES=$2; shift 2 ;;
    -s) STATES=$2; shift 2 ;;
    -w) WARM_N=$2; shift 2 ;;
    -c) COLD_N=$2; shift 2 ;;
    -o) OUT=$2; shift 2 ;;
    --) shift; break ;;
    -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d' >&2; exit 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
XOPTS=("$@")

# libseccomp from flong's dev shell (nix print-dev-env --offline --json on the host).
SECCOMP_LIB=/nix/store/mbbl1pkb733zxgf8hyjhk5d4igyrm2v3-libseccomp-2.6.1-lib/lib
SECCOMP_INC=/nix/store/wlczvsvhm24p7fbrcrmm5m58diny7yjy-libseccomp-2.6.1-dev/include
[ -d "$SECCOMP_LIB" ] && [ -d "$SECCOMP_INC" ] || { echo "libseccomp store paths are gone; refresh them from nix print-dev-env" >&2; exit 2; }
[ -d "$SEEDP" ] && [ -d "$W" ] || { echo "missing $SEEDP or $W" >&2; exit 2; }
HOPTS=(--workspace "$W" --cache-image "$IMG"
  --env "NIX_LDFLAGS=-L$SECCOMP_LIB" --env "NIX_CFLAGS_COMPILE=-isystem $SECCOMP_INC" "${XOPTS[@]}")

[ -n "$OUT" ] || OUT=$B/runs/$(date +%Y%m%d-%H%M%S)
mkdir -p "$OUT"
: >> "$OUT/results"

ORIG=$OUT/launch.zig.orig
git -C "$W" show "HEAD:$EDIT" > "$ORIG" || exit 2
restore() { cp "$ORIG" "$W/$EDIT"; }
trap restore EXIT
restore

# The warm loop, run in the guest (or on the host) as one command.
WARM_SCRIPT='
n=$1 f=$2
mise run check >/dev/null 2>&1; echo "@@BENCH-WARMUP rc=$?" >&2
for ((i = 1; i <= n; i++)); do
  printf "// bench edit %s %s\n" "$i" "$EPOCHREALTIME" >> "$f"
  s=$EPOCHREALTIME
  mise run check; rc=$?
  e=$EPOCHREALTIME
  awk -v i=$i -v rc=$rc -v s=$s -v e=$e "BEGIN{printf \"@@BENCH-WARM i=%d rc=%d wall_s=%.4f\\n\", i, rc, e-s}" >&2
done
exit 0'

reset_cold() {
  rm -rf "$W/.zig-cache" "$W/zig-out"
  rm -rf "$IMG.d/xdg/zig"
  mkdir -p "$IMG.d/xdg/zig"
  cp -a "$SEEDP" "$IMG.d/xdg/zig/p"
  "$H/seed-cache.sh" --cache-image "$IMG" --image-only >/dev/null 2>&1 || { echo "bench: image remake failed" >&2; exit 1; }
}

harness() { # <mode> <command...> ; output to the log, last @@RESULT on stdout
  local m=$1; shift
  "$H/run-in-vm.sh" --mode "$m" "${HOPTS[@]}" -- "$@" > "$OUT/cur.log" 2>&1
  local rc=$?
  cat "$OUT/cur.log" >> "$OUT/log"
  return $rc
}

record() { echo "$1 $2 $3 rc=$4 wall_s=$5" >> "$OUT/results"; }

echo "bench: out=$OUT load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2
for m in $MODES; do
  for st in $STATES; do
    echo "=== $m $st $(date +%T) load=$(cut -d' ' -f1-3 /proc/loadavg)" >> "$OUT/log"
    case $st in
      cold)
        for ((i = 1; i <= COLD_N; i++)); do
          restore; reset_cold
          harness "$m" mise run check
          r=$(grep -a '^@@RESULT' "$OUT/cur.log" | tail -n 1)
          rc=$(sed -n 's/.* rc=\([0-9]*\).*/\1/p' <<< "$r"); w=$(sed -n 's/.* wall_s=\([0-9.na]*\).*/\1/p' <<< "$r")
          record "$m" cold "$i" "${rc:-125}" "${w:-nan}"
        done ;;
      warm)
        restore
        harness "$m" bash -c "$WARM_SCRIPT" warm "$WARM_N" "$EDIT"
        grep -a '^@@BENCH-WARMUP' "$OUT/cur.log" | grep -qv 'rc=0' && echo "bench: $m warm-up failed" >&2
        got=0
        while read -r _ i rc w; do
          record "$m" warm "${i#i=}" "${rc#rc=}" "${w#wall_s=}"; got=$((got + 1))
        done < <(grep -a '^@@BENCH-WARM ' "$OUT/cur.log")
        [ $got = "$WARM_N" ] || { echo "bench: $m warm gave $got of $WARM_N runs" >&2; tail -n 3 "$OUT/cur.log" >&2; }
        restore ;;
      rerun)
        restore
        harness "$m" mise run check   # make sure the persistent state is warm
        for ((i = 1; i <= WARM_N; i++)); do
          printf '// bench edit %s %s\n' "$i" "$EPOCHREALTIME" >> "$W/$EDIT"
          harness "$m" mise run check
          r=$(grep -a '^@@RESULT' "$OUT/cur.log" | tail -n 1)
          rc=$(sed -n 's/.* rc=\([0-9]*\).*/\1/p' <<< "$r"); w=$(sed -n 's/.* wall_s=\([0-9.na]*\).*/\1/p' <<< "$r")
          record "$m" rerun "$i" "${rc:-125}" "${w:-nan}"
        done
        restore ;;
      *) echo "unknown state $st" >&2; exit 2 ;;
    esac
  done
done
rm -f "$OUT/cur.log"
echo "bench: end load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2

for m in $MODES; do
  for st in $STATES; do
    awk -v m="$m" -v st="$st" '
      $1 == m && $2 == st {
        split($4, a, "="); split($5, b, "=")
        if (a[2] == 0 && b[2] != "nan") v[++n] = b[2] + 0; else bad++
      }
      END {
        if (bad) printf "bench: %s %s: %d failed runs (not in the median)\n", m, st, bad > "/dev/stderr"
        if (!n) { printf "flong %s %s median_s=nan min_s=nan runs=0\n", m, st; exit }
        for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (v[j] < v[i]) { t = v[i]; v[i] = v[j]; v[j] = t }
        med = (n % 2) ? v[(n + 1) / 2] : (v[n / 2] + v[n / 2 + 1]) / 2
        printf "flong %s %s median_s=%.2f min_s=%.2f runs=%d\n", m, st, med, v[1], n
      }' "$OUT/results"
  done
done
