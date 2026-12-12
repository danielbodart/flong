# Spike: Cloud Hypervisor and QEMU microvm with virtiofs

Scope: pure research for a future flong hardware-isolation backend.
All numbers are MEASURED here unless marked otherwise.
Host: NixOS, kernel 6.18.66, i9-12900K (hybrid P/E cores, 24 threads), user in group kvm. No sudo.
Load warning: other spikes built in parallel. Load average was 15 to 30 during all tests.
So all timings are noisy. Use them for relative comparison only. The serial bench run gives the real numbers.

## Artifacts (all under this directory)

| Path | What |
|---|---|
| `bench.sh` | The bench script. `RUNS`, `WARMUP`, `ONLY=<regex>` env vars are optional. |
| `out/vmlinux` | Minimal guest kernel 6.18.66, ELF with PVH note (13.9 MB unstripped). |
| `out/bzImage` | Same kernel, bzImage, LZ4 (3.2 MB). |
| `out/initramfs.cpio` | Uncompressed cpio (1.4 MB): `/init` + static busybox. |
| `out/.config` | Final kernel config. |
| `kconf/micro.config` | Config fragment on top of `make tinyconfig`. |
| `init/init.c` | Guest PID 1 (static, musl, 24 KB). |
| `tools/launch.c` | Timer: CLOCK_MONOTONIC, fork/exec/waitpid, optional virtiofsd pre-start. |
| `tools/chv-phases.sh`, `tools/chv-vfs-phases.sh` | CHV phase breakdown from `-vv` log timestamps. |
| `tools/cmp-*.sh` | Ad hoc A/B comparisons. |
| `kvmprobe/kvmprobe.c` | Raw KVM create/run/destroy timing probe. |
| `tools/coresched-hold.c` | Holds a core-scheduling cookie (see below). |
| `qemu-minimal.nix`, `qemu-tiny.nix` | Smaller QEMU builds. |

Nix store paths used:
- cloud-hypervisor 53.1: `/nix/store/x8y21drd4pwn2sy3v4pg06rn1hjd5zxn-cloud-hypervisor-53.1`
- virtiofsd 1.13.3: `/nix/store/id6aapqvdg7x73qja8vjnwp5ssiwg5m7-virtiofsd-1.13.3`
- QEMU 10.2.4 stock (`nixpkgs#qemu_kvm`): `/nix/store/4y4zn1kls8bn0s3ivjc3nphjrlrvf8rf-qemu-host-cpu-only-10.2.4`
- QEMU 10.2.4 tiny (`qemu-tiny.nix`): `/nix/store/3npcp2zh8p4kkmc58mz9y81a3pp622cz-qemu-tiny-10.2.4`
- busybox static 1.37.0: `/nix/store/ypi8alz3a26vcj34hv83pln7j54p2pjz-busybox-static-x86_64-unknown-linux-musl-1.37.0`

## How to rebuild

1. Get the source: `nix build nixpkgs#linux.src` (6.18.66 tarball). Extract it to `kernel/`.
2. In the source dir, run `nix develop nixpkgs#linux --command bash -c 'make tinyconfig && ./scripts/kconfig/merge_config.sh -m .config ../../kconf/micro.config && make olddefconfig && make -j24 vmlinux bzImage'`.
3. Put `lz4` (`nixpkgs#lz4`) on PATH for the bzImage step.
4. Build init: `zig cc -target x86_64-linux-musl -static -Os -s -o init init.c`.
5. Make the cpio: `find . | cpio -o -H newc --owner=0:0` in a rootfs with `/init`, `/bin/busybox`, `/bin/true -> busybox`, `/bin/sh -> busybox`, `/ws`, `/proc`, `/dev`.
6. Build QEMU tiny: `nix build --impure -f qemu-tiny.nix`.

Kernel build time: 1 min 16 s wall for `vmlinux` (12.5 min CPU) on 24 threads, under load. MEASURED.

## Guest kernel

- Base: `tinyconfig` plus `kconf/micro.config`. Built in: PVH, virtio PCI and MMIO, virtio-fs, FUSE DAX, vsock, erofs, overlayfs, virtio-blk, virtio-net, ACPI (minimal), 8250 serial, hvc.
- No modules. LZ4 for bzImage. Uncompressed initramfs.
- Kernel to `/init` (in-guest CLOCK_MONOTONIC at init start), MEASURED, single samples:
  - CHV, quiet, no console device: about 5.7 ms.
  - QEMU microvm with ACPI: about 10.6 ms.
  - QEMU microvm `acpi=off`: about 4.1 ms.
