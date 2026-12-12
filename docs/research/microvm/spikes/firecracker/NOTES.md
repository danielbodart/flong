# Firecracker spike notes

Goal: measure Firecracker as a hardware-isolated flong backend. This is research, not a design.

Labels: MEASURED = measured here, by this spike. CLAIMED = a source says so (URL given).
Host load: other spikes ran builds in parallel (load average 7 to 20 on 24 cores).
All MEASURED times are rough. A separate agent runs `bench.sh` serially for clean numbers.

## Result

- Cold boot works rootless: `firecracker --no-api --config-file`, user in group kvm, no sudo, no jailer.
- Full snapshot and restore work, after one guest workaround (`noxsaves`, see "Surprises").
- The restored guest gets its entrypoint over vsock and sends the exit status back.
- MEASURED (smoke, 3 runs, loaded host):
  - fc-cold-true: median 46 ms.
  - fc-cold-pmem-true: median 47 ms.
  - fc-snapshot-restore-true (to VMM exit): median 41 ms.
  - fc-snapshot-restore-true-status (to exit status on the host): median 13 ms.
- MEASURED: a trimmed kernel (no INET, no PTYs, no 8250, no printk) boots `true` in about 35 to 41 ms wall.
  The guest reaches the entrypoint about 12 ms after the VMM starts (boot timer).
- Compare: flong today is about 10 ms for `true` (bubblewrap, from the task brief).

## Where the time goes (MEASURED, cold, quiet console)

- VMM start to first KVM_RUN: about 6 ms (strace). This includes reading 6.8 MB of kernel PT_LOAD data.
- VMM start to guest entrypoint: about 15 ms with the normal tiny kernel, 12 ms with the trimmed kernel.
- `true` plus guest reboot: about 3 ms.
- VMM teardown: about 15 to 30 ms. This is the largest single cost.

## The KVM teardown floor (important for every KVM backend)

- MEASURED with `kvmprobe` (raw KVM, no Firecracker, a guest that runs one HLT):
  - KVM_CREATE_VM: 0.1 ms. Memory slot and vCPU: 0.3 ms. Run to HLT: 0.1 ms.
  - close(vm fd): 17 to 28 ms.
- MEASURED: wchan sampling during close shows `rcu_barrier` (100 of 100 samples for kvmprobe).
  Firecracker teardown also showed `rcu_barrier`, `__synchronize_srcu` and `__flush_workqueue`.
- Host facts: kvm tdp_mmu=Y, CONFIG_RCU_LAZY=y, PREEMPT_RCU, HZ=1000, kernel 6.18.66.
- Hypothesis (not tested, needs root): RCU knobs could change this cost. Do not change host config without a decision.
- Consequence: a VMM process exit is always about 20 ms after the guest finishes, on this host.
- Possible mitigation: report the exit status before the VMM tears down. Reap the VMM later, in the background.
  In the restore scenario the status arrives about 25 to 35 ms before the VMM exits (MEASURED).

## Surprises

1. Snapshot restore crashed the guest at first (MEASURED).
   - Symptom: after restore, the first user process hit "stack guard page" in a GP fault loop in `os_xrstor`.
   - Cause: the host CPU (i9-12900K) has CET. KVM 6.18 exposes CET to guests.
     The guest enabled xstate feature 0x800 (CET user) with XSAVES.
     Firecracker 1.15.1 `SERIALIZABLE_MSR_RANGES` (src/vmm/src/arch/x86_64/msr.rs) does not include IA32_XSS or the CET MSRs.
     After restore XSS is 0, so XRSTORS faults.
   - Workaround: guest cmdline `noxsaves` (xstate drops to 0x207). Also `CONFIG_X86_KERNEL_IBT=n`.
   - `clearcpuid=shstk,ibt` did not help.
   - Other route: a Firecracker CPU template that hides CET from the guest (not tested).
   - With `panic=-1`, a guest panic also reboots, so Firecracker exits with 0. Exit code 0 does not prove success.
2. Firecracker always exits 0 after a guest reboot. The guest exit status must come back over vsock or serial.
3. The i8042 driver in the guest cost about 780 ms (probe timeouts). Remove CONFIG_SERIO, CONFIG_INPUT.
4. Firecracker uses its default cmdline only when `boot_args` is not set. Your own `boot_args` must add the speed options.
5. The serial console costs about 40 ms (printk flush to 8250). Use `quiet` and `8250.nr_uarts=0`, or no 8250 driver.
6. Vsock race after restore: a host-initiated connection right after restore can be closed by the guest transport reset.
   Fix: the guest connects to the host after the reset (guest-initiated, port 1001). This is race-free.
