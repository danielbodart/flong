#!/usr/bin/env bash
# wbcheck.sh: does a guest see a host in-place edit that changes the file size?
# Usage: wbcheck.sh 0|1   (1 = virtiofsd --writeback). Prints the guest's reads.
HB=/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid
R2=/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace
VFSD=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
rd=$HB/run/wb.$$; mkdir -p $rd
printf 'ab' > $HB/bws/t/s
cat > $HB/bws/.bridge/wb.sh <<'G'
cat /ws/t/s; echo " <- first read"; echo GO > /ws/t/go
for i in 1 2 3 4 5 6 7 8; do sleep 0.5; printf '%s: ' $i; cat /ws/t/s; echo " size=$(stat -c %s /ws/t/s)"; done
echo "after drop_caches:"; echo 2 > /proc/sys/vm/drop_caches; cat /ws/t/s; echo
G
extra=(); [ "$1" = 1 ] && extra=(--writeback)
$VFSD --socket-path=$rd/vfs.sock --shared-dir=$HB/bws --cache=auto --sandbox=namespace --log-level=error "${extra[@]}" &
while [ ! -S $rd/vfs.sock ]; do sleep 0.01; done
rm -f $HB/bws/t/go
( while [ ! -e $HB/bws/t/go ]; do sleep 0.01; done; printf 'abcdefgh' > $HB/bws/t/s ) &
$CHV --kernel $HB/out/vmlinux --cmdline "console=ttyS0 quiet root=/dev/vda rootfstype=erofs ro init=/init WS_FS=virtiofs WS_OPTS= WS_RUN=.bridge/wb.sh" \
  --disk path=$R2/guest/root.erofs,readonly=on,image_type=raw --cpus boot=2 --memory size=1024M,shared=on \
  --fs tag=ws,socket=$rd/vfs.sock --serial file=$rd/serial.log --console off >/dev/null 2>&1
wait
grep -av -e devtmpfs -e reboot $rd/serial.log
rm -rf $rd
