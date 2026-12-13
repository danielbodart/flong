# Research report: a hardware-isolated (KVM microVM) backend for flong

Date: 2026-12-12. Status: research only. This report maps the options. It does not choose a design.

Round 1 is sections 1-6. [Round 2](#round-2-2026-12-12) measures the time to the exit status, a minimal Zig VMM, libkrun with a trimmed kernel and real work on a live workspace. [Round 3](#round-3-2026-12-13) adds a virtiofs share and a control channel to the Zig VMM, and tests hybrid workspace layouts. A later round corrects an earlier one where they differ; for example, round 3 withdraws round 2's `--writeback` advice. [Round 4](#round-4-2026-12-13-real-builds-and-the-synced-workspace) measures the real `check` of five projects and a two-way synced workspace.

**Labels.**
- **MEASURED**: measured on this machine (i9-12900K, kernel 6.18.66, user dan, no sudo).
- **CLAIMED**: a source says it. The URL is in the row or in section 7.
- **ESTIMATE**: arithmetic or judgement by the research agents.

**Which numbers to trust.**
- The final benchmark run (section 2.1) is the most reliable. It ran on a quiet host (load 1.3-2.3), with 20 runs per row. Each row ran 2-4 times. Use those numbers first.
- The spikes ran at load 7-80. Treat their numbers as upper bounds.
- The workloads differ between rows: busybox `true` from an initramfs, coreutils `true` from erofs, a Nix closure over virtiofs, or a Unikraft helloworld. Compare rows with care.

The spike files are in [`spikes/`](spikes/): one directory per spike, each with a `NOTES.md` and a `bench.sh`. Only the notes, scripts and small sources are kept. Build outputs, logs, images and downloads are not kept. Many scripts still use the absolute scratch paths of the original run (`/tmp/claude-1000/.../microvm/<spike>`). Change these paths before you run a script again.

The research agents also wrote notes for `vmm-landscape`, `unikernels` and `fs-snap-net`. Their results are in this report, but their files are not kept.

## Decisions so far

These are the user's answers to the first open questions (2026-12-12). They are not locked.

1. **The workspace must be live, in both directions, within 1 s.** A disk image with copy-back at exit is not enough. A guest change must reach the host, and a host change must reach the guest, each within 1 s. The user does not notice a delay of up to 1 s. At exit, all guest changes must be on the host. A virtiofs share meets this, and so does a guest-local copy with two-way sync (round 4). (Clarified 2026-12-13.)
2. **Start time is the main number. Shutdown time matters less.** Measure two numbers for every option: the time to the exit status at the host, and the time to the end of the VMM process. The ~20 ms `rcu_barrier` close is acceptable for v1. A helper process that closes VMs after the exit status is a possible v2 item. It is not dropped.
3. **flong builds and pins the guest kernel (preferred).** A trimmed kernel is the largest start-time lever (section 2.2). This is a preference, not a locked decision.
4. **The workspace is a live virtiofs share (design A), not a synced copy.** Use `cache=auto` without `--writeback`, the inotify bridge (R3.5) for guest watchers, and the secure virtiofsd mode (R3.3). Round 4's real builds showed little difference between the two designs. The synced copy (R4.4) is parked. The long tail of share speed (small-file reads, `git status`) is work for the custom Zig VMM: virtio-pci with MSI-X, polling, and maybe host invalidation in the pinned guest kernel. (2026-12-13.)
5. **Plain live share by default; special layouts are optional.** Everything stays on the share, as in flong today: the source, build outputs (`.zig-cache`, `zig-out`) and user caches. Round 4's `plain` mode measured warm checks at 1.04-1.39x the host, about 0.5-1 s more than the best special layout (mosey: about 7 s on a 90 s check). Cold builds cost more (flong 1.66x), but they are rare. Caches on the share survive between VMs, so each new VM starts warm, with no cache image and no long-lived VM. Guest tmpfs output dirs and a persistent cache image stay as optional features, added only if a real project needs them. (2026-12-13.)

---

## 1. Summary

1. All the VMMs we tested run rootless here with only `/dev/kvm`. No jailer and no sudo are needed. `/dev/vhost-net`, `/dev/vhost-vsock` and `/dev/net/tun` are mode 0666 (MEASURED).
2. flong today runs `true` in 8.3-8.8 ms without network, and in 24.5-30.7 ms with pasta (MEASURED, quiet host).
3. Fastest cold boots (MEASURED): Unikraft on Firecracker 28-31 ms, Cloud Hypervisor (CHV) 36-40 ms, QEMU microvm (tiny build) 43 ms, Firecracker 46-50 ms, libkrun 59-62 ms.
4. Fastest result: a Firecracker snapshot restore gets the exit status to the host in 11.2 ms (MEASURED). flong today takes 8.5 ms.
5. Every KVM VM destroy costs about 20 ms (range 12-30 ms) in the host kernel, in `rcu_barrier` during `close(vm_fd)`. This is true for every VMM and every RAM size (MEASURED). A second holder of the VM fd, or a CLONE_VM helper, takes this cost off the critical path.
6. Shared workspace cost (MEASURED):
   - libkrun's in-process virtiofs adds almost 0 ms.
   - An external virtiofsd adds 30-45 ms on CHV and QEMU, or 10-15 ms when guest RAM is on a huge-page tmpfs.
   - Firecracker has no virtiofs and no 9p.
7. virtiofs metadata work is 10-20 times slower than on the host, and it gets much worse under host CPU load (MEASURED). erofs on virtio-pmem with DAX is near tmpfs speed and shares the host page cache (MEASURED).
8. Unikernels cannot run bash or the Nix wrapper scripts today, because they have no `fork()` (MEASURED with strace; SOURCE). Only a Linux guest runs any NixOS closure.
9. flong keeps its prologue, hooks, cgroups, records and tty relay. bwrap, the mount helper, the U1/U2 user namespaces and the gate pipes must be replaced. seccompPolicy, user mapping and limits mean something different under a VM.
10. Three option families look strongest:
    - libkrun embedded: the simplest, but the slowest boot.
    - An external Firecracker or CHV: fast, but each has filesystem trade-offs.
    - A custom Zig VMM: the most control, about 5-8k LOC (ESTIMATE).

---

## 2. Measured results

### 2.1 Final benchmark run (MEASURED, quiet host, medians of 20, two or more full reruns)

| Scenario | Median ms | p90 ms | Notes |
|---|---|---|---|
| host fork+exec `true` | 1.3 | 1.4 | loop floor |
| **flong `true`, no network** | **8.3-8.8** | 8.7-9.4 | README CLAIMS ~10 |
| **flong `true`, pasta network** | **24.5-30.7** | 45-60 | two clusters, at ~15 ms and ~45 ms; README CLAIMS ~19 |
| libkrun, virtiofs root | 60.1 / 61.0 | 79-87 | 1 vCPU, 512 MiB |
| libkrun + virtiofs workspace | 61.7 / 61.4 | 85-86 | |
| libkrun, Zig launcher | 59.1 / 59.7 | 67-78 | |
| libkrun in bwrap overlay + workspace (same shape as a flong run) | 76.8 / 79.4 | 80-88 | bwrap adds ~17 ms |
| libkrun erofs root (virtio-blk) | 60.0 / 62.7 | 84-90 | needs a `withBlk` build |
| libkrun erofs root + virtiofs workspace | 60.6 / 61.9 | 66-81 | |
| crun krun handler | 96.9 / 102.1 | 104-114 | |
| muvm | 595 / 622 | 622-654 | passt, udev and GPU setup |
| Firecracker cold, virtio-blk erofs | 46.5 / 49.7 | 56-58 | 1 vCPU, 128 MiB, tiny 6.12 kernel |
| Firecracker cold, virtio-pmem DAX | 50.0 / 49.4 | 56-58 | |
| Firecracker restore, to VMM exit | 41.3 / 40.1 | 45 | |
| **Firecracker restore, to exit status at host** | **11.2 / 11.3** | 13.4-13.9 | excludes ~29 ms teardown |
| CHV `true` | 39.8 / 36.4 | 39-42 | PVH vmlinux, 256 MiB, initramfs |
| CHV + virtiofs | 85.8 / 84.1 | 96-97 | memfd RAM |
| CHV, no core scheduling | 44.3 / 38.6 | 46-48 | |
| CHV + virtiofs, no core scheduling | 68.1 / 70.2 | 80-82 | |
| CHV, no seccomp | 35.3 / 38.2 | 40-47 | |
| CHV, shared memory | 50.8 / 50.5 | 57-69 | |
| CHV + virtiofs, huge-tmpfs RAM, no core scheduling | 46.5 / 52.7 | 53-60 | inside `unshare -Urm` |
| QEMU microvm (tiny build, qboot, no ACPI) | 43.2 / 42.8 | 48 | |
| QEMU microvm + virtiofs | 76.9 / 76.0 | 86-88 | memfd RAM |
| QEMU microvm + virtiofs, huge-tmpfs RAM | 58.5 / 67.6 | 65-76 | |
| QEMU microvm, qboot + ACPI | 48.8 / 50.2 | 53-56 | |
| QEMU microvm, SeaBIOS | 63.2 / 63.2 | 68-72 | |
| QEMU stock nixpkgs, default microvm | 93.9 / 94.9 | 100-101 | binary loads 170 shared libraries |
| QEMU stock nixpkgs, fast flags | 72.9 / 76.7 | 78-83 | |
| virtiofsd start until its socket exists | 0.8 | 0.9 | both sandbox modes |
| **Unikraft helloworld, Firecracker** | **27.9 / 29.9** | 33-34 | with a kvmclock TSC patch |
| Unikraft helloworld prebuilt, Firecracker | 129.8 / 129.3 | 134-136 | spends ~100 ms on PIT TSC calibration |
| **Unikraft elfloader, static `true`, Firecracker** | **31.0 / 31.5** | 35-36 | |
| Unikraft elfloader, QEMU microvm | 68.9 / 72.3 | 76-77 | |
| Unikraft elfloader + 9p, QEMU microvm | 68.5 / 71.4 | 75-77 | |

The timing methods differ between rows:
- flong and libkrun: bash EPOCHREALTIME. This includes ~1 ms of fork+exec.
- CHV, QEMU and Unikraft: a C helper with CLOCK_MONOTONIC.
- Firecracker: `date +%s%N`. The "status" row uses the launcher's own timer.

### 2.2 Phase and component measurements (MEASURED in the spikes, some under load)

| Item | Value | Spike |
|---|---|---|
| KVM `close(vm_fd)`, empty VM that ran one HLT | 17-28 ms wall, 0.10-0.17 ms CPU, blocked in `rcu_barrier` | firecracker, unikraft, chv-qemu |
| The same close, with a second process holding the VM fd | 0.001 ms | unikraft |
| Process exit with a CLONE_VM helper that keeps the mm alive | ~2.5 ms (was ~21 ms) | chv-qemu |
| Firecracker start to first KVM_RUN | ~6 ms | firecracker |
| libkrun execve to first KVM_RUN | 7.6 ms | libkrun |
| Guest kernel to /init, untrimmed Firecracker CI config, 6.18 | ~43 ms | vmm-landscape |
| Guest kernel to /init, libkrunfw 6.12 | 38-45 ms | libkrun |
| Guest kernel to /init, trimmed 6.18, CHV | ~5.7 ms | chv-qemu |
| Guest kernel to /init, trimmed 6.18, QEMU with acpi=off | ~4.1 ms | chv-qemu |
| Guest kernel to /init, stock NixOS kernel on CHV | ~219 ms | chv-qemu |
| Firecracker, trimmed kernel: VMM start to entrypoint | 12-13 ms | firecracker |
| Initcall trim (ged, virtio-rng, virtio-console, acpi_pm, legacy ptys) | 86 ms → 15 ms | chv-qemu |
| bzImage (gzip) instead of a PVH vmlinux | +65 ms on QEMU, +76 ms on CHV | vmm-landscape |
| OVMF instead of SeaBIOS on q35 | +258 ms | vmm-landscape |
| Serial console on | about +40 ms | firecracker |
| i8042 driver left in the guest | about +780 ms | firecracker |
| CHV per-vCPU core-scheduling cookie | 9-15 ms; 0.2 ms with `core_scheduling=off` or with a long-lived cookie-holder process | chv-qemu |
| Guest RAM for vhost-user: memfd vs huge tmpfs | CHV+virtiofs 70-71 ms vs 45-48 ms | chv-qemu |
| Exec time only: stock QEMU (170 libs) / tiny QEMU (10 libs) / CHV | 42-45 / 3.4 / 0.9 ms | chv-qemu |
| Seccomp filter cost: Firecracker / CHV | ~6 ms / ~1 ms | vmm-landscape |
| `KVM_CREATE_PIT2` / `KVM_CREATE_VCPU` | 2.8 ms / 2.1 ms | vmm-landscape |
| Firecracker 1.15.1 restore, new process, to first guest I/O tick | 8.5-10.1 ms, 256 MiB | vmm-landscape |
| Firecracker 1.18 restore, spawn to first guest output | 36-44 ms, same for 256 MiB and 2 GiB | fs-snap-net |
| CHV restore in `copy` mode | 72-313 ms to API ready; RSS 269 MB | fs-snap-net |
| Firecracker clone RSS after restore | 36-47 MB | fs-snap-net |
| libkrun maximum RSS for `true` | 57 MB | libkrun |
| libkrun vCPU scaling (noisy) | 1=154, 2=180, 4=299, 8=350, 16=621 ms | libkrun |
| Rootless TAP in `unshare -rn`, guest to netns, 512 MiB | 0.27 s (~1.9 GiB/s) | fs-snap-net |
| passt over vhost-user, guest to host, 512 MiB | 1.23-1.66 s (~310-420 MiB/s) | fs-snap-net |
| `pasta --config-net -- true` | ~56 ms (load ~30) | fs-snap-net |
| cgroup MemoryMax=400M, 1 GiB guest touches 600 MB | the kernel OOM-kills the VMM | fs-snap-net |
| Free page reporting after the guest frees 600 MB | host RSS 724 → 464 MB in ~2 s | fs-snap-net |

### 2.3 Filesystem benchmark (MEASURED: CHV 53.1, 4 vCPU, 3 GiB, load ~4; times in seconds)

The tree has 22,617 files and 214 MB.

| Op | host | virtiofs default | virtiofs cache=never | guest tmpfs | erofs blk | erofs pmem DAX |
|---|---|---|---|---|---|---|
| find, cold | – | 0.34 | 4.20 | 0.04 | 0.07 | 0.07 |
| read all files | – | 1.59 | 10.75 | 0.67 | 0.91 | 0.73 |
| cp -a tree | 0.30 | 4.18 | 33.48 | 0.24 | 0.35* | 0.41* |
| rm -rf tree | 0.11 | 0.78 | 8.50 | 0.08 | – | – |
| 2000 small creates | 0.033 | 0.15 | 0.40 | 0.01 | – | – |

\* For the erofs columns, the copy goes to guest tmpfs.
- Under load ~30, the virtiofs default `cp -a` took 49.85 s (MEASURED).
- libkrun's in-process virtiofs read 2000 small files in 0.39-0.50 s. The host took 0.022 s (MEASURED).
- DAX page-cache sharing (MEASURED): guest `Cached` rose by 6 MB with DAX and by 255 MB without it. Two VMs on one image showed `Shared_Clean` 258 MB and `Pss_File` 128 MB each.

### 2.4 Key CLAIMED numbers

| Claim | Value | Source |
|---|---|---|
| Firecracker spec | ≤125 ms to guest init; VMM ready in ~12 ms; ≤5 MiB overhead | https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md |
| learningMicroVMs, Core Ultra 9 285 | Firecracker cold 17-21 ms, CH 22-28 ms; Firecracker restore 7.7 ms; resume of a paused VM 1.3 ms | https://github.com/danthegoodman1/learningMicroVMs/blob/main/fast-start/REPORT.md |
| Same source | hugepages −20 ms; kernel trim −16 to −21 ms; console off −71 to −107 ms | same |
| Firecracker CHANGELOG | Intel hosts on 6.18 pay one ~25 ms wait at vCPU creation | https://raw.githubusercontent.com/firecracker-microvm/firecracker/main/CHANGELOG.md |
| Unikraft, EuroSys'21 | guest boot <1 ms; total ~3 ms on Firecracker or Solo5, ~10 ms on QEMU microvm | https://arxiv.org/abs/2104.12721 |
| Lupine (specialized Linux 4.0) | 23 ms boot on Firecracker; 18 ms without KML | https://people.cs.vt.edu/djwillia/papers/eurosys20-lupine.pdf |
| Hyperlight | 1-2 ms per micro-VM; no guest OS | https://opensource.microsoft.com/blog/2024/11/07/introducing-hyperlight-virtual-machine-based-security-for-functions-at-scale/ |
| flong docs | 9.2-9.8 ms, 18.5-19.3 ms with network (24 cores); Docker rootless 120-124 ms | flong DESIGN.md:1731-1765 |
| virtiofs DAX, fio | randread 84.5 → 627 MB/s with DAX | https://github.com/rhvgoyal/virtiofs-tests/tree/master/performance-results/feb-23-2021 |

### 2.5 Where flong spends its own time (MEASURED per stage at host load ~60, so absolute values are about 5x too high)

| Stage | Time |
|---|---|
| User-namespace mapping (newuidmap, newgidmap) | 16.3 ms |
| bwrap builds the root | 10.0 ms |
| pasta | 33.5 ms |
| tini + `true` + exit | 8.2 ms |
| mounts | 4.1 ms |

A VM backend may remove the first two stages. pasta stays if the backend keeps it.

---

## 3. Building blocks and options

### 3.1 KVM access
- `/dev/kvm` is rw for group kvm, and dan is in that group. Nested KVM is on (`kvm_intel nested=Y`) (MEASURED).
- `/dev/vhost-net` and `/dev/vhost-vsock` are `root:kvm 0666`. `/dev/net/tun` is 0666 (MEASURED).
- `/dev/userfaultfd` is `root:root 0600`, and `vm.unprivileged_userfaultfd=0` (MEASURED). So lazy restore through uffd is not rootless here.
- Huge pages are off: `nr_hugepages=0`, THP is `madvise`, `shmem_enabled=never` (MEASURED). A tmpfs with `huge=always`, mounted inside a user namespace, works without root (MEASURED).
- The host CPU has CET, and KVM 6.18 exposes CET to guests. This broke Firecracker 1.15.1 restore (MEASURED; see 3.12).

### 3.2 VMM

| Option | Cold `true` (MEASURED) | Shared FS | Snapshot | Notes |
|---|---|---|---|---|
| Firecracker 1.15.1 (nixpkgs; upstream is at 1.18.0) | 46-50 ms | none (no virtiofs, no 9p) | yes; the File backend is rootless | virtio-mmio; pmem, vsock, TAP network; always exits 0 |
| Cloud Hypervisor 53.1 (upstream is at 55.0) | 36-40 ms | virtiofs over vhost-user with an external virtiofsd; no DAX | yes, but restore fails when virtiofs is attached | ACPI and PCI always on (~4 ms, CLAIMED); Landlock; it reboots in a loop, so the guest must power off through ACPI |
| QEMU 10.2.4 microvm, tiny build | 43 ms | built-in 9p; virtiofs over vhost-user; no DAX | savevm | the stock nixpkgs build takes ~43 ms just to exec |
| libkrun 1.17.4 (a library; upstream is at 1.19.8; `main` is 2.0) | 59-62 ms | in-process virtiofs server | none found | TSI networking; the kernel is inside libkrunfw; it takes over the calling process |
| crosvm | 138 ms (vmm-landscape, loaded host) | built-in virtiofs and 9p, with DAX | has snapshot commands | its minijail sandbox fails rootless |
| Dragonball (inside the Kata runtime-rs) | not measured | – | – | not standalone; the standalone repo is archived |
| Custom Zig VMM | not built | to be decided | to be decided | references: zvm (5.4k LOC), zvisor (2.3k LOC), the rust-vmm crates |

### 3.3 Firmware and boot
- Direct PVH boot of a vmlinux with no firmware is the fastest path. Firecracker, CHV and libkrun use it (MEASURED).
- A bzImage costs +65-76 ms (MEASURED). Use an uncompressed vmlinux.
- QEMU microvm firmware:
  - qboot vs SeaBIOS: ~4 ms apart in vmm-landscape, and ~15-20 ms apart in chv-qemu with `x-option-roms=off`.
  - The default microvm firmware in QEMU 10.2.4 is SeaBIOS, not qboot (MEASURED).
- OVMF costs +258 ms (MEASURED). That rules it out.
- How each VMM exits (MEASURED):
  - Firecracker exits on `reboot=k` (i8042 reset).
  - QEMU exits on `reboot=t` with `-no-reboot`.
  - CHV needs an ACPI poweroff.

### 3.4 Guest kernel: Linux vs unikernel
- **Linux, with a dedicated config.** Required to run any closure.
  - A trimmed 6.18 kernel reaches /init in 4-6 ms (MEASURED).
  - The untrimmed CI config takes ~43 ms. The stock NixOS kernel takes ~219 ms, and in it virtiofs is a module (MEASURED).
  - A kernel build takes about 1 min (MEASURED).
  - flong must pin and ship this kernel.
- **libkrunfw.**
  - A fixed 6.12.76 kernel inside a 21 MB .so, mapped straight into guest memory.
  - It reaches /init in 38-45 ms (MEASURED).
  - It is patched for TSI. flong cannot change the config unless it rebuilds libkrunfw.
- **Unikraft 0.21 + app-elfloader.**
  - Runs PIE Linux ELFs.
  - No fork: clone without CLONE_VM returns `-ENOTSUP` (SOURCE). bash and every Nix wrapper script fork. A `cargo build` made 8 fork-style clones (MEASURED with strace).
  - Needs a local TSC patch and gcc13 (MEASURED).
  - Fork support is in PR #1986, which is still open (SOURCE).
- **OSv and Nanos.** No fork. Nanos shares host files over 9p only. OSv's virtiofs was read-only in 2020 (CLAIMED).
- **Hermit, MirageOS, Hyperlight.** They have no Linux ABI, or no OS at all. They cannot run NixOS closures.
- **Lupine and UKL.** Specialized Linux kernels that keep fork. Lupine shows that the speed comes from specialization, not from KML (CLAIMED).

### 3.5 Rootfs (the NixOS closure)
- **An erofs image** on virtio-blk or virtio-pmem.
  - `mkfs.erofs` runs rootless: 0.24 s for a 69 MB closure, 1.85 s for 214 MB (MEASURED).
  - File owners go into the image, so flong's cache key may not need its subuid `<map>` part.
- **virtio-pmem + erofs + DAX.**
  - Near tmpfs speed, and VMs share the host page cache (MEASURED).
  - The Firecracker docs warn that shared pages can be a side channel (CLAIMED).
  - The image must be a multiple of 2 MiB (MEASURED).
- **A virtiofs share** of a prepared directory or of `/nix/store`. Simple, but metadata operations are slow (MEASURED). It exposes the whole store unless the share is narrowed.
- **A libkrun root directory** built by a bwrap overlay. Tested, and it works (MEASURED).
- Prior art (CLAIMED): the NixOS test driver option `useNixStoreImage` builds an erofs image from closureInfo. microvm.nix defaults its store disk to erofs.

### 3.6 Workspace filesystem
- **virtiofs with an external virtiofsd.**
  - Rootless with `--sandbox=namespace` (MEASURED). `chroot` mode needs root.
  - Without CAP_DAC_READ_SEARCH, it holds one O_PATH fd per inode the guest knows (MEASURED, `--help`).
  - It starts in 0.8 ms (MEASURED).
  - It needs shared guest RAM (a memfd or a file).
- **libkrun's in-process virtiofs.**
  - About 0 ms of extra cost (MEASURED).
  - It gives no escape protection, so the host must confine the mounts (CLAIMED, libkrun README).
  - It follows bwrap's mount namespace (MEASURED).
- **virtio-9p.** QEMU and crosvm only. Slower than virtiofs: 50.5 vs 84.5 MB/s randread (CLAIMED).
- **A block image of the workspace.** Works on Firecracker and adds 0-3 ms (MEASURED). It is not shared live: flong must copy files in and out.
- **A FUSE or 9P proxy over vsock, or NFS over TAP.** Described, not tested.
- **virtiofs DAX:** neither upstream QEMU nor CHV has it (CLAIMED). The guest kernel has `FUSE_DAX=y` (MEASURED).
- virtiofsd `--translate-uid/gid` maps uids without a user namespace (MEASURED, `--help`).
- With virtiofs mounted, guest `poweroff -f` took ~2.4 s longer than sysrq-o (MEASURED). Do not rely on a clean guest unmount at teardown.

### 3.7 Writable layer
- Guest overlayfs with the upper layer on guest tmpfs. It is discarded with the VM. It adds 1-3 ms (MEASURED, Firecracker init).
- With libkrun, bwrap `--tmp-overlay` puts the upper layer on a host tmpfs inside flong's cgroup (MEASURED).
- How much the guest can write then depends on guest RAM, not on the host `memory.max` of a tmpfs.

### 3.8 Init (PID 1 in the guest)
- flong's init (src/init.zig) is already static, with no libc and no allocator. It is a natural guest /init.
- New duties for it:
  - mount proc, sys, dev, virtiofs and the overlay;
  - configure the network;
  - read the config blob;
  - report the exit status.
- libkrun's `init.krun` does not mount extra virtiofs tags, and it does not overlay an erofs root (MEASURED). A helper or a replacement init is needed.
- The spikes used a 21 KB static musl init (Firecracker) and a static C init with busybox (CHV, QEMU).

### 3.9 Control channel (argv, env, stdio, signals, exit code)
- **Exit code.**
  - Firecracker always exits 0, even when the guest panics with `panic=-1` (MEASURED).
  - QEMU with isa-debug-exit always exits 83 (MEASURED).
  - So the guest must send the status over vsock or serial.
- **vsock** through the in-kernel vhost-vsock, which is rootless here. After a Firecracker restore, a guest-initiated connect-back is race-free. A host-initiated connect can be reset by the guest transport (MEASURED).
- **Kernel cmdline** for argv (libkrun does this). A literal `--` cuts off the rest, and embedded quotes break parsing (MEASURED). The maximum is 64 KiB on x86 (CLAIMED). Use a config blob instead.
- **Serial or hvc0** merges stdout and stderr and loses EOF. A backend that behaves like today's needs three streams, stdin EOF, window size, signals and the exit status (from the flong map).

### 3.10 Network
- **A TAP device in a user netns.** The VMM creates tap0 inside `unshare -rn`.
  - The fastest option: ~1.9 GiB/s (MEASURED).
  - flong's nftables postStart hooks can run in that netns.
  - Egress still needs pasta or something similar.
- **passt over vhost-user.**
  - Rootless, and port forwards work. ~310-420 MiB/s with busybox nc (MEASURED).
  - There is no host netns for postStart.
- **libkrun TSI.** Guest sockets become sockets of the VMM process. A guest with only `lo` reached a host 127.0.0.1 server (MEASURED). The firewall is the VMM's netns.
- The guest needs a static IP or a working DHCP client. udhcpc failed without AF_PACKET (MEASURED).
- vhost-net with TAP was not tested.

### 3.11 Resource limits
- Guest RAM is charged to the VMM's cgroup. When the limit is hit, the OOM killer kills the VMM (MEASURED).
- Free page reporting gives freed guest memory back to the host (MEASURED). CHV and Firecracker also have virtio-mem (CLAIMED).
- CPU: a vCPU count, plus `cpu.max` on the vCPU threads in a threaded child cgroup. E2B does this (CLAIMED).
- vCPU count and boot time (MEASURED):
  - On libkrun, each extra vCPU makes boot slower.
  - On Firecracker, 2 vCPUs gave no gain.
  - QEMU `-smp 4` booted faster than `-smp 1`. Nobody explained why.

### 3.12 Snapshot and pool
- **Firecracker File backend (MAP_PRIVATE).** Rootless and lazy. RSS is 36-47 MB per clone (MEASURED).
- **Firecracker 1.15.1 on this host.**
  - Restore crashed the guest in XRSTORS, because Firecracker 1.15.1 does not save IA32_XSS or the CET MSRs.
  - The guest cmdline `noxsaves` works around it (MEASURED).
  - Firecracker 1.18.0 restores cleanly without the workaround (MEASURED).
- **The spikes disagree on restore latency.**
  - 8.5-10.1 ms to the first guest tick (Firecracker 1.15.1).
  - 11.2 ms to the host status (Firecracker 1.15.1 with `noxsaves`).
  - 36-44 ms to the first guest output (Firecracker 1.18). This includes a ~27 ms load call. The CHANGELOG claims a 25 ms wait at vCPU creation on Intel hosts with 6.18.
  - The cause of the gap is an open question.
- **Clone uniqueness.**
  - Firecracker 1.18 exposes VMGenID, and two clones gave different urandom bytes (MEASURED).
  - boot_id stays the same across clones (CLAIMED).
- **virtiofs does not survive a restore.**
  - On CHV 53.1, restore fails at the vhost-user SET_FEATURES message (MEASURED). Firecracker has no virtiofs.
  - One option: snapshot without the workspace, then attach it after the restore (not tested).
- **CHV restore modes.**
  - `copy` reads all of guest memory (RSS 269 MB, MEASURED).
  - `ondemand` needs uffd, so it is not rootless here.
  - `copyonwrite` needs a CHV newer than 53.1 (CLAIMED).
- **A pool of paused VMs.** Resume takes 1.3 ms (CLAIMED, learningMicroVMs). This conflicts with "no daemon", unless the pool lives in a user systemd unit.
- **Teardown deferral.** Report the status first, then let a reaper hold the VM fd. This removes ~20-30 ms from the time the user sees. Each part was measured, but not the whole path with a real VMM. Possible v2 item: see decision 2.

---

## 4. How flong concepts map to a VM backend

Main point: count the guest kernel as untrusted. Any rule that the guest enforces is defence in depth only. The real boundary is on the host: the VMM process, its seccomp, virtiofsd, passt or pasta, and the cgroup.

| flong concept | Today | Under a VM backend | What changes |
|---|---|---|---|
| Prologue (`assemble.run`); workspace, approve, binds, guard and exec hooks | on the host, before launch | the same, before the VMM exists | nothing |
| `spec.Spec` | plain value between the prologue and the launch | the main seam: add a backend tag, or a `runVm` beside `run` | – |
| Rootfs cache (`prepare.zig`, `cache.nix`) | activate into a subuid-owned directory | an erofs image per key, a virtiofs share of the directory, or activate at boot | the key may drop `<map>`; a guest kernel becomes a new artefact |
| /nix/store | read-only bind of the whole host store | a virtiofs share, or an image of the closure only | an image closes the "every container can read every store path" gap |
| Overlay | bwrap `--tmp-overlay` on a host tmpfs in the cgroup | guest overlayfs on guest tmpfs, or a host bwrap overlay (libkrun) | write capacity = guest RAM |
| Binds, workspace | mount helper with a symlink-safe walker | virtiofs shares; virtiofsd enforces read-only | escape defence moves to virtiofsd's share root |
| masks inside a share | host mount masks | advisory only; need virtiofsd deny rules or a refusal | yes |
| allowedDevices (/dev/snd, /dev/kvm) | bound into the container | a virtio device, vfio or nested KVM; probably refused | yes |
| seccompPolicy and the tier filters | host kernel enforces them through bwrap | guest init loads them; the host boundary is seccomp on the VMM and virtiofsd | yes: from host boundary to guest hardening |
| User mapping U1/U2 | newuidmap, 65536 subuids, nested U2 | the guest has its own uids; a single-uid host userns may stay for the netns and virtiofsd | yes; removes the largest stage we measured |
| VMM as a subordinate uid | – | possible, because /dev/kvm and the vhost devices are 0666; gives PLAN.md item 1 as a side effect | new option |
| postStart | nsenter into U1 and the netns; rules go in before egress | keep a host netns that holds the VMM's TAP; `$leader` = the VMM pid | kept with TAP; lost with passt or TSI unless moved |
| postStop, records, sweeper | host | the same | nothing |
| Network, ports, DNS | pasta into the container netns | TAP + pasta in a host netns, passt over vhost-user, or TSI; resolv.conf goes in the config blob | depends on the option |
| tty, stdio | host pty relay or fd passthrough | a vsock stdio protocol; the host relay, watchdog, escape and marks stay | transport only |
| Signals | pidfd_send_signal to the leader; tini -g | over the control channel to guest init; launcher death kills the VMM | transport only |
| Exit code | bwrap = tini = entrypoint; 125 = never ran | guest init reports it over vsock before poweroff; the VMM exit code is not reliable | the host meanings of 125, 1, 2 and 128+n stay |
| Gate (ready and gate pipes) | init waits for the gate byte | a vsock message, or start the VM only after all host policy is in place | the fail-closed property must stay |
| Cgroups | holder, session, and sandbox/hooks/pasta leaves | the same layout; the sandbox leaf holds the VMM and virtiofsd | see the limits below |
| /proc, /sys, cgroup view | from the host; read-only cgroup2 | the guest's own; `nproc` sees vCPUs | yes |
| Layers | merge limits and ports | the same; new VM fields (vcpus, memory, kernel) need a scope | new fields |
| nestedSandbox | nested userns on the host | surface inside the guest only | much lower risk |
| Compiled-in paths (`-Dbwrap` etc.) | build.zig LaunchPaths | add `-Dvmm`, `-Dvirtiofsd`, `-Dkernel` | – |
| Bench (`tests/bench.nix`) | NixOS VM, 4 cores | needs nested KVM (it is on here); also run on the bare host | – |

New meaning of the cgroup limits:
- MemoryMax becomes guest RAM plus VMM overhead.
- CPUQuota becomes a vCPU count plus `cpu.max`.
- TasksMax applies inside the guest only.
- oomGroup kills the VMM.

**Reused as they are:** assemble, prologue, record.zig, cgroup.zig, proc.zig, sig.zig, fd.zig, msg.trace, tty.zig, hook.zig, decl and check.

**Replaced:** ns.create U2, bwrap.spawn, spec.bwrapArgv, childpid, mount.zig, the gate pipes, `tty.wait(bw, leader)`, `--add-seccomp-fd`.

---

## 5. Option families

### 5.1 libkrun embedded
- **Shape:**
  - flong forks a small helper that links libkrun and calls `krun_start_enter`.
  - The helper runs inside flong's existing bwrap, userns, netns and cgroup.
  - bwrap builds the overlay root and binds the workspace. libkrun serves all of it through one virtiofs device. This works (MEASURED).
- **For:**
  - The smallest change to flong. One process, no virtiofsd.
  - The workspace costs about 0 ms.
  - Zig links it with @cImport (MEASURED).
  - With TSI, flong's netns, ports and firewall apply to guest traffic.
- **Against:**
  - 59-62 ms cold, and 77-79 ms in the flong-shaped test (MEASURED).
  - The guest kernel (~40 ms) is fixed inside libkrunfw.
  - No snapshot support.
  - The VMM and the guest share one security context, so bwrap must stay (CLAIMED).
  - The nixpkgs build has no BLK and no NET.
  - argv on the kernel cmdline breaks on some inputs.
  - libkrun 2.0 breaks the API.
  - It keeps the bwrap and U1 costs.

### 5.2 External VMM process (Firecracker or Cloud Hypervisor)
- **Firecracker:**
  - The fastest snapshot path: 11 ms to the status (MEASURED). Built-in seccomp.
  - No shared filesystem. The workspace needs a block image, a vsock file proxy that flong writes, or NFS.
  - The exit status needs vsock.
  - On this CET host it needs Firecracker 1.17/1.18 or later, or `noxsaves`.
- **Cloud Hypervisor:**
  - The fastest cold boot of the Linux VMMs: 36-40 ms (MEASURED).
  - virtiofs through virtiofsd costs 47-53 ms in total with huge-tmpfs RAM and no core scheduling (MEASURED).
  - Restore fails when virtiofs is attached.
  - The core-scheduling cookie costs 9-15 ms, unless it is turned off or a long-lived process holds a cookie.
- **QEMU microvm (tiny build):**
  - 43 ms, but only with a custom minimal build.
  - Has 9p and virtiofs.
  - A large code base and attack surface.
- **What they share:**
  - flong spawns the VMM, an optional virtiofsd and a network helper into the session cgroup.
  - Teardown costs ~20-30 ms unless it is deferred. An external VMM cannot easily hand its VM fd to a reaper.

### 5.3 Custom Zig VMM inside flong
- **Shape:** flong itself, or a forked child, does all of these:
  - the KVM ioctls and PVH boot;
  - virtio-mmio, vhost-vsock, vhost-net and virtio-pmem/blk;
  - a virtiofs frontend or server.
- **For:**
  - It controls every millisecond: no PIT, no PCI, and no seccomp compile cost.
  - It can defer teardown by handing off the fd, report the exit status in-process, and use its own snapshot format.
  - It matches flong's static, allocator-free style.
  - About 5-8k LOC and a 200-600 KB static binary (ESTIMATE).
  - VMM setup could be at or below Firecracker's ~6-10 ms (ESTIMATE).
- **Against:**
  - A lot of new security-critical code.
  - The workspace filesystem is the hard part. Either a vhost-user frontend to virtiofsd (~1-1.5k LOC, ESTIMATE) or an in-process FUSE server (+5-10k LOC, ESTIMATE).
  - Snapshot state for CET, XSS and the MSRs is easy to get wrong. Firecracker got it wrong (MEASURED).
  - Long-term upkeep as KVM changes.
- **References:** the rust-vmm crates; zvm (5.4k LOC), zvisor (2.3k LOC) and gokvm (8.5k LOC), all counted with `wc` (MEASURED).

### 5.4 Unikernel guest
- **For:**
  - The fastest cold boot we measured: 28-31 ms, most of it KVM teardown.
  - Tiny images: 250 KB-1.6 MB (MEASURED).
- **Against:**
  - No fork, so no bash and no Nix wrappers. Partial syscall coverage.
  - The workspace works only over 9p on QEMU (68-72 ms), and it crashes after a write (MEASURED).
  - Needs local patches and gcc13.
  - The exit status is lost.
- **Fit:** only a special "one static binary" mode. Watch Unikraft PR #1986.

### 5.5 Snapshot-first (combines with 5.2 or 5.3)
- Build a per-container snapshot at prepare time. Restore it for each run.
- This is the only path we measured near flong's current speed (11 ms).
- It needs:
  - a way to attach the workspace after the restore;
  - a guest reseed (VMGenID);
  - a unique boot_id per clone;
  - a snapshot cache keyed on CPU, kernel and VMM version.

### 5.6 Strongest-looking options (not a decision)
- **Fastest to a working prototype:** 5.1 libkrun. It reuses bwrap and needs no filesystem or network work.
- **Best speed potential with a live workspace:** 5.3, a custom Zig VMM with:
  - a trimmed Linux guest and an erofs-on-pmem root;
  - a virtiofs workspace and a vsock control channel;
  - deferred teardown, maybe with 5.5 snapshots.
- **Best speed with existing VMMs:** 5.2 Firecracker with snapshots, if the workspace can use something other than virtiofs. Use CHV if a live virtiofs workspace matters more than snapshots.

---

## 6. Open questions and next spikes

**Open questions**
1. Why does restore take 8.5-11 ms in two spikes and 36-44 ms in a third (Firecracker 1.18)? Does the 25 ms SRCU wait at vCPU creation depend on the version or the code path?
2. Can we hide the ~20 ms `rcu_barrier` teardown end to end with a real VMM (fd hand-off to a reaper, or a CLONE_VM helper)? Does it slow down back-to-back launches? (Possible v2 item: see decision 2.)
3. Is a live virtiofs workspace a hard requirement? Or can some declarations use a block image with copy-back?
4. Is virtiofs metadata speed good enough for real workloads (cargo, git, npm)? How bad does it get under flong's normal host load?
5. Is a shared erofs page cache across VMs (pmem DAX) an acceptable side channel for a public Nix closure?
6. Which network model keeps the postStart "rules before egress" property: TAP in a host netns, or TSI in the VMM's netns? passt over vhost-user loses the host netns.
7. Should U1 (newuidmap) stay at all? Can the VMM run as a subordinate uid, with only virtiofsd as dan?
8. Is a long-lived user process acceptable (core-sched cookie holder, paused-VM pool, teardown reaper), given flong's "no daemon" rule?
9. How should flong present seccompPolicy to users once it is guest hardening and not a host boundary?
10. Who builds and pins the guest kernel: a flong package, or the container closure?
11. Can a per-user ACL give access to uffd without a change to system config?

**Next spikes**
1. Teardown deferral with Firecracker or CHV: the launcher reports the status, and a reaper holds the VM fd. Measure the time the user sees. (Possible v2 item: see decision 2.)
2. Firecracker 1.18 restore of a trimmed guest, with the status over vsock, with and without `noxsaves`. Explain the 11 ms vs 40 ms gap.
3. A minimal Zig KVM loop: PVH boot of the trimmed kernel, console off, triple-fault exit and fd hand-off. Measure VMM setup and the total.
4. Real workloads on each workspace option: `cargo build`, `git status` on a large repo, `npm install`. Include host load.
5. A full flong-shaped CHV run: huge-tmpfs RAM, virtiofs, an erofs pmem root, TAP in a userns netns, and nft rules from postStart.
6. libkrun with a trimmed libkrunfw kernel config, to see how far its 40 ms guest time drops.
7. Attach the workspace after a restore: virtio-blk or pmem hotplug on Firecracker 1.16+, or virtiofs hotplug on CHV.
8. Add `backend=vm` rows to `tests/bench.nix` under nested KVM. Also run them on the bare host.
9. A vsock stdio protocol prototype with flong's tty relay: three streams, EOF, window size, signals and the status.
10. Retest bash on Unikraft once PR #1986 (fork) builds.

---

## Round 2 (2026-12-12)

All numbers in this section are MEASURED on this machine unless a label says otherwise. Each start bench ran 2 full passes (20 runs, 2 warm-ups). Noisy rows got a 3rd pass. The 1-minute load was 0.85-1.83 at the start of each bench. The 5-minute load was still 3-7. The raw outputs are in [`spikes/round2-runs/`](spikes/round2-runs/) (`zigkvm-*.out`, `libkrun-trim-*.out`, `remeasure-*.out`, `workload-*.out`).

### R2.1 Summary

1. The start-time floor is now **below flong**. A minimal Zig KVM VMM gets the guest exit status to the host in 7.3-8.8 ms. flong takes 8.3-8.4 ms. Unikraft elfloader takes 7.5-7.9 ms.
2. Most of the round 1 boot times were KVM teardown after the status. On the status number, CHV takes 14-18 ms, a Firecracker restore 12.6-13.9 ms, and QEMU and a Firecracker cold boot 22-24 ms.
3. The exit number is still 20-35 ms after the status for every VMM except libkrun and a VMM with a CLONE_VM close helper. With the helper, zigkvm exit is 8.3-11 ms.
4. A live virtiofs workspace works for real builds, but it costs more than the VM. Builds take 1.4-1.6x the host time with `virtiofsd --writeback`. A cold `git status` on a 56k-file repo takes 16-18x, and no cache mode fixes that.
5. The share costs seconds, and the start costs milliseconds. For real work, the workspace transport matters more than the choice of VMM.
6. With the workspace copied into guest tmpfs, the VM runs at host speed. The penalty comes from the FUSE share.
7. libkrun with a trimmed libkrunfw kernel is competitive on exit but not on status. It takes 33-36 ms to status and exit in the flong shape (round 1: 77-79 ms). With FUSE DAX off it takes 32-34 ms.
8. libkrun's in-process virtiofs is the slowest live share without DAX (zig build 3.7x host). DAX makes builds fast but adds 4-6 ms of boot and a 4.7 s host-to-guest edit lag.
9. Every share has two correctness gaps: no inotify from the host and no flock across the boundary.

### R2.2 Start time (MEASURED; ms; each cell gives the range of the pass medians or p90s)

"status" is spawn to the moment the host knows the guest entrypoint's exit status. "exit" is spawn to the end of the VMM process (or of bwrap in bwrap rows). The guest workloads differ:
- zigkvm: static `true` from a 10 KB initramfs, 1 vCPU, 256 MiB.
- CHV, QEMU and Firecracker: busybox `true` from an initramfs or erofs.
- libkrun: `true` through `/init.krun` on a virtiofs root.
- Unikraft: static `true` in elfloader.

| Scenario | status median | status p90 | exit median | exit p90 | Notes |
|---|---|---|---|---|---|
| host fork+exec `true` | 1.1-1.2 | 1.2-1.3 | 1.1-1.2 | 1.2-1.3 | loop floor |
| **flong `true`, no network** | **8.3-8.4** | 8.7-8.8 | 8.3-8.4 | 8.7-8.8 | baseline |
| flong `true`, pasta network | 23.7-31.0 | 48.3-58.6 | 23.7-31.0 | 48.3-58.6 | noisy after 3 passes |
| **zigkvm, full irqchip + PIT** | **8.7-8.8** | 10.8-11.1 | 31.2-33.9 | 36.6-37.4 | status on I/O port 0xf4 |
| zigkvm, split irqchip | 7.6 | 10.1-10.2 | 26.4-27.4 | 31.4-33.5 | |
| zigkvm, no irqchip | 7.4 | 9.8-10.0 | 27.0-27.3 | 31.0-31.7 | jiffies do not advance |
| zigkvm, no-printk kernel | 7.3-7.4 | 9.7-9.8 | 25.9-27.8 | 31.3-31.6 | |
| zigkvm, 2 vCPU, split irqchip | 8.0-8.3 | 9.3-9.4 | 26.6-28.7 | 33.4-33.6 | |
| **zigkvm, defer-close helper** | 8.8-10.8 | 11.3-14.0 | **8.9-10.8** | 11.4-14.1 | CLONE_VM helper closes the VM |
| zigkvm, fastest (split + defer-close) | 8.2-10.9 | 11.6-16.1 | 8.3-11.0 | 11.7-16.1 | medians vary by pass |
| zigkvm, huge-tmpfs RAM | 9.3-9.8 | 12.4 | 30.5-32.3 | 35.6-36.4 | shared RAM for vhost-user |
| zigkvm, memfd RAM | 15.1-15.7 | 16.8-18.5 | 36.5-42.4 | 41.4-47.3 | shared RAM, +6-7 ms |
| zigkvm, status over vsock | 9.4-9.5 | 11.3-12.7 | 41.8-42.8 | 46.4-46.6 | vhost worker adds ~10 ms to exit |
| zigkvm, vsock + defer-close | 9.4-9.8 | 11.3-13.1 | 20.3-24.9 | 28.4-32.4 | helper does not own vhost fds |
| zigkvm, no MP table | 11.7-12.1 | 14.0-14.5 | 32.9-37.9 | 39.3-41.4 | +3-3.5 ms |
| zigkvm, 2 GiB RAM | 15.0-15.1 | 18.7-19.4 | 39.9-40.3 | 44.5-46.4 | +6.3 ms |
| zigkvm, anon RAM without THP | 14.0-14.3 | 16.1-16.7 | 34.8-39.4 | 38.2-43.4 | |
| Unikraft elfloader, Firecracker | 7.5-7.9 | 8.6-8.8 | 29.7-32.5 | 32.4-36.3 | no fork |
| Firecracker snapshot restore | 12.6-13.9 | 14.9-15.4 | 37.3-38.5 | 44.0-44.1 | round 1: 11.2 |
| CHV `true` | 14.1-15.3 | 18.9-21.9 | 37.4-39.4 | 42.4-47.4 | |
| CHV, no core scheduling | 14.2-18.1 | 16.0-22.8 | 35.3-41.0 | 40.5-47.7 | noisy |
| CHV, status over vsock | 16.6-19.2 | 21.8-34.4 | 38.0-44.4 | 45.4-57.5 | noisy |
| QEMU microvm (tiny) | 22.1-23.9 | 25.8-27.2 | 45.2-45.4 | 50.3-52.4 | |
| QEMU microvm, vsock | 22.6-24.3 | 25.3-28.2 | 64.5-66.7 | 70.3-74.3 | 2 of 20 runs failed once; cause not known |
| Firecracker cold, virtio-blk | 23.9-24.0 | 26.8-27.6 | 46.3-48.6 | 54.5-56.7 | |
| Firecracker cold, pmem | 22.4-23.1 | 28.2-30.4 | 49.2-50.4 | 55.1-55.3 | |
| **With a live workspace** | | | | | |
| libkrun stock, bwrap overlay + ws | 58.7-59.3 | 60.8-61.9 | 59.8-60.3 | 85.1-87.0 | round 1 shape, with fd fix |
| libkrun stock `true` | 56.6 | 59.7-60.3 | 58.3-59.0 | 79.7-82.8 | |
| libkrun trim `true`, no fd fix | 48.4-50.2 | 52.6-54.8 | 48.6-50.4 | 52.8-55.0 | fd-table stall |
| libkrun trim `true` | 32.7-33.1 | 34.3-35.4 | 32.9-33.4 | 34.6-35.7 | |
| libkrun trim + ws | 33.9 | 36.6-36.8 | 34.2-34.3 | 36.8-40.7 | |
| **libkrun trim, bwrap overlay + ws** | **35.9** | 38.1-39.6 | **36.3** | 38.4-40.0 | flong shape |
| libkrun trim no DAX `true` | 28.6 | 30.5-33.3 | 28.8-29.0 | 30.6-33.4 | |
| libkrun trim no DAX, bwrap overlay + ws | 31.8-33.5 | 34.3-40.8 | 32.3-33.9 | 34.8-41.3 | |
| libkrun trim no DAX, 128 MiB | 24.9-25.4 | 27.8-27.9 | 25.1-25.6 | 28.0-28.2 | |
| CHV + virtiofs, memfd RAM | 44.1-44.9 | 51.0-53.3 | 83.2-88.7 | 92.5-97.5 | |
| CHV + virtiofs, memfd, no core sched | 28.2-29.1 | 31.2-32.4 | 68.5-74.4 | 81.2-82.4 | |
| **CHV + virtiofs, huge-tmpfs RAM, no core sched** | **20.2-22.1** | 25.0-27.2 | 44.2-49.8 | 55.1-59.1 | includes virtiofsd start |
| same, status over vsock | 20.7-23.4 | 25.3-28.6 | 48.7-49.6 | 61.0-67.4 | |
| QEMU + virtiofs, memfd RAM | 33.1-33.3 | 36.0-36.8 | 70.7-73.4 | 78.4-79.3 | |
| QEMU + virtiofs, huge-tmpfs RAM | 25.0-25.1 | 28.6-30.3 | 64.8-66.7 | 72.1-74.6 | |
| same, status over vsock | 26.0-26.3 | 29.2-39.9 | 69.8-80.5 | 83.2-91.3 | |

Points:
- No row has zigkvm with a virtiofs device yet. The huge-tmpfs row shows the RAM cost that vhost-user needs (+0.6-1.1 ms). The cost of the virtiofs device, virtiofsd and the guest mount is not measured.
- virtiofs makes the gap from status to exit larger: 24-50 ms with vhost-user-fs, 20-25 ms without it.
- A signal device (serial marker or vsock) changes VMM exit by 2 ms or less (controls, 15 runs).

### R2.3 Live workspace (MEASURED; 5 runs, fresh 4-vCPU VM per run, in-guest wall time of the command only, VM boot not included)

Each cell is the ratio to `host` in the same load state: quiet / loaded. "Loaded" is `stress-ng -c 12` (load about 15.5). The host column gives seconds.

| Workload | host s (q / l) | bwrap | chv-tmpfs (not live) | chv-auto | chv-always-wb | chv-metadata | krun (no DAX) | krun-dax |
|---|---|---|---|---|---|---|---|---|
| zig build (flong copy) | 1.90 / 2.69 | 0.98 / 0.99 | 1.03 / 0.98 | 2.36 / 2.55 | **1.61 / 1.64** | 2.10 / 2.18 | 3.74 / 3.54 | **1.21 / 1.31** |
| git status, cold (56k files) | 0.155 / 0.200 | 0.99 / 1.44 | 0.84 / 1.01 | 15.7 / 17.7 | 16.3 / 20.0 | 16.3 / 20.9 | 18.1 / 27.5 | 18.4 / 23.6 |
| git status, warm | 0.156 / 0.188 | 0.99 / 1.31 | 0.81 / 0.79 | 14.0 / 18.2 | **6.2 / 7.6** | 6.3 / 8.1 | 16.5 / 21.4 | 16.6 / 21.8 |
| git log --stat -200 | 0.045 / 0.065 | 0.98 / 0.66 | 0.93 / 1.05 | 4.07 / 4.65 | 3.96 / 4.58 | 4.04 / 4.25 | 3.87 / 4.02 | **1.58 / 1.25** |
| cargo build (offline) | 4.61 / 6.22 | 0.98 / 0.97 | 1.35 / 1.42 | 1.89 / 1.94 | **1.44 / 1.41** | 2.00 / 2.05 | 2.41 / 2.93 | 1.51 / 1.53 |
| npm ci | 1.16 / 1.51 | 1.01 / 1.30 | 1.40 / 1.95 | 1.71 / 2.29 | 1.73 / 2.18 | 1.69 / 2.32 | 1.88 / 2.47 | 1.81 / 2.24 |
| rm -rf node_modules | 0.077 / 0.083 | 1.00 / 1.39 | 0.29 / 0.47 | 5.71 / 8.96 | 7.21 / 10.05 | 5.61 / 8.72 | 8.62 / 14.67 | 8.66 / 11.89 |

Points:
- chv-tmpfs runs at host speed for zig and git. Its cargo and npm gap matches `host4` (4 pinned P-cores: cargo 1.22x). So the gap comes from the vCPU count, not the VM.
- `--writeback` gives the best virtiofsd builds. `cache=always` or `metadata` halves warm `git status`.
- Worse settings: `cache=never` (cold git status 47.5x / 54.7x) and `--thread-pool-size=8` (slower in every workload).
- Host load makes the share worse than the host. The ratio grows by up to 55% for chv-auto, and up to 96% for krun git status. In absolute terms, a loaded chv-auto zig build takes 6.87 s against 1.90 s on a quiet host.
- CHV 53.1 and QEMU 10.2.4 have no DAX option. Only libkrun was tested with DAX.
- 9p on QEMU is blocked: zig build and git status hang with tasks in D state, in every cache mode and msize.

Correctness issues (MEASURED with `check-correctness.sh`):
- No transport passes host inotify events into the guest. File watchers do not work.
- No transport passes flock across the boundary. Only 9p passes fcntl locks.
- With `cache=always`, host edits do not show in the guest within 5 s. With krun-dax they show after about 4.7 s. With `cache=auto` and krun without DAX they show after 0.05 s.
- With `--writeback`, a guest write reaches the host only at close.
- A non-root guest user gets EINVAL on file create. `--translate-uid/gid squash-guest` fixes it. Then chown reports success but changes nothing.
- virtiofsd `--sandbox=namespace` lets guest root read dan's mode-000 files. libkrun and 9p return EACCES. This is a security issue.
- 9p truncates sub-second mtimes and remaps inode numbers, so git sees every file as changed.
- The libkrun guest clock lags: a new file's mtime is 64 ms after the guest's "now" (CHV: 3-6 ms).
- One CHV `cache=auto` run showed a flushed guest write that was not yet on the host. A rerun did not reproduce it.
- Good: a guest `git status` on virtiofs does not rewrite the host index.

Is it fast enough? For builds, yes, with `--writeback`: the share adds 1-3 s to a 2-5 s build. For metadata-heavy work on large trees, no: cold `git status` and `rm -rf` stay 6-18x slower. A hybrid layout looks necessary. Keep the source live on virtiofs. Put heavy outputs (`.zig-cache`, `target/`, `node_modules`) on guest-local storage.

### R2.4 Zig KVM floor (spike 3)

- **Code:** `zigkvm.zig` 594 lines and `vsock.zig` 163 lines, in Zig 0.15.2 (flong's Zig). No libc. 79 KB static binary.
- **Guest:** nixpkgs linux_6_18 (6.18.66) with tinyconfig plus a fragment. It is micro.config without PCI and ACPI, plus `X86_IOPL_IOPERM` and `MPPARSE`. PVH boot. The Nix build takes about 2-3 min.
- **Phases** (MEASURED in the spike, n=15, load 2-5):

| Phase | ms |
|---|---|
| fork+exec of the VMM | 0.16 |
| KVM_CREATE_VM, TSS, identity map | 0.11 |
| kernel + initramfs load (pread of 8.3 MB) | 1.75 |
| memslot, CPUID, vCPU | 0.23 |
| guest kernel to `/init` | 4.9 (guest printk 3.7-5.4) |
| init + `true` + status port write | 0.05 |
| KVM close (`rcu_barrier`) | 17-20 |

- **Levers found:**
  - Always write an MP table. Without it, `smp_scan_config()` remaps up to 64 KiB for every 16-byte step: +3-4 ms.
  - Register ioeventfd/irqfd after vCPU creation. The other order costs about 2.7 ms (cause not traced).
  - Set boot MSRs (fast strings, MTRR write-back).
  - Keep guest RAM small. 2 GiB adds about 6 ms.
  - Use huge-tmpfs RAM, not memfd, when RAM must be shared (+0.6-1.1 ms against +6-7 ms).
  - KVM_CREATE_PIT2 costs only 0.04 ms (round 1 said 2.8 ms).
- **Teardown:** the defer-close helper takes the KVM close off the exit path. vhost-vsock puts the exit back at 20-25 ms, because the vhost worker belongs to the VMM process. A reaper must also own the vhost fds.
- **What a real flong VMM still needs (ESTIMATE, about 3-4.5k lines in total; round 1 said 5-8k):**
  - a vhost-user virtio-fs frontend to virtiofsd, 600-900 lines (virtio-mmio exists);
  - a vsock control protocol and a guest agent for argv, env, stdio, signals and the status, 500-1000 lines;
  - vhost-net or passt, 300-500 lines;
  - an erofs root on virtio-pmem or virtio-blk, 200-400 lines;
  - an IOAPIC decision (split irqchip is fastest, but irqfd routing needs a userspace IOAPIC);
  - the PCI hole for guests with more than 3 GiB;
  - seccomp for the VMM and checks on all guest input;
  - the close helper (v2), which must own the VM fd and the vhost fds.

### R2.5 libkrun with a trimmed kernel (spike 6)

- **Build:** a `libkrunfw.overrideAttrs` (5.3.0) with tinyconfig plus a fragment. It keeps virtio-mmio, hvc, virtiofs, FUSE DAX, vsock, TSI, erofs, overlay, namespaces, cgroups and seccomp. It builds in 1.5 min. The .so drops from 21.3 MB to 10.2 MB. libkrun 1.17.4 loads it through `LD_LIBRARY_PATH`.
- **Result:** status falls from 56.6 to 32.7-33.1 ms for `true`. It is 35.9 ms in the flong shape (bwrap overlay root, workspace bind). Without FUSE DAX it is 28.6 ms and 31.8-33.5 ms. With 128 MiB RAM it is 25 ms. Guest time to `/init.krun`: stock 28.2 ms, trim 18.0 ms, no DAX 14.4 ms.
- **Exit is about equal to status:** the median gap is 0.2-0.5 ms. Some runs still pay 20-26 ms. We cannot explain why libkrun usually skips the `rcu_barrier` cost without a host kernel trace.
- **How libkrun reports the exit status:**
  1. `init.krun` in the guest calls ioctl 0x7602 on the virtiofs root.
  2. The in-process virtiofs server keeps the code in an atomic.
  3. The guest reboots. The VMM thread calls `libc::_exit(code)`.
  4. The host gets the code only as the VMM's exit status. libkrun calls `_exit` through the dynamic symbol. The launcher `krun-st` defines `_exit` and writes `S <code>` to a pipe first. This gives the status time with no libkrun patch.
- **Required launcher fixes:**
  - Grow the fd table before `krun_create_ctx` (`dup2(2, 255)`). Otherwise the virtiofs root open waits 12-25 ms in `synchronize_rcu`. This fix alone saves 15-17 ms.
  - Fix the stdio race. With a fast kernel, `init.krun` looks for the virtio-console ports before they exist. Without a fix, output was lost in 7 of 10 runs (trim) and 8 of 10 (no DAX). A guest helper (`krun-redir`) fixed it in 10 of 10 runs at no measured cost. A proper fix needs an upstream init change or flong's own init.
  - libkrun 1.17.4 has no API for the DAX window of the root device. Removing FUSE DAX from the kernel was the only way to turn DAX off.
- **Caution:** tinyconfig turns off guest CPU mitigations. Review the config before a design.
- **Competitive?** On exit, yes. libkrun trim (32-36 ms) is the fastest existing VMM with a live workspace, because CHV and QEMU pay 44-80 ms. On status, no. CHV with virtiofs and huge-tmpfs RAM takes 20-22 ms, and zigkvm takes 9-10 ms without a share. For real work, libkrun has a trade-off: DAX off gives the faster start but the slowest share (zig 3.7x). DAX on gives fast builds but +4-6 ms boot and a 4.7 s edit lag.

### R2.6 What this means for the option families (not a decision)

- **5.3 custom Zig VMM: now the strongest for speed.**
  - The cold-boot floor (7.3-8.8 ms status) is at or below flong.
  - The real code base is smaller than round 1 thought (ESTIMATE 3-4.5k lines).
  - It can use virtiofsd with `--writeback`, which was the best live share for builds.
  - The open risk is the vhost-user-fs frontend and its start cost. That cost is not measured yet.
  - Under v1 rules (no close helper), exit is 26-34 ms.
- **5.1 libkrun: much better than round 1, and still the shortest path to a prototype.**
  - 33-36 ms to status and exit in the flong shape. One process. No virtiofsd.
  - Against: status is 4x flong, the stdio race needs flong's own init or a helper, DAX is all or nothing, and libkrun without DAX has the slowest share.
- **5.2 external VMM:**
  - CHV + virtiofsd + huge-tmpfs RAM is the best existing live-workspace status (20-22 ms). Exit is 44-50 ms, and it cannot hand its VM fd to a reaper.
  - Firecracker still has no shared filesystem, so it fails decision 1.
  - QEMU is slower than CHV on every row, and 9p hangs.
- **5.4 unikernel:** status is fast (7.5-7.9 ms), but there is still no fork and no working live workspace. No change.
- **5.5 snapshot-first:** a Firecracker restore takes 12.6-13.9 ms to status. A zigkvm cold boot is faster. A snapshot could save at most the guest boot and the kernel load (about 6.5 ms) in a Zig VMM. It would add workspace attach after restore, reseeding and a snapshot cache. The gain is now small.
- **Overall:** the workspace transport sets the cost of real work more than the VMM does. The families now differ mainly in which share they can use. 5.3 with virtiofsd and 5.1 with in-process virtiofs look strongest. 5.2 CHV is the fallback with existing tools.

### R2.7 Updated open questions and next spikes

**Answered or changed**
- Q2 (hide the teardown): partly answered. A CLONE_VM helper works in zigkvm (exit 8.3-11 ms). It must also own the vhost fds. It is still a v2 item.
- Q3 (live workspace): decided by the user (decision 1).
- Q4 (virtiofs speed for real work): answered for builds (1.4-1.6x with `--writeback`). It is not good enough for metadata-heavy work on large trees (6-18x). Load makes it worse.
- Q10 (who builds the kernel): flong (decision 3). Builds take 45 s to 3 min with Nix.

**New open questions**
1. How much does a vhost-user-fs device, virtiofsd start and the guest mount add to the zigkvm status time?
2. Which hybrid layout works: live source, with outputs on guest tmpfs, virtio-blk scratch or a second share? How does flong declare it?
3. How does flong bridge host file changes to guest watchers (inotify)? How does it handle locks that do not cross the boundary?
4. Must virtiofsd run in a mode where guest root cannot read mode-000 files (not `--sandbox=namespace`)? What does that cost?
5. Is uid squash (`--translate-uid/gid squash-guest`) the right mapping for flong's user model, given that chown has no effect?
6. Why does libkrun's process exit usually skip the `rcu_barrier` cost? Can a Zig VMM get the same effect?
7. Which irqchip mode does a real VMM use, given that split irqchip needs a userspace IOAPIC for irqfd?
8. Which guest CPU mitigations must the trimmed kernel keep, and what do they cost?
9. Why does 9p hang on multi-threaded tools? (Low priority: 9p also breaks git.)
10. Why did `qemu-microvm-true-vsock` fail 2 of 20 runs once?
11. Old Q5-Q9 and Q11 stay open.

**Next spikes (in order)**
1. **zigkvm + vhost-user-fs:** add a virtio-fs frontend to virtiofsd with huge-tmpfs RAM. Measure status and exit. Then run the spike 4 workload bench on it with `--writeback` and squash.
2. **zigkvm control channel:** a vsock protocol and a small guest agent (argv, env, three stdio streams, window size, signals, status). Join it to flong's tty relay. vsock status costs about 9.4-9.8 ms today.
3. **Hybrid workspace layout:** measure live source with outputs on guest-local storage, with the spike 4 workloads, quiet and loaded.
4. **Change notifier:** a host inotify watcher that sends events over vsock to the guest.
5. **libkrun prototype path:** flong's own init in place of `init.krun` (fixes the stdio race). Look for a per-device DAX window API in libkrun 1.18 or 2.0.
6. **Close helper (v2):** a reaper that owns the VM fd and the vhost fds. Measure back-to-back launches.
7. Re-run the start benches when the 5-minute load is under 2.
8. **Snapshot + live workspace: hold.** A cold zigkvm boot is already faster than a Firecracker restore, and a snapshot saves at most about 6.5 ms. Run it only if spikes 1 and 2 push the cold status well above flong (for example, over 15 ms).
9. Round 1 spikes 5 (flong-shaped CHV with TAP and nft), 8 (`backend=vm` rows in `tests/bench.nix`) and 10 (Unikraft fork) stay open at a lower priority.

Bench scripts (scratch paths of the original run; copies are in `spikes/`):
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm/bench.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/libkrun-trim/bench.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/remeasure/bench.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/workspace/bench-workload.sh`

---

## Round 3 (2026-12-13)

Round 3 tests the three spikes that round 2 put first: a virtio-fs share in the Zig VMM (`zigkvm-vfs`), a vsock control channel with a guest agent (`zigkvm-ctl`), and hybrid workspace layouts with a host-to-guest inotify bridge (`hybrid`). The hybrid spike ran on Cloud Hypervisor (CHV) 53.1, not on the Zig VMM.

All numbers in this section are MEASURED on this machine unless a label says otherwise. A separate measure agent reran all start benches, workload benches and checks as the only agent on the host (2026-12-13, 02:07-02:59). Each start bench ran 2 full passes of 20 runs plus 2 warm-ups. At the start of each start bench, the 1-minute load was 0.81-1.80 and the 5-minute load was 2.78-2.97. Quiet workload runs started at a 1-minute load of 0.55-1.11. "Loaded" means `stress-ng -c 12` (load about 15). The spikes themselves ran at load 4-30, so this section uses their numbers only where the measure agent did not rerun a test.

The raw outputs are in [`spikes/round3-runs/`](spikes/round3-runs/). There is one file for each script run, and each file starts and ends with the load:
- Start benches: `baseline-{1,2}.txt`, `zigkvm-{1,2}.txt`, `remeasure-{1,2}.txt`, `zvfs-{1,2}.txt`, `zctl-{1,2}.txt`, `hybrid-{1,2}.txt`.
- Workload benches: `zvfs-wl-quiet.txt`, `zvfs-wl-load.txt`, `hy-wl-quiet.txt`, `hy-wl-load.txt`.
- Checks: `zctl-tests.txt`, `zctl-io.txt`, `zvfs-security.txt`, `zvfs-security2.txt`, `vfsd-ready.txt`, `hy-wbcheck0.txt`, `hy-wbcheck1.txt`, `hy-ovlcheck.txt`, `hy-fsmcheck.txt`, `hy-bridge-nowb.txt`, `hy-bridge-wb.txt`, `hy-bridge-nobridge.txt`, `hy-zwatch.txt`.
- Driver scripts: `measure3/start.sh`, `extras.sh`, `workload.sh`, `waitload.sh`.

The spike dirs are `spikes/zigkvm-vfs`, `spikes/zigkvm-ctl` and `spikes/hybrid`. Each dir has a `NOTES.md`. The measure driver scripts are in `spikes/measure3`.

### R3.1 Summary

1. The Zig VMM with a live virtiofs share gets the exit status to the host in 9.4-9.7 ms. That is 1.1-1.4 ms more than flong (8.3-8.4 ms) and half of CHV+virtiofs (19.7-20.6 ms).
2. The share adds only 0.6-0.8 ms. flong can spawn virtiofsd for each run with no pool, because the start of virtiofsd hides behind the guest boot.
3. A secure virtiofsd mode closes round 2's mode-000 issue at about 0 ms. This mode runs virtiofsd as uid 0 in an outer user namespace and drops `dac_override` and `dac_read_search`.
4. A vsock control channel (argv, env, stdio, tty, signals, status) works, and 36 of 36 tests pass. Its status is 9.6-9.8 ms. The channel itself costs 0.1-0.3 ms.
5. An in-VMM virtio-vsock device (no vhost) has the same status as vhost and an exit about 13 ms shorter (28 against 41 ms). With a CLONE_VM helper, exit equals status in all modes: 8.5-9.7 ms.
6. New correctness bug: `virtiofsd --writeback` is not live. Round 2 recommended it. Do not use it for the workspace.
7. Hybrid layouts fix builds. With the source live (no writeback) and the outputs on guest tmpfs, zig build is 1.09x the host. A single share is 2.35x. Mass unlink is 0.32x the host.
8. The inotify bridge delivers a host edit to a guest watcher in 0.7-1.0 ms (median). `zig build --watch` in the guest rebuilds as fast as on the host.
9. The Zig VMM share is 17-39 % slower than CHV on metadata-heavy work. The cause is virtio-mmio: every interrupt makes the guest read InterruptStatus, and each read is a userspace exit.
10. git status on the 56k-file repo stays at 14-21x in every layout. git's untracked cache brings it to 0.47 s cold and 0.04-0.10 s warm, but only if the guest mounts the workspace at the host path.

### R3.2 Start time with a virtiofs share in the Zig VMM

**What the spike built** (`zigkvm-vfs`, a copy of round 2's zigkvm):
- A vhost-user virtio-fs frontend on a virtio-mmio v2 transport. It talks to nixpkgs virtiofsd 1.13.3.
- A read-only userspace virtio-blk for an erofs root (used by the workload bench).
- RAM above 4 GiB: a 1 GiB hole, two memslots and 3 E820 entries.
- `--virtiofsd`: the VMM spawns virtiofsd with `--fd=4` on an abstract socket that already holds the connection. The VMM queues the vhost-user setup messages before virtiofsd runs.
- The InterruptACK write goes to a KVM ioeventfd, so it causes no userspace exit.
- Code size: `virtio.zig` 414 lines (virtio-mmio about 100, vhost-user-fs about 150, virtio-blk about 110). `zigkvm.zig` grows from 594 to 713 lines. The guest init (`init/init.zig`) is 100 lines.
- The vhost-user part is much smaller than round 2's 600-900 line ESTIMATE. It negotiates no protocol features and has no DAX, reset or reconnect.

**Start time** (ms, pass 1 / pass 2, 1 vCPU, 256 MiB huge-tmpfs RAM, `--irq nopit`, round 2 kernel; "dev" and "mount" rows include the virtiofsd spawn):

| Scenario | status median | status p90 | exit median | exit p90 |
|---|---|---|---|---|
| flong `true`, no network | 8.4 / 8.3 | 8.8 / 8.7 | 8.4 / 8.3 | 8.8 / 8.7 |
| zigkvm-true (round 2 default, reference) | 8.76 / 8.75 | 9.85 / 11.67 | 29.50 / 34.51 | 34.75 / 40.49 |
| zvfs, no device | 8.79 / 8.95 | 9.78 / 9.79 | 26.26 / 28.72 | 32.38 / 32.24 |
| zvfs, device, no mount | 9.27 / 9.30 | 10.23 / 13.04 | 35.86 / 32.19 | 44.16 / 37.27 |
| **zvfs, device + mount + run `/ws/true`** | **9.41 / 9.73** | 10.18 / 12.40 | 35.29 / 29.26 | 47.44 / 39.48 |
| same, virtiofsd started before the timer | 9.91 / 9.74 | 12.35 / 13.17 | 31.39 / 29.98 | 34.12 / 35.58 |
| same, `--sandbox=chroot` | 9.62 / 9.44 | 10.52 / 9.83 | 28.44 / 28.30 | 34.21 / 31.34 |
| same, secure mode (namespace) | 9.54 / 9.64 | 10.14 / 10.37 | 33.07 / 31.26 | 38.40 / 39.41 |
| same, secure mode (chroot) | 9.40 / 9.52 | 9.94 / 10.96 | 30.17 / 31.22 | 33.14 / 34.25 |
| same, memfd RAM | 16.27 / 16.27 | 16.78 / 16.96 | 47.50 / 52.31 | 58.45 / 64.58 |
| **same, defer-close helper** | 9.52 / 9.71 | 9.75 / 10.55 | **9.57 / 9.74** | 9.78 / 10.60 |
| CHV + virtiofs, huge-tmpfs, no core sched (reference) | 19.7 / 20.6 | 26.2 / 26.4 | 46.8 / 48.3 | 57.1 / 52.4 |

Points:
- The device, virtiofsd and the mount add 0.6-0.8 ms to the status time. The spike measured 10.1-10.3 ms at load 6-7, which is about 0.6 ms too high.
- A virtiofsd that already runs gives no gain. virtiofsd is ready 2.9 ms after exec with `--sandbox=namespace` and 1.8-1.9 ms with chroot or none. The guest boot takes longer than that. The guest waited 0.02 ms for the features reply (spike).
- chroot, namespace and the secure flags cost the same within noise.
- memfd RAM costs +6.5 ms, as in round 2. Use huge-tmpfs RAM. The VMM needs a user and mount namespace for this tmpfs, and flong already makes one.
- Under v1 rules, exit is 26-36 ms. Round 2's CLONE_VM defer-close helper works with vhost-user-fs: exit equals status. It works because no kernel vhost worker belongs to the VMM process.
- A combined build with the share and the control channel does not exist yet. ESTIMATE: 10.2-10.7 ms status (8.8 ms base, +0.6-0.8 ms share, +0.8-1 ms vsock device).

**Workloads on the Zig VMM share** (`bench-workload.sh`, 4 vCPU, 8 GiB, median of 3, ratio to the host in the same load state, quiet / loaded):

| Workload | host s (q / l) | CHV memfd | CHV huge-tmpfs | zvfs auto-wb | zvfs always-wb | zvfs secure |
|---|---|---|---|---|---|---|
| zig build | 1.92 / 2.57 | 1.68 / 1.78 | 1.51 / 1.65 | 1.77 / 2.00 | 1.76 / 1.97 | 1.74 / 2.21 |
| git status, cold | 0.155 / 0.290 | 15.4 / 14.1 | 15.2 / 11.9 | 20.5 / 18.7 | 20.6 / 19.0 | 20.4 / 18.9 |
| git status, warm | 0.155 / 0.287 | 13.9 / 13.5 | 13.9 / 11.9 | 18.9 / 18.4 | 8.7 / 8.0 | 18.8 / 19.6 |
| git log --stat | 0.042 / 0.059 | 4.0 / 5.1 | 2.7 / 2.6 | 3.0 / 2.9 | 3.0 / 3.0 | 3.0 / 3.5 |
| cargo build | 4.52 / 5.67 | 1.48 / 1.69 | 1.39 / 1.53 | 1.43 / 1.66 | 1.37 / 1.54 | 1.46 / 1.51 |
| npm ci | 1.15 / 1.41 | 1.71 / 2.57 | 1.54 / 2.12 | 1.83 / 2.11 | 1.78 / 2.17 | 1.82 / 2.44 |
| rm node_modules | 0.076 / 0.085 | 7.5 / 10.5 | 7.4 / 11.1 | 10.3 / 13.8 | 10.2 / 14.8 | 10.2 / 17.0 |

Points:
- All these rows use `--writeback`. R3.5 shows that `--writeback` is not live. Read the rows as a transport comparison, not as a usable configuration.
- On a quiet host, zvfs is 17-39 % slower than CHV huge-tmpfs on zig, git status and mass unlink. It is about equal on cargo and git log.
- Cause (MEASURED in the spike): one git run made 370,941 MMIO exits, and 370,695 of them were InterruptStatus reads. On virtio-mmio the guest must read this register after each interrupt. CHV uses virtio-pci with MSI-X and has no such read.
- The secure mode costs about 0 on a quiet host. Loaded, it is noisier.
- The 8 GiB, 4-vCPU workload VM reaches init in 56 ms (spike, one run). Large RAM is a start-time cost that flong must size.

### R3.3 virtiofsd security modes

**Problem** (round 2): with `--sandbox=namespace`, guest root can read dan's mode-000 files.

**Findings** (`tools/security.sh`, `tools/security2.sh`, 20+ modes; the measure agent's rerun matches the spike row for row):
- In rootless namespace mode, virtiofsd ignores `--modcaps`. Its sandbox child keeps all capabilities (CapEff `000001ffffffffff`). So guest root reads the mode-000 file, with or without `--modcaps`.
- `--modcaps` works only when virtiofsd starts as uid 0, for example inside an outer `unshare -Ur`.
- If you drop `dac_read_search`, virtiofsd refuses to start unless `--inode-file-handles=never` is also set ("can't disable DAC_READ_SEARCH when using --inode-file-handles=Prefer").
- The fix: run virtiofsd as uid 0 in an outer user namespace with `--modcaps=-dac_override:-dac_read_search --inode-file-handles=never`. Guest root then gets EACCES with sandbox chroot, namespace or none.
- `--sandbox=none` as plain dan also gives EACCES, but it has no sandbox.
- Guest create as uid 1000 works with squash: `userns-ns-dropdac-squash-host` gives read EACCES, create ok, owner 1000:100.
- `--translate-uid=map:1000:0:1` gives EINVAL in the userns modes (cause not traced). `squash-guest` plus a `host:0:1000:1` rule works instead.
- virtiofsd 1.13.3 has no `--security-label` option. Not tested.

**Limit:** in every mode, guest root can chmod dan's file and then read it, because guest root acts as dan on the host. bwrap has the same behavior. So EACCES on mode 000 gives parity with bwrap. It is not a hard boundary.

**Cost** (virtiofsd exec to ready, median ms, pass 1 / pass 2):

| Mode | plain | secure flags |
|---|---|---|
| userns, `--sandbox=namespace` | 2.93 / 2.89 | 2.92 / 2.87 |
| userns, `--sandbox=chroot` | 1.91 / 1.87 | 1.79 / 1.79 |
| userns, `--sandbox=none` | - | 1.80 / 1.81 |
| host, `--sandbox=namespace` | 2.80 / 2.82 | - |
| host, `--sandbox=none` | 1.76 / 1.76 | - |

The secure flags cost 0 ms. chroot starts about 1.1 ms faster than namespace, but the boot hides both (R3.2).

**Operational traps** (spike):
- After you kill virtiofsd, its sandbox child can still hold the pid-file lock. The next virtiofsd on the same socket path then fails. Use a new socket path for each run, or wait for the child.
- A socket path over 108 bytes makes virtiofsd fail at once.

### R3.4 Control channel

**What the spike built** (`zigkvm-ctl`):
- `proto.zig` (210 lines): argv, env and cwd go in a `/start` file. The VMM appends it to the initramfs as a second cpio archive, so it needs no round trip. Each stream uses one vsock connection with an id byte. CTL frames carry SIG, WINSZ and EXIT.
- `agent.zig` (387 lines): a static guest agent (PID 1, 21 KB). It mounts, reads `/start`, makes pipes or a pty, forks early and relays in one poll loop. At payload exit it kills all, drains and sends EXIT. The guest never shuts down.
- `relay.zig` (280 lines): the host relay on the model of flong's `tty.zig`. It has blocked signals with a signalfd, tty or pipe mode, a kcmp check for merged stderr, raw mode with restore and the `^]^]^]` escape.
- `vsockdev.zig` (547 lines): a virtio-vsock device inside the VMM, with no vhost. TX runs on the vCPU thread, RX on a device thread, with credit flow control and a socketpair hand-off.
- Total: about 1,050 lines without the in-VMM device and about 1,600 with it. Round 2's ESTIMATE was 500-1,000 for the protocol and agent.

**Function** (MEASURED): 36 of 36 tests pass over vhost-vsock and over the in-VMM device. The channel carries three stdio streams with EOF, tty mode with termios, window size and SIGWINCH, SIGINT and SIGTERM to the payload group, and the exit status (128+n for a signal death). Each stream keeps its order. stdout and stderr keep their order with each other when they share one open file description (`2>&1`; tested with 20,000 lines).

**Start time** (ms, pass 1 / pass 2; status means EXIT has arrived and every output stream is at EOF on the host):

| Scenario | status median | status p90 | exit median | exit p90 |
|---|---|---|---|---|
| r2-true-port (round 2 init, I/O port) | 8.83 / 8.56 | 11.32 / 9.37 | 26.42 / 28.85 | 34.48 / 34.85 |
| r2-true-vsock (round 2 init) | 9.40 / 9.75 | 12.53 / 12.38 | 46.15 / 48.87 | 52.55 / 52.51 |
| zctl agent, I/O port | 9.24 / 9.34 | 11.94 / 12.18 | 28.91 / 27.16 | 34.22 / 30.31 |
| **zctl, vhost-vsock** | **9.65 / 9.61** | 12.52 / 12.12 | 41.27 / 41.50 | 52.44 / 53.24 |
| **zctl, in-VMM vsock** | **9.70 / 9.77** | 12.40 / 11.64 | 27.95 / 28.32 | 31.34 / 35.48 |
| zctl `echo hi`, vhost | 9.57 / 9.60 | 13.03 / 12.18 | 46.77 / 46.40 | 55.23 / 56.34 |
| zctl `echo hi`, in-VMM | 9.21 / 9.62 | 10.27 / 12.99 | 27.93 / 30.87 | 32.31 / 34.55 |
| vhost + defer-close | 9.28 / 9.40 | 10.14 / 10.12 | 25.90 / 22.33 | 30.32 / 28.32 |
| **vhost + owner helper** | 8.52 / 9.28 | 10.30 / 10.56 | **8.55 / 9.32** | 10.34 / 10.60 |
| **in-VMM + defer-close** | 8.59 / 8.63 | 9.68 / 9.76 | **8.68 / 8.69** | 9.79 / 9.79 |

Points:
- Status is 9.2-9.8 ms in every vsock mode. vhost and the in-VMM device are equal within noise.
- Phase data (spike, n=11) puts only 0.06-0.29 ms between agent start and status. The rest of the vsock cost over the port path is guest boot work for the device, or noise.
- Why round 2's vsock exit was 20-25 ms worse: two `synchronize_rcu` calls in the host kernel. One is in `vhost_worker_killed()` during the VMM's `exit_group` (the worker is a thread of the VMM process). The other is in `vhost_vsock_dev_release()`. The spike confirmed both in the 6.18.66 sources.
- The in-VMM device avoids both. Its exit is the KVM close only (28 ms).
- A CLONE_VM helper that makes the `VHOST_SET_OWNER` call itself takes over the vhost worker. vhost exit then equals status. The defer-close helper does the same for the in-VMM device.
- Round 2's vsock init had a race: it wrote the status and rebooted at once. Under load, the reboot could stop the device before vhost sent the packet (4 of 6 runs failed at load 26 in the spike). The new agent never shuts down the guest, so it has no such race. Round 2's QEMU vsock failures may have the same cause (not checked).

**I/O** (`io.sh`, measure rerun, MB/s):

| Path | vhost | in-VMM | vhost `--direct` | in-VMM `--direct` |
|---|---|---|---|---|
| 100 MB guest stdout to host pipe | 3475 | 2753 | 3639 | 3390 |
| 100 MB host file through guest `cat` (stdin) | 2012 | 1268 | 2368 | 1474 |

- Host `gen | cat` is 6536 MB/s.
- Ctrl-C to status 130 at the host: vhost 0.090 ms, in-VMM 0.145 ms.
- `--direct` (the payload writes to the vsock socket) gains little and breaks opening `/dev/stdout` (ENXIO on a socket).

**Spike recommendation (not a decision):** use the in-VMM device for v1. Its status matches vhost, and its exit is about 13 ms shorter with no helper. It needs no host-wide CID or port and no `/dev/vhost-vsock`, and no host process can reach the guest. vhost with the owner helper is a v2 choice if stdin throughput matters.

**Not ported yet:** the tty watchdog, SIGTTOU for a background job, a queue for signals that arrive before CTL is up, and the OSC 666 container mark.

### R3.5 Hybrid workspace layouts and the inotify bridge

All hybrid numbers are on CHV 53.1 with virtiofsd 1.13.3, 4 vCPU and 8 GiB, not on the Zig VMM.

**Correctness: `--writeback` is not live.**
- With `--writeback`, the FUSE writeback cache trusts the guest's cached file size. A host in-place edit that changes the size stays invisible for 4 s or more, until inode eviction or `drop_caches` (`wbcheck`, MEASURED by the spike and the rerun).
- With the bridge on a writeback share, 19 of 20 in-place edits showed stale or truncated content.
- Atomic saves (temp file + rename) are seen.
- So round 2's advice to use `--writeback` is wrong for a live workspace. Use `cache=auto` without `--writeback` for the source.

**Layouts** (source always live on virtiofs, `cache=auto`, no writeback):
- `vfs`: one share, no local outputs (control).
- (a) `tmpfs`: output dirs on guest tmpfs.
- (b) `ext4`, `xfs`: output dirs on a virtio-blk image, made new for each run with mkfs on the host.
- (c) `vfs2`: output dirs on a second virtiofsd with `cache=always --writeback`.
- (d) `overlay`: a guest overlay over the share.

**Workloads** (`bench-hybrid.sh`, median of 5, ratio to the host in the same load state, quiet / loaded):

| Workload | host s (q / l) | vfs | tmpfs | ext4 | xfs | vfs2 | overlay |
|---|---|---|---|---|---|---|---|
| zig build | 1.90 / 2.37 | 2.35 / 2.91 | **1.09 / 1.25** | 1.09 / 1.24 | 1.16 / 1.29 | 1.59 / 1.91 | 1.07 / 1.16 |
| cargo build | 4.51 / 5.86 | 1.90 / 2.12 | 1.44 / 1.64 | 1.41 / 1.54 | 1.43 / 1.58 | 1.46 / 1.61 | 1.44 / 1.51 |
| npm ci | 1.14 / 1.42 | 1.74 / 2.58 | 1.48 / 2.06 | 1.48 / 2.05 | 1.49 / 2.05 | 1.78 / 2.51 | 1.49 / 1.95 |
| npm_rm | 0.078 / 0.091 | 5.54 / 7.92 | **0.32 / 0.46** | 2.46 / 2.66 | 1.26 / 1.40 | 7.28 / 10.13 | 0.42 / 0.55 |
| git status, cold | 0.161 / 0.287 | 14.9 / 13.4 | 15.2 / 13.5 | 15.4 / 13.0 | 15.1 / 14.0 | 15.0 / 14.2 | 15.6 / 13.5 |
| git status, warm | 0.159 / 0.289 | 13.6 / 11.9 | 13.7 / 12.4 | 13.9 / 12.9 | 13.6 / 12.1 | 13.8 / 12.3 | 13.9 / 13.0 |

Points:
- `npm_rm` removes the contents of `node_modules`, because a mount point cannot be removed. Round 2 used `rm -rf node_modules`.
- The hybrid layouts bring zig build to host speed. Without writeback, they are as fast as with it (spike), so `--writeback` is not needed.
- cargo and npm ci stay at 1.4-1.5x in every layout. The spike found the cause: the vCPU count. With 8 vCPUs, cargo on tmpfs was 1.14x (spike only, not rerun).
- (c) `vfs2` gives no gain over one share. Drop it.
- (d) `overlay` is fast, but no guest write reaches the host, source edits included. After the guest writes a file, the overlay hides later host edits to that file (`ovlcheck`). The bridge cannot work with it. It fits only an explicit "discard all writes" mode.
- ext4 mass unlink is about 2.5x the host with or without a journal. xfs is 1.3x.
- The hosts git rows under load have a high spread (min 0.17 s, median 0.29 s). This is why the loaded git ratios look lower than the quiet ones.

**git status:**
- No layout helps git status on the 56k-file repo (14-16x on CHV).
- git's untracked cache helps (`fsmcheck`, rerun): plain cold / warm 2.47 / 2.20 s in the first VM. After that VM wrote the cache, plain was 0.47 / 0.10 s, and an fsmonitor stub gave 0.47 / 0.04 s. The host takes 0.04-0.06 s.
- The untracked cache stores the worktree path. If the guest mounts the workspace at a different path, git rewrites the host index, and the host then rewrites it back. The guest must mount the workspace at the host path.

**Start cost** (CHV start bench, memfd RAM and a micro kernel, so the absolute values are higher than in R2.2; status median ms, pass 1 / pass 2):

| Row | status | exit |
|---|---|---|
| chv-vfs | 29.2 / 29.9 | 67.3 / 71.7 |
| chv-tmpfs | 29.4 / 30.5 | 71.3 / 70.9 |
| chv-overlay | 30.1 / 29.7 | 74.4 / 74.9 |
| chv-vfs2 | 32.0 / 30.9 | 73.1 / 74.1 |
| chv-blk-ext4-premade | 32.0 / 32.6 | 73.7 / 72.9 |
| chv-blk-ext4-mkfs | 41.3 / 41.6 | 82.0 / 82.7 |
| chv-blk-xfs-premade | 35.0 / 34.7 | 77.4 / 79.2 |
| chv-blk-xfs-mkfs | 38.7 / 38.6 | 81.7 / 79.0 |
| chv-vfs-vsock | 32.3 / 31.5 | 73.6 / 78.0 |
| chv-tmpfs-vsock | 33.5 / 31.9 | 72.8 / 75.7 |

- tmpfs and overlay add 0-1 ms. A second virtiofsd adds 1-2 ms. virtio-blk adds 3-6 ms.
- mkfs on the host takes 9.2 ms for ext4 and 3.8 ms for xfs (mean of 20). Do it before the run or keep a pool of premade images.
- Layout setup in the guest takes 0-13 ms.
- The vsock device for the bridge adds 2-3 ms on CHV. On the Zig VMM, the in-VMM vsock device adds about 0.8-1 ms (R3.4), and the control channel already needs it.

**The inotify bridge:**
- Linux virtiofs has no notification queue, so virtiofsd cannot send `FUSE_NOTIFY_INVAL` to the guest (CLAIMED: patches were posted, not merged). Without a bridge, no host change makes a guest inotify event (0 of 5 for each kind, MEASURED).
- The spike wrote the bridge in C (about 270 lines):
  - `hwatch` on the host: recursive inotify, sends events over CHV hybrid vsock.
  - `gbridge` in the guest: `statx` with `AT_STATX_FORCE_SYNC`, then `open(O_WRONLY)`+`close` or `utimensat`, which makes a guest event.
- Event mapping: new or changed files give `IN_CLOSE_WRITE`. Deletes and new dirs give `IN_ATTRIB` on the parent. No route exists for a real `IN_CREATE`, `IN_DELETE` or `IN_MOVED` in the guest.
- A host rename-over left the guest dentry on the old inode. The fix: when `nlink == 0`, read the parent dir from offset 0, so FUSE uses READDIRPLUS. After the fix, 20 of 20 atomic saves were correct.
- Latency, host edit to guest event (measure rerun, quiet, no writeback, median / p90 ms): modify 0.83 / 1.39, create 0.91 / 1.47, atomic save 1.03 / 1.74, delete 0.74 / 0.91. 20 of 20 correct for each kind, none stale.
- The vsock hop itself is 0.02-0.03 ms (spike).
- `zig build --watch` (fanotify) in the guest, host edit to new binary (10 of 10): guest with bridge 206.8 / 213.7 ms, host 215.9 / 225.7 ms.
- Watch setup: 39.6k dirs take 156-271 ms, 69 dirs take 1.1-1.5 ms (spike). Start the host watcher in parallel with the boot.
- With outputs on guest-local storage, build outputs do not echo back through the bridge.
- The rerun did not run the bridge and zwatch benches under load (the scripts have no LOAD option).

**Spike recommendation (not a decision):**
- Mount the source live with `cache=auto` and no `--writeback`.
- Put heavy output dirs on guest tmpfs by default. Offer a virtio-blk xfs image for outputs larger than guest RAM, or for a cache that persists between runs.
- flong needs a workspace declaration, for example `workspace.local = [ ".zig-cache" "zig-out" "target" "node_modules" ]`. These dirs never reach the host, so host IDE and LSP tools do not see them. Tell the user.
- Mount the workspace at the host path, and enable `core.untrackedCache` for big repos.
- A Zig port of the bridge is CLAIMED by the spike to be about 300-400 lines.

### R3.6 What this means for the option families (not a decision)

- **5.3 custom Zig VMM: still the strongest, and the main risks are now measured.**
  - Live share status: 9.4-9.7 ms. Control channel status: 9.6-9.8 ms. ESTIMATE for both together: 10.2-10.7 ms, that is about 2 ms over flong.
  - virtiofsd can start for each run with no pool. The secure mode costs 0 ms and gives bwrap parity on mode-000 files.
  - A CLONE_VM helper gives exit = status with vhost-user-fs and with the in-VMM vsock device. The helper stays a v2 item (decision 2). Under v1 rules, exit is 26-36 ms.
  - New code so far: about 250 lines for virtio-mmio and vhost-user-fs, and about 1,600 lines for the control channel with the in-VMM device. This fits round 2's 3-4.5k line ESTIMATE.
  - The open cost is share speed. virtio-mmio makes metadata-heavy work 17-39 % slower than CHV. A virtio-pci transport with MSI-X would remove the InterruptStatus exit (spike ESTIMATE +400-600 lines).
  - The hybrid layout reduces the share's part in builds, so it also reduces the virtio-mmio penalty (ESTIMATE; the hybrid bench did not run on the Zig VMM).
- **5.1 libkrun:** not tested in round 3. No change. libkrun also uses virtio-mmio, which may explain part of its slow share without DAX (ESTIMATE, not measured).
- **5.2 external VMM:** CHV + virtiofs with huge-tmpfs RAM stays at 19.7-20.6 ms status and 47-48 ms exit. That is about twice the Zig VMM. CHV is the best existing tool for the share's speed (virtio-pci). The hybrid layouts and the bridge work on CHV too.
- **5.4 unikernel:** no change.
- **5.5 snapshot-first:** stays on hold. The cold Zig VMM with share and channel is about 10 ms (ESTIMATE), far below round 2's 15 ms trigger.
- **Cross-family results:**
  - Do not use `--writeback` for a live share. This applies to every family that uses virtiofsd.
  - The hybrid layout, the workspace declaration, the bridge and the git mount-path rule do not depend on the VMM.
  - The vCPU count sets the cargo and npm ci ratio more than the transport does. RAM size adds start time. flong must choose defaults for both.

### R3.7 Updated open questions and next spikes

**Answered or changed**
- R2 Q1 (vhost-user-fs start cost): answered. The device, virtiofsd and the mount add 0.6-0.8 ms. Status is 9.4-9.7 ms.
- R2 Q2 (hybrid layout): mostly answered. Live source plus guest tmpfs outputs is fastest. An xfs image is the large-output option. Drop the second share. Overlay only for "discard all writes". The declaration format is still open.
- R2 Q3 (inotify): answered for watchers that accept `IN_CLOSE_WRITE` and `IN_ATTRIB`. The bridge works at about 1 ms per event. Locks across the boundary are still open.
- R2 Q4 (mode-000 files): answered. The secure virtiofsd mode gives EACCES at 0 ms. It is bwrap parity, not a hard boundary.
- R2 Q5 (uid mapping): partly answered. `squash-guest` plus `host:0:1000:1` works. `--translate-uid=map:1000:0:1` gives EINVAL (cause not traced). chown still has no effect.
- R2 Q6 (exit cost): partly answered for vhost. The extra exit cost is two `synchronize_rcu` calls in vhost. The libkrun question stays open.
- R2 Q10 (QEMU vsock failures): maybe the same status-then-reboot race (not checked).
- Round 2's `--writeback` advice is withdrawn.

**New open questions**
1. virtio-pci with MSI-X in the Zig VMM, or keep virtio-mmio? What does it cost in lines and in start time, and does it close the gap to CHV?
2. Is the hybrid layout on the Zig VMM as fast as on CHV, given the virtio-mmio exits on the source share?
3. What default vCPU count and RAM size give good build ratios without a large start cost? (8 GiB RAM reached init in 56 ms in one spike run.)
4. How does flong declare guest-local dirs, and how does it tell the user that host tools cannot see them?
5. Is `IN_CLOSE_WRITE` and `IN_ATTRIB` on the parent enough for real watchers (IDEs, test runners, Vite, cargo-watch)? Must flong also feed an fsmonitor hook for git?
6. How does flong handle flock across the boundary?
7. Which close helper does v2 use: an owner helper for vhost, a defer-close helper for in-VMM devices, or one design for both? It must own the VM fd and any vhost fds.
8. How does flong clean up virtiofsd safely (pid-file lock held by the sandbox child) and keep socket paths under 108 bytes?
9. Old R2 Q7 (irqchip mode), Q8 (guest CPU mitigations) and Q9 (9p) stay open. Old round 1 Q5-Q9 and Q11 stay open.

**Next spikes (in order)**
1. **Combined Zig VMM:** join `zigkvm-vfs` and `zigkvm-ctl` in one build. Use virtiofsd in secure chroot mode, the in-VMM vsock device and huge-tmpfs RAM. Measure status and exit.
2. **Hybrid on the Zig VMM:** add guest tmpfs outputs, no writeback, and run the workload bench quiet and loaded against CHV.
3. **virtio-pci + MSI-X transport:** measure the line count, the start-time change and the metadata workloads against virtio-mmio.
4. **Bridge in Zig:** port the bridge onto the control channel's vsock. Test it with common watchers.
5. **vCPU and RAM sizing:** measure start time and build ratios for 1-8 vCPUs and 256 MiB-8 GiB.
6. **Close helper (v2):** one helper that owns the VM fd and any vhost fds. Measure back-to-back launches.
7. **Rest of the VMM:** an erofs root (the read-only virtio-blk exists), network (vhost-net or passt), seccomp for the VMM, and checks on all guest input.
8. **Guest kernel review:** CPU mitigations and their cost.
9. **libkrun prototype path:** lower priority. 5.3 now has working parts for the share and the channel.
10. Snapshots stay on hold.

Bench scripts (scratch paths of the original run; copies are in `spikes/`):
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs/bench.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs/bench-workload.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs/tools/security.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs/tools/security2.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-vfs/tools/vfsd-ready.py`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-ctl/bench.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-ctl/io.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/zigkvm-ctl/tests.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid/bench-hybrid.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid/bench.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid/bridge/bridge-bench.py`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid/bridge/zwatch-bench.py`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid/bridge/wbcheck.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid/bridge/ovlcheck.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/hybrid/bridge/fsmcheck.sh`
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/measure3/` (driver scripts of the measure rerun)