7. `accept()` on a guest listen socket survives restore, but the first connection can die (see 6).
8. VM teardown (above) is half of the cold time.

## Build (all via Nix, no sudo)

- Kernel: Linux 6.12.120 source from nixpkgs, `make tinyconfig`, merge `tiny.fragment`, `make vmlinux`.
  - File: `kernel.nix`. Output: uncompressed `vmlinux` (ELF, PVH note set), `.config`, `System.map`.
  - Build time: about 1 minute (MEASURED).
  - Content: virtio-mmio (with cmdline devices), virtio-blk, vsock, erofs (with lz4), ext4, tmpfs, overlay, devtmpfs, /dev/mem.
  - Off: PCI, ACPI, modules, SERIO/INPUT/VT, IPv6, RTC, KASLR, kernel IBT.
  - `tiny2.fragment` also removes INET, PTYs, 8250, printk, BUG, ext4 (faster, no debug output).
  - `tiny-pmem.fragment` adds virtio-pmem and FS_DAX (needs MEMORY_HOTPLUG, MEMORY_HOTREMOVE, MIGRATION, ZONE_DEVICE).
- Init: `init/init.c`, static musl, 21 KB. File: `init.nix`.
  - Env from the kernel cmdline: FLMODE (cold, snap, snapc, snapl), FLOV=1 (tmpfs overlay over the erofs root, then chroot),
    FLWS=1 (mount /dev/vdb ext4 on /workspace), FLCMD (entrypoint), FLDEBUG=1.
  - Writes 123 to the Firecracker boot-timer MMIO (0xc0000000) just before the entrypoint.
  - Ends with `reboot(RB_AUTOBOOT)`. With `reboot=k` the guest uses the i8042 reset, and Firecracker exits.
- Rootfs: `rootfs.nix`. Closure of nixpkgs coreutils plus /init. 51 MB.
  - Outputs: rootfs.erofs (51 MB), rootfs-lz4.erofs (27 MB), rootfs.ext4 (70 MB). `mkfs.erofs --all-root`, `mkfs.ext4 -d`.
  - MEASURED: erofs, erofs-lz4 and ext4 roots show no clear difference for `true`.
- Launcher: `launcher/fcrestore.c`, static. It forks firecracker with `--api-sock`, sends PUT /snapshot/load (resume_vm),
  serves the entrypoint on `<uds>_1001`, reads the status byte, and waits for the VMM.
  It stands in for what flong would do in process (no curl, no shell).
- Snapshot creation: `mksnap.py`. Boots a FLMODE=snap or snapc guest, waits for "R" on vsock port 1000, pauses, takes a Full snapshot.
  - MEASURED: Full snapshot of a 128 MiB guest: 100 to 480 ms. vm.mem is 128 MiB (32 MiB for a 32 MiB guest). vm.snap is 14 KB.

## Kernel cmdline used

`reboot=k panic=-1 root=/dev/vda rootfstype=erofs ro init=/init quiet 8250.nr_uarts=0 noxsaves FLOV=1`

- Firecracker appends `pci=off` and `virtio_mmio.device=...` itself.
- Firecracker default (CLAIMED, docs/kernel-policy.md in the source):
  `reboot=k panic=1 nomodule 8250.nr_uarts=0 i8042.noaux i8042.nomux i8042.dumbkbd swiotlb=noforce`.
  https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md
- `i8042.*` options are not necessary when the guest has no i8042 driver.
- `noxsaves` is necessary for restore on this host (see Surprises 1).

## Other MEASURED observations (rough, loaded host)

- Guest memory 32 vs 128 MiB: no clear difference in cold boot. Restore to status: about 10 to 15 ms in both.
- 2 vCPUs instead of 1: about the same or a little slower.
- Overlay (FLOV=1) costs about 1 to 3 ms.
- A second virtio-blk drive with an ext4 workspace (rw, mounted by init): about 0 to 3 ms extra. ext4 with or without a journal: the same.
- virtio-pmem root (erofs, `rootflags=dax`): the same as virtio-blk for `true`.
- Firecracker inside bubblewrap (`--unshare-all`, ro /nix/store, only /dev/kvm and the config): works, no clear extra cost.
  flong could wrap the VMM in its present sandbox. The jailer needs root for chroot/cgroups/mknod (CLAIMED, docs/jailer.md).
