#!/usr/bin/env bash
# This spike has no two-number start bench (the task says so). bench.sh runs
# the workload bench. See bench-workload.sh for the env vars (RUNS, LOAD, ...).
exec /tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace/bench-workload.sh "$@"