---

## Round 4 (2026-12-13): real builds and the synced workspace

Round 4 measures the VM cost on the real `check` task of five projects: flong, mosey, chase, dragoman and a private work monorepo (Node/pnpm). The work monorepo is called "work-monorepo" here. Its name, details, bench files and logs are not in this public repo. It also tests a guest-local copy of the workspace that a guest agent and a host daemon sync in both directions. This is the "synced workspace" of decision 1.

All numbers in this section are MEASURED on this machine unless a label says otherwise. A measure agent ran the six benches one at a time. Each bench started when the 1-minute load was under 2. Another session's mosey tests ran during some benches, so the load in a bench was 4-27 (median 6.7, max 57 over 536 samples). Treat all numbers as rough. VM modes slow down more under load than host modes.

The raw outputs are in [`spikes/round4-runs/`](spikes/round4-runs/):
- One `<bench>-<time>.txt` per bench, with the load at the start and at the end. One `<bench>-runs-*` dir per bench, with one log per run.
- `mosey-hostrerun-*.txt`: a second run of the mosey host modes.
- `writeback-*.txt`: the synced-copy bench. Its run files are from `writeback/out/bench-20261213-191315/`.
- `loadlog.txt` (load every 15 s). The driver script is `spikes/realbuild/driver.sh`.

