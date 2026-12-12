#!/usr/bin/env bash
# flong baseline, in the style of flong's tests/bench.nix: 2 warm-ups, RUNS timed launches of `true`,
# EPOCHREALTIME around each launch. Configs: plain.json (no hooks, no network), net.json (same, network = {} -> pasta).
set -u
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/baseline
F=/nix/store/nfdpws643rska864df82rg5x5814p95v-flong-launcher-0-unstable-2026-11-30/bin/flong
RUNS=${RUNS:-20}
cd "$D/ws"
b() {
  local name=$1; shift; local s=() f=0 i t0 t1
  "$@" >/dev/null 2>&1 </dev/null; "$@" >/dev/null 2>&1 </dev/null
  for ((i=0;i<RUNS;i++)); do
    t0=${EPOCHREALTIME/./}; "$@" >/dev/null 2>&1 </dev/null || f=$((f+1)); t1=${EPOCHREALTIME/./}
    s+=($((t1-t0)))
  done
  printf '%s\n' "${s[@]}" | sort -n | awk -v n="$name" -v f=$f '{v[NR]=$1} END{m=(NR%2)?v[(NR+1)/2]:(v[NR/2]+v[NR/2+1])/2; p=v[int(0.9*NR+0.999999)]; printf "%s median_ms=%.1f p90_ms=%.1f min_ms=%.1f runs=%d%s\n",n,m/1000,p/1000,v[1]/1000,NR,(f?" failures="f:"")}'
}
b flong-true-nonet "$F" launch "$D/plain.json"
b flong-true-net   "$F" launch "$D/net.json"
b host-fork-exec-true /run/current-system/sw/bin/true
