#!/usr/bin/env bash
# Build zigkvm-vfs, the timing helper, the guest inits and the initramfs files. No sudo.
#   out/initramfs.cpio  /init (init.zig), /bin/true, /ws          for the start bench
#   out/winit.cpio      /init (winit.zig), /dev, /r               for the workload bench (erofs root)
#   out/share/true      a static true inside the start-bench share (exec from the share)
set -euo pipefail
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs
cd "$D"
[ -e out/zig ] || nix build nixpkgs#zig_0_15 -o out/zig
[ -e out/kernel ] || (cd kernel && nix build --impure -f kernel.nix -o ../out/kernel)
[ -e out/kernel-workload ] || (cd kernel && nix build --impure -f kernel.nix --arg fragment ./workload.fragment -o ../out/kernel-workload)
[ -e out/cpio ] || nix build nixpkgs#cpio -o out/cpio
[ -e out/virtiofsd ] || nix build nixpkgs#virtiofsd -o out/virtiofsd
Z=$D/out/zig/bin/zig
export ZIG_GLOBAL_CACHE_DIR=$D/out/zig-cache ZIG_LOCAL_CACHE_DIR=$D/out/zig-cache
$Z build-exe -O ReleaseFast -fstrip -target x86_64-linux-none src/zigkvm.zig -femit-bin=out/zigkvm
$Z build-exe -O ReleaseFast -fstrip -target x86_64-linux-none tools/tlaunch.zig -femit-bin=out/tlaunch
$Z build-exe -O ReleaseSmall -fstrip -target x86_64-linux-none init/init.zig -femit-bin=out/init
$Z build-exe -O ReleaseSmall -fstrip -target x86_64-linux-none init/winit.zig -femit-bin=out/winit
$Z build-exe -O ReleaseSmall -fstrip -target x86_64-linux-none init/true.zig -femit-bin=out/true
rm -rf out/rootfs && mkdir -p out/rootfs/bin out/rootfs/dev out/rootfs/proc out/rootfs/ws
cp out/init out/rootfs/init && cp out/true out/rootfs/bin/true
(cd out/rootfs && find . | sort | $D/out/cpio/bin/cpio -o -H newc --owner=0:0 --quiet > $D/out/initramfs.cpio)
rm -rf out/wroot && mkdir -p out/wroot/dev out/wroot/r
cp out/winit out/wroot/init
(cd out/wroot && find . | sort | $D/out/cpio/bin/cpio -o -H newc --owner=0:0 --quiet > $D/out/winit.cpio)
mkdir -p out/share && cp out/true out/share/true
ls -la out/zigkvm out/tlaunch out/init out/winit out/true out/initramfs.cpio out/winit.cpio
