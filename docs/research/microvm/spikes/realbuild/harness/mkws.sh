#!/usr/bin/env bash
# mkws.sh <project dir> [<dest dir>]: copy a project into <realbuild>/ws/<name>
# (the harness workspace). Build outputs (.zig-cache zig-out target) are not
# copied; node_modules is. Then git status refreshes the copied index.
set -eu
unset CDPATH
H=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$1" && pwd -P)
dst=${2:-${H%/harness}/ws/$(basename "$src")}
mkdir -p "$dst"
rsync -a --delete --exclude=/.zig-cache --exclude=/zig-out --exclude=/target "$src/" "$dst/"
[ -d "$dst/.git" ] && git -C "$dst" status --short >/dev/null 2>&1 || true
echo "$dst"
