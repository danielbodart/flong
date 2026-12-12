# Spike: libkrun as a flong microVM backend

Status: pure research. No design decision here.
All numbers: MEASURED = by me on this desktop (24 cores, kernel 6.18.66, /dev/kvm rw, rootless).
Host load during the measurements was high (load average 10 to 80) because other spikes ran in parallel.
Treat every MEASURED number as an upper bound. The bench agent runs `bench.sh` later on a quiet machine.

## Versions (nixpkgs, 2026-12-12)

- libkrun 1.17.4 (`/nix/store/jihl0kn1lfn9hdy4k1a6xym97khnzsyp-libkrun-1.17.4`)
- libkrunfw 5.3.0: guest kernel Linux 6.12.76, inside `libkrunfw.so.5.3.0` (21 MB).
- krunvm 0.2.4, muvm 0.6.0, crun 1.27.1 (built `+LIBKRUN`, ships a `krun` binary).
- nixpkgs `libkrun` defaults: `withBlk = false`, `withNet = false`, no GPU, no sound, no timesync.
  So `krun_add_disk*`, `krun_set_root_disk_remount` and virtio-net are NOT in the default .so (link error).
  I built `libkrun.override { withBlk = true; withNet = true; }` (`src/libkrun-blk.nix`, about 4 min). Result: `/nix/store/kf6v0404al6ya9l7sajjc3wxm593yxdr-libkrun-1.17.4`.

## What works (all rootless, no sudo)

| Route | Result |
|---|---|
| C launcher `krun-run` (krun_create_ctx, krun_set_root, krun_add_virtiofs, krun_set_exec, krun_start_enter) | works, `true` and `ls` of host dir |
| Zig launcher `krun-zig` (`@cImport("libkrun.h")`, Zig 0.16) | works, exit code of guest propagates (`false` -> 1) |
| Nix closure as root: `nix copy --to local?root=$DIR` + `bin` symlink | works, 0.5 s to copy 63 MB, 15 store paths |
| Nix closure as root, no copy: bwrap tmpfs root + `--ro-bind` of each closure path | works |
| bwrap (flong-style) overlay root + bind workspace, then libkrun inside bwrap | works, see below |
| erofs root image via virtio-blk + `krun_set_root_disk_remount` (needs BLK build) | works, root is read-only |
| crun `krun` handler, rootless OCI bundle, bind mount of workspace | works |
| muvm | works, but slow (desktop/GPU oriented, see below) |
| krunvm | NOT tried: it needs buildah and OCI images from a registry. It is only a CLI over libkrun. |

## How libkrun boots (facts from source `init/init.c`, `src/libkrun/src/lib.rs`)

- `krun_start_enter` never returns on success. The VMM calls `exit()` with the guest exit code
  from a VMM thread; `atexit` handlers did not run in my test. flong must fork (or exec a helper) per VM.
- The kernel is inside libkrunfw.so. libkrun maps it directly as guest memory slot 1 (21 MB). No kernel file on disk, no decompression.
- Guest PID 1 is `/init.krun`. The virtiofs passthrough server injects it as a virtual file in the root. The rootfs needs no init.
- init mounts /dev, /proc, /sys, cgroup2, devpts, /dev/shm, brings up `lo`, chdir to KRUN_WORKDIR, forks, execs the entrypoint, waits, sends the exit code to the VMM with an ioctl on the virtiofs root.
- Extra virtiofs tags (`krun_add_virtiofs`) are NOT mounted by init. You need a guest-side mount. I wrote `src/krun-mnt.c` (static musl, 18 KB): `krun-mnt tag:/dir + prog args`.
- argv and env go on the kernel command line (`KRUN_INIT=... -- "arg1" "arg2"`).
  - A literal `--` argument cuts off all later arguments.
  - An argument with a space and a `"` (e.g. `bash -c 'echo "a b" c'`) breaks.
  - Limit: CMDLINE_MAX_SIZE 64 KiB on x86_64, 2048 bytes on aarch64 (source `src/arch/src/*/layout.rs`).
  - Workaround: do not call `krun_set_exec`; write `/.krun_config.json` (OCI process JSON: args, env, cwd) into the root. init reads it. crun does this.
