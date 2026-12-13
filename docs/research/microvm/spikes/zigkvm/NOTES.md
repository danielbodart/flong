# Spike 3: a minimal Zig KVM VMM (zigkvm)

Goal: find the start-time floor for a KVM backend for flong.
All numbers are MEASURED here unless they are marked CLAIMED.
Host: NixOS, kernel 6.18.66, i9-12900K, 24 threads. No sudo.
Load warning: other agents built kernels during this spike. The load average was 2 to 38.
Phase numbers come from the quietest windows (load 2 to 7). Use `bench.sh` on a quiet host for the final numbers.

## Result

- zigkvm boots the trimmed 6.18 PVH vmlinux and runs `true` as the guest entrypoint.
- **Status at the host: about 6.9-8.9 ms** (medians of 15 in several windows, load 2-5). flong with bubblewrap takes 8.3-8.8 ms.
- **VMM process exit: about 23-28 ms.** The KVM teardown (`rcu_barrier`) adds about 17-20 ms after the status.
- **With a CLONE_VM helper that keeps the VM (`--defer-close`), exit is 7.1 ms.** The helper pays the teardown later.
- **Status over vhost-vsock instead of an I/O port: about 9.4-9.8 ms.** Exit is about 43-49 ms (vhost adds teardown).
- Code: `src/zigkvm.zig` 594 lines of code, `src/vsock.zig` 163. Static binary 79 KB. Guest init 42 lines, 9 KB.
- Compare round 1: CHV 36-40 ms, Firecracker cold 46-50 ms, Firecracker restore 11.2 ms to status.

## Where the time goes (default: 1 vCPU, 256 MiB anon THP RAM, split irqchip, load ~2)

Times are from the fork in the timing helper. MEASURED, median of 15.

| Phase | Ends at | Cost |
|---|---|---|
| fork + execve of the static VMM | 0.16 ms | 0.16 ms |
| open /dev/kvm, KVM_CREATE_VM, TSS, identity map | 0.27 ms | 0.11 ms |
| irqchip (split: KVM_ENABLE_CAP) | 0.28 ms | ~0.01 ms |
| guest RAM mmap (lazy) | 0.28 ms | ~0.01 ms |
| load vmlinux (8.3 MB PT_LOAD, pread) + initramfs + boot info | 2.03 ms | **1.75 ms** |
| memslot, KVM_GET_SUPPORTED_CPUID, KVM_CREATE_VCPU, CPUID, MSRs, regs | 2.26 ms | 0.23 ms |
| guest kernel, first KVM_RUN to /init | 7.12 ms | **4.9 ms** |
| /init: fork + exec `true` + wait, status to port 0xf4 | 7.17 ms | 0.05 ms |
| helper reads the status from the pipe | 6.9-7.2 ms | ~0 |
| VMM exit (close of the VM fd: rcu_barrier) | 23.4 ms | **~17-20 ms** |

- Guest kernel to /init by the guest's own printk clock: 3.7-5.4 ms (median of 9).
- With full irqchip + PIT: the guest takes about 1 ms more (IOAPIC setup, MMIO exits to the in-kernel IOAPIC).
- KVM_CREATE_PIT2 cost about 0.04 ms here. Round 1 had 2.8 ms (vmm-landscape). KVM_CREATE_VCPU cost about 0.1 ms.

## Findings

1. **No MP table costs about 3.5-4 ms in the guest.** MEASURED with a guest RIP profiler (`tools/prof.sh`).
   - Linux `smp_scan_config()` (arch/x86/kernel/mpparse.c:566) calls `early_memremap(base, length)` for every 16-byte step.
   - For the 64 KiB scan at 0xF0000 it maps and unmaps up to 16 pages 4096 times. The profile showed `native_flush_tlb_one_user`.
   - Fix: always write an MP table at 0x9fc00, also for one vCPU. The scan then stops at its second region.
   - Phase effect: guest-to-/init 8.7 ms -> 4.9 ms. `--no-mptable` keeps the slow path for comparison.
   - Firecracker always writes an MP table (CLAIMED from its source layout: arch/x86_64/mptable.rs). CHV and QEMU use ACPI.
