# Unikraft spike: notes

Date: 2026-12-12. Host: i9-12900K (24 threads), NixOS, kernel 6.18.66, user in group `kvm`.
Other spikes built in parallel. All times below are from a loaded host. Treat them as rough.

Labels: MEASURED = measured here by this spike. CLAIMED = from a source (URL given).

## Tools (all from nixpkgs 26.05.20261205.3c1b4ae, no sudo)

- `nixpkgs#kraft` = KraftKit 0.12.5. The attribute is `kraft`, not `kraftkit`.
- `nixpkgs#qemu_kvm` = QEMU 10.2.4 (host-cpu-only build).
- `nixpkgs#firecracker` = Firecracker 1.15.1.
- `nixpkgs#gcc13` for Unikraft builds. GCC 15 fails (see below).
- `nixpkgs#zig` 0.16.0 (`zig cc -target x86_64-linux-musl`) for static-pie guest ELFs.
- Kraft state is kept out of `$HOME`: see `env.sh` (HOME and XDG dirs point into this spike dir).

## Directory map

- `artifacts/` : final kernels, rootfs.cpio, Firecracker JSON, `tm` timing helper, `share/` (9p test dir).
- `bench.sh` : benchmark script (7 scenarios).
- `dl/` : prebuilt images from the registry (`kraft pkg pull`).
- `build/hw` : helloworld from `catalog/library/helloworld` (Unikraft "stable", 0.21.0~476b59c, patched).
- `build/base` : app-elfloader "base" from `catalog/library/base` (Unikraft staging 6b43e32, patched).
- `src/` : git clones (unikraft staging, catalog, app-elfloader, lib-lwip, lib-libelf).
- `patches/` : spike patches (Python scripts plus `unikraft-tsc.diff`).
- `guest/` : guest programs (true, ls, wr, three) and host test programs (tm, kvmclose).

## Results: what works

| Item | Result |
|---|---|
| Pull prebuilt `unikraft.org/helloworld:latest` (qemu and fc) | Works, about 18 s (MEASURED) |
| Prebuilt helloworld on QEMU `-M pc` | Works |
| Prebuilt helloworld on QEMU `-M microvm` (default) | Hangs. See F1 |
| Prebuilt helloworld on microvm with `pit=on,rtc=on` and `-cpu host,+invtsc,vmware-cpuid-freq=on` | Works |
| Prebuilt helloworld on Firecracker | Works, exit code 0 |
| Source build helloworld (kraft build, gcc13) | Works, about 9 s from clean (MEASURED) |
| Source build base/app-elfloader (kraft build, local sources, gcc13) | Works, 15 to 26 s (MEASURED) |
| app-elfloader runs static-pie musl ELF (`/true`, `/ls`) from initrd, microvm | Works |
| app-elfloader runs static-pie musl ELF from initrd, Firecracker | Works after fix F4 |
| 9pfs host dir share, QEMU `-M pc` + virtio-9p-pci | Works (lists host files) |
| 9pfs host dir share, QEMU microvm + virtio-9p-device (virtio-mmio) | Works after fixes F5 and F6 |
| 9pfs write from guest to host | File arrives on host. Then the guest crashes at unmount (F7) |
| 9pfs on Firecracker | Not possible. Firecracker 1.15.1 has no 9p or virtio-fs device (F8) |
| Guest exit code to VMM exit code | Not propagated (F9) |

## Findings and failures

F1. Unikraft x86 calibrates the TSC against the i8254 PIT for 100 ms at boot.
It does this when CPUID leaf 0x40000010 is missing. QEMU microvm has no PIT by default, so the guest spins forever in `tscclock_init`.
On Firecracker and QEMU pc the guest boots, but each boot costs 100 ms more.
Evidence: guest timestamps jump from 0.000 to 0.100 s at "Calibrating TSC clock against i8254 timer" (MEASURED).
Fixes found:
- QEMU: `-cpu host,+invtsc,vmware-cpuid-freq=on` exposes leaf 0x40000010. Unikraft then reads the TSC frequency.
- Firecracker: no CPUID option. Firecracker does not expose leaf 0x15/0x16 to the guest either (a CPUID 0x15/0x16 patch had no effect, MEASURED).
- Patch (`patches/tsc-kvmclock.py`): read the TSC frequency from the KVM pvclock page (MSR 0x4b564d01). This works on Firecracker and QEMU.
  Firecracker helloworld went from about 130 ms to about 25-45 ms (MEASURED).

