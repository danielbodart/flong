#!/usr/bin/env bash
# bench.sh: real-build benchmark of `mise run check` for dragoman, in every mode.
#
# Usage: bench.sh [harness options, e.g. --pin --vcpus 8]
# Env:   MODES="host host-8cpu plain hybrid hybrid-nm hybrid-cache synced"
#        STATES="warm cold"  N_WARM=3  N_COLD=2  OUT=<dir>
# Prints one line for each mode and state:
#   dragoman <mode> <state> median_s=<n> min_s=<n> runs=<n> fails=<n>
# Raw @@RESULT lines go to $OUT/results, command output to $OUT/log.
#
# The command is the full `mise run check` (lint + test). It needs no network,
# Docker or Nix build, so nothing is dropped. mise caches nothing here (the
# tasks have no sources/outputs) and `go test -count=1` reruns every test.
# Go's build and vet caches stay on: they are the dev loop. GOPROXY=off in
# every mode, so the host cannot use the network either.
#
# States (reset by this script before each run; --clean is NOT used, because
# in hybrid-nm the harness --clean deletes the workspace node_modules):
#   cold  workspace reset from the pristine copy (no build outputs);
#         cache dir and cache image reset from cold/ (Go module cache only,
#         empty GOCACHE). Each cold run gets a fresh reset.
#   warm  as cold, then one untimed priming run in the same mode, then
#         N_WARM timed runs back to back (caches and outputs present).
set -u
unset CDPATH
D=$(cd "$(dirname "$0")" && pwd)
H=${D%/dragoman}/harness
P=dragoman
WS=$D/ws/$P
PRISTINE=$D/pristine/$P
IMG=$D/caches/$P.img
COLD=$D/cold
MODES=${MODES:-host host-8cpu plain hybrid hybrid-nm hybrid-cache synced}
STATES=${STATES:-warm cold}
N_WARM=${N_WARM:-3}
N_COLD=${N_COLD:-2}
OUT=${OUT:-$D/runs/$(date +%Y%m%d-%H%M%S)}
mkdir -p "$OUT"
CMD=(mise run check)

[ -d "$PRISTINE" ] && [ -f "$COLD/$P.img" ] && [ -d "$COLD/$P.img.d" ] ||
  { echo "bench: missing $PRISTINE or $COLD/$P.img(.d)" >&2; exit 2; }

reset_cold() { # workspace and caches to the cold state (not timed)
  rsync -a --delete "$PRISTINE/" "$WS/"
  # Go makes the module cache read-only; make it writable so rm works.
  [ -d "$IMG.d" ] && chmod -R u+w "$IMG.d"
  rm -rf "$IMG.d"
  [ ! -e "$IMG.d" ] || { echo "bench: cannot remove $IMG.d" >&2; exit 1; }
  cp -a "$COLD/$P.img.d" "$IMG.d"
  cp --sparse=always "$COLD/$P.img" "$IMG"
}

run() { # <mode> <state> <timed 0|1>
  local tag=$2
  [ "$3" = 1 ] || tag=prime
  echo "### $1 $tag" >>"$OUT/log"
  "$H/run-in-vm.sh" --mode "$1" --workspace "$WS" --cache-image "$IMG" "${EXTRA[@]}" -- "${CMD[@]}" \
    >>"$OUT/log" 2>"$OUT/err.tmp"
  local rc=$?
  cat "$OUT/err.tmp" >>"$OUT/log"
  local res
  res=$(grep '^@@RESULT' "$OUT/err.tmp" | tail -n 1)
  [ -n "$res" ] || res="@@RESULT mode=$1 rc=$rc wall_s=NA setup_s=NA total_s=NA"
  [ "$3" = 1 ] && echo "$P $2 $res" >>"$OUT/results"
  [ "$rc" = 0 ] || echo "bench: $1 $tag failed rc=$rc (see $OUT/log)" >&2
}

# GOPROXY=off: a host run must not fetch a missing module that a VM run cannot.
EXTRA=(--env GOPROXY=off "$@")
echo "bench: out=$OUT load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2
for s in $STATES; do
  for m in $MODES; do
    case $s in
      cold) for ((i = 0; i < N_COLD; i++)); do reset_cold; run "$m" cold 1; done ;;
      warm) reset_cold; run "$m" warm 0
            for ((i = 0; i < N_WARM; i++)); do run "$m" warm 1; done ;;
      *) echo "bench: unknown state $s" >&2; exit 2 ;;
    esac
  done
done
rm -f "$OUT/err.tmp"
reset_cold
echo "bench: end load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2

for s in $STATES; do
  for m in $MODES; do
    awk -v p="$P" -v m="$m" -v s="$s" '
      $2 == s { delete f; for (i = 4; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
                if (f["mode"] != m) next
                if (f["rc"] != 0 || f["wall_s"] == "NA") { bad++; next }
                v[++n] = f["wall_s"] + 0 }
      END { if (n + bad == 0) exit
            for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (v[j] < v[i]) { t = v[i]; v[i] = v[j]; v[j] = t }
            med = n ? (n % 2 ? v[(n + 1) / 2] : (v[n / 2] + v[n / 2 + 1]) / 2) : "NA"
            printf "%s %s %s median_s=%s min_s=%s runs=%d fails=%d\n", p, m, s, med, n ? v[1] : "NA", n, bad + 0 }
    ' "$OUT/results"
  done
done | tee "$OUT/summary"
