# Spike: hybrid workspace layouts and a host-to-guest inotify bridge (Cloud Hypervisor)

Status: research only. Numbers are MEASURED on this machine unless a label says CLAIMED.
Other agents built and benched at the same time (1-minute load 3-15 outside our own LOAD=1). Treat all timings as rough.

## Summary

1. **Hybrid layouts fix builds.** With the outputs on guest-local storage, zig build is 1.08-1.10x the host (one live share: 1.72x with `--writeback`, 2.43x without). npm `rm -rf node_modules` goes from 6-7x to 0.3-0.5x (tmpfs, overlay) or 1.3x (xfs).
2. **New correctness bug: `virtiofsd --writeback` is not live.** The guest keeps its cached file size. A host in-place edit that changes the size is not seen: the guest reads the old length for 4+ s (until the inode is evicted). Atomic saves (write a temp file, rename) are seen. Round 2 recommended `--writeback`; that is wrong for a live workspace.
3. **The hybrid removes the need for `--writeback`.** Without it, the hybrid layouts are as fast as with it (zig 1.08-1.10x, cargo 1.29-1.34x). So: source on `cache=auto` without writeback, outputs on guest-local storage.
4. **cargo and npm ci stay at 1.3-1.5x** in every layout. The cause is the vCPU count, not the share: with 8 vCPUs, cargo on the tmpfs layout is 1.14x (4 vCPUs: 1.34x).
5. **No layout helps `git status`** on the 56k-file repo (14-23x). git's untracked cache fixes most of it: cold 0.46-0.68 s, warm 0.04-0.11 s (plain: 2.4-2.9 s). The guest must mount the workspace at the host path, or git rewrites the host index.
6. **Layout (c), a second virtiofs share for outputs, does not help.** It is as slow as one share (zig 1.67x).
7. **The inotify bridge works.** Host edit to guest inotify event: 0.8-1.1 ms median, 1.0-1.6 ms p90 (quiet). Without the bridge, no event arrives. `zig build --watch` in the guest rebuilds after a host edit in 211 ms (host: 217 ms).
8. **Start cost of the layouts is small.** tmpfs and overlay add 0-1 ms to status, a second virtiofsd 1-1.5 ms, the vsock device for the bridge 2-3 ms. A virtio-blk scratch disk adds 3.5-6 ms; mkfs in the start path adds another 1-9 ms (ext4 about 8-9 ms, xfs about 1-7 ms).

## Files (all under this directory)

| Path | What |
|---|---|
| `bench-hybrid.sh` | Workload bench (benchScript). Prints `<metric> <layout> median_s=<n> min_s=<n> runs=5`. Env: `RUNS`, `WORKLOADS`, `LAYOUTS`, `LOAD=1`, `SRC_WB` (default 0), `CPUS`, `MEM_MIB`, `IMG_GIB`, `KEEP_LOGS`, `VERBOSE`. |
| `ratios.sh` | Makes a ratio-to-host table from a `bench-hybrid.sh` output. |
| `bench.sh` | Start-time bench (2 warm-ups + 20 runs per scenario, status and exit). |
| `tools/vmt.c` | Timer. Copy of `remeasure/tools/vmt.c` plus `--vfs2` (second virtiofsd) and `--pre` (a command in the timed region, for mkfs). |
| `start/init.c`, `start/initramfs.cpio` | Start-bench guest PID 1: mounts the layout, runs `/bin/true`, writes `@FLRC=<n>` to ttyS0. Rootfs = `remeasure/chvq/rootfs` with this init. |
| `out/vmlinux` | Workload kernel: round 2 `workspace` kernel + `kconf/hybrid.config` (ext4, xfs). Full config: `kconf/vmlinux.config`. |
| `out/vmlinux-micro` | Start kernel: tinyconfig + `chv-qemu/kconf/micro.config` + `kconf/hybrid.config` + `kconf/micro-hybrid.config` (inotify). Full config: `kconf/vmlinux-micro.config`. |
| `ws/` | Copy of the round 2 workspace (flong copy, zgc, nixpkgs, crate, npmproj). |
| `bridge/hwatch.c` | Host watcher: recursive inotify, sends changed paths over CHV hybrid vsock. 114 lines. |
| `bridge/gbridge.c` | Guest helper: makes the guest kernel emit local fsnotify events. 93 lines. |
| `bridge/gwatch.c` | Test watcher in the guest: plain inotify, reports events and file content to the host. |
| `bridge/bridge-bench.py` | Edit-to-guest-event latency bench (`N`, `WB`, `BRIDGE`, `SHOW_STALE`). |
| `bridge/zwatch-bench.py` | End-to-end `zig build --watch` bench, guest vs host. |
| `bridge/wbcheck.sh` | Shows the `--writeback` size bug. |
| `bridge/ovlcheck.sh` | Shows what layout (d) does with host and guest writes. |
| `bridge/fsmcheck.sh`, `bws/.bridge/fsm.sh` | git untracked cache and fsmonitor test in the guest. |
| `bws/` | Share for the bridge tests (flong copy, nixpkgs copy, `hello/` zig project, test dir `t/`). |
| `run/*.txt` | Raw outputs: `quiet.txt`, `load.txt` (source with writeback), `quiet-nowb.txt`, `load-nowb.txt`, `cpus8.txt`, `start1.txt`, `start2.txt`, `bridge.txt`. |

