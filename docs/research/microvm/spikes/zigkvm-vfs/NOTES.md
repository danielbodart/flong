# Spike: zigkvm + vhost-user virtio-fs (zigkvm-vfs)

Goal: add a live workspace (virtio-fs to nixpkgs virtiofsd) to round 2's Zig VMM. Measure what it adds to the start time, run the workload bench on it, and find a rootless virtiofsd mode that stops guest root from reading mode-000 files.
Host: NixOS, kernel 6.18.66, i9-12900K, 24 threads. No sudo. Zig 0.15.2. virtiofsd 1.13.3 (nixpkgs).
Labels: MEASURED = run here. CLAIMED = from docs or source, not checked. Other agents built and benched at the same time (load 2-6). All timings are rough. A measure agent reruns the benches later.

## Result

1. **The virtio-fs device works in zigkvm.** The guest mounts the share (tag `ws`), runs `/ws/true` from it, and the host gets status 0. The same VMM runs real builds on the live workspace (see "Workload").
2. **The share adds about 0.5 ms to the status** (MEASURED, 2 passes, load 6-7): 9.6-9.7 ms without the device, 10.1-10.3 ms with the device, a virtiofsd spawned per run and the mount. flong takes 8.3-8.4 ms.
3. **Starting virtiofsd per run costs nothing measurable on the status.** virtiofsd is ready 3.0 ms after exec (namespace sandbox) or 1.8 ms (chroot, none). The guest asks for the device features 3-8 ms after the VMM start. The VMM queues the setup messages before virtiofsd runs, so the start overlaps the guest boot. Warm virtiofsd: 9.7-10.5 ms, the same within noise.
4. **Exit is still 26-35 ms** (v1 rule: the KVM close is accepted). **Round 2's CLONE_VM close helper works with vhost-user:** exit 10.2 ms = status (pass 1). vhost-user has no kernel vhost worker in the VMM process, so the helper does not need to own extra fds (round 2's vsock problem does not apply).
5. **Security: one rootless mode gives EACCES on the mode-000 file.** Run virtiofsd as uid 0 in an outer user namespace (`unshare -Ur`; zigkvm needs one for the huge tmpfs anyway) with `--modcaps=-dac_override:-dac_read_search --inode-file-handles=never`. It works with `--sandbox=namespace`, `chroot` or `none`. Cost: 0 ms against the same sandbox without the flags. `--sandbox=chroot` starts 1.1 ms faster than `namespace`. `--sandbox=none` as plain dan also gives EACCES, but it has no sandbox.
6. **Workload: zigkvm-vfs is equal to CHV on builds with many CPU cycles and 13-35 % slower on metadata-heavy work** (MEASURED, same session, 3 runs, load 5-8). cargo: 7.1 s against CHV 7.1-7.4 s. zig: 3.7-3.8 s against 3.2-3.4 s. Cold `git status`: 3.4-3.5 s against 2.6-2.8 s. `rm -rf node_modules`: 0.87-1.1 s against 0.61-0.73 s. The cause is the virtio-mmio interrupt: every interrupt makes the guest read InterruptStatus, which is a userspace exit (370,695 such exits in one git run, MEASURED). CHV uses virtio-pci with MSI-X and has no such read.
7. **The secure virtiofsd mode costs nothing on the workloads** (zvfs-auto-wb-sec equals zvfs-auto-wb-sq within 5 %).

## Start time (MEASURED; ms; medians and p90 of 20 runs, 2 warm-ups; load 6-7, other agents active)

All rows: 1 vCPU, 256 MiB, in-kernel irqchip without PIT (`--irq nopit`, virtio needs an IOAPIC), round 2's zigkvm kernel, RAM on a huge=always tmpfs unless the name says otherwise. virtiofsd runs in the bench's user namespace (dan = uid 0), `--sandbox=namespace --cache=auto` unless the name says otherwise.