- Big wins from `initcall_debug` on CHV (first config versus trimmed config), MEASURED:
  - Kernel to init went from 86 ms to 15 ms (with a virtio console attached for the log).
  - `ged_driver_init` 15.8 ms -> 0.1 ms after the ACPI trim (EC, battery, fan, thermal, processor, debug, etc. off).
  - `virtio_rng` probe 13.6 ms: CHV adds virtio-rng by default. Removed `HW_RANDOM`.
  - `virtio_console` probe 20 ms (only when `--console` is a device). Use `--console off` in production; it is a debug cost.
  - `init_acpi_pm_clocksource` 5 ms: `X86_PM_TIMER=n`.
  - `pty_init` 4.4 ms: `LEGACY_PTYS=n`.
- Stock NixOS kernel (`nixpkgs#linux` 6.18.66, vmlinux from `.dev`, 398 MB with debug info) on CHV:
  - Kernel to init about 219 ms. CHV "guest" phase 263 ms versus 73 ms for the minimal kernel in the same load window. MEASURED.
  - virtio-pci, virtio-fs, fuse, vsock, erofs, overlay are modules (`=m`). So virtiofs needs a module-loading initramfs too.
  - Conclusion: the stock kernel costs about 200 ms more per boot. A dedicated guest kernel is needed.
- Serial console warning: `console=ttyS0` with full printk adds tens of ms (8250 port I/O exits per byte). Use `quiet` or hvc.
- QEMU microvm + PVH vmlinux + SeaBIOS + ISA serial gives a divide error in `console_flush_all` at boot. With qboot, or with `isa-serial=off`, PVH works. Not investigated further.

## Guest init and exit

- `/init` reads env from the kernel cmdline: `FLONG_FS=virtiofs`, `FLONG_DAX=1`, `FLONG_CMD`, `FLONG_EXIT=poweroff|reboot`, `FLONG_TRACE=1`, `FLONG_DMESG=1`.
- It mounts virtiofs tag `ws` on `/ws`, forks `/bin/true`, waits, then calls `reboot()`.
- CHV: exit needs ACPI poweroff (`reboot(RB_POWER_OFF)`). CHV has no `-no-reboot`. A guest reboot or triple fault makes CHV reboot the VM in a loop. `acpi=off` on CHV does not boot either.
- QEMU microvm: ACPI poweroff works. With `acpi=off`, use `reboot=t` in the guest and `-no-reboot` on QEMU. This is the fastest QEMU path.

## Cloud Hypervisor findings

Phase breakdown from `-vv` log timestamps, medians of 9, 1 vCPU, 256 MiB, MEASURED (noisy):

| Phase | Default | `core_scheduling=off` |
|---|---|---|
| Setup (start to vCPU start) | 5.0-5.8 ms | 4.8-4.9 ms |
| vCPU thread start | 9-15 ms | 0.2 ms |
| Guest (booted to ACPI shutdown) | 15-18 ms | 16-22 ms |
| Teardown (shutdown event to VM deleted) | 15-19 ms | 17-19 ms |

1. Core scheduling: CHV creates a `PR_SCHED_CORE` cookie per vCPU by default. When no other task on the host has a cookie, the kernel enables the core-sched static key on each launch. That cost 9-15 ms. MEASURED.
   - `--cpus core_scheduling=off` removes it.
   - Keeping core scheduling on is also possible: one long-lived process that holds a cookie (`tools/coresched-hold`) keeps the static key on. With it, vCPU start was 0.2 ms with default CHV flags. MEASURED.
   - This matters for flong: a tiny user service (or flong itself) can hold the cookie and keep the SMT isolation.