### R4.1 Summary

1. On a full `check`, the best VM layout adds 0.1-3.8 s warm (1.01-1.31x the host). The one exception is dragoman, a sub-second check (2.1x). Each line below gives the host time, then the best VM mode.
2. flong: warm 10.4 s, then 11.1 s (+0.7 s, 1.06x). Cold 16.0 s, then 18.3 s (+2.3 s, 1.15x).
3. mosey: warm 86.5 s, then 90.3 s (+3.8 s, 1.04x). Cold 109.6 s, then 128.5 s (+18.8 s, 1.17x). Against the host on 8 P-core threads the cold ratio is only 1.03x.
4. chase: warm 15.6 s, then 15.7 s (+0.1 s, 1.01x). Cold 23.0 s, then 25.9 s (+2.9 s, 1.13x).
5. dragoman: warm 0.35 s, then 0.73 s (+0.4 s, 2.05x). Cold 3.7 s, then 5.1 s (+1.4 s, 1.39x). Most of the warm cost is a fixed cost in each new guest.
6. work-monorepo (pnpm monorepo, many small files): warm 9.6 s, then 12.5 s (+3.0 s, 1.31x). Cold 9.9 s, then 12.9 s (1.30x).
7. These times are in-guest command times. The CHV harness adds 0.22-0.47 s for each run, and up to 3 s when a 1-1.5 GB cache image is attached. The Zig VMM start is about 10 ms (R3.1).
8. Most of the gap comes from vCPUs (8 against 24 host threads), the fixed cost per guest, and small-file reads over virtiofs. Build outputs are not the main cause. A plain single share is the worst layout on flong (cold 1.66x) and work-monorepo (1.39-1.44x).
9. The synced copy meets decision 1. Median sync delay is 21 ms guest-to-host and 34-38 ms host-to-guest. All 9 edit kinds are correct, and exit flush works. Two gaps stay open. After a mass write in the guest, the host p90 lag was 1068 ms, which is over 1 s. A concurrent guest edit 20 ms after a host edit was lost with no saved copy.
10. The `synced` rows in R4.3 are a build-only proxy. They do not meet decision 1 (see R4.2).