Rebuild:
1. Workload kernel: copy the round 2 kernel tree. Run `merge_config.sh -m .config kconf/hybrid.config`, `make olddefconfig`, `make -j16 vmlinux` in `nix develop nixpkgs#linux`. About 1 min.
2. Start kernel: the same tree, `make tinyconfig`, merge `chv-qemu/kconf/micro.config kconf/hybrid.config kconf/micro-hybrid.config`, `make olddefconfig`, `make vmlinux`.
3. C tools: `zig cc -target x86_64-linux-musl -static -O2 -o <x> <x>.c` (Zig 0.15.2). `gbridge.c` and `gwatch.c` must include `sys/socket.h` before `linux/vm_sockets.h`.
4. Start initramfs: copy `remeasure/chvq/rootfs`, put `start/init` in as `/init`, add `/run`, `find . | cpio -o -H newc --owner=0:0`.
5. Workspace: `cp -a workspace/ws ws`. Run `git status` once on the host in `ws/nixpkgs` (the copy changes inode numbers).

## Setup of the workload bench

- VM: CHV 53.1, 4 vCPUs, 8 GiB memfd (`shared=on`), round 2 erofs guest root on virtio-blk, `out/vmlinux`.
- Main share: virtiofsd 1.13.3 `--cache=auto --sandbox=namespace`, plus `--writeback` when `SRC_WB=1`.
- Times are in-guest wall times of the command only. VM boot, mounts and mkfs are not in them. Each run boots a new VM.
- The layout mounts run before the timer (1-11 ms in the guest; see the `# setup` lines).
- `npm_rm` removes the contents of `node_modules`, on every layout and on the host. A mount point itself cannot be removed. Round 2 used `rm -rf node_modules`.
- `LOAD=1` = `stress-ng -c 12` for the whole bench (load about 15).

| Layout | Output dirs (`.zig-cache`, `zig-out`, `target`, `node_modules`) |
|---|---|
| vfs | on the live share (no hybrid) |
| tmpfs | (a) guest tmpfs mounted on each dir |
| ext4 / ext4nj / xfs | (b) sparse 32 GiB raw image, new per run, mkfs on the host, virtio-blk, mounted `noatime`, bind-mounted on each dir. ext4nj = no journal. |
| vfs2 | (c) second virtiofsd `--cache=always --writeback` on a host dir outside the workspace, bind-mounted on each dir |
| overlay | (d) guest overlayfs on the whole workspace: lower = live share, upper = guest tmpfs |

## Results: ratio to the host (MEASURED, median of 5, host column in seconds)

### Main share WITHOUT `--writeback` (the live-correct setting)

Quiet (1-minute load 3-8 from other agents):

