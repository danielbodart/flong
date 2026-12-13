# Spike 6: libkrun with a trimmed guest kernel

Status: research only. No design decision here.

Labels:
- MEASURED: measured by me on this desktop (i9-12900K, kernel 6.18.66, user dan, no sudo).
- CLAIMED: a source says it.

Host load during my runs: load average 8 to 40 (other agents ran in parallel).
Treat every MEASURED number as an upper bound. The bench agent runs `bench.sh` later on a quiet machine.
All smoke numbers below are medians of 3 runs.

## Result in one paragraph

A trimmed libkrunfw kernel cuts libkrun `true` from about 62 ms to about 35 ms (status), or about 29-32 ms without FUSE DAX.
Two launcher-side items gave as much as the kernel trim:
1. Grow the fd table before libkrun starts its threads. This removes a 12-25 ms `synchronize_rcu()` stall in the host (applies to the stock kernel too).
2. Turn off FUSE DAX in the guest (or give the device no DAX window). This saves about 4-6 ms.
The trimmed kernel exposes a race in libkrun's `init.krun`: the guest entrypoint loses stdout/stderr in 7-8 of 10 runs. A 20-line guest helper fixes it.
The bwrap overlay (flong shape) adds only 1-5 ms now, not 17 ms as in round 1.

## Versions (MEASURED, nixpkgs 2026-12-12)

- libkrun 1.17.4 (`/nix/store/jihl0kn1lfn9hdy4k1a6xym97khnzsyp-libkrun-1.17.4`), same as round 1.
- Stock libkrunfw 5.3.0, guest Linux 6.12.76, `libkrunfw.so.5.3.0` = 21.3 MB.
- Trimmed libkrunfw (same source, same 26 kernel patches, TSI included), `.so` = 10.2 MB.
  - `trim`: `/nix/store/nz774b7gldnan6bb7c7icb9i40chbkm2-libkrunfw-trim-5.3.0` (FUSE DAX on).
  - `trimnd`: `/nix/store/11nmbl175yhw1shnsd7r1avlkjikfx80-libkrunfw-trim-nodax-5.3.0` (FUSE DAX, ZONE_DEVICE, memory hotplug off).
- Build time: about 1.5 min per variant (`-j24`).

## How the trimmed libkrunfw is built

File: `nix/libkrunfw-trim.nix`. It is `pkgs.libkrunfw.overrideAttrs`:
- The libkrunfw Makefile copies `config-libkrunfw_x86_64` to `.config`, then runs `olddefconfig`.
- The override replaces the copy with `make tinyconfig` + `scripts/kconfig/merge_config.sh -m .config <fragment>`. `olddefconfig` still runs after.
- All libkrunfw patches stay (TSI, "do not panic when init dies", vsock dgram, DAX fixes).
- `postInstall` copies the final `.config` to `$out/kernel.config`. It fails the build if a required option is missing (virtio-mmio, cmdline devices, virtio-console, virtio-fs, FUSE, vsock, TSI, INET, UNIX, devtmpfs, tmpfs).

Build command:
```
nix build --impure -f nix/libkrunfw-trim.nix --argstr fragment $PWD/kconf/krun-trim.config -o result-trim
nix build --impure -f nix/libkrunfw-trim.nix --argstr fragment $PWD/kconf/krun-trim-nodax.config --argstr tag trim-nodax -o result-trim-nodax
```

Fragment `kconf/krun-trim.config` (based on `chv-qemu/kconf/micro.config`). Differences for libkrun:
- No ACPI, no PCI. libkrun x86_64 uses an MP table and virtio-mmio devices from the kernel command line.
- Kept: virtio-mmio, virtio-console (hvc0 and the krun-std* ports), virtio-fs, FUSE (+DAX in `trim`), vsock, TSI, INET, IPv6, UNIX, virtio-blk, virtio-net, erofs, overlayfs, tmpfs, devtmpfs (+auto mount), namespaces, cgroups (memcg, pids, cpu), seccomp filter, NO_HZ_IDLE.
- Removed: virtio-balloon (free page reporting), virtio-rng, DRM/virtio-gpu, input, VT, i8042, serial 8250, RTC, PTP, ext4, xfs, btrfs, device mapper, loop, SELinux, BPF syscall, kallsyms, modules.
- `reboot=k` still works without an i8042 driver. The guest writes to port 0x64, and libkrun emulates that port.
- tinyconfig also turns off the guest-side CPU mitigations (PTI, retpoline). This affects isolation between processes inside one guest only. Decide this later.