2. Seccomp: `--seccomp false` changed little once core scheduling was off (setup 4.8 ms both). MEASURED, noisy.
3. Teardown: about 20 ms after the guest has stopped. See "KVM VM destroy cost" below.
4. DAX: CHV 53.1 `--fs` has no `dax` or `cache_size` option. Only `tag, socket, num_queues, queue_size, id, pci_segment, pci_device_id`. MEASURED (from `--help`).
5. Shared memory (`--memory shared=on`) is required for vhost-user. It costs +2.6 ms setup and +11 ms guest phase versus anonymous memory. MEASURED.
   - Cause (likely): host `shmem_enabled=never`, so memfd guest RAM gets 4 KiB pages, not THP. Anonymous RAM gets THP (`enabled=madvise`, CHV madvises).
   - Fix without host changes: in a user+mount namespace, mount a private tmpfs with `huge=always`. Put guest RAM in a fresh file there (`--memory size=0 --memory-zone id=m0,size=256M,file=<tmpfs>/mem,shared=on`).
   - CHV + virtiofs: memfd 70-71 ms versus huge tmpfs 45-48 ms versus no virtiofs/anon 35 ms. Medians of 11, MEASURED.
   - Security note: use a fresh file per run (the bench does: create, truncate, unlink). A reused file leaks guest memory between runs.
   - CHV refuses a directory for `file=` ("Using a directory as a backing file for memory is not supported").
6. The vhost-user-fs device adds about 20 ms to teardown in the `-vv` breakdown (39 ms versus 19 ms). strace shows one blocking gap of about 26 ms right after the guest RAM munmap. It is probably the KVM VM fd close. Not fully traced.

## QEMU microvm findings

1. Library loading dominates stock QEMU start. MEASURED with hyperfine, 30 runs, `--version`:
   - Stock `nixpkgs#qemu_kvm` (`.qemu-system-x86_64-wrapped`, 170 shared libs): 42-45 ms.
   - `nixpkgs#qemu_test`: 60 libs, 12.7 ms.
   - `qemu.override { minimal = true; hostCpuOnly = true; }`: 46 libs, 8.6 ms.
   - `qemu-tiny.nix` (minimal + `--disable-curl/gnutls/nettle/gcrypt/libssh/zstd/linux-aio/selinux/...`): 10 libs, 3.4 ms.
   - For comparison: `cloud-hypervisor --version` 0.9 ms, `virtiofsd --version` 0.8 ms.
   - The minimal builds have no firmware blobs. Pass `-L <stock qemu>/share/qemu` and `-bios .../qboot.rom`.
2. Default microvm firmware in QEMU 10.2.4 is SeaBIOS (`bios-microvm.bin`, banner "SeaBIOS rel-1.17.0"). It is not qboot. qboot is still shipped as `qboot.rom`.
   - SeaBIOS needs the `linuxboot_dma.bin` option ROM to load `-kernel`. With `x-option-roms=off` SeaBIOS finds no boot device and loops forever.
   - qboot loads the kernel itself, so `x-option-roms=off` works with qboot. Both bzImage and PVH vmlinux boot with qboot.
3. Smoke results (3 runs each, `bench.sh`, MEASURED, noisy):
   - qemu-microvm-true (tiny, qboot, no option ROMs, `acpi=off`, PVH, reboot exit): about 39 ms.
   - qemu-microvm-qboot-acpi-true (same, ACPI on, poweroff): about 47 ms.
   - qemu-microvm-seabios-true (tiny, default SeaBIOS, bzImage): about 61 ms.
   - qemu-microvm-seabios-trimmed-true (SeaBIOS, pit/pic/rtc/isa-serial off): about 53 ms.
   - qemu-stock-microvm-default-true (stock QEMU, all defaults): about 84 ms.
   - qemu-stock-microvm-fast-true (stock QEMU, fast flags): about 75 ms.
   - So: firmware choice (SeaBIOS versus qboot) is about 15-20 ms. ACPI is about 8 ms. Stock QEMU libraries are about 35 ms.
4. Virtiofs on QEMU (medians of 11, MEASURED): anon 38-41 ms; memfd shared without a device 53-55 ms; plus vhost-user-fs 62-70 ms; plus mount 68-71 ms.
   - Huge tmpfs with `memory-backend-file,...,share=on,align=2M`: 55 ms versus memfd 64 ms (5 runs). Without `align=2M` there was no gain. THP use not verified.
5. DAX: `vhost-user-fs-device` in QEMU 10.2.4 has no cache-size/DAX property. MEASURED (from `-device vhost-user-fs-device,help`).
6. Odd result, not explained: QEMU with `-smp 4` was faster than `-smp 1` (28 ms versus 42 ms at 256 MiB; 33 versus 49 at 2 GiB; 9 runs each). The guest ran correctly with 4 CPUs. CHV was slower with 4 vCPUs (48 versus 36 ms), as expected.

## virtiofsd findings

