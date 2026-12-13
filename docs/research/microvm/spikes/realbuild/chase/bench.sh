#!/usr/bin/env bash
# bench.sh: real-build benchmark of chase's `mise run check`, per workspace mode.
#
# Usage: bench.sh [-m "<modes>"] [-w <warm runs>] [-c <cold runs>] [-o <out dir>] [--smoke]
#   default modes: host host-8cpu plain hybrid hybrid-cache synced (chase has no node_modules)
#   default: warm x3, cold x2. --smoke: one cold run for each mode, then exit.
# Prints one line for each mode and state:
#   chase <mode> <state> median_s=<n> min_s=<n> runs=<n> [fails=<n>]
# The times are the in-guest command wall time (wall_s of the harness).
#
# Command (all modes): mise run --force check
#   = lint (gofmt -l, go vet ./...), test (go test ./...), shellcheck, scripts-test.
#   --force: mise skips lint and shellcheck when their sources did not change.
#   GOFLAGS=-count=1: go test does not reuse cached test results, so every run
#   runs all tests. The build cache stays (that is what warm measures).
#   GOPROXY=off, GOTOOLCHAIN=local: no network; the modules are in the cache.
#   CHASE_GENERATE_SPECS: the pinned API specs, fetched once on the host into
#   the cache dir. Without them, four TestOperations* tests fetch from the
#   network on the host and skip in the VM (no network).
#
# States:
#   cold: the cache dir is a fresh copy of caches/pristine.d (Go modules and specs,
#         no go-build cache, no mise task state), and the image is made again from it.
#         No build outputs (chase makes none in the workspace).
#   warm: as cold, then one untimed priming run in the same mode, then the timed runs.
#         Each timed run reuses the caches that the run before it left.
# Host modes and plain/hybrid use the cache dir <img>.d. hybrid-cache and synced use
# the image <img>, so each mode primes its own warm state.
set -u
unset CDPATH
B=$(cd "$(dirname "$0")" && pwd)
H=${B%/chase}/harness
WS=$B/ws
IMG=$B/caches/chase.img
PRISTINE=$B/caches/pristine.d
MODES="host host-8cpu plain hybrid hybrid-cache synced"
NW=3 NC=2 OUT= SMOKE=0
while [ $# -gt 0 ]; do
  case $1 in
    -m) MODES=$2; shift 2 ;;
    -w) NW=$2; shift 2 ;;
    -c) NC=$2; shift 2 ;;
    -o) OUT=$2; shift 2 ;;
    --smoke) SMOKE=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUT" ] || OUT=$(mktemp -d "$B/runs.XXXXXX")
mkdir -p "$OUT"
[ -d "$PRISTINE/specs" ] || { echo "no $PRISTINE/specs" >&2; exit 2; }

SPECS=
for f in "$PRISTINE"/specs/*; do SPECS+="${SPECS:+ }$IMG.d/specs/${f##*/}"; done
ENVS=(--env GOPROXY=off --env GOTOOLCHAIN=local --env GOFLAGS=-count=1 --env "CHASE_GENERATE_SPECS=$SPECS")
CMD=(mise run --force check)

reset_cold() { # <mode>
  chmod -R u+w "$IMG.d" 2>/dev/null
  rm -rf "$IMG.d"
  cp -a "$PRISTINE" "$IMG.d"
  case $1 in
    hybrid-cache|synced) "$H/seed-cache.sh" --cache-image "$IMG" --image-only 2>>"$OUT/log" ;;
  esac
}

run() { # <mode> <state> <tag>
  echo "=== $1 $2 $3 $(date +%T) load=$(cut -d' ' -f1 /proc/loadavg)" >>"$OUT/log"
  "$H/run-in-vm.sh" --mode "$1" --workspace "$WS" --cache-image "$IMG" --clean \
    "${ENVS[@]}" --result-file "$OUT/raw.$2.$3" -- "${CMD[@]}" >>"$OUT/log" 2>&1
  local rc=$?
  [ $rc = 0 ] || echo "bench: $1 $2 $3 rc=$rc (see $OUT/log)" >&2
  return 0
}

summary() { # <mode> <state>
  local f=$OUT/raw.$2.timed
  [ -f "$f" ] || return
  awk -v m="$1" -v s="$2" '
    $1 == "@@RESULT" || /^@@RESULT/ {
      for (i = 1; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
      if (f["mode"] != m) next
      n++; w[n] = f["wall_s"]; if (f["rc"] != 0) bad++
    }
    END {
      if (!n) exit
      for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (w[j] + 0 < w[i] + 0) { t = w[i]; w[i] = w[j]; w[j] = t }
      med = (n % 2) ? w[(n + 1) / 2] : (w[n / 2] + w[n / 2 + 1]) / 2
      printf "chase %s %s median_s=%.2f min_s=%.2f runs=%d%s\n", m, s, med, w[1], n, bad ? " fails=" bad : ""
    }' "$f"
}

echo "bench: out=$OUT load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2
for m in $MODES; do
  if [ $SMOKE = 1 ]; then
    reset_cold "$m"; run "$m" cold timed; summary "$m" cold; continue
  fi
  for ((i = 1; i <= NC; i++)); do reset_cold "$m"; run "$m" cold timed; done
  summary "$m" cold
  reset_cold "$m"; run "$m" warm prime
  for ((i = 1; i <= NW; i++)); do run "$m" warm timed; done
  summary "$m" warm
done | tee -a "$OUT/summary"
echo "bench: end load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2