| metric | host | vfs | tmpfs | ext4 | ext4nj | xfs | vfs2 | overlay |
|---|---|---|---|---|---|---|---|---|
| zig_build | 1.961 s | 2.43 | **1.09** | 1.10 | 1.09 | 1.21 | 1.67 | **1.08** |
| cargo_build | 5.275 s | 1.88 | 1.34 | 1.32 | 1.30 | 1.29 | 1.37 | 1.31 |
| npm_ci | 1.170 s | 1.85 | 1.48 | 1.49 | 1.51 | 1.48 | 1.90 | 1.48 |
| npm_rm | 0.077 s | 6.23 | **0.31** | 2.57 | 2.51 | 1.29 | 8.25 | 0.48 |
| git_status (cold) | 0.159 s | 15.6 | 15.7 | 15.9 | 15.7 | 15.2 | 15.2 | 15.7 |
| git_status_warm | 0.156 s | 14.2 | 14.3 | 14.7 | 14.2 | 13.9 | 14.8 | 14.2 |

LOAD=1:

| metric | host | vfs | tmpfs | ext4 | ext4nj | xfs | vfs2 | overlay |
|---|---|---|---|---|---|---|---|---|
| zig_build | 2.435 s | 2.73 | 1.16 | 1.20 | 1.23 | 1.32 | 1.87 | 1.14 |
| cargo_build | 5.945 s | 2.00 | 1.56 | 1.63 | 1.58 | 1.63 | 1.57 | 1.52 |
| npm_ci | 1.669 s | 2.18 | 1.68 | 1.74 | 1.72 | 1.71 | 2.10 | 1.51 |
| npm_rm | 0.084 s | 8.77 | 0.37 | 2.39 | 2.65 | 1.65 | 11.2 | 0.58 |
| git_status (cold) | 0.171 s | 23.1 | 22.8 | 22.4 | 21.6 | 21.6 | 23.2 | 21.8 |
| git_status_warm | 0.249 s | 14.4 | 14.7 | 14.8 | 13.8 | 14.0 | 14.7 | 13.4 |

### Main share WITH `--writeback` (fast, but NOT live: see "Correctness")

| metric | host q / L | vfs | tmpfs | ext4 | xfs | vfs2 | overlay |
|---|---|---|---|---|---|---|---|
| zig_build | 1.889 / 2.856 s | 1.72 / 1.69 | 1.09 / 1.02 | 1.10 / 1.07 | 1.18 / 1.16 | 1.67 / 1.78 | 1.09 / 1.07 |
| cargo_build | 4.507 / 5.838 s | 1.48 / 1.54 | 1.46 / 1.59 | 1.46 / 1.53 | 1.46 / 1.61 | 1.47 / 1.57 | 1.45 / 1.48 |
| npm_ci | 1.147 / 1.444 s | 1.72 / 2.44 | 1.45 / 2.05 | 1.45 / 1.79 | 1.44 / 1.86 | 1.76 / 2.42 | 1.46 / 1.78 |
| npm_rm | 0.076 / 0.096 s | 7.25 / 9.46 | 0.33 / 0.43 | 2.55 / 2.31 | 1.32 / 1.44 | 7.16 / 9.00 | 0.46 / 0.37 |
| git_status (cold) | 0.153 / 0.287 s | 16.0 / 13.7 | 16.1 / 14.1 | 16.1 / 14.4 | 15.8 / 13.6 | 15.9 / 14.2 | 16.4 / 13.6 |
| git_status_warm | 0.156 / 0.286 s | 13.9 / 12.4 | 14.0 / 13.0 | 14.3 / 13.8 | 13.9 / 12.3 | 13.8 / 12.4 | 14.6 / 12.8 |

(The loaded host git rows had one slow outlier set, so the loaded git ratios look lower than the quiet ones.)

### vCPU check (MEASURED, quiet-ish, 3 runs, no writeback, tmpfs layout, 8 vCPUs)

| metric | host | tmpfs, 4 vCPU | tmpfs, 8 vCPU |
|---|---|---|---|
| cargo_build | 4.53 s | 1.34x (other run) | **1.14x** |
| zig_build | 1.91 s | 1.09x | 1.13x |

### Readings