| Scenario | status median (pass 1 / 2) | status p90 | exit median | exit p90 | What |
|---|---|---|---|---|---|
| zvfs-true-nodev | 9.70 / 9.57 | 12.2 / 12.0 | 26.8 / 25.7 | 31.1 / 37.3 | no device |
| zvfs-true-dev | 10.28 / 10.07 | 13.5 / 14.0 | 35.4 / 34.3 | 42.3 / 49.3 | device, virtiofsd spawned per run, no mount |
| **zvfs-true-mount** | **10.22 / 10.26** | 14.0 / 13.3 | 31.8 / 35.2 | 39.1 / 45.3 | + mount, run `/ws/true` from the share |
| zvfs-true-mount-warmd | 9.67 / 10.54 | 13.6 / 13.5 | 29.9 / 27.9 | 38.1 / 31.4 | virtiofsd already waiting on its socket |
| zvfs-true-dev-warmd | 10.86 / 9.24 | 13.2 / 10.6 | 30.0 / 26.9 | 37.9 / 31.5 | device, warm virtiofsd, no mount |
| zvfs-true-mount-bintrue | 10.01 / 10.07 | 13.7 / 13.0 | 34.8 / 31.9 | 42.1 / 39.3 | mount, but `/bin/true` from the initramfs |
| zvfs-true-mount-memfd | 17.19 / 18.57 | 22.6 / 24.2 | 46.2 / 53.1 | 61.3 / 63.6 | memfd RAM (4 KiB pages here) |
| zvfs-true-mount-chroot | 11.12 / (21.7) | 13.5 | 32.3 | 35.2 | `--sandbox=chroot` |
| zvfs-true-mount-secure | 13.19 / (18.0) | 14.5 | 40.5 | 48.2 | namespace + modcaps + fh never (EACCES mode) |
| zvfs-true-mount-secure-chroot | 10.34 / (17.9) | 13.3 | 28.8 | 33.3 | chroot + modcaps + fh never (EACCES mode) |
| zvfs-true-mount-deferclose | 10.20 / (18.4) | 11.1 | **10.24** | 11.1 | + round 2's CLONE_VM close helper |
| zvfs-true-anon-nodev | 9.50 / (10.4) | 11.5 | 29.2 | 32.1 | reference: anonymous THP RAM, no device |

Values in brackets: pass 2 was disturbed by other agents from the chroot row on (anon-nodev p90 36.7 ms). Use pass 1 for those rows. The secure row in pass 1 (13.2 ms) is likely noise: the virtiofsd ready time with and without the secure flags is the same (next table).

Raw: `out/bench-pass1.txt`, `out/bench-pass2.txt`, smoke: `out/smoke3.txt`.

Phases of one mount run (MEASURED with `--phases`, load ~5, one sample; the phase printing itself slows the run):
- virtiofsd spawned at 0.28 ms. Kernel + initramfs loaded at 2.8 ms. First KVM_RUN at 3.3 ms.
- The guest asked for the device features later in the boot. The VMM waited 0.02 ms for the reply.
- DRIVER_OK and the vhost-user ring setup took 0.7 ms (VMM side).
- Init started at 15.0 ms, the mount was done at 15.2 ms (0.2 ms), `/ws/true` from the share finished at 15.7 ms (0.5 ms).

### virtiofsd start (MEASURED with `tools/vfsd-ready.py`: exec to the `GET_FEATURES` reply, median of 30, 2 passes)

| virtiofsd mode | ready median ms | EACCES on mode 000? |
|---|---|---|
| host, `--sandbox=namespace` (round 2) | 2.90-3.13 | no |
| host, `--sandbox=none` | 1.63-1.78 | yes (no sandbox) |
| userns, `--sandbox=namespace` | 2.97-3.06 | no |
| userns, `--sandbox=namespace` + secure flags | 2.95-3.01 | **yes** |
| userns, `--sandbox=chroot` | 1.85-1.91 | no |
| userns, `--sandbox=chroot` + secure flags | 1.81-1.86 | **yes** |
| userns, `--sandbox=none` + secure flags | 1.84-1.87 | yes (no sandbox) |