### R4.2 Method

**Harness** (`realbuild/harness`; CHV 53.1, virtiofsd 1.13.3 in secure chroot mode, squash-guest):
- The guest gets the user's toolchain: `/nix/store` and `~/.local/share/mise` read-only, and the host PATH.
- The workspace is mounted at the host path. The command runs as uid 1000 with no network (only `lo`).
- Default size: 8 vCPU, 8 GiB, vCPUs not pinned. RAM is a private `huge=always` tmpfs in a user namespace.
- `wall_s` is timed in the guest. It does not include VM start or shutdown.

**Modes:**

| Mode | Source | In-tree outputs | User caches (GOCACHE, zig global, pnpm store, ...) |
|---|---|---|---|
| host | host | host | host dir |
| host-8cpu | host, `taskset` to threads 0,2,...,14 (one per P-core) | host | host dir |
| plain | virtiofs `cache=auto`, no writeback | on the share | per-project dir on virtiofs |
| hybrid | virtiofs `cache=auto` | guest tmpfs | per-project dir on virtiofs |
| hybrid-nm | as hybrid, plus `node_modules` on guest tmpfs | guest tmpfs | per-project dir on virtiofs |
| hybrid-cache | virtiofs `cache=auto` | guest tmpfs | per-project ext4 image (virtio-blk, persistent) |
| synced | overlay: lower virtiofs `cache=always`, upper guest tmpfs | guest tmpfs | per-project ext4 image |

