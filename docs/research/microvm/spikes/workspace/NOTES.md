# Spike 4: real workloads on a LIVE workspace

Status: research only. All numbers are MEASURED on this machine (i9-12900K, kernel 6.18.66, no sudo) unless marked.
The times are in-guest wall times of the workload command only (bash EPOCHREALTIME around it). VM boot and teardown are not in them.
Every VM run boots a fresh VM, so guest caches are cold and the host page cache is warm. This is the flong case: one VM per run.

## Summary

1. The live share is the main cost. The VM itself is not. A VM with the workspace copied into guest tmpfs (`chv-tmpfs`) runs at host speed for git and zig. It is 1.4x the host for cargo and npm (4 vCPUs against 24 host threads).
2. virtiofs costs 1.5-2.5x on builds and 15-20x on a metadata scan (`git status` of 56k files). `rm -rf` of node_modules is 6-8x slower.
3. The best virtiofs settings for builds:
   - virtiofsd `--writeback`: cargo 8.5 s to 6.7 s, zig 4.6 s to 3.1 s (quiet).
   - libkrun with DAX (`dax=always`): zig 2.3 s (host 1.9 s), git log 0.065 s (host 0.05 s).
   - `cache=always`/`metadata`: warm `git status` 2.2 s to 1.0 s. The cold scan does not change.
4. Worse settings: `cache=never` (git status 9 s, npm ci 5 s), `--thread-pool-size=8` (slower in every workload), libkrun without DAX (zig 7-14 s).
5. 9p on QEMU is blocked: `zig build` and `git status` hang in D state (see "Blockers").
6. Correctness: the coherence/caching modes trade "live" against speed. No mode gives host->guest inotify or cross-boundary locks. Non-root guest users cannot create files unless virtiofsd squashes uids.

## Setup (all under this directory)

| Path | What |
|---|---|
| `bench-workload.sh` | The workload bench (benchScript). Env: `RUNS` (5), `WARMUP` (1), `WORKLOADS`, `TRANSPORTS`, `LOAD=1`, `CPUS` (4), `MEM_MIB` (8192), `HANG` (900 s per run), `KEEP_LOGS=1`, `VERBOSE=1`. |
| `bench.sh` | Wrapper that runs `bench-workload.sh`. This spike has no two-number start bench. |
| `check-correctness.sh` | Semantics checks per transport (one run each). Env: `CT_TRANSPORTS`. Uses `guest/correct.py`. |
| `out/vmlinux` | Guest kernel 6.18.66, PVH. chv-qemu's `micro.config` plus `kconf/workload.config`. |
| `kconf/workload.config` | Adds ADVISE_SYSCALLS (madvise), INOTIFY_USER, FHANDLE, MEMBARRIER, RSEQ, 9P, VIRTIO_PMEM, NO_HZ_IDLE, HIGH_RES_TIMERS. |
| `guest/env.nix` | Guest tools: bash, coreutils, git, zig 0.15.2, cargo/rustc 1.95, gcc, nodejs 24, libseccomp, python3, inotify-tools, util-linux. Closure 4.26 GB, 186 paths. |
| `guest/mkimage.sh` | Builds `guest/root.erofs` (4.07 GB, uncompressed) from the closure with `mkfs.erofs --tar`. 10 s. |
| `guest/init.c`, `guest/init.sh` | Guest PID 1 (static musl) and the setup script. Env from the cmdline: `WS_FS=virtiofs|9p|virtiofs-copy`, `WS_OPTS`, `WS_COPY`. |
| `tools/krun-ws.c` | libkrun launcher: erofs root on virtio-blk (BLK build of libkrun 1.17.4), workspace on in-process virtiofs tag `ws`, optional DAX window. |
| `ws/` | The live workspace: `flong/` (copy, no caches), `zgc/` (warm Zig global cache), `nixpkgs/` (full clone, 1,083,425 commits, 56,311 files, 3.6 GB), `crate/` + `cargo-home/` (33 vendored crates), `npmproj/` + `npm-cache/` (378 packages, 12,957 entries in node_modules). |

The guest root is the same erofs image (virtio-blk, read-only) for CHV, QEMU and libkrun. libkrun uses its own libkrunfw 6.12.76 kernel. CHV and QEMU use `out/vmlinux`.

