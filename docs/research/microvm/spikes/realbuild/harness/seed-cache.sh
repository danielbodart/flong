#!/usr/bin/env bash
# seed-cache.sh: make the per-project cache dir (<image>.d) and the cache
# image (<image>, sparse ext4, made with mkfs.ext4 -d, no root needed).
#
# Usage:
#   seed-cache.sh --cache-image <file> [--workspace <dir>] [--copy <list>] [--size 16G]
#                 [--image-only] [-- <warm command...>]
#   --copy <list>  comma list of host caches to copy in (read only on the host):
#                  zigp    ~/.cache/zig/p          (Zig packages, small)        [default]
#                  gomod   only the modules that the workspace's go.mod files need, from
#                          ~/go/pkg/mod/cache/download used as a file:// GOPROXY [default]
#                  zig     all of ~/.cache/zig     (3.9 GB here)
#                  bun     ~/.bun/install/cache    (2.3 GB here)
#                  npm     ~/.npm/_cacache
#                  pnpm    ~/.local/share/pnpm/store
#                  none
#   -- <cmd>       a warm run on the host (run-on-host.sh --mode host) that fills the
#                  compile caches (go-build, zig o/) in the cache dir. Needs --workspace.
#   --image-only   only (re)make the image from the cache dir.
# The image is made again from the dir each time this script runs (old image is replaced).
set -eu
unset CDPATH
H=$(cd "$(dirname "$0")" && pwd)
IMG= WS= COPY=zigp,gomod SIZE=16G ONLY=0
while [ $# -gt 0 ]; do
  case $1 in
    --cache-image) IMG=$2; shift 2 ;;
    --workspace) WS=$2; shift 2 ;;
    --copy) COPY=$2; shift 2 ;;
    --size) SIZE=$2; shift 2 ;;
    --image-only) ONLY=1; shift ;;
    --) shift; break ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ -n "$IMG" ] || { echo "need --cache-image" >&2; exit 2; }
D=$IMG.d
mkdir -p "$D"/{xdg,gopath,bun,npm,pnpm-store,mise-state}
if [ $ONLY = 0 ]; then
  for c in ${COPY//,/ }; do
    case $c in
      none) ;;
      zigp) [ -d ~/.cache/zig/p ] && mkdir -p "$D/xdg/zig" && cp -a ~/.cache/zig/p "$D/xdg/zig/" ;;
      zig) [ -d ~/.cache/zig ] && cp -a ~/.cache/zig "$D/xdg/" ;;
      bun) [ -d ~/.bun/install/cache ] && cp -a ~/.bun/install/cache/. "$D/bun/" ;;
      npm) [ -d ~/.npm/_cacache ] && cp -a ~/.npm/_cacache "$D/npm/" ;;
      pnpm) [ -d ~/.local/share/pnpm/store ] && cp -a ~/.local/share/pnpm/store/. "$D/pnpm-store/" ;;
      gomod)
        [ -n "$WS" ] || { echo "gomod needs --workspace" >&2; continue; }
        while IFS= read -r m; do
          echo "seed: go mod download in ${m%/go.mod}" >&2
          "$H/run-on-host.sh" --mode host --workspace "$WS" --cache-image "$IMG" --cwd "${m%/go.mod}" \
            --env GOPROXY="file://$HOME/go/pkg/mod/cache/download" --env GOSUMDB=off --env GOFLAGS=-mod=mod \
            -- go mod download all || echo "seed: go mod download failed in ${m%/go.mod}" >&2
        done < <(find "$WS" -maxdepth 3 -name go.mod -not -path '*/vendor/*')
        ;;
      *) echo "unknown cache $c" >&2 ;;
    esac
  done
  if [ $# -gt 0 ]; then
    [ -n "$WS" ] || { echo "a warm command needs --workspace" >&2; exit 2; }
    "$H/run-on-host.sh" --mode host --workspace "$WS" --cache-image "$IMG" -- "$@" || echo "seed: warm run failed" >&2
  fi
fi
# The workspace's go mod download also makes read-only module dirs; that is fine for ext4 -d.
rm -f "$IMG"
truncate -s "$SIZE" "$IMG"
s=$EPOCHREALTIME
mkfs.ext4 -q -F -d "$D" -E root_owner="$(id -u):$(id -g)",lazy_itable_init=1,lazy_journal_init=1 "$IMG"
awk -v s=$s -v e=$EPOCHREALTIME -v d="$(du -sh "$D" | cut -f1)" 'BEGIN{printf "seed: image made from %s in %.1f s\n", d, e-s}' >&2