- Firecracker applies its own seccomp filters by default (CLAIMED, docs/seccomp.md).

## Workspace options (Firecracker has no virtio-fs and no virtio-9p)

- CLAIMED: Firecracker does not implement virtio-fs. Feature request: https://github.com/firecracker-microvm/firecracker/issues/1180
  The virtio devices in the 1.15.1 source: block (also vhost-user-block), net, vsock, balloon, rng, pmem, mem. No fs device.
  vhost-user is used only for block. A vhost-user-fs device would need a Firecracker change.
- Option A: virtio-blk image per workspace (tested, works).
  - The guest owns the filesystem while the VM runs. The host must not mount it at the same time.
  - Copy in: `mkfs.ext4 -d <dir>` (rootless). Copy out: `debugfs`, `fuse2fs` (rootless FUSE), or the guest sends a tar over vsock.
  - Good for: batch jobs, ephemeral work. Bad for: live edits from the host editor.
- Option B: file proxy over vsock.
  - The guest runs a FUSE client (CONFIG_FUSE_FS) that talks to a host server on a vsock port. Firecracker maps it to `<uds>_<port>`.
  - Protocol options: 9P (for example diod or a small Zig 9P server), the FUSE protocol itself, or a custom RPC.
  - Cost: one round trip per uncached operation. Live sharing works. More code, and a new attack surface on the host side.
- Option C: virtio-pmem with a host file (tested as root device, read-only).
  - The guest maps host page cache pages directly (DAX). Good to share a read-only Nix store image between many VMs.
  - Not a shared read-write filesystem: host and guest caches are not coherent for a mounted fs.
- Option D: network filesystem (NFS or SMB) over a tap device. Needs network setup. Not tested.
- Option E: sync model: copy in at start, sync back after exit (rsync over vsock). Not tested.

## Snapshot protocol (works)

1. Guest init (FLMODE=snapc): mount overlay, connect to host vsock port 1000, send "R", block on read.
2. Host: on "R", PATCH /vm Paused, PUT /snapshot/create (Full). Kill the VMM.
3. Restore: start the VMM with an API socket. PUT /snapshot/load with resume_vm=true.
4. On resume the vsock transport reset closes the port-1000 connection. The guest read returns.
5. Guest connects to host port 1001. Firecracker forwards it to `<uds>_1001`. The host sends the entrypoint path.
6. Guest runs the entrypoint, sends one status byte, reboots. MEASURED: /bin/false (absent here) gives 127 on the host.

Constraints (CLAIMED, docs/snapshotting/snapshot-support.md in the source):
- Paths of drives and the vsock uds must be the same at restore.
- Restore only on the same host software and hardware config.
- Each restored VM from one snapshot shares the same RNG state and identity. Reseed in the guest (VMGenID exists in 1.15).

## CLAIMED numbers

- `<= 125 ms` from InstanceStart to guest /sbin/init, 1 vCPU, 128 MiB, serial off.
  https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md
- VMM memory overhead `<= 5 MiB`. Same URL.

## Open questions for later

- Can the KVM teardown cost go away? Options: async reap, a pool of pre-created VMs, host RCU knobs (root).
- Restore with UFFD or hugepages: not tested. The File backend uses MAP_PRIVATE and page faults from the page cache.
- Snapshot memory file on tmpfs vs ext4: not tested (the page cache holds it after the first run).
- Network: flong forwards ports today. Firecracker needs a tap device (root or a pre-made tap). Not tested.
- Cgroups: flong uses systemd scopes. The VMM process can go in the same scope. Not tested.

## Files

All under /tmp/claude-1000/s/399488573919/scratchpad/microvm/firecracker:
- bench.sh: the benchmark. `bench.sh [runs]`.
- kernel.nix, tiny.fragment, tiny2.fragment, tiny-pmem.fragment: guest kernels.
- init/init.c, init.nix: guest init. rootfs.nix: images.
- launcher/fcrestore.c, launcher.nix: restore launcher.
- mksnap.py: snapshot creation. mkcfg.sh: config generator. try.sh: quick timing loop.
- kvmprobe/kvmprobe.c: raw KVM create/destroy timing.
- result-*: Nix out links (GC roots).