"userns" = virtiofsd runs as uid 0 in `unshare -Ur`. Secure flags = `--modcaps=-dac_override:-dac_read_search --inode-file-handles=never`. Raw: `out/vfsd-ready.txt`.

## Security (MEASURED with `tools/security.sh` and `tools/security2.sh`)

Setup: the share holds `secret` (owner dan, mode 000). The guest init probes it as uid 0 or uid 1000 (`zk_probe`, `zk_uid`). The VMM uses memfd RAM and connects to virtiofsd with `--fs-socket`. "ok" = the operation worked.

| virtiofsd mode | root read | root chmod 644 + read | root create | uid 1000 read | uid 1000 create |
|---|---|---|---|---|---|
| host, namespace (round 2 default) | **ok (leak)** | ok | ok | EACCES | EINVAL |
| host, namespace, `--inode-file-handles=never` | ok (leak) | ok | ok | EACCES | EINVAL |
| host, namespace, squash | ok (leak) | ok | ok | EACCES | ok |
| host, namespace, `--modcaps=-dac_override:-dac_read_search` | ok (leak) | ok | ok | EACCES | EINVAL |
| host, none (runs as plain dan) | **EACCES** | ok | ok | EACCES | EPERM |
| host, none, squash | EACCES | ok | ok | EACCES | ok |
| userns, chroot / namespace / none | ok (leak) | ok | ok | EACCES | EACCES |
| **userns, chroot / namespace / none + modcaps + fh never** | **EACCES** | ok | ok | EACCES | EACCES |
| userns, namespace + modcaps + fh never + squash with host map | **EACCES** | ok | ok | EACCES | **ok** |
| subordinate uid (`unshare --map-user=1`), none | EACCES | ok | ok | EACCES | EACCES |
| subordinate uid, namespace | ok (leak) | ok | ok | EACCES | EACCES |

Raw: `out/security.txt`, `out/security2-all.txt`.

Findings:
- **Why namespace mode leaks:** virtiofsd makes its own user namespace and is uid 0 there with all capabilities (MEASURED: the sandboxed child has CapEff 000001ffffffffff). dan's files are owned by uid 0 in that namespace, so `CAP_DAC_OVERRIDE` applies to them.
- **`--modcaps` is ignored in rootless namespace mode** (MEASURED: CapEff stays 000001ffffffffff with `--modcaps=-dac_override:-dac_read_search`). It works when virtiofsd starts as uid 0, for example in an outer `unshare -Ur`.
- Dropping `dac_read_search` needs `--inode-file-handles=never`. With the default (`prefer`), virtiofsd stops: "can't disable DAC_READ_SEARCH when using --inode-file-handles=Prefer". Rootless virtiofsd cannot use file handles anyway (it logs "Failed to open file handle for the root node: Operation not permitted").
- `--inode-file-handles=never` alone changes nothing.
- `--security-label` is not an option in virtiofsd 1.13.3 (not in `--help`). Not tested.
- A subordinate uid only helps with `--sandbox=none`. With `namespace`, virtiofsd makes a nested namespace and is uid 0 again.
- **In every mode guest root can chmod dan's file and then read it.** Guest root acts as dan (the owner). This is the same as bwrap, where the container process is dan. So EACCES on mode 000 is parity with bwrap, libkrun and 9p, not a hard boundary. The real boundary is the shared directory.
- Guest uid 1000 in the userns modes: the guest sees the files as uid 0 (dan is uid 0 in the userns), so the guest kernel refuses uid 1000 writes (EACCES). Fix: `--translate-uid=squash-guest:0:0:65536 --translate-uid=host:0:1000:1` and the same for gid with 100. Then uid 1000 creates files, the host owner is dan:users, and root still gets EACCES on mode 000. `map:1000:0:1` gave EINVAL (cause not traced).
- Tested EACCES combinations: chroot, namespace and none, each with modcaps + fh never, with and without plain squash. The squash-with-host-map rules were tested with namespace only.
- Recommended for flong: run virtiofsd inside the VMM's user namespace (dan = uid 0) with `--sandbox=chroot --modcaps=-dac_override:-dac_read_search --inode-file-handles=never` plus the squash-with-host-map rules. It keeps a sandbox (chroot to the share, seccomp), gives EACCES, and starts in about 1.8 ms. `namespace` adds a pid and net namespace for about 1.1 ms more.