`synced` here is a build-only proxy for a guest-local copy. Guest writes never reach the host. Host edits that the guest makes after it copies up a file are not seen. So it does NOT meet decision 1 (edits both ways within 1 s). R4.4 tests the real synced copy. ESTIMATE: a real copy on tmpfs or erofs builds at the same speed or faster, because the source reads stay guest-local.

**Fixes that real projects needed in the guest** (each one broke a test only in the VM):
- Kernel `IA32_EMULATION` and `COMPAT_32BIT_TIME`. Without both, Go 386 tests fail. Without only the second, one test fails and the rest pass.
- nix-ld for non-Nix binaries such as mise's bun: a `/lib64` loader link, `/run/current-system`, and `NIX_LD*` passthrough.
- Read-only store links for selected `/etc` entries (`dbus-1`, zoneinfo, CA bundle). `dbus-run-session` needs them.
- `/dev/fd` and `/dev/std{in,out,err}` links. Bash `<(...)` needs them.
- PID 1 must reap orphans. Zombies made `kill(pid, 0)` succeed, and a chase timeout test failed.

**States:**
- cold: no build cache and no in-tree outputs. The module cache and package caches are seeded.
- warm: the dev loop. The definition differs per project:
  - flong: one long-lived VM per mode. One edit to `src/launch.zig` before each run. hybrid modes keep `.zig-cache` on tmpfs, so each new VM starts empty.
  - mosey: caches after two runs, plus a real code edit in `internal/wire`. 13 dependent packages build and test again.
  - chase, dragoman: one untimed priming run, then timed runs. Each run uses a new VM. `-count=1`, so all tests run.
  - work-monorepo: each warm run follows a finished run.
