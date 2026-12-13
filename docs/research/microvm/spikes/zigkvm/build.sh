#!/usr/bin/env bash
# Build zigkvm, the timing helper, the guest init and the initramfs. No sudo.
set -euo pipefail
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm
cd "$D"
[ -e out/zig ] || nix build nixpkgs#zig_0_15 -o out/zig
[ -e out/kernel ] || (cd kernel && nix build --impure -f kernel.nix -o ../out/kernel)
[ -e out/cpio ] || nix build nixpkgs#cpio -o out/cpio
Z=$D/out/zig/bin/zig
export ZIG_GLOBAL_CACHE_DIR=$D/out/zig-cache ZIG_LOCAL_CACHE_DIR=$D/out/zig-cache
$Z build-exe -O ReleaseFast -fstrip -target x86_64-linux-none src/zigkvm.zig -femit-bin=out/zigkvm
$Z build-exe -O ReleaseFast -fstrip -target x86_64-linux-none tools/tlaunch.zig -femit-bin=out/tlaunch
$Z build-exe -O ReleaseSmall -fstrip -target x86_64-linux-none init/init.zig -femit-bin=out/init
$Z build-exe -O ReleaseSmall -fstrip -target x86_64-linux-none init/true.zig -femit-bin=out/true
rm -rf out/rootfs && mkdir -p out/rootfs/bin out/rootfs/dev out/rootfs/proc
cp out/init out/rootfs/init && cp out/true out/rootfs/bin/true
(cd out/rootfs && find . | sort | $D/out/cpio/bin/cpio -o -H newc --owner=0:0 --quiet > $D/out/initramfs.cpio)
ls -la out/zigkvm out/tlaunch out/init out/true out/initramfs.cpio