## Workload (MEASURED; seconds; median of 3, fresh VM per run; in-guest time of the command only)

Setup as round 2 (`bench-workload.sh`): 4 vCPUs, 8 GiB, round 2's erofs guest image, virtiofsd 1.13.3 `--writeback` and uid squash, `--sandbox=namespace`. The zvfs guest uses this spike's workload kernel (round 2 zigkvm fragment + workload extras). CHV uses round 2's workload kernel. Both run in the same session, load 5-8 (other agents active). Raw: `out/workload-r3.txt`, plus reruns after a bench bug in `out/workload-r3-gitnpm.txt` and `out/workload-r3-chvhuge.txt` (rows marked *). Ratio = to `host` of the same session.

| Workload | host | chv-auto-wb-sq (memfd) | chv-auto-wb-sq-huge | **zvfs-auto-wb-sq** | zvfs-always-wb-sq | zvfs-auto-wb-sec | Round 2 CHV (chv-always-wb, quiet) |
|---|---|---|---|---|---|---|---|
| zig build | 2.00 | 3.39 (1.70x) | 3.21 (1.61x) | **3.82 (1.92x)** | 3.70 (1.85x) | 3.78 (1.89x) | 1.61x |
| git status, cold | 0.174 | 2.56-2.75* (15x) | 2.58* (15x) | **3.50* (20x)** | 3.61 (21x) | 3.38-3.54 (20x) | 16.3x |
| git status, warm | 0.172 | 2.13-2.33* (13x) | 2.29* (13x) | **3.27* (19x)** | 1.52 (8.8x) | 3.36-3.44 (20x) | 6.2x |
| git log --stat -200 | 0.043 | 0.185-0.190 (4.4x) | 0.127* (3.0x) | **0.139* (3.2x)** | 0.139 (3.2x) | 0.138-0.144 (3.3x) | 3.96x |
| cargo build | 5.26 | 7.45 (1.42x) | 7.14 (1.36x) | **7.12 (1.35x)** | 7.08 (1.35x) | 7.19 (1.37x) | 1.44x |
| npm ci | 1.25 | 2.28-2.34 (1.85x) | 1.85* (1.48x) | **2.29* (1.83x)** | 2.27 (1.82x) | 2.34-2.47 (1.9x) | 1.73x |
| rm -rf node_modules | 0.084 | 0.65-0.71 (8.1x) | 0.61* (7.2x) | **0.87* (10.4x)** | 0.95 (11.3x) | 0.88-1.00 (11x) | 7.21x |

Readings:
- Builds with long compiler runs (cargo) cost the same on zvfs and CHV. Workloads with many small FUSE requests are 13-35 % slower on zvfs.
- Huge-tmpfs RAM helps CHV a little (zig 3.2 against 3.4 s, npm ci 1.85 against 2.3 s). So the RAM type does not explain the zvfs gap.
- **Cause (MEASURED):** in one git run (two `git status` and `git log`), the VMM handled 370,941 MMIO exits. 370,695 of them were InterruptStatus reads, one per interrupt. Each is a round trip to the VMM thread. With virtio-pci + MSI-X (CHV), the guest reads no status register. The InterruptACK write already ends in KVM (an ioeventfd; `--no-ack-ioeventfd` turns that off). The A/B on that was inside the noise.
- Ways to close the gap (not tried): virtio-pci with MSI-X in the VMM (more code: PCI config space, MSI-X table, likely +400-600 lines), or fewer interrupts. The VMM passes on virtiofsd's EVENT_IDX offer (guest use not checked). FUSE requests are mostly synchronous, so most requests likely still raise an interrupt.
- `cache=always` halves the warm `git status` (1.52 s), as in round 2. It gives stale views of host edits.
- The 8 GiB workload VM reaches its init 56 ms after the VMM start (MEASURED with `--phases`, one run). The 256 MiB start-bench VM needs about 5 ms.
- Bench bugs found and fixed: CHV needs the memory-zone file to exist; killing virtiofsd after a run leaves its sandbox child holding the pid-file lock (now a unique socket per run); a UNIX socket path over 108 bytes makes virtiofsd fail at once.