How libkrun picks the kernel: `libkrun.so` has `NEEDED libkrunfw.so.5` and a RUNPATH. `LD_LIBRARY_PATH=<trim>/lib` wins over RUNPATH. libkrun then `dlopen`s the same soname and gets the loaded copy. MEASURED: guest `uname -r` = `6.12.76-kruntrim`.

## How libkrun reports the exit status (source: libkrun 1.17.4 `init/init.c`, `src/vmm/src/lib.rs`, `src/devices/src/virtio/fs/linux/passthrough.rs`)

1. `init.krun` (guest PID 1) waits for the entrypoint, then calls `ioctl(open("/"), KRUN_EXIT_CODE_IOCTL=0x7602, code)`.
   This works only if the root is virtiofs. With a block-device root there is no exit code (the VMM exits 0).
2. The in-process virtiofs server stores the code in an `AtomicI32`.
3. `init.krun` returns. The patched guest kernel does an orderly reboot (`reboot=k`, port 0x64).
4. libkrun's i8042 emulation signals `exit_evt`. The VMM thread reads the atomic and calls `libc::_exit(code)`.
5. The host sees the code only as the VMM process exit status. libkrun has no callback or fd for it. (`krun_get_shutdown_eventfd` is host-to-guest only.)

How I get the "status" number without patching libkrun:
- `libkrun.so` imports `_exit@GLIBC_2.2.5` dynamically (MEASURED with `nm -D`).
- `src/krun-st.c` defines `_exit` in the executable. ELF symbol interposition makes libkrun call it.
- My `_exit` writes `S <code>\n` to fd `$KRUN_STATUS_FD`, then calls `exit_group(code)`.
- `src/tlaunch.c` passes a pipe as fd 3 and timestamps the line with CLOCK_MONOTONIC. It also passes through bwrap (bwrap keeps inherited fds and the environment).
- So "status" = the moment libkrun itself knows the code, before the kernel tears down the VMM process.
- flong can use the same trick in production: it is two small functions, no libkrun change.
- Alternatives (not built): a guest wrapper that writes the status to a vsock port (`krun_add_vsock_port` maps it to a host unix socket), or a console marker on the krun-stdout port. Both need a guest-side wrapper and cost one more exec through virtiofs.

## Finding 1: fd table growth stalls the virtiofs root open (MEASURED)

- strace of one stock-launcher run: `dup(63)` on the main thread took 16.9 ms. At the same time, the virtiofs worker's `openat(rootdir)` waited 16.9 ms. The guest waited for that FUSE reply.
- Cause: the fd count passes 64 (NR_OPEN_DEFAULT) after libkrun has started threads. The kernel grows the fd table with `synchronize_rcu()` when `files->count > 1` (fs/file.c `expand_fdtable`). An RCU grace period on this host is 12-25 ms.
- Fix: in the launcher, before `krun_create_ctx`, do `dup2(2, 255); close(255);`. The table grows while the process has one thread, so there is no grace-period wait. The table does not shrink.
- Effect (smoke, medians of 3): stock 72 -> 62 ms; trim 53-63 -> 35 ms. Guest printk: stock "Mounted root" moved from 49.7 ms to 25.9 ms.
- This probably also explains part of round 1's virtiofs gap ("24.7 ms root mounted, 36.4 ms devtmpfs mounted").
- `KRUN_NO_FDPREGROW=1` turns the fix off (bench scenarios `*-nofdpre`).