- Runs: 3 warm and 2 cold per mode. Medians are shown.

**Subset per project** (command, and what was dropped):

| Project | Command | Dropped | Offline inputs |
|---|---|---|---|
| flong | `mise run check` (`zig build test lint compile-fail fmt -Ddev=true`) | nothing | zwanzig 0.18.0 seeded into the zig package cache; libseccomp `NIX_LDFLAGS`/`NIX_CFLAGS_COMPILE` from the dev shell |
| mosey | `mise run --force check` | nothing | `GOPROXY=off`, `GOTOOLCHAIN=local`, `MOSEY_MAHIMAHI_FETCH=0` with seeded traces |
| chase | `mise run --force check` | nothing | `GOFLAGS=-count=1`, 5 pinned API specs through `CHASE_GENERATE_SPECS` |
| dragoman | `mise run check` (now Go, not Bun) | nothing | `GOPROXY=off`, gokit seeded |
| work-monorepo | an offline subset of its `mise run check`: format, lint-style checks, compile of every package and the unit tests of 5 packages | the test packages that need a database in Docker | pnpm store, `pnpm_config_store_dir`, persistent `TMPDIR` (test cache) |

Parity check: each project gives the same test counts and skip lists on the host and in every VM mode. chase found a hidden network fetch this way. flong found a stderr CR loss in the bench's serial relay. This is a harness bug only. flong's vsock agent passes raw streams.

