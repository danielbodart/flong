#!/usr/bin/env bash
set -u
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/chv-qemu
VFS=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
QT=/nix/store/3npcp2zh8p4kkmc58mz9y81a3pp622cz-qemu-tiny-10.2.4/bin/qemu-system-x86_64
QS=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4/share/qemu
S=$D/run/cq.sock
M=microvm,acpi=off,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=off
Q=($QT -L $QS -bios $QS/qboot.rom -enable-kvm -cpu host -m 256M -smp 1 -nodefaults -no-user-config -display none -no-reboot -initrd $D/out/initramfs.cpio -kernel $D/out/vmlinux)
V=(--vfs-sock $S --vfs $VFS --socket-path=$S --shared-dir=$D/ws --sandbox=namespace --log-level=error ---)
med(){ sort -n | awk '{v[NR]=$1} END{printf "median_ms=%.1f n=%d\n", v[int((NR+1)/2)]/1000, NR}'; }
for r in 1 2; do
echo -n "anon:            "; for i in $(seq 11); do $D/tools/launch -- "${Q[@]}" -M $M -append "quiet FLONG_EXIT=reboot reboot=t" | cut -d' ' -f1; done | med
echo -n "memfd-nodev:     "; for i in $(seq 11); do $D/tools/launch -- "${Q[@]}" -M $M,memory-backend=mem -object memory-backend-memfd,id=mem,size=256M,share=on -append "quiet FLONG_EXIT=reboot reboot=t" | cut -d' ' -f1; done | med
echo -n "memfd-vfs-nomount:"; for i in $(seq 11); do $D/tools/launch "${V[@]}" -- "${Q[@]}" -M $M,memory-backend=mem -object memory-backend-memfd,id=mem,size=256M,share=on -chardev socket,id=vfs,path=$S -device vhost-user-fs-device,chardev=vfs,tag=ws -append "quiet FLONG_EXIT=reboot reboot=t" | cut -d' ' -f1; done | med
echo -n "memfd-vfs-mount: "; for i in $(seq 11); do $D/tools/launch "${V[@]}" -- "${Q[@]}" -M $M,memory-backend=mem -object memory-backend-memfd,id=mem,size=256M,share=on -chardev socket,id=vfs,path=$S -device vhost-user-fs-device,chardev=vfs,tag=ws -append "quiet FLONG_EXIT=reboot reboot=t FLONG_FS=virtiofs" | cut -d' ' -f1; done | med
done
