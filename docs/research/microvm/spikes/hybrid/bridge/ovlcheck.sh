#!/usr/bin/env bash
# ovlcheck.sh: what "live" means for layout (d), guest overlayfs over the live share.
HB=/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid
R2=/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace
VFSD=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
rd=$HB/run/ovl.$$; mkdir -p $rd
T=$HB/bws/t; rm -f $T/o1 $T/o2 $T/o3 $T/go $T/g1
printf 'v1' > $T/o1; printf 'v1' > $T/o2
cat > $HB/bws/.bridge/ovl.sh <<'G'
mkdir -p /run/l /run/rw; mount --move /ws /run/l; mount -t tmpfs tmpfs /run/rw; mkdir -p /run/rw/u /run/rw/w
mount -t overlay overlay -o lowerdir=/run/l,upperdir=/run/rw/u,workdir=/run/rw/w /ws || echo OVERLAY-FAIL
echo "o1 before: $(cat /ws/t/o1)"
printf 'guest' > /ws/t/o2; printf 'guest-new' > /ws/t/g1
echo GO > /run/l/t/go
sleep 1.5
echo "o1 after host edit (not copied up): $(cat /ws/t/o1)"
echo "o2 after host edit (copied up by guest write): $(cat /ws/t/o2)"
echo "o3 created by host: $(cat /ws/t/o3 2>&1)"
G
$VFSD --socket-path=$rd/vfs.sock --shared-dir=$HB/bws --cache=auto --sandbox=namespace --log-level=error &
while [ ! -S $rd/vfs.sock ]; do sleep 0.01; done
( while [ ! -e $T/go ]; do sleep 0.01; done; printf 'v2-host' > $T/o1; printf 'v2-host' > $T/o2; printf 'host-new' > $T/o3 ) &
$CHV --kernel $HB/out/vmlinux --cmdline "console=ttyS0 quiet root=/dev/vda rootfstype=erofs ro init=/init WS_FS=virtiofs WS_OPTS= WS_RUN=.bridge/ovl.sh" \
  --disk path=$R2/guest/root.erofs,readonly=on,image_type=raw --cpus boot=2 --memory size=1024M,shared=on \
  --fs tag=ws,socket=$rd/vfs.sock --serial file=$rd/serial.log --console off >/dev/null 2>&1
wait
grep -av -e devtmpfs -e reboot -e '@@RC' $rd/serial.log
echo "host view: o2=$(cat $T/o2) g1=$(cat $T/g1 2>&1)"
rm -rf $rd
