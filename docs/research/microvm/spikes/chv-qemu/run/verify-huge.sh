set -u
D=/tmp/claude-1000/s/399488573919/scratchpad/microvm/chv-qemu
VFS=/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3/bin/virtiofsd
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
QT=/nix/store/3npcp2zh8p4kkmc58mz9y81a3pp622cz-qemu-tiny-10.2.4/bin/qemu-system-x86_64
QS=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4/share/qemu
S=$D/run/h.sock; M=$D/run/hugemnt
mount -t tmpfs -o huge=always,size=2G none $M
rm -f $S; $VFS --socket-path=$S --shared-dir=$D/ws --sandbox=namespace --log-level=error & while [ ! -S $S ]; do :; done
truncate -s 256M $M/mem
$CHV --kernel $D/out/vmlinux --initramfs $D/out/initramfs.cpio --serial tty --console off --cpus boot=1,core_scheduling=off --fs tag=ws,socket=$S --cmdline "console=ttyS0 quiet FLONG_TRACE=1 FLONG_FS=virtiofs" --memory size=0 --memory-zone id=m0,size=256M,file=$M/mem,shared=on 2>&1 | grep -E "init|ws/"
wait; grep ShmemHugePages /proc/meminfo; rm -f $M/mem
rm -f $S; $VFS --socket-path=$S --shared-dir=$D/ws --sandbox=namespace --log-level=error & while [ ! -S $S ]; do :; done
truncate -s 256M $M/mem
$QT -L $QS -M microvm,acpi=off,x-option-roms=off,pit=off,pic=off,rtc=off,memory-backend=mem -bios $QS/qboot.rom -enable-kvm -cpu host -m 256M -smp 1 -nodefaults -no-user-config -display none -no-reboot -object memory-backend-file,id=mem,size=256M,mem-path=$M/mem,share=on -chardev socket,id=vfs,path=$S -device vhost-user-fs-device,chardev=vfs,tag=ws -serial stdio -kernel $D/out/vmlinux -initrd $D/out/initramfs.cpio -append "console=ttyS0 quiet FLONG_TRACE=1 FLONG_FS=virtiofs FLONG_EXIT=reboot reboot=t" 2>&1 | grep -E "init|ws/"
wait
