#!/usr/bin/env bash
# Run a command inside a user+mount namespace with a huge=always tmpfs on $HUGE (guest RAM files).
# Usage: unshare -Urm tools/inhuge.sh CMD...   (the namespace setup is not part of any timing)
# MKFILE=name SIZE_MIB=n: also create $HUGE/name with that size (Cloud Hypervisor needs an existing file).
set -e
HUGE=${HUGE:-/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs/out/hugemnt}
mkdir -p "$HUGE"
mount -t tmpfs -o huge=always,size=16g,mode=0700 none "$HUGE"
if [ -n "${MKFILE:-}" ]; then truncate -s "${SIZE_MIB}M" "$HUGE/$MKFILE"; fi
exec "$@"
