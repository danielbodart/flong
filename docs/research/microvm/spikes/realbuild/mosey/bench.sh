#!/usr/bin/env bash
# bench.sh: the real-build bench of mosey's `mise run --force check` subset.
# For each state (warm, then cold) and each repetition, it runs every mode
# once (modes interleaved, so load changes hit all modes alike). Before each
# run it resets the state (state.sh): fresh cache dir and image copies, the
# workspace at HEAD (plus the dev edit for warm), output dirs deleted
# (--clean). The reset is not timed. Then it prints one line per mode and state:
#   mosey <mode> <state> median_s=<n> min_s=<n> runs=<n> [fails=<n>]
# median_s and min_s are of the in-guest command wall time (wall_s). A run
# with rc != 0 counts in fails and not in the times.
#
# Usage: bench.sh [-m "<modes>"] [-s "<states>"] [-w <warm runs>] [-c <cold runs>]
#                 [-o <out dir>] [-- <extra harness opts, e.g. --pin>]
# Defaults: -m "host host-8cpu plain hybrid hybrid-cache synced" -s "warm cold" -w 3 -c 2.
# (No hybrid-nm: mosey has no node_modules.) States: warm cold noop.
#
# The subset: all of `check` (lint test secret shellcheck actionlint
# actions-pinned scripts-test) runs with no network, Docker or Nix build, so
# nothing is dropped. Two inputs change, the same in every mode:
#   - GOPROXY=off, GOTOOLCHAIN=local: the module cache is seeded; no download.
#   - MOSEY_MAHIMAHI_FETCH=0: internal/testkit/netsim reads its Mahimahi
#     traces from the seeded cache (xdg/mosey-netsim) and does not fetch them.
# Not in check, so not here: race (needs cgo and gcc), test-slow, fuzz-smoke,
# build, cmd/moseygui (its own module) and the spikes (their own modules).
# The workspace copy has no .claude/worktrees (3.2 GB of agent checkouts that
# go, gofmt and the scripts do not read).
set -u
. "$(dirname "$0")/state.sh"
MODES="host host-8cpu plain hybrid hybrid-cache synced" STATES="warm cold" NW=3 NC=2 NN=3 OUT=
while [ $# -gt 0 ]; do
  case $1 in
    -m) MODES=$2; shift 2 ;;
    -s) STATES=$2; shift 2 ;;
    -w) NW=$2; shift 2 ;;
    -c) NC=$2; shift 2 ;;
    -o) OUT=$2; shift 2 ;;
    --) shift; break ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUT" ] || OUT=$B/runs/bench.$(date +%Y%m%d-%H%M%S)
mkdir -p "$OUT"
RES=$OUT/results
echo "bench: out=$OUT load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2
for st in $STATES; do
  case $st in warm) n=$NW ;; cold) n=$NC ;; noop) n=$NN ;; *) echo "bad state $st" >&2; exit 2 ;; esac
  for ((i = 1; i <= n; i++)); do
    for m in $MODES; do
      reset_state "$st" || { echo "bench: reset $st failed" >&2; exit 1; }
      log=$OUT/$m.$st.$i.log
      run_mode "$m" "$@" >"$log" 2>&1
      line=$(grep -a '^@@RESULT' "$log" | tail -n 1)
      echo "state=$st run=$i load=$(cut -d' ' -f1 /proc/loadavg) $line" >> "$RES"
      echo "bench: $st $i ${line#@@RESULT }" >&2
    done
  done
done
reset_ws cold
echo "bench: end load=$(cut -d' ' -f1-3 /proc/loadavg)" >&2
for st in $STATES; do
  for m in $MODES; do
    awk -v m="$m" -v s="$st" '
      { delete f; for (i = 1; i <= NF; i++) { k = $i; sub(/=.*/, "", k); v = $i; sub(/^[^=]*=/, "", v); f[k] = v } }
      f["state"] == s && f["mode"] == m { if (f["rc"] == 0 && f["wall_s"] != "nan") w[++n] = f["wall_s"] + 0; else bad++ }
      END {
        if (n + bad == 0) exit
        for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (w[j] < w[i]) { t = w[i]; w[i] = w[j]; w[j] = t }
        med = n ? (n % 2 ? w[(n + 1) / 2] : (w[n / 2] + w[n / 2 + 1]) / 2) : "nan"
        printf "mosey %s %s median_s=%s min_s=%s runs=%d%s\n", m, s, (n ? sprintf("%.2f", med) : "nan"), (n ? sprintf("%.2f", w[1]) : "nan"), n, (bad ? " fails=" bad : "")
      }' "$RES"
  done
done | tee "$OUT/summary"
