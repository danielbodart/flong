#!/usr/bin/env bash
# Build zigkvm-ctl: the VMM (with the control channel), tlaunch, the guest agent, tbox,
# and two initramfs images:
#   out/initramfs.cpio      round 2's init + /bin/true (the reference "r2" rows)
#   out/ctl.cpio            the agent as /init + /bin/true + /bin/tbox (+ applet links)
# The kernel is round 2's (out/kernel -> Nix store). No sudo.
set -euo pipefail
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-ctl
cd "$D"
[ -e out/zig ] || nix build nixpkgs#zig_0_15 -o out/zig
[ -e out/kernel ] || (cd kernel && nix build --impure -f kernel.nix -o ../out/kernel)
[ -e out/cpio ] || nix build nixpkgs#cpio -o out/cpio
Z=$D/out/zig/bin/zig
export ZIG_GLOBAL_CACHE_DIR=$D/out/zig-cache ZIG_LOCAL_CACHE_DIR=$D/out/zig-cache
$Z build-exe -O ReleaseFast -fstrip -target x86_64-linux-none src/zigkvm.zig -femit-bin=out/zigkvm
$Z build-exe -O ReleaseFast -fstrip -target x86_64-linux-none tools/tlaunch.zig -femit-bin=out/tlaunch
$Z build-exe -O ReleaseFast -fstrip -target x86_64-linux-none tools/ptydrive.zig -femit-bin=out/ptydrive
$Z build-exe -O ReleaseSmall -fstrip -target x86_64-linux-none init/init.zig -femit-bin=out/init
$Z build-exe -O ReleaseSmall -fstrip -target x86_64-linux-none init/true.zig -femit-bin=out/true
$Z build-exe -O ReleaseSmall -fstrip -target x86_64-linux-none src/agent.zig -femit-bin=out/agent
$Z build-exe -O ReleaseFast -fstrip -target x86_64-linux-none init/tbox.zig -femit-bin=out/tbox
mk() { (cd "$1" && find . | sort | $D/out/cpio/bin/cpio -o -H newc --owner=0:0 --quiet > "$2"); }
rm -rf out/rootfs && mkdir -p out/rootfs/bin out/rootfs/dev out/rootfs/proc
cp out/init out/rootfs/init && cp out/true out/rootfs/bin/true
mk out/rootfs $D/out/initramfs.cpio
rm -rf out/ctlroot && mkdir -p out/ctlroot/bin out/ctlroot/dev out/ctlroot/proc out/ctlroot/tmp
cp out/agent out/ctlroot/init && cp out/true out/ctlroot/bin/true && cp out/tbox out/ctlroot/bin/tbox
for a in echo cat rcat gen ord tty sigwait exit killme env; do ln -s tbox out/ctlroot/bin/$a; done
mk out/ctlroot $D/out/ctl.cpio
ls -la out/zigkvm out/tlaunch out/agent out/tbox out/initramfs.cpio out/ctl.cpio
