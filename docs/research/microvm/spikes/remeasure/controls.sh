#!/usr/bin/env bash
# Controls (not part of bench.sh): does the status-signal device change the VMM exit time?
# Runs round 1 configs (no signal device, exit time only) interleaved with the signal configs.
# CHV runs use core_scheduling=off to remove the cookie noise.
# Prints the median exit time (ms) of RUNS runs for each.
set -u
R=/tmp/claude-1000/s/399488573919/scratchpad/microvm/remeasure; VMT=$R/tools/vmt; RUNS=${RUNS:-15}
CHVK=/tmp/claude-1000/s/399488573919/scratchpad/microvm/chv-qemu/out/vmlinux; INITRD=$R/chvq/initramfs.cpio
CHV=/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1/bin/cloud-hypervisor
QTINY=/nix/store/3npcp2zh8p4kkmc58mz9y81a3pp622cz-qemu-tiny-10.2.4/bin/qemu-system-x86_64
QSHARE=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4/share/qemu
FC=/nix/store/4vphlcwl1g888y3i4l5ksfrmbx60gm0v-firecracker-1.15.1/bin/firecracker
FCK=/nix/store/67f93ihsyg43awhpx0ppc932x76yk0la-fc-tiny-vmlinux-6.12.120/vmlinux
FCROOT=/nix/store/b126yz09578ax9s56198jjjd0mx13xs3-fc-rootfs/rootfs.erofs
RUN=$R/run/ctl.$$; mkdir -p $RUN; trap 'rm -rf $RUN' EXIT
FCARGS="reboot=k panic=-1 ro init=/init quiet 8250.nr_uarts=0 noxsaves FLOV=1"
cat > $RUN/cold.json <<J
{ "boot-source": { "kernel_image_path": "$FCK", "boot_args": "$FCARGS root=/dev/vda rootfstype=erofs" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "$FCROOT", "is_root_device": false, "is_read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 } }
J
cat > $RUN/coldv.json <<J
{ "boot-source": { "kernel_image_path": "$FCK", "boot_args": "$FCARGS root=/dev/vda rootfstype=erofs FLMODE=coldv" },
  "drives": [{ "drive_id": "rootfs", "path_on_host": "$FCROOT", "is_root_device": false, "is_read_only": true }],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 128 }, "vsock": { "guest_cid": 3, "uds_path": "$RUN/fcv.sock" } }
J
QM=(-L "$QSHARE" -enable-kvm -cpu host -m 256M -smp 1 -nodefaults -no-user-config -display none -no-reboot -initrd "$INITRD" -bios $QSHARE/qboot.rom -kernel $CHVK)
declare -A T
add() { T[$1]+="$2 "; }
for ((i=0;i<RUNS+1;i++)); do
  add chv-r1-serialoff "$($VMT --no-status -- $CHV --kernel $CHVK --initramfs $INITRD --cpus boot=1,core_scheduling=off --serial off --console off --memory size=256M --cmdline quiet | cut -d' ' -f2)"
  add chv-serialtty-marker "$($VMT --marker -- $CHV --kernel $CHVK --initramfs $INITRD --cpus boot=1,core_scheduling=off --serial tty --console off --memory size=256M --cmdline 'quiet FLONG_SIG=serial' | cut -d' ' -f2)"
  add qemu-r1-isaserialoff "$($VMT --no-status -- $QTINY -M microvm,acpi=off,x-option-roms=off,pit=off,pic=off,rtc=off,isa-serial=off "${QM[@]}" -append 'quiet FLONG_EXIT=reboot reboot=t' | cut -d' ' -f2)"
  add qemu-isaserial-marker "$($VMT --marker -- $QTINY -M microvm,acpi=off,x-option-roms=off,pit=off,pic=off,rtc=off "${QM[@]}" -serial stdio -append 'quiet FLONG_EXIT=reboot reboot=t FLONG_SIG=serial' | cut -d' ' -f2)"
  add fc-r1-novsock "$($VMT --no-status -- $FC --no-api --config-file $RUN/cold.json | cut -d' ' -f2)"
  add fc-vsock-coldv "$($VMT --unlink $RUN/fcv.sock --uds-listen $RUN/fcv.sock_1001 -- $FC --no-api --config-file $RUN/coldv.json | cut -d' ' -f2)"
done
for k in chv-r1-serialoff chv-serialtty-marker qemu-r1-isaserialoff qemu-isaserial-marker fc-r1-novsock fc-vsock-coldv; do
  echo ${T[$k]} | tr ' ' '\n' | sed 1d | grep . | sort -n | awk -v n=$k '{v[NR]=$1} END{m=(NR%2)?v[(NR+1)/2]:(v[NR/2]+v[NR/2+1])/2; printf "%s exit_median_ms=%.1f runs=%d\n", n, m/1000, NR}'
done