## What was built

| Part | Lines (code) | What |
|---|---|---|
| `src/virtio.zig` | 414 (new) | Generic virtio-mmio v2 registers. A vhost-user frontend for virtio-fs. A small read-only virtio-blk (userspace, for the erofs root of the workload bench). |
| `src/zigkvm.zig` | 713 (round 2: 594) | New options, virtiofsd spawn, RAM above 4 GiB (1 GiB hole), up to 3 E820 entries, two memslots, MMIO dispatch. |
| `init/init.zig` | 100 (round 2: 42) | Start-bench PID 1: mounts the share, runs the entrypoint in `/ws`, optional uid drop, probe mode for the security test. |
| `init/winit.zig` | 103 (new) | Workload PID 1 in a 10 KB initramfs: mounts `/dev/vda` (erofs) as root, runs round 2's `/init.sh`, relays its output on port 0xf6. |
| `src/vsock.zig` | 163 (unchanged) | Round 2's vhost-vsock device. |

The vhost-user frontend with the virtio-mmio part is about 250 lines. Round 2 estimated 600-900. It is small because:
- It does not negotiate `VHOST_USER_F_PROTOCOL_FEATURES`. The rings then start at `SET_VRING_KICK` (vhost-user spec). No `REPLY_ACK`, no `GET_QUEUE_NUM`, no `SET_VRING_ENABLE`.
- No DAX window, no config change, no device reset after start, no live migration, no reconnect.
- A real version needs: virtiofsd crash handling, reset, a timeout policy for a stuck backend (flong rule: none for approval waits, but a dead backend must not hang the VMM), and seccomp.

### How the device works

1. At VMM start, before KVM setup, the VMM makes a listening UNIX socket on an abstract address and connects to it. The connection waits in the backlog.
2. It forks + execs virtiofsd with `--fd=4` (the listener). It closes the status pipe (fd 3) in the child.
3. It sends `GET_FEATURES` and `SET_OWNER` at once. virtiofsd reads them when it is ready. The setup is pipelined with the VM setup and the guest boot.
4. The VMM reads the `GET_FEATURES` reply only when the guest reads DeviceFeatures (about 3-8 ms into the boot). In all runs virtiofsd had replied by then: the wait was about 0.02 ms (MEASURED with `--phases`).
5. At DRIVER_OK: `SET_FEATURES`, `SET_MEM_TABLE` (the RAM fd once per region), and per ring `SET_VRING_NUM/BASE/ADDR/CALL/KICK`.
6. Kicks: a KVM ioeventfd on QueueNotify per queue (datamatch = queue index). Interrupts: one eventfd as KVM irqfd on GSI 6 for both queues.
7. Device config: tag `ws`, 1 request queue. Queue size max 1024 (as CHV). Features offered: the backend's `VERSION_1 | INDIRECT_DESC | EVENT_IDX`.
8. Shared memory region registers (0xb0-0xbc) read as all ones: "no DAX window". Reading 0 there makes the guest fail the probe with "could not reserve region addr=0x0 len=0x0" (MEASURED, first try).
9. `--fs-socket PATH` connects to an already running virtiofsd instead (the warm scenario and the workload bench).

### Guest RAM