## Finding 2: stdout/stderr race in init.krun with a fast kernel (MEASURED)

- Symptom: with the trimmed kernel, `echo hi` in the guest printed nothing in 7 of 10 runs (trim) and 8 of 10 (trimnd). Stock: 10 of 10 OK. Errors were "write error: Bad file descriptor".
- Cause:
  - The kernel boots so fast that hvc0 is not registered when it opens `/dev/console` ("Warning: unable to open an initial console" at 16.5 ms; "console [hvc0] enabled" at 18.1 ms, after `Run /init.krun`). So PID 1 starts with no fds 0-2.
  - `init.krun` `setup_redirects()` scans `/sys/class/virtio-ports` once. The krun-stdin/stdout/stderr ports are added later by the host through the virtio-console control queue. It finds none, so the entrypoint inherits no stdio.
- Workaround: `src/krun-redir.c` (static musl, built with `zig cc`). Entrypoint is `/krun-redir N prog args`. It waits until N krun-std* ports exist (sysfs name + /dev node), opens them on fds 0/1/2, then execs prog. The host knows N (the number of its stdio fds that are not ttys).
- Result: 10 of 10 OK for every kernel. In my runs the ports were already there when krun-redir ran (0 spins), because the extra exec takes long enough. Cost: about 0-2 ms (smoke: krun-trim-redir-true 35.8-37.6 ms vs krun-trim-true 35.5-35.6 ms).
- Real fix: `init.krun` should wait for the ports, or flong should ship its own guest init. libkrun 1.17.4 always injects `/init.krun` as PID 1, so flong's code would run as its child.

## Finding 3: FUSE DAX costs boot time (MEASURED)

- libkrun gives every virtiofs device a 512 MiB DAX window ("virtiofs virtio3: Cache len: 0x20000000").
- With FUSE_DAX in the guest, the driver maps the window with ZONE_DEVICE pages at probe time.
- Guest printk "Run /init.krun": stock 28.2 ms, trim 18.0 ms, trimnd 14.4 ms (one run each, after the fd fix).
- Smoke status: trim 35.5-35.6 ms, trimnd 29.2-32.2 ms.
- Trade-off: round 1 and the chv-qemu spike show DAX helps large reads and page-cache sharing. For short jobs, no DAX is faster. libkrun API `krun_add_virtiofs2(ctx, tag, path, shm_size)` sets the window size for extra devices; I did not find an API for the root device in 1.17.4.

## Finding 4: guest RAM size (MEASURED, trimnd, 3 sets of 5)

- 128 MiB: 24-30 ms. 512 MiB: 28-34 ms. About 3-4 ms less with 128 MiB (memmap init for fewer pages).

## Finding 5: bwrap overlay (flong shape) is cheap now (MEASURED)

- trim-ws 33.7-37.3 ms vs trim-bwrap-ws 34.9-40.6 ms; stock-ws 58.8-61.4 vs stock-bwrap-ws 60.5-66.0.
- Round 1 measured +17 ms for bwrap. I did not find why the gap is smaller now. Possible reason: round 1 ran at higher load.

## Finding 6: libkrun exit is usually fast after the status (MEASURED, not explained)

- With libkrun, waitpid returned 0.1-1.4 ms after the status line in 12 of 12 runs (trim). In smoke sets, a 20-26 ms gap appeared in some runs (for example stock-ws exit 84.7 vs status 58.8).
- With a minimal KVM program (`kvmexit/kvmexit.c`: create VM, 512 MiB, run one instruction, `_exit`), exit always took 13-35 ms after the status. This is true for plain, irqchip, irqfd, ioeventfd, PIT2, and a vCPU thread blocked in HLT.
- strace of libkrun exit: `exit_group` at +0 ms, last thread gone at +0.3 ms.
- I do not know why libkrun usually skips the ~20 ms `rcu_barrier` cost. I could not trace the host kernel without root. The bench agent should look at the "exit" columns on a quiet host.

## Smoke numbers (MEASURED, RUNS=3, load 8-21, ms)