- crun writes `/.krun_config.json` into the rootfs as read-only and fails on the next run if it is still there. So the rootfs must be fresh per run (overlay).
- `krun_set_mapped_volumes` is "NO LONGER SUPPORTED" on Linux. The header says: "on Linux use user_namespaces and bind-mounts instead".

## Security model (CLAIMED, libkrun README, https://github.com/containers/libkrun#security-model)

- "both the guest and the VMM pertain to the same security context".
- virtio-fs: libkrun "does not provide any protection against the guest attempting to access other directories in the same filesystem, or even other filesystems in the host. A mount point isolation mechanism from the host should be used".
- TSI (default networking when no NIC): guest AF_INET sockets become sockets of the VMM process.
  MEASURED: a guest with only `lo` fetched `http://127.0.0.1:18765/x` from a host-loopback python server. So the guest reaches whatever the VMM's network namespace reaches.
- Consequence for flong: the VMM must run inside flong's existing bwrap/userns/netns/seccomp sandbox. libkrun gives the hardware boundary for the kernel; bwrap still gives the filesystem and network boundary for the VMM.

## flong fit: bwrap outside, libkrun inside (MEASURED, works)

```
bwrap --ro-bind /nix /nix --dev /dev --dev-bind /dev/kvm /dev/kvm --proc /proc --tmpfs /tmp \
  --overlay-src rootA --tmp-overlay /vmroot --bind ws /vmroot/work \
  --ro-bind krun-run /krun-run --unshare-all --die-with-parent \
  /krun-run /vmroot -- /bin/bash -c '...'
```

- Order matters: `--dev /dev` before `--dev-bind /dev/kvm`, else KVM open fails (`Error creating the Kvm object: Error(2)`).
- The virtiofs server follows the mounts inside the bwrap mount namespace: the overlay root and the workspace bind both appear in the guest. No guest mount helper and no second virtio device needed.
- Guest is uid 0. Files it writes appear on the host as uid 1000 (dan). Writes to /tmp in the guest go to the tmpfs overlay and vanish. Writes to /work land in the host workspace.
- `--unshare-all` gives the VMM an empty netns, so TSI has no network. flong's netns/forwarding would give the VM its network.
- bwrap adds about 10 ms (bwrap-only run: 9 to 11 ms; bwrap+krun vs krun: same order).
- Without the overlay, the guest writes into the root dir on the host (MEASURED: `touch /nix/store/x` in guest created `rootA/nix/store/x`).

## Timings

End to end: VMM process start until exit, 1 vCPU, 512 MiB, entrypoint `/bin/true`.

| Scenario (bench.sh name) | MEASURED, smoke runs at load 10 | notes |
|---|---|---|
| krun-true | 58 to 60 ms median of 3; 68 to 80 ms in 8-run sets at load 23 to 26 | virtiofs root (copied closure) |
| krun-true-virtiofs-workspace | 62 to 82 ms | second virtiofs device + krun-mnt |
| krun-zig-true | 58 to 60 ms | same as C |
| krun-bwrap-overlay-workspace | 79 to 82 ms | flong-shaped |
| krun-erofs-root | 63 to 80 ms | virtio-blk erofs, BLK build |
| krun-erofs-root-virtiofs-workspace | 60 to 81 ms | |
| crun-krun-true (krun.cpus=1, krun.ram_mib=512) | 94 to 102 ms | crun default is min(host CPUs,16) vCPUs and 1024 MiB: 460 to 480 ms |
| muvm-true (-c 0) | 650 to 690 ms | default all CPUs: 860 to 990 ms; starts passt, udev, netlink setup, GPU fallback |

Breakdown of one krun-true run (MEASURED):

- Host, from strace: execve to first KVM_RUN = 7.6 ms (dlopen, KVM_CREATE_VM, memory slots, vCPU setup). VMM setup is cheap.
- Guest kernel: printk time at `Run /init.krun` = 38 to 45 ms. Gaps: about 11 ms early (mem init), 17.6 ms "Free page reporting", 24.7 ms root virtiofs mounted, 36.4 ms devtmpfs mounted.
- Guest `/proc/uptime` at the entrypoint: 0.04 to 0.05 s.
- Shutdown after `true` exits: under 1 ms on host (exit-code ioctl, then `exit_group`).
- The rest is guest userspace through virtiofs: every exec path lookup is a FUSE round trip to the VMM thread.
- VMM max RSS: 57 MB for `true` (GNU time).
- Host threads: about 10 (vCPU, fs worker, console, vsock, balloon, rng, ...).