- Runs unprivileged. `--sandbox=namespace` works without root: it makes its own user namespace. `--sandbox=none` also works. `--sandbox=chroot` needs root.
- Start until the socket exists: 0.9 ms (namespace) and 0.8 ms (none). Median of 3, MEASURED with `tools/launch`.
- Warnings when unprivileged: rlimit capped at 524288; "Couldn't set the process uid/gid as root" (namespace); file handles disabled (needs CAP_DAC_READ_SEARCH), so it uses O_PATH fds.
- Ownership: guest root writes files that are owned by `dan:users` on the host. The guest sees host files as uid 1000, gid 100. `chown` from the guest will fail (not tested; expected from single-uid mapping). Use `--translate-uid/--translate-gid` or `--uid-map` if flong needs other mappings.
- virtiofsd exits by itself when the VMM disconnects. One virtiofsd per VM, no daemon.
- DAX: neither VMM exposes DAX, so DAX was not tested. The guest kernel has `FUSE_DAX=y` and the init supports `FLONG_DAX=1` for a future test.

## KVM VM destroy cost (applies to every VMM)

- `kvmprobe` (create VM, one vCPU, run a `hlt`, close): `close(vm_fd)` takes 12-30 ms, typically about 21 ms. Same with 2 MiB or 1 GiB guest RAM. MEASURED.
- Likely cause (from reading the 6.18 source, not traced): `kvm_mmu_uninit_tdp_mmu()` calls `rcu_barrier()` (arch/x86/kvm/mmu/tdp_mmu.c:53). Also `srcu_barrier()` in `kvm_destroy_vm()`. A busy 24-thread host makes RCU grace periods long.
- QEMU under strace: `exit_group` to process gone took about 22 ms. Same cost.
- Fork does not help: the child inherits the fd, but the parent's mm teardown still blocks (mmu notifier release). MEASURED: 17-27 ms.
- What helps: keep the mm alive in a `clone(CLONE_VM)` helper process, then exit the main process. Process exit went from about 21 ms to about 2.5 ms. The helper does the slow teardown later, off the critical path. MEASURED.
- For flong: the launcher can report the entrypoint exit code before the VMM is fully gone. Options: a VMM that signals completion early (vsock, pipe, or serial), or a VMM built with the CLONE_VM trick. Stock CHV and QEMU do neither. So about 20 ms of every stock VMM run is teardown.

## Cost summary for one `true` run (rough, MEASURED, noisy)

| Item | CHV | QEMU microvm (tiny) |
|---|---|---|
| VMM exec | about 1 ms | about 3.4 ms (stock: about 43 ms) |
| VMM setup to vCPU run | about 5 ms | not split out |
| Core scheduling | 9-15 ms (fixable) | n/a |
| Guest kernel to init | about 6 ms | about 4 ms (acpi=off) |
| Guest total | 15-20 ms | not split out |
| KVM teardown | about 20 ms | about 20 ms |
| Shared memory (memfd, for vhost-user) | +13 ms | +13 ms |
| Shared memory on huge tmpfs | about +0-5 ms | partial gain |
| vhost-user-fs device | +2 ms guest, teardown +20 ms (not fully traced) | +10-15 ms |
| virtiofsd start | about 0.9 ms | about 0.9 ms |
| virtiofs mount in guest | under 1 ms | under 1 ms |

## Fit with flong

- Both VMMs and virtiofsd run fully unprivileged with /dev/kvm. Each run is self-contained: no daemon.
- flong already uses user namespaces. The huge-tmpfs trick fits there: mount a private tmpfs in the session namespace and put guest RAM there.
- flong host hooks map well: `binds` -> virtiofs shares (one virtiofsd per share, or one share with submounts); `exec`/entrypoint -> kernel cmdline or a vsock/virtio-console protocol; `postStop` -> after VMM exit; per-session cgroups apply to VMM + virtiofsd processes.
- The guest needs its own kernel (built once, about 1-2 min) and a static init. The rootfs from the NixOS closure could ship as erofs (virtio-blk or pmem) plus overlayfs in the guest. Not tested here.
- Today, the fastest end-to-end stock-VMM path is about 30-45 ms for `true` under load. flong bubblewrap is 10 ms. The gap is mostly KVM teardown (about 20 ms) and VMM/guest setup.

## Not done / open

- vsock is built into the kernel but was not tested end to end.
- erofs rootfs and overlay in the guest were not tested.
- DAX: not possible with these VMM versions.
- The `-smp 4` QEMU speedup is not explained.
- No numbers on an idle host. The serial bench run should give them.