F2. QEMU microvm also needs `rtc=on`. Unikraft reads the CMOS RTC at boot. Without it the boot hangs (MEASURED).
`pit=on` is needed because Unikraft uses PIT channel 0 for its one-shot timer.

F3. The QEMU target uses Multiboot v1 (ELF32 kernel). QEMU microvm loads it with qboot. The Firecracker target uses the Linux 64-bit boot protocol (ELF64).
QEMU refuses the Firecracker kernel: "Error loading uncompressed kernel without PVH ELF Note" (MEASURED). Unikraft has no PVH entry point.

F4. Unikraft takes the first cmdline word as argv[0] (the kernel name).
QEMU Multiboot puts the kernel path first. Firecracker passes `boot_args` as-is and appends ` pci=off`.
So on Firecracker the first real argument (`vfs.fstab=...`) was lost and the initrd was not mounted.
Fix: start `boot_args` with a dummy word, for example `uk vfs.fstab=initrd0:/:extract::: -- /true`.
Firecracker also drops the quotes in `vfs.fstab=[ "..." ]`. Use the bare form `vfs.fstab=initrd0:/:extract:::`.

F5. QEMU microvm does not add `virtio_mmio.device=` to a Multiboot cmdline.
Fix: add it by hand. With `acpi=off,ioapic2=off` the first device goes on transport 7: `virtio_mmio.device=512@0xfeb00e00:12`.
The Unikraft build needs `CONFIG_LIBVIRTIO_MMIO=y` and `CONFIG_VIRTIO_MMIO_LINUX_COMPAT_CMDLINE=y`. The upstream QEMU prebuilt does not have the second option enabled for this use.
Unikraft PCI on x86 uses port I/O config space. microvm `pcie=on` has ECAM only, so Unikraft finds no PCI devices (MEASURED).

F6. Unikraft x86 delivers device IRQs through the legacy 8259 PIC (`LIBUKINTCTLR_XPIC`).
It depends on firmware to set LAPIC LINT0 to ExtINT. qboot (the microvm default firmware) does not do this.
Result: IRQ 12 stays pending in the PIC (`info pic`: pic1 irr=10) and the 9p mount waits forever.
Fix: `-bios .../share/qemu/bios-microvm.bin` (SeaBIOS) plus `pic=on,ioapic2=off,acpi=off`. Boot time stays about the same (MEASURED, 3-run smoke).
A better fix is a Unikraft patch that programs LINT0 itself. Not tried.

F7. After a guest write over 9pfs, the staging tree asserts at unmount:
`[libuk9p] 9pdev.c @ 118 Assertion failure: uk_list_empty(&fid_mgmt->fid_active_list)`. The file is on the host before the crash.
Read-only use (`ls`, `true`) exits cleanly.

F8. Firecracker 1.15.1 has no 9p and no virtio-fs. A string scan of the binary finds only drives, network-interfaces, vsock, balloon, entropy, pmem, memory-hotplug (MEASURED, weak evidence).
So a shared workspace with Unikraft on Firecracker needs another path (block device, vsock file protocol, or virtio-pmem). Unikraft has no virtio-pmem driver in staging (not checked in depth).

F9. Exit status is lost. Firecracker exits 0 and QEMU (with isa-debug-exit) exits 83 for any app exit code. Test: guest `/three` returns 3 (MEASURED).
flong would need a side channel: a patched isa-debug-exit write of the app status, a serial marker, or vsock.

F10. KVM VM teardown is slow on this host: `close()` of the VM fd takes 12-21 ms of wall time but only 0.1-0.17 ms of CPU (MEASURED, `guest/kvmclose.c`, `guest/kvmclose2.c`).
It looks like a sleep for an RCU/SRCU grace period in `kvm_destroy_vm` (not verified with tracing).
Firecracker strace: `close(7)` (the VM fd) took 21.7 ms of a 64 ms traced run (MEASURED). This is most of the Firecracker helloworld time.
This affects every KVM VMM, not only Unikraft.
If a helper process holds a second reference to the VM fd, the VMM's own close takes 0.001 ms (MEASURED for a bare VM).
Idea for flong: hand the VM fd to a reaper, or report the guest result before teardown. Not tested with Firecracker.