Status = spawn to exit status at host. Exit = spawn to waitpid of VMM (or bwrap). 1 vCPU, 512 MiB unless noted. Virtiofs root = copy of round 1 closure (bash + coreutils).

| Scenario | status median | exit median | notes |
|---|---|---|---|
| krun-stock-true | 62.3-62.8 | 63.0-81.0 | stock libkrunfw, with fd fix |
| krun-trim-true | 35.5-35.6 | 35.7-35.9 | |
| krun-trim-ws | 33.7-37.3 | 34.1-37.5 | + virtiofs workspace, krun-mnt |
| krun-trim-bwrap-ws | 34.9-40.6 | 35.4-41.2 | bwrap overlay root + ws bind, VMM inside bwrap |
| krun-stock-ws | 58.8-61.4 | 61.7-84.7 | |
| krun-stock-bwrap-ws | 60.5-66.0 | 62.8-66.3 | |
| krun-trimnd-true | 29.2-32.2 | 29.3-32.4 | no FUSE DAX |
| krun-trimnd-ws | 30.4-33.9 | 30.6-34.2 | |
| krun-trimnd-bwrap-ws | 32.5-37.4 | 33.1-37.9 | |
| krun-trimnd-true-m128 | 26.9-29.2 | 27.1-29.4 | 128 MiB |
| krun-trim-redir-true | 35.8-37.6 | 36.1-37.9 | stdout workaround |
| krun-stock-true-nofdpre | 68.7-72.3 | 72.3-89.8 | round 1 launcher behaviour |
| krun-trim-true-nofdpre | 53.0-63.1 | 53.2-63.3 | |

Round 1 for reference (quiet host, 20 runs, process end): libkrun virtiofs root 60-61 ms; in bwrap 77-79 ms.

Where the rest of the time goes (trimnd, ~29 ms): host setup to first KVM_RUN about 7 ms (round 1 strace; dlopen, KVM_CREATE_VM, PIT, irqfds, vCPU), guest kernel to `/init.krun` about 14 ms, then init.krun + exec of the entrypoint through virtiofs.

## Ideas not tried

- Smaller host setup (7 ms): fewer virtio devices (balloon, rng, vsock when not needed), libkrun build without unused features.
- `krun_set_kernel` with an external vmlinux (loses nothing if it is built from the same patched source).
- Own guest init instead of `init.krun` (needs a libkrun change or newer API); it would fix the stdout race and skip the fork.
- libkrun 1.19 / 2.0 (main) may have changed init, exit reporting or DAX defaults. Not checked.

## Files

- `bench.sh`: benchmark. `RUNS=3 ./bench.sh` for a smoke test. `./bench.sh krun-trim-true` runs one scenario.
- `nix/libkrunfw-trim.nix`: libkrunfw override.
- `kconf/krun-trim.config`, `kconf/krun-trim-nodax.config`: kernel fragments.
- `result-trim`, `result-trim-nodax`: build outputs (GC roots); `kernel.config` inside each.
- `src/krun-st.c`, `krun-st`: launcher with `_exit` interposition and fd table pre-grow. Options `-v tag=dir -c cpus -m mib -w dir -e K=V`.
- `src/tlaunch.c`, `tlaunch`: timing helper (status and exit, CLOCK_MONOTONIC).
- `src/krun-redir.c`, `bin/krun-redir`: guest stdio race workaround. `bin/krun-mnt`: round 1 mount helper, rebuilt.
- `rootT/`: guest root (copy of `libkrun/rootA` + `/krun-mnt` + `/krun-redir`). `ws/`: workspace.
- `kvmexit/kvmexit.c`: KVM exit-cost probe.
- `kmsg2-{stock,trim,trimnd}.txt`: guest boot logs (fd fix on). `kmsg-*.txt`: same without fd fix. `strace-trim.txt`: host strace without fd fix.
- `gcroots/`: GC roots for libkrun, stock libkrunfw, bwrap, guest env.