- The hybrid gain is in the writes to output dirs: zig (`.zig-cache`) and `rm -rf node_modules`. cargo and npm ci gain only when the share has no `--writeback`.
- tmpfs and overlay are the fastest. ext4 and xfs are close for builds. ext4 is slow on mass unlink (2.5x); a journal does not change it. xfs unlink is 1.3x.
- mkfs on the host per run: ext4 8-13 ms, xfs 4-5 ms (sparse 32 GiB file).
- vfs2 (`cache=always --writeback` on a second share) is no faster than one share. Every create and unlink is still a FUSE round trip.
- Load makes the FUSE paths worse (vfs, vfs2: up to 11x on unlink). The local layouts stay near the host.

### git status (MEASURED, separate test, `bridge/fsmcheck.sh`, nixpkgs copy, quiet-ish, 2-3 VMs each)

| Guest config | cold s | warm s |
|---|---|---|
| plain (bench rows above) | 2.4-2.5 | 2.1-2.2 |
| untracked cache in the index, workspace mounted at the host path | 0.48-0.56 | 0.11 |
| same + `core.fsmonitor` stub that reports "no change" | 0.46-0.48 | 0.04-0.07 |
| untracked cache, workspace mounted at `/ws` (path differs from the host) | 2.87 (first VM), then 0.53-0.68 | 0.06-0.10 |
| host | 0.06 | 0.04-0.06 |

- The untracked cache is set up on the host once: `git -c core.untrackedCache=true status`. It is correct with no bridge: git checks directory mtimes.
- The cache stores the worktree path. If the guest path differs, the first guest `git status` rebuilds the cache and WRITES the host index. Then the host does the same. Mount the workspace at the same path as on the host.
- The fsmonitor stub is a lower bound. A real hook needs the change list from the bridge (hwatch knows it). The gain over the untracked cache is small for cold (0.02-0.1 s), larger for warm.

## Correctness: what "live" means per layout (MEASURED with `wbcheck.sh`, `ovlcheck.sh`, the bridge bench)

| Layout | Host edit seen by the guest | Guest write seen by the host | Notes |
|---|---|---|---|
| vfs, `cache=auto`, no writeback | yes, about 0.05 s (round 2), or at once with the bridge | yes, at write | live |
| vfs, `cache=auto --writeback` | **NO for in-place edits that change the size**: the guest keeps the old size (stale for 4+ s, until inode eviction; `drop_caches` fixes it). Atomic rename saves: yes. | at close/flush (round 2) | not live |
| tmpfs (a) | source: as vfs | source: yes. Outputs: never; they are lost at VM exit | host tools (IDE, rust-analyzer, TS server) do not see `node_modules`, `target`, `zig-out` |
| ext4 / xfs (b) | source: as vfs | source: yes. Outputs: never (they are in the image; a rootless host cannot mount it without fuse2fs or a VM) | an image kept per project could give warm incremental builds; one VM at a time |
| vfs2 (c) | source: as vfs. Host edits in the output dir: not seen (`cache=always`) | source: yes. Outputs: at close (writeback) | the host sees the outputs; no speed gain |
| overlay (d) | yes for files the guest has not written (copy-up); new host files: yes. Files the guest wrote: no (the guest copy hides the host edit) | **NEVER**: all guest writes, also to source files, stay in guest RAM and are lost at VM exit | formatters, codegen, `git commit` in the guest do not reach the host. The bridge does not work: its open-for-write would copy the file up. |

## Host inotify -> guest bridge (prototype)

How it works:
1. `hwatch` (host) watches the workspace with recursive inotify (one watch per directory, skips `.git` and the given names). It sends `M|C|D|A <path>` lines over the CHV hybrid vsock socket (`CONNECT 7000`).
2. `gbridge` (guest) listens on vsock 7000. For each path it makes the guest kernel emit a local event:
   - `M`, `C`: `statx(AT_STATX_FORCE_SYNC)` (fresh attributes), then `open(O_WRONLY)` + `close`. Guest watchers get `IN_OPEN` + `IN_CLOSE_WRITE`; fanotify watchers (zig) get `FAN_CLOSE_WRITE`. The open also drops the stale page cache (`cache=auto`).
   - If `statx` shows `nlink == 0` (the dentry points to an inode that a host rename replaced), it reads the parent dir from offset 0. FUSE then uses READDIRPLUS, which replaces the stale dentry.
   - `D`, new dir: `utimensat` on the parent with its own times. Watchers get `IN_ATTRIB` on the dir.
   - Read-only file or running executable: `utimensat` on the file (`IN_ATTRIB`).
