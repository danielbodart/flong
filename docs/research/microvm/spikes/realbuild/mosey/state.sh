# state.sh: the mosey bench states. Source it; do not run it.
#
# States:
#   cold  The cache dir and image are fresh copies of snap/cold.img(.d): the Go
#         module cache (seeded from ~/go/pkg/mod/cache/download) and the
#         Mahimahi traces (xdg/mosey-netsim). No go-build cache, no mise task
#         state, no output dirs. The workspace is at HEAD.
#   warm  The cache dir and image are fresh copies of snap/warm.img(.d): the
#         state after `check` ran twice (go-build cache full, test results
#         cached, mise state present). Then one dev-loop edit: a code change
#         in internal/wire (see EDIT below). So wire and every package that
#         imports it (transport, server, client, e2e and 9 more) vet, build
#         and test again. Without the edit, a rerun takes about 2 s: go test
#         and go vet take every result from the cache.
#   noop  warm without the edit (optional; everything comes from the cache).
# `mise run --force` makes the mise tasks with sources/outputs (lint,
# shellcheck, actionlint, actions-pinned) run in every state.
unset CDPATH
B=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
H=$B/../harness
WS=$B/ws/mosey
IMG=$B/caches/mosey.img
SNAP=$B/snap
EDIT_FILE=internal/wire/pad.go

# The subset of `mise run check` that runs in the VM: all of it (see bench.sh).
CMD=(mise run --force check)
# The same env in every mode: no network, no toolchain switch, no trace fetch.
ENVOPTS=(--env GOPROXY=off --env GOTOOLCHAIN=local --env MOSEY_MAHIMAHI_FETCH=0)

rmtree() { [ -e "$1" ] || return 0; chmod -R u+w "$1" && rm -rf "$1"; }

# reset_ws <state>: the workspace at HEAD, plus the edit for warm.
reset_ws() {
  git -C "$WS" checkout -q -- "$EDIT_FILE" || return 1
  # A fixed mtime: internal/e2e stats the sources (skipUntilBuilt), so go
  # test keys its cached result on their mtimes. Without this, the checkout's
  # new mtime makes e2e (82 s) run again even in noop.
  touch -d @1796000000 "$WS/$EDIT_FILE"
  [ -z "$(git -C "$WS" status --porcelain --untracked-files=no)" ] || { echo "state: $WS has other changes" >&2; return 1; }
  if [ "$1" = warm ]; then
    printf '\n// benchEdit is a dev-loop edit made by the benchmark: a code change in\n// wire, so wire and every package that imports it build and test again.\nvar benchEdit int\n\nfunc init() { benchEdit++ }\n' >> "$WS/$EDIT_FILE"
  fi
}

# reset_cache <state>: fresh copies of the snapshot dir and image.
reset_cache() {
  local s=$1; [ "$s" = noop ] && s=warm
  [ -d "$SNAP/$s.img.d" ] && [ -f "$SNAP/$s.img" ] || { echo "state: no snapshot $s (run prep.sh)" >&2; return 1; }
  rmtree "$IMG.d" && cp -a "$SNAP/$s.img.d" "$IMG.d" || return 1
  rm -f "$IMG" && cp --sparse=always "$SNAP/$s.img" "$IMG"
}

reset_state() { reset_cache "$1" && reset_ws "$1"; }

# run_mode <mode> [harness opts]: one timed run of CMD.
run_mode() {
  local m=$1; shift
  "$H/run-in-vm.sh" --mode "$m" --workspace "$WS" --cache-image "$IMG" --clean "${ENVOPTS[@]}" "$@" -- "${CMD[@]}"
}