### R4.3 Results per project

Median wall s (MEASURED). The ratio columns are warm / cold.

**flong** (`mise run check`):

| Mode | warm s | cold s | / host | / host-8cpu |
|---|---|---|---|---|
| host | 10.41 | 15.97 | 1.00 / 1.00 | 0.94 / 0.94 |
| host-8cpu | 11.13 | 16.91 | 1.07 / 1.06 | 1.00 / 1.00 |
| plain | 11.89 (2 runs, 1 fail) | 26.45 | 1.14 / 1.66 | 1.07 / 1.56 |
| hybrid | 11.06 | 19.86 | 1.06 / 1.24 | 0.99 / 1.17 |
| hybrid-cache | 11.69 | 18.31 | 1.12 / 1.15 | 1.05 / 1.08 |
| synced | 12.00 | 20.74 | 1.15 / 1.30 | 1.08 / 1.23 |

- warm is mostly CPU. The `run test fuzz` step takes 14 s alone, and a no-op rerun still does real work.
- cold writes about 680 MB to `.zig-cache`. A single share pays for this: plain cold is 1.66x.
- The plain warm failure is a flong fuzz flake (`cgroup-own`, random seed, `error.Unreached` at `tests/zig/fuzz.zig:254`). It is not a VM fault.
- A new VM per command with `.zig-cache` on tmpfs is close to cold. Earlier trial, under load: hybrid 35-41 s, synced 20-28 s, host about 15 s.

**mosey** (`mise run --force check`):

| Mode | warm s | cold s | / host | / host-8cpu |
|---|---|---|---|---|
| host (rerun) | 86.50 | 109.63 | 1.00 / 1.00 | 0.99 / 0.88 |
| host-8cpu (rerun) | 87.22 | 124.58 | 1.01 / 1.14 | 1.00 / 1.00 |
| plain | 97.49 | 136.50 (1 run, 1 fail) | 1.13 / 1.25 | 1.12 / 1.10 |
| hybrid | 98.41 | 136.68 | 1.14 / 1.25 | 1.13 / 1.10 |
| hybrid-cache | 91.55 | 130.31 (1 run, 1 fail) | 1.06 / 1.19 | 1.05 / 1.05 |
| synced | 90.27 | 128.47 | 1.04 / 1.17 | 1.03 / 1.03 |

- `internal/e2e` takes 80-90 % of each run. It is CPU-bound. The cold gap to `host` is mostly the vCPU count: 8 vCPUs against 24 threads.
- GOCACHE on the ext4 image (hybrid-cache, synced) is 7-8 s faster warm than GOCACHE on virtiofs (plain, hybrid).
- An earlier light-load smoke test ran with no edit (fully cached): host 1.6 s, VM 3.1-4.5 s. This is the clean signal for filesystem cost. It was not rerun.
- The host rows come from a second run. In the main bench, the host modes failed 8 of 10 runs: the same 3 `internal/server` idle-hangup tests, in the `[secret]` task. They never failed in a VM. They failed only while other processes ran on the host. The cause is not proved.
- The VM failures are a known load race in `TestTheSessionGoesOnWithoutTheAgentWhenTheServerRefusesIt`.
- e2e stats its source files, so go test keys its cached result on mtimes. A sync layer must keep mtimes, or each sync reruns e2e (80-150 s).

**chase** (`mise run --force check`, no failures):

| Mode | warm s | cold s | / host | / host-8cpu |
|---|---|---|---|---|
| host | 15.55 | 22.99 | 1.00 / 1.00 | 1.09 / 0.94 |
| host-8cpu | 14.23 | 24.36 | 0.92 / 1.06 | 1.00 / 1.00 |
| plain | 16.24 | 26.32 | 1.04 / 1.14 | 1.14 / 1.08 |
| hybrid | 16.33 | 26.13 | 1.05 / 1.14 | 1.15 / 1.07 |
| hybrid-cache | 15.82 | 25.91 | 1.02 / 1.13 | 1.11 / 1.06 |
| synced | 15.69 | 26.41 | 1.01 / 1.15 | 1.10 / 1.08 |

- warm is test run time (`internal/selector` takes about 19 s). The layouts are within 4 % of each other.

**dragoman** (`mise run check`, no failures):

| Mode | warm s | cold s | / host | / host-8cpu |
|---|---|---|---|---|
| host | 0.354 | 3.69 | 1.00 / 1.00 | 0.94 / 0.78 |
| host-8cpu | 0.375 | 4.73 | 1.06 / 1.28 | 1.00 / 1.00 |
| plain | 0.928 | 5.25 | 2.62 / 1.42 | 2.47 / 1.11 |
| hybrid | 0.892 | 5.32 | 2.52 / 1.44 | 2.38 / 1.12 |
| hybrid-nm | 0.727 | 5.12 | 2.05 / 1.39 | 1.94 / 1.08 |
| hybrid-cache | 0.758 | 5.15 | 2.14 / 1.40 | 2.02 / 1.09 |
| synced | 0.746 | 5.14 | 2.11 / 1.39 | 1.99 / 1.09 |

- The VM adds about 0.4-0.6 s inside `wall_s`, which excludes boot. ESTIMATE of the cause: each new guest starts with a cold page cache and cold go tool state. The cause was not traced.
- `node_modules` is an unused leftover here, so hybrid-nm says nothing about Node.

**work-monorepo** (offline subset, no failures):

| Mode | warm s | cold s | / host | / host-8cpu |
|---|---|---|---|---|
| host | 9.55 | 9.87 | 1.00 / 1.00 | 0.96 / 0.92 |
| host-8cpu | 9.99 | 10.74 | 1.05 / 1.09 | 1.00 / 1.00 |
| plain | 13.26 | 14.20 | 1.39 / 1.44 | 1.33 / 1.32 |
| hybrid | 13.32 | 13.78 | 1.39 / 1.40 | 1.33 / 1.28 |
| hybrid-nm | 16.17 | 17.37 | 1.69 / 1.76 | 1.62 / 1.62 |
| hybrid-cache | 13.42 | 14.21 | 1.41 / 1.44 | 1.34 / 1.32 |
| synced | 12.53 | 12.87 | 1.31 / 1.30 | 1.25 / 1.20 |

- The check makes no in-tree outputs. The cost is reading `node_modules` and the sources: many small files over virtiofs. synced (cached lower) is the best VM mode.
- hybrid-nm is the worst. With `node_modules` on tmpfs, each run does a full pnpm install from the store.
- In the harness, `--clean` with hybrid-nm ran `rm -rf` on the host `node_modules`. The benches avoid it. flong must never delete host data in a dir that host tools use.

**Overhead outside `wall_s`** (total_s - wall_s, CHV harness, mean per mode):
- plain, hybrid and hybrid-nm: 0.24-0.59 s.
- hybrid-cache and synced: 0.30-0.37 s with small images. With the 1.1-1.5 GB images of work-monorepo and mosey: 0.80-1.07 s, max 3.0 s.
- The cause of the large-image cost is not traced.

### R4.4 The synced workspace

Prototype (`realbuild/writeback/sync`):
- The guest has a full copy of the workspace on its own storage.
- `syncagent.c` (about 680 lines, fanotify, static musl) runs in the guest. `synchost.py` (about 470 lines, inotify) runs on the host. They use one CHV hybrid-vsock stream.
- Each side keeps the last agreed state of each path, so it never sends back a change it just received.
- Both sides use a 20 ms debounce (max 50 ms).
- The bench used CHV 53.1 with 4 vCPU and 4 GiB (12 GiB for flong-full).

**Snapshot-in on ext4 (no reflink).** Ready = host prep + CHV start until the agent connects. Values are median ms (guest setup / host prep), RUNS=5:

| Source | overlay on live share | sharecp | tar (vsock) | tarblk | initrd | ext4 `-d` | erofs lower + tmpfs upper |
|---|---|---|---|---|---|---|---|
| flong (27 MB, 3.3k entries) | 147 (4/0) | 486 (341/0) | 189 (46/0) | 203 (37/15) | 210 (2/34) | 271 (5/101) | 213 (4/66) |
| mosey (103 MB) | 154 (5/0) | 695 (550/0) | 309 (154/0) | 329 (124/47) | 412 (2/125) | 428 (9/228) | 238 (4/90) |
| mosey-full (236 MB) | 144 (4/0) | 976 (837/0) | 434 (276/0) | 492 (246/89) | 721 (2/269) | 1145 (17/939) | 292 (4/142) |
| flong-full (4.3 GB `.zig-cache`) | 229 | 5376 | 15007 | 9428 | FAIL | 18532 | 1549 |

- The flong rows and the first flong-full rows ran at load about 50.
- The overlay on the live share is the fastest, but it is NOT correct for two-way sync. The host writes into a mounted lower layer, which overlayfs does not support. The spike saw ESTALE on agent renames, stale guest views after a host rename-over, no guest inotify for host edits, and 6 diverged files. Do not use it.
- erofs (an image of the tree as the overlay lower, plus a tmpfs upper) has the lowest ready time of the correct options. Its lower never changes.
- tar and initrd are simpler full copies. They are good for small trees.
- initrd fails at 4.3 GB: CHV exits at start. ESTIMATE: a limit on initrd size or placement.
- Copy speed is about 100-300 MB/s. Build caches must never go into the snapshot. Put them on guest-local output dirs or the cache image.

**Latency** (flong, N=20 per kind, median ms; all 20/20 correct):

| Copy | guest to host | g2h p90 max | host to guest | h2g p90 max |
|---|---|---|---|---|
| tar | 20.7-21.1 | 21.3 | 33.6-37.6 | 41.6 |
| initrd | 20.7-21.1 | 21.3 | 33.5-37.6 | 45.5 |
| erofs | 20.8-21.5 | 21.9 | 33.5-37.7 | 41.6 |
| ext4 | FAIL (ENOSPC: image too small for the 256 MiB test) | | | |

- Kinds tested: modify, create, atomic save, delete, chmod, symlink, rename-over, mkdir, and mmap (guest to host only).
- The 20 ms debounce is most of the delay. The host sends at 20.2-21.7 ms (trace). The rest of the host-to-guest time is the guest seeing the file late. Spike traces show vCPU wait under load.
- ESTIMATE on a quiet host: about 21-23 ms each way. With a 5 ms debounce: about 6-8 ms each way.
- The guest got an inotify event for every host edit (20/20 for each kind). They are real `IN_CREATE`, `IN_DELETE` and `IN_MOVED` events, because the agent does real renames and unlinks. The R3.5 bridge gives only `IN_CLOSE_WRITE` and `IN_ATTRIB`.
- Big files (spike, under load): guest to host 256 MiB in 2.0-2.8 s, host to guest 64 MiB in 0.45-1.0 s.

**Correctness** (MEASURED):
- Echo: 250 edits per side give 0 bounced paths and 0 log growth after a quiet period.
- Host `git checkout` of 482 files during a guest workload converged in 185 ms. The checkout took 85 ms. 0 conflicts, 0 differences.
- A file that the guest writes and then deletes never reaches the host.
- mmap writes after close make no fsnotify event. An exit rescan (`-S`) is the real guarantee. A periodic rescan (`-P`) is optional.
- The final tree compare shows 0 differences for tar and initrd, and 1 difference for erofs (open).
- The spike saw one intermittent divergence: 3 files, erofs mode, high load. It did not happen again in 2 traced reruns.
- Mass write: after a guest untar of 3352 files, the host lag was median 232 ms, p90 1068 ms. The p90 is over the 1 s limit. ESTIMATE: the Python host writer (about 0.1 ms per file) is the cause. A Zig writer should stay well under 0.5 s.
- With the agent on, zig build took 1852 ms. Without it, 1889 ms. No agent cost is visible.

