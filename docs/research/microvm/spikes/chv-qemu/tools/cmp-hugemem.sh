#!/usr/bin/env bash
# Compare CHV+virtiofs with memfd shared memory vs a fresh file on tmpfs huge=always (userns mount).
set -u
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/chv-qemu
VFS=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
S=$D/run/h.sock; M=$D/run/hugemnt
mount -t tmpfs -o huge=always,size=2G none $M
B=(--kernel $D/out/vmlinux --initramfs $D/out/initramfs.cpio --serial off --console off --cpus boot=1,core_scheduling=off --fs tag=ws,socket=$S --cmdline "quiet FLONG_FS=virtiofs")
V=(--vfs-sock $S --vfs $VFS --socket-path=$S --shared-dir=$D/ws --sandbox=namespace --log-level=error ---)
med(){ sort -n | awk '{v[NR]=$1} END{printf "median_ms=%.1f n=%d\n", v[int((NR+1)/2)]/1000, NR}'; }
for r in 1 2; do
echo -n "memfd:     "; for i in $(seq 11); do $D/tools/launch "${V[@]}" -- $CHV "${B[@]}" --memory size=256M,shared=on | cut -d' ' -f1; done | med
echo -n "tmpfs-huge:"; for i in $(seq 11); do $D/tools/launch "${V[@]}" --memfile $M/mem 256 -- $CHV "${B[@]}" --memory size=0 --memory-zone id=m0,size=256M,file=$M/mem,shared=on | cut -d' ' -f1; done | med
echo -n "anon-novfs:"; for i in $(seq 11); do $D/tools/launch -- $CHV --kernel $D/out/vmlinux --initramfs $D/out/initramfs.cpio --serial off --console off --cpus boot=1,core_scheduling=off --cmdline quiet --memory size=256M | cut -d' ' -f1; done | med
done
grep -i ShmemHugePages /proc/meminfo
