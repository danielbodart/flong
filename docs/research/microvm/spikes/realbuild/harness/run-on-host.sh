#!/usr/bin/env bash
# run-on-host.sh: run a project command on the host with the same interface
# and the same environment as run-in-vm.sh. Modes:
#   host       all host CPUs
#   host-8cpu  taskset to --vcpus host CPUs (default 8: one thread on each P-core)
# The caches go to <cache-image>.d, never to ~/.cache or ~/go.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
parse_args "$@"
case $MODE in host|host-8cpu) ;; *) echo "run-on-host.sh: mode must be host or host-8cpu" >&2; exit 2 ;; esac

ensure_cache_dir
local_dirs hybrid
[ "$CLEAN" = 1 ] && clean_dirs
build_env
PIN=()
[ "$MODE" = host-8cpu ] && PIN=(taskset -c "$(cpu_list "$VCPUS")")

cd "$CWD" || exit 2
s=$EPOCHREALTIME
env -i "${ENVS[@]}" "${PIN[@]}" "${CMD[@]}" </dev/null
rc=$?
e=$EPOCHREALTIME
wall=$(awk -v s=$s -v e=$e 'BEGIN{printf "%.4f", e-s}')
result_line "$MODE" $rc "$wall" 0 "$wall"
exit $rc