Scaling (MEASURED, noisy, load 11 to 17; medians of 6):

- vCPUs: 1 -> 154 ms, 2 -> 180, 4 -> 299, 8 -> 350, 16 -> 621. Each vCPU costs boot time (SMP bring-up). Use 1 vCPU for short jobs.
- RAM: 128/512/2048 MiB about the same; 8192 MiB about +150 ms. An earlier set at lower load: 64 MiB 74, 512 MiB 80, 2048 MiB 103 ms.

Filesystem micro-benchmark (MEASURED, one run each, load about 25):

| op | host | virtiofs ws (guest) | erofs root + virtiofs ws | bwrap overlay, ws in root virtiofs |
|---|---|---|---|---|
| cat 2000 small files | 0.022 s | 0.388 s | 0.475 s | 0.498 s |
| ls -l 2000 files | 0.025 s | 0.101 s | 0.087 s | 0.186 s |
| cat 256 MiB file | 0.005 s (page cache, splice) | 0.188 s | 0.193 s | 0.224 s |
| write 2000 small files | 0.048 s | 0.520 s | 1.260 s | 0.719 s |

Small-file metadata on virtiofs is 10x to 20x slower than host. libkrun gives each virtiofs device a 512 MiB DAX window by default ("virtiofs virtio3: Cache len: 0x20000000"); `krun_add_virtiofs2` sets its size.

## Guest kernel (libkrunfw)

- 6.12.76, built by libkrunfw, has: virtiofs, fuse, overlay, erofs, ext4, xfs, btrfs, vfat, tmpfs, cgroup2, bpf, selinux.
- Has TSI patches (needed for vsock networking without a NIC). A custom kernel via `krun_set_kernel` loses TSI unless patched.
- Cmdline: `reboot=k panic=-1 panic_print=0 nomodule console=hvc0 rootfstype=virtiofs rw quiet no-kvmapf init=/init.krun`.
- Kernel boot (about 38 ms) is the biggest single cost. A slimmer libkrunfw config is the obvious place to look (not tried).

## Ideas not tried (for the design phase)

- Slim libkrunfw kernel config (fewer subsystems, no btrfs/xfs/selinux) to cut the 38 ms.
- Read-only erofs root + guest tmpfs overlay: needs a small custom init step (init.krun does not do it).
- `/.krun_config.json` instead of `krun_set_exec` to avoid cmdline quoting limits.
- Pre-warmed VM pool: libkrun has no snapshot/restore (no `snapshot` code outside rutabaga_gfx).
- virtio-net + passt vs TSI inside flong's netns.
- Seccomp on the VMM process (flong already has profiles); the VMM needs KVM ioctls, eventfd, epoll, file syscalls for virtiofs.

## Files

- `bench.sh` - benchmark (8 scenarios). `RUNS=3 ./bench.sh` for a smoke test.
- `src/krun-run.c` - C launcher (`-v tag=dir`, `-c cpus`, `-m mib`, `-w workdir`, `--`).
- `src/krun-disk.c` - erofs block-root launcher (links BLK build).
- `src/krun-time.c` - instrumented launcher.
- `src/krun-mnt.c` - guest-side virtiofs mount helper (static musl, built with `zig cc`). Separator is `+`, not `--`.
- `zig/krun.zig` - Zig launcher.
- `src/flake-free-env.nix` - guest buildEnv (bash + coreutils). `src/libkrun-blk.nix` - BLK+NET libkrun.
- `rootA/` - root dir (copied closure). `rootC/` - copy for crun. `root.erofs` - erofs image of rootA (69 MB, 0.24 s to build).
- `bundle-true/config.json` - crun krun OCI bundle. `gcroots/` - GC roots of the store paths bench.sh uses.
- `kmsg1.raw`, `strace1.rel` - boot traces.