**Git rules:**
- Do not sync `.git/**/*.lock`. With lock sync on, host `git checkout` failed during a guest `git status`.
- In the guest, set `core.checkStat=minimal` and `core.trustctime=false`. With the default config, each side's status rewrites `.git/index`, and the other side then rehashes every file: 79-91 ms against 6.6 ms warm on mosey. With the two settings: 5-9 ms on both sides and 0 index syncs. The sync keeps mtime and size.
- Mount the copy at the host path (R3.5, untracked cache).

**Conflict policy:** host wins. The guest version is saved outside the tree and listed at exit. The person at the host must not lose work. Result per offset (negative = guest edit first; 2-4 trials per offset):

| Offset (ms) | Final content | Saved aside |
|---|---|---|
| -200, -50 | host (host edit is later) | none |
| -20 to +10 | host | guest version |
| +20 | host | **none: the later guest edit is lost** |
| +50, +200 | guest (guest edit is later) | none |

- No pair diverged.
- At +20 ms the guest wrote before it got the host change, so this is a real conflict. The detection missed it, and the guest edit is lost. The cause is not found. A resend acknowledgement, or a check of the guest base sequence number on every apply, should close it (ESTIMATE).
- Mutagen (CLAIMED, https://mutagen.io/documentation/synchronization/) uses a three-way ancestor snapshot. By default it leaves both sides and reports the conflict. The per-path sequence check plays the part of the ancestor here.

**Exit flush:**
- The agent drains, rescans and sends END. The host replies with a report and the conflict list.
- 200/200 guest files reached the host, and 50/50 host edits were kept.
- The drain takes 10-40 ms with no large data in flight, and 0.6-3 s with large data in flight.
- Host edits still in flight at exit stay on the host only. This is correct: the guest is gone.
- "Flushed" means visible on the host, the same as the bwrap backend. `syncfs` flushes all of `/home` (33-580 ms under load), so it is off by default.

**Compared with the live share (R3.5 hybrid):**

| | Live share (`cache=auto`, bridge) | Synced copy |
|---|---|---|
| Guest to host | write-through | about 21 ms (debounce) |
| Host to guest | up to 1 s attr timeout (CLAIMED, `cache=auto`); bridge event 0.7-1.0 ms | 34-38 ms median |
| Guest inotify | `IN_CLOSE_WRITE`, `IN_ATTRIB` only | all event kinds |
| git status, small-file reads | 14-16x host (R2.3); work-monorepo 1.39x | tmpfs speed (R2.3); work-monorepo 1.31x (proxy) |
| Start | no copy; virtiofsd spawn hides behind boot | erofs image: +58-142 ms host prep (ESTIMATE: hides behind boot if built in parallel) |
| Conflicts | none (one copy) | needs a policy; one open lost-update case |
| flock across the boundary | through FUSE | none; git locks excluded |
| Workspace virtiofsd | needed (R3.3 security mode) | not needed |
| New code | bridge about 300-400 lines | agent + host daemon, about 1.2k lines (prototype) |

Both designs meet decision 1. They differ in where the cost goes.

### R4.5 Policy per ecosystem

These are recommendations, not decisions. "Local" = guest tmpfs or a guest image, not seen by the host. "Cache" = a persistent per-project image (virtio-blk ext4).

| Ecosystem | Local | Persistent cache image | Must stay visible to the host | Notes |
|---|---|---|---|---|
| Zig | `.zig-cache` | global zig cache (`~/.cache/zig`: `p/`, `o/`, `z/`) | `zig-out` if the host runs the built binaries (open) | With `.zig-cache` on tmpfs, a new VM is close to cold (flong +5-10 s). Keep the VM up for each project, or put `.zig-cache` on the image. Seed `p/` so that `-Ddev` lazy deps resolve offline. |
| Go | none in-tree | GOCACHE, GOMODCACHE | sources only | The image is 7-8 s faster than virtiofs on mosey warm. Keep mtimes (e2e cache key). The module cache is read-only, so run `chmod -R u+w` before delete. Use `GOPROXY=off` and `GOTOOLCHAIN=local` offline. |
| Node / pnpm | `dist`, `build`, `coverage` per package | pnpm store (`pnpm_config_store_dir`; pnpm 11 ignores `npm_config_*`), `TMPDIR` (jest cache, node compile cache), corepack | `node_modules` (IDE, LSP, tsc, eslint on the host) | `node_modules` on tmpfs costs a full install on each run (work-monorepo 1.69x). Keep it in the synced copy or on the live share. The output dirs are per package, so the declaration needs globs. |
| Rust | `target` | `~/.cargo/registry` | none | Not measured in round 4. See R3.5 for cargo. |
| mise | none | mise task state (`--force` is needed for a fair rerun) | none | Share `~/.local/share/mise` read-only. Set `MISE_OFFLINE=1`. Use nix-ld for upstream binaries. |
| git | none | none | `.git` (synced or live) | Mount at the host path. In the guest set `checkStat=minimal` and `trustctime=false`. Never sync `*.lock`. |

General rules:
- A local dir must never be deleted on the host by a "clean" step.
- Tell the user which dirs the host cannot see (R3.7 Q4).
- A cache image must be made again after seeding. An old image lacked zwanzig, and the offline build failed.

### R4.6 What this means for the option families (not a decision)

- **Cross-family:**
  - On real checks, the VM cost comes from three things: vCPUs, a fixed cost per guest, and small-file reads. The VMM is not the main cause.
  - The layouts, the cache image, the synced copy and the guest fixes (IA32, COMPAT_32BIT_TIME, nix-ld, `/etc` links, `/dev/fd`, PID 1 reaping) do not depend on the VMM.
  - The default vCPU count matters: mosey cold is 1.17x the host but only 1.03x host-8cpu.
- **5.3 custom Zig VMM: still the strongest.**
  - The synced copy needs only a stream on the control channel (R3.4). It removes virtiofsd from the workspace path, so the virtio-mmio share penalty (R3.6) no longer touches the source.
  - New work: a writable virtio-blk for the cache image, the agent ported into the `zigkvm-ctl` agent, and the host sync daemon in Zig inside flong.
  - virtiofs may stay for read-only `/nix/store` and mise.
- **5.2 external VMM (CHV):** all of round 4 runs on it today. It is the fallback if 5.3 slips. Start and exit stay about 2x the Zig VMM (R3.1).
- **5.1 libkrun:** not tested. The synced copy would need a vsock stream and a guest agent. libkrun's TSI is not tested for this.
- **5.5 snapshot-first:** still on hold. Warm `.zig-cache` points to a long-lived VM for each project (a keep-alive, not a snapshot), or to a persistent output image. This is a new trade-off for flong.
- **Workspace design:** two candidates meet decision 1.
  - (A) Live share with `cache=auto` plus the bridge. It is simpler. git and small-file reads are slow.
  - (B) Synced copy on an erofs lower plus a tmpfs upper. It runs at local speed and gives full inotify. It needs a conflict policy and has no shared flock.
  - The real-build numbers do not separate them much. work-monorepo and git status (R2.3) favour B.

### R4.7 Open questions and next spikes

**Answered or changed**
- R3.7 Q2 (hybrid layout on real builds): partly answered on CHV. hybrid-cache is the best default for Go and Zig. plain is worst on output-heavy builds.
- R3.7 Q3 (vCPU and RAM): partly answered. 8 vCPUs give 1.03-1.10x host-8cpu cold on the Go projects.
- Decision 1: a synced copy can meet it (median 21 / 34-38 ms). Two gaps stay open (Q2, Q3).

**New open questions**
1. What do real builds cost with the real synced copy (erofs + tmpfs + agent on)? The `synced` rows are a proxy only.
2. Can a Zig host writer keep mass guest writes (untar, pnpm install, codegen) under 1 s at p90? Now: 1068 ms.
3. Why is the +20 ms concurrent guest edit lost with no saved copy? Why does erofs mode leave 1 difference (and once 3 files)? Add a resend acknowledgement or a periodic hash reconcile.
4. Long-lived VM per project, or a persistent `.zig-cache` / output image? What are the cost and the cleanup rules of each?
5. Must `zig-out` and similar dirs be visible to the host? If yes, sync them, which means large write volumes.
6. What goes into the snapshot: tracked files only, or also untracked files that are not ignored? How are ignored dirs that the host uses (`node_modules`) handled?
7. Where does the fixed in-guest cost of 0.4-0.6 s (dragoman warm) come from? Where does the up-to-3 s exit cost with large cache images come from?
8. Why did the mosey host-mode idle-hangup tests fail only on the host while other processes ran?
9. What are the default vCPU count and RAM? How do the VM modes behave under load, which hurts them more than the host?
10. flock across the boundary in the synced copy (git locks are excluded, the rest is open).
11. Cleanup on failure: the writeback runner leaked CHV, virtiofsd and `synchost.py` processes after the ext4 ENOSPC crash and the initrd failures. flong must own and reap every helper.
12. Kernel config: make IA32_EMULATION, COMPAT_32BIT_TIME, namespaces, seccomp and cgroups part of flong's pinned guest kernel.

**Next spikes (in order)**
1. **Real synced mode in the harness:** erofs lower, tmpfs upper and the agent on. Rerun the five real benches and a host-edit-during-build test.
2. **Host sync daemon in Zig:** mass-write lag, big files, and the conflict fixes (Q3). Repeat the conflict table at 20 trials per offset.
3. **Synced agent on the Zig VMM control channel:** measure status, exit and latency against CHV.
4. **Persistent output image:** `.zig-cache` on the cache image against a long-lived VM. Measure a new VM per command for flong.
5. **Writable virtio-blk in the Zig VMM** for the cache image.
6. **Node policy:** work-monorepo with `node_modules` in the synced copy, and a guest `pnpm install` through the sync.
7. **vCPU sweep on real checks:** 4, 8, 12 and 16 vCPUs, quiet and under `stress-ng`.
8. Open items from R3.7 (virtio-pci, close helper, rest of the VMM, kernel review) stay in their order after these.

Bench scripts (scratch paths of the original run; copies are in `spikes/realbuild/`, raw outputs in `spikes/round4-runs/`):
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/realbuild/harness/` (`run-in-vm.sh`, `run-on-host.sh`, `bench-modes.sh`, `common.sh`, `tools/vm-inner.sh`, `guest/`, `kconf/realbuild.config`, `README.md`)
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/realbuild/{flong,mosey,chase,dragoman}/bench.sh` (plus `mosey/state.sh`, `mosey/prep.sh`; the work-monorepo files are not kept)
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/realbuild/writeback/bench.sh` and `sync/` (`syncagent.c`, `synchost.py`, `syncrun.py`, `gdrv2.py`, `guest/srun.sh`, `initrd-init.c`)
- `/tmp/claude-1000/s/399488573919/scratchpad/microvm/realbuild/measure/driver.sh`

---

## 7. Sources

**flong** (read-only, commit 83e657c):
- `/home/dan/Projects/flong/DESIGN.md`: launch :16-71 and :2442-2492; numbers :1729-1765; spec :2371-2527.
- `src/launch.zig`, `src/launch/assemble.zig`, `src/spec.zig`, `src/init.zig`, `src/mount.zig`, `src/cgroup.zig`, `src/record.zig`, `src/launch/prepare.zig`, `cache.nix`, `tests/bench.nix`.

**VMMs:**
- https://github.com/firecracker-microvm/firecracker/blob/main/SPECIFICATION.md
- https://raw.githubusercontent.com/firecracker-microvm/firecracker/main/CHANGELOG.md
- https://github.com/firecracker-microvm/firecracker/blob/main/docs/snapshotting/snapshot-support.md (also random-for-clones.md, handling-page-faults-on-snapshot-resume.md, pmem.md)
- https://raw.githubusercontent.com/firecracker-microvm/firecracker/v1.16.1/docs/jailer.md
- https://github.com/firecracker-microvm/firecracker/issues/1180
- https://raw.githubusercontent.com/cloud-hypervisor/cloud-hypervisor/main/README.md (also docs/fs.md, docs/snapshot_restore.md)
- https://www.qemu.org/docs/master/system/i386/microvm.html
- https://mail-archive.com/qemu-devel@nongnu.org/msg632110.html
- https://lists.gnu.org/archive/html/qemu-devel/2018-11/msg05206.html
- https://lists.gnu.org/archive/html/qemu-devel/2015-05/msg04673.html
- https://documentation.ubuntu.com/server/explanation/virtualisation/qemu-microvm
- https://github.com/containers/libkrun (docs/networking.md, docs/security-model.md)
- https://phoronix.com/news/Synchronous-VirtIO-FS
- https://rywalker.com/research/libkrun
- https://chromium.googlesource.com/crosvm/crosvm/+/refs/heads/main/ARCHITECTURE.md
- https://kata-containers.github.io/kata-containers/design/virtualization
- https://github.com/openanolis/dragonball-sandbox
- https://github.com/rust-vmm/community
- https://github.com/tw4452852/zvm
- https://github.com/b0bleet/zvisor
- https://github.com/bobuhiro11/gokvm
- https://github.com/danthegoodman1/learningMicroVMs/pull/5
- https://github.com/danthegoodman1/learningMicroVMs/blob/main/fast-start/REPORT.md
- https://kvm-forum.qemu.org/2022/ (Bradford talk; the PDF now returns 404)

**Filesystem and network:**
- https://gitlab.com/virtio-fs/virtiofsd/-/raw/main/README.md
- https://docs.rs/crate/virtiofsd/latest (doc/migration.md)
- https://github.com/rhvgoyal/virtiofs-tests/tree/master/performance-results/feb-23-2021
- https://lkml.iu.edu/2502.0/06732.html
- https://microvm-nix.github.io/microvm.nix/shares.html
- https://raw.githubusercontent.com/microvm-nix/microvm.nix/main/CHANGELOG.md
- nixpkgs `nixos/modules/virtualisation/qemu-vm.nix` (local copy)
- https://passt.top/passt/about/
- https://developers.redhat.com/articles/2025/07/29/enable-rootless-vms-user-mode-networking-using-passt
- https://go-mod-viewer.appspot.com/github.com/rootless-containers/rootlesskit/v2@v2.3.4/docs/network.md

**Snapshots and prior art:**
- https://arxiv.org/abs/2102.12892
- https://infoscience.epfl.ch/record/283308/files/asplos21-reap.pdf
- https://www.sysnet.ucsd.edu/~voelker/pubs/faasnap-eurosys22.pdf
- https://docs.aws.amazon.com/lambda/latest/dg/snapstart.html
- https://docs.fly.io/reference/suspend-resume
- https://raw.githubusercontent.com/e2b-dev/infra/main/docs/ARCHITECTURE.md
- https://dev.to/codesandboxio/how-we-clone-a-running-vm-in-2-seconds-39m3
- https://modal.com/blog/mem-snapshots
- https://gvisor.dev/blog/2023/05/08/rootfs-overlay/
- https://gvisor.dev/blog/2023/06/27/directfs/

**Unikernels:**
- https://unikraft.org/docs/concepts/compatibility
- https://unikraft.org/docs/concepts/performance
- https://unikraft.org/blog/2025-05-15-multiprocess
- https://arxiv.org/abs/2104.12721
- https://github.com/unikraft/unikraft/pull/1986 (also /pull/1741, /pull/1742, /pull/1884, /pull/1963, /issues/1883)
- https://github.com/unikraft/unikraft/blob/staging/lib/posix-process/clone.c
- https://github.com/unikraft/app-elfloader
- https://unikraft.com/docs/features/scale-to-zero
- https://www.businesswire.com/news/home/20251009046776/en/
- https://www.infoq.com/news/2026/03/qcon-million-sandboxes-server
- https://github.com/cloudius-systems/osv/blob/master/README.md
- https://github.com/cloudius-systems/osv/wiki/OSv-Linux-ABI-Compatibility
- https://qemu.org/2020/11/04/osv-virtio-fs
- https://github.com/nanovms/nanos/blob/master/src/unix/thread.c
- https://dse.in.tum.de/wp-content/uploads/2024/10/socc24-uIO.pdf
- https://github.com/hermit-os/kernel
- https://github.com/hermit-os/uhyve/blob/master/README.md
- https://discuss.ocaml.org/t/mirageos-on-unikraft/16975
- https://people.cs.vt.edu/djwillia/papers/eurosys20-lupine.pdf
- https://arxiv.org/abs/2206.00789
- https://opensource.microsoft.com/blog/2024/11/07/introducing-hyperlight-virtual-machine-based-security-for-functions-at-scale/
- https://opensource.microsoft.com/blog/2025/02/11/hyperlight-creating-a-0-0009-second-micro-vm-execution-time/
- https://www.cncf.io/blog/2026/11/09/run-linux-applications-in-hypervisor-isolated-micro-vms-with-hyperlight/

**Other:** GitHub REST API (repository, release and language data), queried 2026-12-12.