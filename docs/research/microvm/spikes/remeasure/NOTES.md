# Remeasure: round 1 options with "status" and "exit" times

Date: 2026-12-12. Host: i9-12900K, 24 threads, NixOS, kernel 6.18.66, user dan, no sudo.

Labels: MEASURED = measured here. CLAIMED = a source says it (URL given).

## Goal

Every scenario reports two numbers:
- **status**: time from the spawn of the VMM (or of virtiofsd) until the host knows the exit status of the guest entrypoint.
- **exit**: time from the same start until the VMM process has exited.

For flong and the host floor, status = exit.

## What changed from round 1

Only the status signal and the timer changed. Memory, vCPUs, kernels, core scheduling and the huge tmpfs are the same as in round 1.

| Scenario family | Round 1 config | Change for the status signal |
|---|---|---|
| CHV 53.1 | PVH vmlinux, 1 vCPU, 256 MiB, `--serial off` | `--serial tty`. The init writes `@FLRC=<n>` to ttyS0. The `-vsock` variants keep `--serial off` and add `--vsock`. |
| QEMU 10.2.4 tiny microvm | qboot, no option ROMs, no ACPI, `isa-serial=off` | ISA serial on, `-serial stdio`, marker as for CHV. The `-vsock` variants keep `isa-serial=off` and add `vhost-vsock-device`. |
| Firecracker 1.15.1 cold | 1 vCPU, 128 MiB, tiny 6.12 kernel, erofs root, overlay | Adds a vsock device. The init (`FLMODE=coldv`) uses the restore protocol: connect to port 1001, read the entrypoint, send the status byte. |
| Firecracker restore | snapshot, vsock control | No change. The guest init is rebuilt with the same snapc code. |
| Unikraft elfloader on Firecracker | round 1 Kraftfile and kernel config | ukboot prints `@FLRC=<status>` before shutdown (`uk/flrc-marker.diff`). |
| flong | `baseline/plain.json`, `baseline/net.json` | No change. Timed with `tools/vmt` and not with bash EPOCHREALTIME. |

Why not an I/O port write: the guest kernels have no `CONFIG_X86_IOPL_IOPERM` and no `/dev/port`. A port write from the init is not possible without a kernel change. The CHV debug console (port 0xe9) needs ioperm too.

Why vsock on Firecracker: the guest kernel boots with `8250.nr_uarts=0`, so there is no ttyS0. The restore scenario already uses vsock.

## Signal device cost (MEASURED, `controls.sh`, 15 runs, load ~2.5)

Exit time medians. The round 1 config has no signal device. CHV uses `core_scheduling=off` here to remove the cookie noise.

| Pair | Round 1 config | With signal | Difference |
|---|---|---|---|
| CHV, serial off vs serial tty + marker | 39.0 ms | 39.8 ms | +0.8 ms |
| QEMU, isa-serial off vs on + marker | 42.6 ms | 44.7 ms | +2.1 ms |
| Firecracker, no vsock vs vsock + coldv | 48.3 ms | 46.0 ms | -2.3 ms (noise) |

Conclusion: the signal adds at most about 2 ms. The numbers compare with round 1.

## Smoke results (MEASURED, 3 runs, load ~3.5; NOT the final numbers)

| Scenario | status ms | exit ms | exit - status |
|---|---|---|---|
| flong-true-nonet | 8.4 | 8.4 | 0 |
| flong-true-net | 43.7 | 43.7 | 0 |
| host-fork-exec-true | 1.2 | 1.2 | 0 |
| chv-true | 15.2 | 41.1 | 26 |
| chv-true-nocoresched | 21.0 | 43.5 | 22 |
| chv-true-vsock | 15.9 | 35.3 | 19 |
| chv-true-virtiofs (memfd) | 44.4 | 80.2 | 36 |
| chv-true-virtiofs-nocoresched | 27.0 | 72.4 | 45 |
| chv-true-virtiofs-hugetmpfs-nocoresched | 22.1 | 46.4 | 24 |
| chv-true-virtiofs-hugetmpfs-nocoresched-vsock | 20.8 | 50.2 | 29 |
| qemu-microvm-true | 23.1 | 42.4 | 19 |
| qemu-microvm-true-vsock | 22.0 | 60.4 | 38 |
| qemu-microvm-true-virtiofs (memfd) | 36.9 | 71.1 | 34 |
| qemu-microvm-true-virtiofs-hugetmpfs | 28.8 | 76.2 | 47 |
| qemu-microvm-true-virtiofs-hugetmpfs-vsock | 24.8 | 74.0 | 49 |
| fc-cold-true | 24.5 | 44.5 | 20 |
| fc-cold-pmem-true | 22.8 | 44.7 | 22 |
| fc-snapshot-restore-true | 10.5 | 30.2 | 20 |
| uk-elfloader-true | 8.2 | 31.1 | 23 |