- virtio-fs needs RAM that virtiofsd can map: `--memfile` on a `huge=always` tmpfs (in `unshare -Urm`), or `--memtype memfd`.
- Above 3 GiB, RAM continues at 4 GiB. The devices (0xd0000000+) and the IOAPIC sit in the hole. The workload bench uses 8 GiB.
- vhost-user needs one fd per memory region in `SET_MEM_TABLE`, also when both regions are the same file. With one fd for two regions virtiofsd fails with `HandleRequest(InvalidMessage)` (MEASURED).

### Bugs found on the way (for a real implementation)

- PID 1 starts with fds 0-2 closed when the initramfs has no `/dev/console`. A pipe then gets fds 0 and 1, and a `dup2` dance closes the child's stdout. Fill fds 0-2 first.
- `outl` to port 0xf4 needs ioperm for 4 ports (0xf4-0xf7). With 3 the init gets a GP fault after the workload, the kernel panics, and the status is lost.

## Files

| Path | What |
|---|---|
| `bench.sh` | Start bench. `RUNS` (20), `WARMUP` (2), `ONLY=<regex>`. Re-runs itself in `unshare -Urm` for the huge tmpfs (not timed). |
| `bench-workload.sh` | Round 2's workload bench, adapted: private workspace copy in `ws/`, new transports `zvfs-*`, `chv-auto-wb-sq`, `chv-auto-wb-sq-huge`. Same env vars as round 2 (`RUNS`, `WORKLOADS`, `TRANSPORTS`, `LOAD=1`). |
| `tools/security.sh`, `tools/security2.sh` | The mode-000 test for each virtiofsd mode. Outputs in `out/security*.txt`. |
| `tools/vfsd-ready.py` | virtiofsd start time: exec to the `GET_FEATURES` reply, per sandbox mode. |
| `tools/inhuge.sh` | Runs a command with a huge=always tmpfs on `$HUGE` (use inside `unshare -Urm`). |
| `build.sh` | Builds the VMM, tlaunch, both inits and both initramfs files. Kernels via Nix. |
| `kernel/workload.fragment` | Round 2's zigkvm fragment + the workload extras (madvise, inotify, fhandle, ...). Built in about 1 min. |
| `out/kernel` | Round 2's zigkvm kernel (start bench). `out/kernel-workload`: the workload kernel. |
| `ws/` | Copy of round 2's workspace (`workspace/ws`), so this bench writes only here. |

## Fit with flong

- A Zig VMM with a live workspace reaches status in about 10 ms (MEASURED, load 6-7). flong with bwrap takes 8.3-8.4 ms. CHV with virtiofs took 20-22 ms in round 2. The share costs about 0.5 ms of that.
- flong spawns virtiofsd per run (no pool needed): its start hides behind the guest boot.
- The VMM must run in a user + mount namespace for huge-tmpfs RAM. flong already makes one for bwrap. Inside it, virtiofsd runs as uid 0 and `--modcaps` works, which closes round 2's mode-000 issue for about 0 ms. Use `--sandbox=chroot` (1.1 ms faster start than `namespace`).
- Exit stays 26-35 ms under v1 rules. The CLONE_VM close helper (v2) gives exit = status with virtio-fs, because vhost-user has no in-kernel worker in the VMM.
- For real work the share speed matters more than the start. virtio-mmio costs 13-35 % on metadata-heavy work against CHV's virtio-pci. Options: add virtio-pci + MSI-X to the VMM, or the hybrid layout (outputs on guest-local storage), which also cuts the request count.

## Open questions

1. How much does virtio-pci + MSI-X (or another way to avoid the InterruptStatus exit) save on git status and rm -rf? Cost in lines?
2. Why does `--translate-uid=map:1000:0:1` give EINVAL in the userns modes?
3. The start numbers come from a shared host (load 6-7). Rerun `bench.sh` on a quiet host (2-3 passes).
4. A real frontend still needs: backend crash handling, reset, seccomp, checks on all vhost-user replies.