Rebuild:
1. Kernel: extract `nix build nixpkgs#linux.src` to `kernel/`. Run `make tinyconfig`, `merge_config.sh -m .config <chv-qemu>/kconf/micro.config kconf/workload.config`, `make olddefconfig`, `make -j24 vmlinux` in `nix develop nixpkgs#linux`. 45 s.
2. Image: run `guest/mkimage.sh`.
3. libkrun launcher: `gcc -O2 -I/nix/store/7krxnnh70awh6mvf8cy2qyfcmkrsahdc-libkrun-1.17.4-dev/include -o tools/krun-ws tools/krun-ws.c -L$L/lib -lkrun -Wl,-rpath,$L/lib` with `L=/nix/store/kf6v0404al6ya9l7sajjc3wxm593yxdr-libkrun-1.17.4` (the BLK build from `libkrun/src/libkrun-blk.nix`).
4. Workspace: `rsync -a --exclude=.zig-cache --exclude=zig-out /home/dan/Projects/flong ws/`. Warm `ws/zgc` with one `zig build`. `cargo vendor` in `ws/crate`. `npm install --cache ws/npm-cache --ignore-scripts` once in `ws/npmproj`. Clone nixpkgs and run `git status` once on the host to refresh the index.

## Workloads

| Metric | Command |
|---|---|
| zig_build | `zig build -Dset=launcher -D...=/x` in the flong copy. `.zig-cache` and `zig-out` removed before each run. Global cache warm (in the workspace). Plain `zig build` fails by design in flong (install needs `-Dset`). |
| git_status | `git status` in nixpkgs, first in the VM |
| git_status_warm | `git status` again in the same VM |
| git_log_stat | `git log --stat -200` |
| cargo_build | `cargo build` (debug, offline, vendored). `target/` removed before each run. |
| npm_ci | `npm ci --offline --ignore-scripts` from the cache in the workspace |
| npm_rm | `rm -rf node_modules` |

## Transports

| Name | What |
|---|---|
| host | bash on the host, all 24 threads |
| host4 | the same, `taskset -c 0,2,4,6` (4 P-cores) |
| bwrap | flong-like bwrap: `--unshare-all`, ro `/nix`, bind workspace on `/ws` |
| chv-auto / -always / -never / -metadata | Cloud Hypervisor 53.1 + virtiofsd 1.13.3 `--cache=...` (`--allow-mmap` with never/metadata) |
| chv-auto-wb / chv-always-wb | the same with `--writeback` |
| chv-auto-tp8 | `--thread-pool-size=8` (default is 0 = no pool) |
| chv-tmpfs | reference: workspace part copied into guest tmpfs before the timer (not live) |
| chv-auto-squash | cache=auto + `--translate-uid/gid=squash-guest:...` (correctness only, not in the default list) |
| krun / krun-dax | libkrun 1.17.4 in-process virtiofs, mounted `dax=never` / `dax=always` (2 GiB window) |
| qemu-9p-mmap / -loose / -none | QEMU 10.2.4 microvm, virtio-9p `security_model=none`, msize 512000 (not in the default list) |

VMs: 4 vCPUs, 8 GiB (memfd, `shared=on` for CHV). virtiofsd `--sandbox=namespace`. CHV keeps its default core scheduling.

DAX: CHV 53.1 `--fs` has no DAX option. QEMU 10.2.4 `vhost-user-fs-device` has no cache-size property. Only libkrun gives DAX here (MEASURED, from `--help` / `-device ...,help`).

## Results

### Smoke, 1 run each, all transports (MEASURED, load 4-6, seconds)