What the smoke run shows (3 runs only; wait for the serial bench):
1. The VMM exit comes 19-49 ms after the status. Without virtiofs it is 19-26 ms: the KVM `rcu_barrier` close from round 1.
2. A vhost-user-fs device adds about 10-25 ms more teardown after the status. The exit time hides that the start cost is smaller.
3. A live virtiofs workspace on CHV costs about 5-7 ms of status time with huge-tmpfs RAM (22 vs 15-21 ms). With memfd RAM it costs about 6-29 ms.
4. QEMU vhost-vsock adds about 18 ms to the exit time, but not to the status time.
5. Firecracker restore gets the status in 10.5 ms. Round 1 measured 11.2 ms with its own timer. This agrees.
6. Unikraft gets the status in 8.2 ms. This is about the same as flong (8.4 ms). Unikraft still cannot run bash or a Nix closure (round 1).
7. The best Linux guest with a live workspace is CHV + virtiofs + huge tmpfs + no core scheduling: about 21-22 ms to the status. That is about 2.5x flong without network, and faster than flong with pasta.

## Surprises

1. The CHV guest uses ttyS0 as a console when the serial port exists, even without `console=`. With `quiet`, only "reboot: Power down" appears, after the marker. It does not change the status time.
2. CHV default core scheduling: the cost depends on other processes on the host. If another process holds a core-scheduling cookie, the cost goes away (round 1). In one control run, `chv-r1-serialoff` with default core scheduling was 51.7 ms and the next pair was 35.9 ms. Use the `-nocoresched` rows to compare VMMs.
3. Under host load ~35 (other agents), the CHV vsock status came 50-150 ms late. At load ~3 it was 15-28 ms. strace showed no delay in CHV itself (guest connect to host accept: 0.5 ms). Treat loaded numbers as noise.
4. The guest CLOCK_MONOTONIC does not line up with the host clock. Do not mix guest and host timestamps.

## Timer

`tools/vmt.c` (static, zig cc, musl). It takes t0 before any per-run setup: socket bind, virtiofsd spawn, memfile. Then it fork+execs the VMM. It polls a pidfd for the VMM exit. It polls the VMM stdout pipe for the marker, or the unix/AF_VSOCK socket for the status byte. Round 1's `launch.c` polled `waitpid` every 50 us. The pidfd removes that small error.

Output: `<status_us> <exit_us> <guest_rc> <vmm_rc>`. The bench marks a run as failed when no status arrives, the guest status is not 0, or the VMM exit code is wrong.

The status signal carries the real exit code (MEASURED): CHV `exit 3` gave 3, CHV vsock `exit 5` gave 5, QEMU vsock `exit 4` gave 4, Firecracker `/bin/false` (absent) gave 127, Unikraft `/three` gave 3.

## Files

All under `/tmp/claude-1000/s/399488573919/scratchpad/microvm/remeasure`:
- `bench.sh`: the benchmark (2 warm-ups + 20 runs per scenario). Env: `RUNS`, `WARMUP`, `ONLY=<regex>`, `BENCH_DEBUG=1`. It re-runs itself in `unshare -Urm` for the huge-tmpfs rows.
- `controls.sh`: signal-device A/B (not part of the bench).
- `tools/vmt.c`, `tools/vmt`: timer.
- `chvq/init.c`, `chvq/initramfs.cpio`: CHV and QEMU guest init (round 1 init + `FLONG_SIG=serial|vsock`) and initramfs (round 1 busybox rootfs).
- `fc/init/init.c`, `fc/init.nix`, `fc/rootfs.nix`, `fc/result-rootfs`: Firecracker init with `FLMODE=coldv`, rebuilt rootfs. It has the same coreutils closure as round 1. `fc/mksnap.py`: copy of round 1.
- `uk/flrc-marker.diff`, `uk/elfloader-fc.kernel`, `uk/rootfs.cpio`, `uk/env.sh`, `uk/build/base/Kraftfile`, `uk/src/`: Unikraft rebuild. Sources are copies of round 1 (with the round 1 TSC patch).
- `flong/plain.json`, `flong/net.json`: copies of the round 1 baseline configs.

Kernels used (unchanged from round 1):
- CHV and QEMU: `chv-qemu/out/vmlinux` (trimmed 6.18.66).
- Firecracker: `/nix/store/67f93ihsyg43awhpx0ppc932x76yk0la-fc-tiny-vmlinux-6.12.120`, pmem: `/nix/store/c7qn4chw7vrjiy9zl3xb7wczpm2znzi7-fc-tiny-vmlinux-6.12.120`.

## Rebuild

1. Timer: `zig cc -target x86_64-linux-musl -static -O2 -o tools/vmt tools/vmt.c` (zig 0.16.0 from nixpkgs).
2. CHV/QEMU init: `zig cc -target x86_64-linux-musl -static -Os -s -o chvq/init chvq/init.c`. Copy `chv-qemu/rootfs`, put the init in, then `find . | cpio -o -H newc --owner=0:0`.
3. Firecracker rootfs: `nix-build fc/rootfs.nix -o fc/result-rootfs`. Update `FCROOT` in `bench.sh` if the store path changes.
4. Unikraft: `. uk/env.sh; cd uk/build/base; kraft build --no-prompt --plat fc --arch x86_64` (about 18 s). Copy `.unikraft/build/base_fc-x86_64` to `uk/elfloader-fc.kernel`.

## Open points

- The bench must run on a quiet host. Another agent does this.
- Both signal types are in the bench for CHV and QEMU. vsock is what flong would use (it also carries argv and the command). The serial marker is the lightest signal.
- No reaper and no CLONE_VM trick here (v2 item).