F11. Firecracker timeline for patched helloworld, one run (MEASURED, `--level Debug`):
process start to first log 1.4 ms; build microvm 4 ms; guest run about 3 ms; "Vmm is stopping" to exit about 20-27 ms (independent of guest memory 16-512 MiB).
Changing the Unikraft halt fallback from spin to `cli; hlt` (`patches/pm-hlt.py`) did not change this.

F12. QEMU startup dominates on microvm. `qemu -M microvm -S` then `quit` alone takes about 60-75 ms (MEASURED, loaded host).
`x-option-roms=off` makes the Multiboot kernel hang (Multiboot needs the option ROM).

F13. Build problems:
- Unikraft "stable" (0.21.0~476b59c) fails with GCC 15 (C23: `(*ctorfn)(argc, argv)` "too many arguments"). Use gcc13.
- The Nix gcc wrapper works with `NIX_HARDENING_ENABLE=""`.
- `kraft build` opens a TUI prompt (fails without a TTY) when `.config.*` already exists. Delete `.config.*` first.
- `kraft build` with `source: https://...git` libraries failed: "cannot determine library app-elfloader path without component source". Fix: clone the libraries and use local paths as `source:`.
- The `base` Kraftfile uses `rootfs: ./Dockerfile` (needs BuildKit). Fix: use a directory as rootfs.
- `libelf` needs `m4`.
- The catalog Kraftfile uses `CONFIG_LIBUKDEBUG_*` names. Staging renamed the print options to `CONFIG_LIBUKPRINT_*` (for example `CONFIG_LIBUKPRINT_KLVL_INFO`).
- `kraft run --rootfs <cpio>` fails: "unknown filesystem type" or "could not open initramfs file: open : no such file". The spike drives QEMU and Firecracker directly.

F14. musl-gcc from nixpkgs with the Nix gcc wrapper makes broken "static-pie" binaries (DT_NEEDED libc.so, segfault). `zig cc -target x86_64-linux-musl -fPIE` makes correct static-pie ELFs.

F15. Unikraft staging (6b43e32) has a `lib/ukfs-virtiofs` skeleton and `drivers/virtio/fs/virtio_fs.c`, but `virtiofs.c` and `virtiofs-fuse.c` are missing. So virtio-fs is not buildable yet. Watch upstream.

## Smoke timings (3 runs, loaded host, MEASURED, not the final benchmark)

| Scenario | median ms |
|---|---|
| uk-helloworld-qemu-microvm (patched source build) | 82 |
| uk-helloworld-qemu-microvm-prebuilt (vmware-cpuid-freq) | 78 |
| uk-helloworld-firecracker (patched source build) | 24 |
| uk-helloworld-firecracker-prebuilt (PIT calibration) | 130 |
| uk-elfloader-true (Firecracker) | 23 |
| uk-elfloader-true-qemu-microvm | 68 |
| uk-elfloader-true-qemu-microvm-9p (SeaBIOS, 9p share attached) | 68 |

Earlier single runs under heavier load were 2x slower. Use the serial benchmark run for real numbers.

## Reproduce

1. `. ./env.sh` (tools and isolated kraft HOME). For builds: `export PATH=$(cat buildenv.path) NIX_HARDENING_ENABLE=""`.
2. Prebuilt: `kraft pkg pull unikraft.org/helloworld:latest --plat qemu --arch x86_64 -w dl/hw-qemu` (and `--plat fc`, and `unikraft.org/base:latest`).
3. Helloworld build: copy `src/catalog/library/helloworld` to `build/hw`, run `kraft build --no-prompt --plat fc --arch x86_64`.
   Apply `patches/tsc-cpuid15.py` then `patches/tsc-kvmclock.py` to `.unikraft/unikraft/plat/kvm/x86/tscclock.c`.
   Rebuild with `make -C .unikraft/unikraft A=$PWD O=$PWD/.unikraft/build C=$PWD/.config.helloworld_fc-x86_64`.
4. Base build: `build/base/Kraftfile` points at `src/` clones. `src/unikraft` carries `patches/unikraft-tsc.diff`. Run `kraft build --no-prompt --plat qemu|fc --arch x86_64`.
5. Guest ELFs: `zig cc -target x86_64-linux-musl -O2 -fPIE -s -o rootfs/true guest/true.c`. Make the cpio with `find . | cpio -o -H newc` inside `rootfs/` (needs `/mnt` for 9p).
6. Run: see the command lines in `bench.sh`.