2. **Boot MSRs matter.** Without IA32_MISC_ENABLE.FAST_STRING the guest prints "Disabled fast string operations".
   zigkvm sets it and MTRRdefType=WB, as Firecracker does. The A/B was too noisy to give a number.
3. **Guest RAM type:**
   - anon + MADV_HUGEPAGE (THP): the fastest.
   - anon without THP: guest phase +8 ms (more EPT faults).
   - memfd MAP_SHARED (what vhost-user needs): status +8-10 ms. The host has `shmem_enabled=never`, so memfd gets 4 KiB pages.
   - A fresh file on a `huge=always` tmpfs inside `unshare -Urm`: about +4 ms instead of +8-10 ms. Round 1 found the same on CHV.
   - MAP_HUGETLB / hugetlbfs: fails, `nr_hugepages=0`. Needs a system change (not done).
4. **Pre-faulting is bad:** MAP_POPULATE on 256 MiB costs about 40 ms (zeroing). Lazy faults touch only what the guest uses.
5. **Kernel by mmap (MAP_PRIVATE file pages) is worse:** load drops 1.75 -> 0.5 ms, but the guest phase grows by ~6 ms (4 KiB copy-on-write faults; alternatives patching writes to text).
6. **RAM size matters:** 64-256 MiB are the same. 1-2 GiB adds 7-8 ms to the guest phase (struct page init and buddy freeing).
7. **Interrupt controller variants (all reach /init and send the status):**
   - full (IRQCHIP + PIT2), nopit (IRQCHIP only, IOAPIC in the MP table, `no_timer_check`), split (LAPIC in KVM, no IOAPIC, `noapic`), none.
   - `none` boots `true` with no timer interrupt at all. jiffies do not advance. A real workload that sleeps would hang. Not usable.
   - split was the fastest in the phases (~1 ms less than full). virtio-mmio needs an IOAPIC, so a real VMM needs full/nopit, or split plus a userspace IOAPIC.
8. **2 vCPUs:** about +0.3-1 ms to status (AP bring-up). Exit is a little slower.
9. **KVM_IOEVENTFD/KVM_IRQFD before KVM_CREATE_VCPU made vCPU creation ~2.7 ms slower.** Register them after the vCPUs. Cause not traced.
10. **vhost-vsock teardown:** with vsock, exit is ~44-49 ms. `--defer-close` does not fix it: the vhost worker is a thread of the VMM process (6.x vhost_task). A reaper must also own the vhost fd (call VHOST_SET_OWNER in the helper).
11. **printk off** (`kernel-noprintk`): status 7.1 ms vs 6.9-8.9 ms with printk (load ~4). Gain is under 1 ms, inside the noise. Keep printk for debug.
12. The serial console costs a lot (each byte is a port exit). Use `zk_dmesg=1`: init reads the kernel log with syslog(2) and sends it on port 0xf6 after the status.

## What zigkvm does

- KVM: CREATE_VM, SET_TSS_ADDR, SET_IDENTITY_MAP_ADDR, irqchip mode, one memslot, CPUID from GET_SUPPORTED_CPUID (APIC id, hypervisor bit, TSC deadline), 2 MSRs, PVH entry state.
- PVH boot: ELF PT_LOAD by p_paddr, entry from the Xen note 18, hvm_start_info v1 with a 2-entry memory map, cmdline, one module (initramfs at top of RAM).
- MP table (processors, ISA bus, IOAPIC + 16 ISA IRQs when there is an IOAPIC).
- I/O ports: 0xf4 status (32-bit), 0xf5 phase markers, 0xf6 debug log, 8250 stub only with `--serial`. Other reads return 0xff.
- Exit: the VMM writes the 4-byte status to fd 3 and calls exit_group. No guest shutdown wait. `--wait-shutdown` waits for the triple fault (`reboot=t`).
- Options for every experiment (see the header of `src/zigkvm.zig`). Debug: `--phases`, `--profile US` (guest RIP sampling with SIGALRM + KVM_GET_REGS).
- vsock (stretch, works): virtio-mmio v2 registers in the VMM, data path in vhost-vsock, kicks through KVM_IOEVENTFD, interrupt through KVM_IRQFD on GSI 5. Host side: the VMM listens on AF_VSOCK and reads the status.