| Metric | host | host4 | bwrap | chv-auto | chv-always | chv-never | chv-metadata | chv-auto-wb | chv-always-wb | chv-auto-tp8 | chv-tmpfs | krun | krun-dax |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| zig_build | 1.91 | 1.81 | 1.87 | 4.40 | 4.36 | 4.03 | 3.99 | 3.11 | 3.05 | 5.53 | 1.98 | 7.24 | 2.31 |
| git_status | 0.17 | 0.20 | 0.20 | 2.79 | 3.28 | 9.21 | 3.26 | 2.80 | 3.19 | 4.15 | 0.15 | 3.50 | 3.44 |
| git_status_warm | 0.20 | 0.19 | 0.17 | 2.58 | 1.20 | 8.49 | 1.21 | 2.67 | 1.25 | 3.87 | 0.14 | 3.10 | 2.96 |
| git_log_stat | 0.050 | 0.047 | 0.051 | 0.206 | 0.204 | 0.289 | 0.216 | 0.261 | 0.213 | 0.313 | 0.047 | 0.221 | 0.083 |
| cargo_build | 5.44 | 6.91 | 5.89 | 10.17 | 9.68 | 10.71 | 9.96 | 6.99 | 6.61 | 9.77 | 6.47 | 11.50 | 6.84 |
| npm_ci | 1.16 | 1.19 | 1.18 | 2.00 | 2.07 | 5.09 | 1.98 | 2.05 | 2.04 | 2.28 | 1.62 | 2.27 | 2.04 |
| npm_rm | 0.080 | 0.086 | 0.081 | 0.434 | 0.439 | 0.738 | 0.501 | 0.561 | 0.576 | 0.692 | 0.022 | 0.670 | 0.626 |

An earlier zig run at load ~40 gave krun 14.2 s and krun-dax 8.1 s. libkrun without DAX suffers most under load.

### Smoke, 3 runs, median (MEASURED; quiet = load 1.4-3.6; LOAD=1 = stress-ng -c 12, load ~15-20)

| Metric | host q / L | chv-auto q / L | chv-always-wb q / L | chv-tmpfs q / L | krun-dax q / L |
|---|---|---|---|---|---|
| zig_build | 1.93 / 2.23 | 4.58 / 6.64 | 3.11 / 4.41 | 1.97 / 2.48 | 2.32 / 3.29 |
| git_status | 0.158 / 0.199 | 2.46 / 3.63 | 2.57 / 3.96 | 0.130 / 0.145 | 2.82 / 3.98 |
| git_status_warm | 0.157 / 0.194 | 2.22 / 3.42 | 1.01 / 1.36 | 0.127 / 0.179 | 2.57 / 3.65 |
| git_log_stat | 0.050 / 0.049 | 0.184 / 0.288 | 0.177 / 0.304 | 0.042 / 0.056 | 0.065 / 0.106 |
| cargo_build | 4.57 / 6.76 | 8.52 / 13.30 | 6.66 / 9.50 | 6.32 / 9.23 | 7.04 / 11.07 |
| npm_ci | 1.15 / 2.10 | 2.02 / 3.49 | 1.97 / 4.89 | 1.60 / 2.55 | 2.13 / 3.58 |
| npm_rm | 0.078 / 0.147 | 0.459 / 1.712 | 0.598 / 1.074 | 0.023 / 0.045 | 0.668 / 1.272 |

Readings:
- Under load the host gets 1.0-1.8x slower. virtiofs gets 1.4-3.7x slower. The FUSE round trip (guest vCPU -> virtiofsd thread -> back) suffers from scheduling delay.
- The cold `git status` (2.5-3.5 s) does not improve with any cache mode: every inode needs one LOOKUP the first time. Only a non-FUSE path (tmpfs copy, or a block image) fixes it.
- With `cache=always`/`metadata` the warm scan is still 6-8x the host. The likely cause is readdir: git's untracked scan reads every directory, and readdir results do not seem to be cached by the guest (not verified in the source).
- `--writeback` helps write-heavy builds (cargo, zig) and costs a little on `rm -rf`.
- DAX helps reads of large files (packs, compiler inputs) the most: git log 0.065 s against 0.18 s.
- `--thread-pool-size=8` is 10-50 % slower everywhere. Keep the default (0).

## Correctness (MEASURED with check-correctness.sh)