3. Echo control: the guest open-for-write gives the host `IN_OPEN` + `IN_CLOSE_WRITE` with no `IN_MODIFY`. hwatch forwards a `CLOSE_WRITE` only after a `MODIFY`, so there is no loop.

Edit-to-guest-event latency (MEASURED, `bridge-bench.py`, N=20 per kind; host write syscall done -> the guest watcher's report arrives at the host; the vsock report hop is 0.02-0.03 ms median):

| Edit | quiet median / p90 ms | LOAD=1 median / p90 ms | content at the first event |
|---|---|---|---|
| modify in place | 1.08 / 1.33 (earlier pass 0.65-0.75 / 1.0-1.4) | 0.58 / 0.82 | correct 20/20 |
| create | 0.88 / 1.39 | 0.57 / 0.66 | correct 20/20 |
| atomic save (temp + rename) | 1.13 / 1.60 | 0.88 / 1.08 | correct 20/20 (before the READDIRPLUS fix: 10/20 stale) |
| delete | 0.82 / 0.98 | 0.34 / 0.42 | event on the parent |
| any edit, no bridge | no event in 1.5 s (0/5) | | |
| modify in place, `--writeback` share | | | **stale 19/20**: the guest reads the old length (see Correctness) |

Latency is lower under load. A likely cause is fewer deep CPU idle states (not verified).

End-to-end (MEASURED, `zwatch-bench.py`, N=10): host edits `src/main.zig`, until `zig build --watch` has installed the new binary.

| | quiet median / p90 ms | loaded median / p90 ms |
|---|---|---|
| host `zig build --watch` | 217 / 220 | 267 / 304 |
| guest, tmpfs on `.zig-cache` + `zig-out`, bridge | **211 / 215** | 335 / 346 |
| guest, no bridge | no rebuild in 4 s (0/3) | |

(The loaded zwatch pass is uncertain: stress-ng stopped early in that pass.)

Watch setup on the host: 39.6k directories (nixpkgs) take 156-271 ms; the flong copy (69 dirs without `.git`) 1.1-1.5 ms. Run it in parallel with the VM boot. Events before a guest watcher exists do not matter.

Limits of the prototype:
- A guest watcher cannot get a real `IN_CREATE`, `IN_DELETE` or `IN_MOVED_*`. It gets `IN_CLOSE_WRITE` for new files and `IN_ATTRIB` on the parent for deletes and new dirs. Recursive watchers that add watches on `IN_CREATE|IN_ISDIR` miss new subdirectories.
- Guest writes come back as host events and give a duplicate guest event. Output dirs on guest-local storage (the hybrid) do not reach the host, so build outputs do not loop.
- `D` and `A` change the host dir ctime (the `utimensat` goes through virtiofs).
- inotify only on the host: unprivileged fanotify cannot mark a whole mount or filesystem (CLAIMED: needs CAP_SYS_ADMIN for a filesystem owned by the initial user namespace). One watch per directory; `max_user_watches` here is 524288.
- No proper kernel path exists: Linux virtiofs has no notification queue, so virtiofsd cannot send `FUSE_NOTIFY_INVAL_*` (CLAIMED: patches were posted, not merged).
- Overlay (d) and the bridge do not work together.
- Locks still do not cross the boundary. Not addressed here.

## Start time (MEASURED, `bench.sh`, 2 passes, 2 warm-ups + 20 runs; load 7-13 from other agents)

CHV 53.1, `out/vmlinux-micro`, initramfs, 1 vCPU, 256 MiB memfd, `core_scheduling=off`, serial marker. Main share `cache=auto`. Cells give pass 1 / pass 2.

| Scenario | status median | status p90 | exit median | exit p90 |
|---|---|---|---|---|
| chv-vfs (baseline) | 29.0 / 30.2 | 35.0 / 33.2 | 70.0 / 71.2 | 76.3 / 81.5 |
| chv-vfs-wb | 28.1 / 28.6 | 30.3 / 29.8 | 72.6 / 68.4 | 79.3 / 72.4 |
| chv-tmpfs | 29.1 / 30.5 | 32.6 / 35.4 | 72.7 / 74.3 | 79.2 / 79.5 |
| chv-blk-ext4-premade | 32.6 / 32.4 | 35.4 / 34.2 | 73.9 / 71.2 | 81.6 / 77.8 |
| chv-blk-ext4-mkfs (mkfs in the timer) | 41.2 / 40.4 | 42.8 / 41.6 | 80.1 / 82.2 | 87.1 / 94.5 |
| chv-blk-xfs-premade | 35.0 / 35.8 | 36.9 / 39.1 | 81.0 / 82.2 | 89.3 / 88.5 |
| chv-blk-xfs-mkfs | 36.2 / 36.7 | 39.5 / 39.1 | 78.9 / 76.5 | 86.2 / 80.9 |
| chv-vfs2 | 30.5 / 31.1 | 32.4 / 35.1 | 70.6 / 71.3 | 79.3 / 78.5 |
| chv-overlay | 29.8 / 29.5 | 33.9 / 33.4 | 72.6 / 64.8 | 80.6 / 73.5 |
| chv-vfs-vsock (bridge device + guest listener) | 32.0 / 32.6 | 36.1 / 36.1 | 73.2 / 72.6 | 77.4 / 78.4 |
| chv-tmpfs-vsock (recommended shape) | 33.2 / 32.4 | 38.9 / 38.2 | 76.9 / 72.4 | 92.3 / 78.0 |

- The baseline matches round 2 (`CHV + virtiofs, memfd, no core sched`: 28.2-29.1 ms).
- tmpfs and overlay cost about 0-1 ms. A second virtiofsd costs 1-1.5 ms (it starts in parallel).
- virtio-blk costs 3.5-6 ms (premade image). mkfs.ext4 in the timer adds about 8-9 ms more; mkfs.xfs adds 1 ms or less in these runs. A pool of premade images or a parallel mkfs hides it.
- The vsock device costs 2-3 ms (round 2: about 2 ms).
- With huge-tmpfs guest RAM, round 2 got 20-22 ms for the baseline. Not tried here.

## Recommendation for flong (not a decision)

- Mount the source live on virtiofs `cache=auto`, WITHOUT `--writeback`.
- Mount the heavy output dirs on guest tmpfs by default (start cost about 0, fastest). Offer a virtio-blk image (xfs) for outputs larger than guest RAM or for a cache kept between runs.
- flong needs a declaration for these dirs, for example `workspace.local = [ ".zig-cache" "zig-out" "target" "node_modules" ]`. Tell the user that these dirs do not reach the host.
- Do not use layout (c). Use overlay (d) only for an explicit "scratch, discard all writes" mode.
- Add the bridge (host inotify -> vsock -> guest helper). It costs 2-3 ms of start (vsock device) and about 1 ms per event.
- For big git repos: mount the workspace at the host path, and enable `core.untrackedCache`. A bridge-fed fsmonitor hook is a later step.

## Blockers and surprises

1. `--writeback` breaks liveness (see above). This changes the round 2 advice.
2. The first atomic-save test gave stale content 10/20: the guest dentry still pointed to the replaced inode. `AT_STATX_FORCE_SYNC` refreshes only the old inode. Fix: a readdir of the parent from offset 0 (READDIRPLUS).
3. git untracked cache: a guest mounted at a different path rewrites the host index (the cache stores the worktree path).
4. `npm ci` and `rm -rf` cannot remove a mount point. The bench removes the contents of `node_modules` instead.
5. `zig build --watch` (fanotify) works on virtiofs in the guest, with the bridge.
6. A host shell `rm -rf` with a glob was refused by the tool safety check; the cleanup used explicit paths.
