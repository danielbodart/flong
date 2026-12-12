#!/usr/bin/env bash
# Unikraft spike benchmark. No sudo. Needs /dev/kvm rw.
# Each scenario: 2 warm-up runs, then 20 timed runs of the VMM process
# (fork of the VMM until waitpid returns). Timing: $A/tm, a small static
# helper that uses CLOCK_MONOTONIC, fork/execv and waitpid (source:
# /tmp/claude-1000/s/399488573919/scratchpad/microvm/unikraft/guest/tm.c).
# VMM stdio goes to /dev/null. A run is a failure if the exit code is wrong.
set -u
A=/tmp/claude-1000/s/399488573919/scratchpad/microvm/unikraft/artifacts
QEMU=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4/bin/qemu-system-x86_64
QSHARE=/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4/share/qemu
FC=/nix/store/4vphlcwl1g888y3i4l5ksfrmbx60gm0v-firecracker-1.15.1/bin/firecracker
RUNS=${RUNS:-20}
WARM=${WARM:-2}

QB=("$QEMU" -cpu host -nodefaults -no-user-config -display none -serial stdio -no-reboot -device isa-debug-exit)

run_scenario() {
  local name=$1 okrc=$2; shift 2
  local i us rc fails=0 times=()
  for ((i = 0; i < WARM; i++)); do "$A/tm" "$@" >/dev/null; done
  for ((i = 0; i < RUNS; i++)); do
    read -r us rc < <("$A/tm" "$@")
    [ "$rc" = "$okrc" ] || fails=$((fails + 1))
    times+=("$us")
  done
  printf '%s\n' "${times[@]}" | sort -n | awk -v name="$name" -v n="$RUNS" -v fails="$fails" '
    { v[NR] = $1 }
    END {
      if (n % 2) med = v[(n + 1) / 2]; else med = (v[n / 2] + v[n / 2 + 1]) / 2
      p = int(0.9 * n + 0.999999); if (p < 1) p = 1
      extra = fails ? sprintf(" FAILED_RUNS=%d", fails) : ""
      printf "%s median_ms=%.1f p90_ms=%.1f runs=%d%s\n", name, med / 1000, v[p] / 1000, n, extra
    }'
}

# 1. Unikraft helloworld, source build (stable tree + kvmclock TSC patch), QEMU microvm, qboot, direct kernel boot (multiboot).
run_scenario uk-helloworld-qemu-microvm 83 \
  "${QB[@]}" -m 64M -M microvm,accel=kvm,pit=on,rtc=on -kernel "$A/hw-qemu.kernel"

# 1b. Same, upstream prebuilt kernel (unikraft.org/helloworld:latest); needs vmware-cpuid-freq to skip 100 ms PIT calibration.
run_scenario uk-helloworld-qemu-microvm-prebuilt 83 \
  "${QB[@]}" -m 64M -M microvm,accel=kvm,pit=on,rtc=on -cpu host,+invtsc,vmware-cpuid-freq=on -kernel "$A/hw-qemu-prebuilt.kernel"

# 2. Unikraft helloworld, source build with kvmclock TSC patch, Firecracker (Linux 64-bit boot protocol).
run_scenario uk-helloworld-firecracker 0 \
  "$FC" --no-api --config-file "$A/fc-hw.json" --level Error

# 2b. Same, upstream prebuilt kernel (spends about 100 ms in i8254 TSC calibration).
run_scenario uk-helloworld-firecracker-prebuilt 0 \
  "$FC" --no-api --config-file "$A/fc-hw-prebuilt.json" --level Error

# 3. app-elfloader (binary compat) running static-pie musl `true` from an initrd, Firecracker.
run_scenario uk-elfloader-true 0 \
  "$FC" --no-api --config-file "$A/fc-elf-true.json" --level Error

# 3b. Same on QEMU microvm (qboot).
run_scenario uk-elfloader-true-qemu-microvm 83 \
  "${QB[@]}" -m 128M -M microvm,accel=kvm,pit=on,rtc=on -kernel "$A/elfloader-qemu.kernel" -initrd "$A/rootfs.cpio" \
  -append 'vfs.fstab=[ "initrd0:/:extract:::" ] -- /true'

# 3c. Same plus a host directory shared over virtio-9p (virtio-mmio). Needs SeaBIOS (bios-microvm.bin), pic=on, ioapic2=off.
run_scenario uk-elfloader-true-qemu-microvm-9p 83 \
  "${QB[@]}" -m 128M -M microvm,accel=kvm,pit=on,rtc=on,pic=on,ioapic2=off,acpi=off -bios "$QSHARE/bios-microvm.bin" \
  -kernel "$A/elfloader-qemu.kernel" -initrd "$A/rootfs.cpio" \
  -fsdev local,id=fs0,path="$A/share",security_model=none,readonly=on -device virtio-9p-device,fsdev=fs0,mount_tag=fs0 \
  -append 'virtio_mmio.device=512@0xfeb00e00:12 vfs.fstab=[ "initrd0:/:extract:::" "fs0:/mnt:9pfs:::" ] -- /true'