## What a real flong VMM still needs (ESTIMATE of added code)

- virtio-fs frontend to virtiofsd through vhost-user (the live workspace): the vhost-user protocol over a UNIX socket, memory table with fds (needs shared RAM: huge tmpfs file), vring setup, the same ioeventfd/irqfd wiring as vsock. About 600-900 lines. The virtio-mmio part exists in `vsock.zig`.
- Control channel over vsock: argv, env, stdio streams, signals, exit status, tty. The device works. The protocol and the guest agent are new: 500-1000 lines (host + guest).
- Network: vhost-net with a TAP in flong's netns, or passt/pasta over vhost-user. About 300-500 lines.
- Root filesystem: virtio-pmem or virtio-blk with erofs (the NixOS closure). About 200-400 lines for pmem.
- A real IOAPIC choice (full irqchip, or split + userspace IOAPIC), several devices, more than 3 GiB RAM (the PCI hole), virtio-mmio config in the cmdline.
- Hardening: seccomp for the VMM, checks on every guest-supplied address and length, no guest-controlled loops in the VMM.
- Teardown reaper (v2): a CLONE_VM helper that owns the VM fd, the vhost fds and the guest RAM.
- Guest kernel pinning: `kernel/kernel.nix` builds it from nixpkgs `linux_6_18` + `kernel/zigkvm.fragment` in ~2-3 min.
- Total with the above: about 3-4.5k lines. Round 1 estimated 5-8k.

## Files

| Path | What |
|---|---|
| `bench.sh` | The bench. `RUNS`, `WARMUP`, `ONLY=<regex>`. Builds with `build.sh` if needed. |
| `build.sh` | Builds zigkvm, tlaunch, init, true, the initramfs (and the kernel via Nix if missing). |
| `src/zigkvm.zig`, `src/vsock.zig` | The VMM. |
| `init/init.zig`, `init/true.zig` | Guest PID 1 and /bin/true. Static, no libc. |
| `tools/tlaunch.zig` | Timer: CLOCK_MONOTONIC, pipe on fd 3 for the status, pidfd for the exit. |
| `tools/phases.sh N [args]` | Median per phase. `KERNEL=` to change the kernel. |
| `tools/kinit.sh N [args]` | Median guest printk time of "Run /init". |
| `tools/prof.sh [args]` | Guest RIP profile, symbolized with System.map. |
| `tools/kvmconst.c`, `tools/vhostconst.c` | Check the ioctl numbers and struct sizes against the UAPI headers. |
| `kernel/kernel.nix`, `kernel/zigkvm.fragment` | Guest kernel: tinyconfig + fragment (no PCI, no ACPI, IOPL on). |
| `kernel/zigkvm-noprintk.fragment` | Same, with printk and 8250 off. |
| `out/` | Build outputs: `zigkvm`, `tlaunch`, `initramfs.cpio` (10 KB), `kernel` -> Nix store, `zig` -> Zig 0.15.2. |

Zig: `nixpkgs#zig_0_15` = 0.15.2, the same as flong (`mise.toml`, `native.nix` uses `pkgs.zig_0_15`).

## Bench scenarios

Every line has status and exit. Scenarios: zigkvm-true (full irqchip + PIT), -nopit, -splitirq, -noirqchip, -2cpu, -2cpu-splitirq,
-memfd, -nothp, -prefault, -kmmap, -128m, -2g, -nomptable, -nomsrs, -waitshutdown, -deferclose, -hugetmpfs (in `unshare -Urm`),
-vsock, -vsock-deferclose, -noprintk, -fastest (split irqchip + defer-close).
Smoke test (3 runs, load 13-17, noisy): every scenario ran and returned guest status 0.
