#!/usr/bin/env bash
# setup.sh: build the guest init (static, musl) with Zig 0.15.2.
# The kernel out/vmlinux comes from build-kernel.sh (round 3 hybrid kernel + kconf/realbuild.config)
# (config: out/vmlinux.config). Run once.
set -eu
unset CDPATH
H=$(cd "$(dirname "$0")" && pwd)
Z=$(nix build --no-link --print-out-paths nixpkgs#zig_0_15)/bin/zig
"$Z" cc -target x86_64-linux-musl -static -Os -s -o "$H/out/init" "$H/guest/init.c"
ls -la "$H/out/init" "$H/out/vmlinux"