| Check | host / bwrap | virtiofs (CHV, all cache modes) | libkrun | 9p (QEMU) |
|---|---|---|---|---|
| Owner of a guest-root-created file on the host | dan:users | dan:users | dan:users | dan:users |
| Guest uid 1000 creates a file | n/a | EINVAL (unmapped uid in virtiofsd's userns). Works with `--translate-uid/gid squash-guest`. | EPERM | works |
| Guest `chown 1234` | EPERM | EINVAL; with squash: "succeeds", host stays 1000 | EPERM | EPERM |
| Guest root reads a host mode-000 file of dan | EACCES | CAN read (virtiofsd has CAP_DAC_OVERRIDE in its own userns) | EACCES | EACCES |
| `utime` with sub-second time | exact | exact | exact | truncated to whole seconds |
| File mtime vs guest clock at create | same | file mtime 3-6 ms ahead of guest `now` (host stamps it) | 64 ms ahead (guest clock lags) | loose: guest sees mtime without ns |
| inode number | host ino | host ino | host ino | different (QEMU remaps): git index stat check fails, `git diff-files` reports changes |
| Host edit seen by guest (stat and data) | 0.05 s | auto: 0.05 s; always/always-wb: not within 5 s | no DAX: 0.05 s; DAX: 4.7 s | not within 5 s (mmap and loose) |
| Guest write (flushed, file open) seen by host | yes | auto/always: yes (one run showed empty, not reproduced); writeback: not until close | yes | n/a |
| inotify, guest-local change | yes | yes | yes | mmap: NO; loose: yes |
| inotify, host change seen in guest | yes | NO | NO | NO |
| flock / fcntl lock inside the guest | ok | ok | ok | ok |
| Host flock visible to guest | yes | NO | NO | NO |
| Host fcntl lock visible to guest | yes | NO | NO | yes |
| symlink (relative, absolute) | ok | ok; absolute target resolves in the guest | ok | ok |
| hard link | nlink 2, same ino | same | same | same |
| mmap MAP_SHARED write, seen on host | ok | ok (`--allow-mmap` needed with never/metadata) | ok | ok |
| mkfifo, AF_UNIX bind in the workspace | ok | ok | ok | ok |
| xattr | ok | ENOTSUP (needs `--xattr`) | ok | ok |
| unlink an open file, rename over an open file | ok | ok | ok | ok |
| git index churn between host and guest | none | none: guest `git status` does not rewrite the index, host stays fast | not checked | yes (ino differs) |

Consequences for flong:
- File watchers in the guest (dev servers, `zig build --watch`, cargo-watch) do not see host edits on any transport. A host-side inotify forwarder (FUSE_NOTIFY_INVAL_* plus guest fanotify) or a polling fallback is needed.
- "Live" means `cache=auto` (or `metadata`). `cache=always` and DAX give stale views of host edits for seconds or longer.
- The guest user must be root, or virtiofsd needs uid squash. Squash also hides `chown` failures.
- Locks do not cross the boundary. Two writers (host editor + guest tool) on one lock file are not serialised.

## Blockers and surprises

1. **9p hangs.** `zig build` and `git status` (preload threads) hang with tasks in D state on QEMU 10.2.4 9p, kernel 6.18.66 guest. All of cache=mmap, loose and none, msize 512000 and 131072. One zig run passed (20.9 s) out of about eight. Single-threaded tools (find, cat, git log) work. Not root-caused (no kallsyms in the guest). 9p is out of the default transport list.
2. The nixpkgs `--depth 300` clone fetched about the full history (1,083,425 commits, 3.1 GB pack). It is still a fair "large repo".
3. libkrun `krun_add_virtiofs2` with a 0 size makes guest memory setup fail (EINVAL). Use `krun_add_virtiofs` for no explicit window.
4. A guest root on read-only erofs via virtio-blk works for CHV, QEMU and libkrun (`krun_set_root_disk_remount`). It needs no initramfs.
5. tinyconfig drops `madvise` (ADVISE_SYSCALLS) and inotify. A workload guest kernel needs them.

## Fit with flong

- The workspace transport decides most of the run time for real work, not the VM start. For a 5-10 s build, the share adds 1-5 s. The ~40-60 ms VM start is small next to it.
- Best existing option for a live workspace: virtiofsd `cache=auto --writeback` with uid squash, or `cache=metadata` with writeback if host edits may lag up to the attr timeout. Use libkrun DAX only where host edits during the run do not matter.
- A hybrid is worth a spike: the project tree live on virtiofs, and the large build outputs (`.zig-cache`, `target/`, `node_modules`) on a guest-local disk or tmpfs (chv-tmpfs speed), synced back only on request.
- `git status` on a huge repo stays 15-20x slower on any FUSE share. A git fsmonitor on the host, or a guest-local clone, would avoid it.
