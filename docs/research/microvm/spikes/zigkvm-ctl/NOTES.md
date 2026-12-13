# Spike: zigkvm control channel (zigkvm-ctl)

Goal: a vsock control channel for the round 2 Zig VMM. It must carry argv, env and cwd, the three stdio streams with EOF, a tty mode with the window size, signals and the exit status.
Base: a copy of `../zigkvm` (round 2, spike 3). Round 2's files are not changed.
Host: NixOS, kernel 6.18.66, i9-12900K, 24 threads. No sudo.
Load warning: other agents ran builds and VMs during this spike. The load average was 4 to 30. All numbers here are rough. A measure agent reruns `bench.sh` later.
Labels: MEASURED (here), CLAIMED (a source says it), ESTIMATE.

## Result

- **It works.** 36 of 36 functional tests pass in both vsock modes (`tests.sh`). The tests cover stdin with EOF, exit codes, 128+n, exec failure, env and cwd, stdout and stderr order, 20 MB stdin and 100 MB stdout, SIGINT and SIGTERM forwarding, and the pty with window size, SIGWINCH, Ctrl-C, ^]^]^] and ^D.
- **The channel adds about 0.1-0.3 ms to the status.** MEASURED, phase medians, n=11, load ~4. The guest kernel boot (about 6.5 ms) dominates every mode. From the agent start to the status at the host:
  - port: 0.06 ms
  - vhost-vsock: 0.16 ms
  - in-VMM vsock: 0.29 ms
- **Why round 2's vsock exit was 20-25 ms worse: two `synchronize_rcu` calls in vhost.** MEASURED and confirmed in the 6.18.66 source:
  1. At `exit_group` the vhost worker (a `vhost_task` thread of the VMM process) gets SIGKILL. `vhost_worker_killed()` (drivers/vhost/vhost.c:474-505) calls `synchronize_rcu()`. The process cannot end until its worker thread ends.
  2. The last close of the vhost fd runs `vhost_vsock_dev_release()` (drivers/vhost/vsock.c:733-742), which calls `synchronize_rcu()` again.
  - Round 2's defer-close helper held the fds, so it hid (2) but not (1). That is the 20-25 ms that was left.
- **Fix A, the virtio-vsock device in the VMM (`--ctl novhost`, `src/vsockdev.zig`):** no vhost fd and no worker thread. Exit is the same as with the port path: the KVM close only. With the close helper, exit is the same as the status. MEASURED, 5 runs, load ~4: exit 19-28 ms without the helper, status + 0.00-0.13 ms with it.
- **Fix B, with vhost (`--owner-helper`):** a CLONE_VM helper is cloned before `VHOST_SET_OWNER` and makes that call itself. The vhost worker is then the helper's thread, and the helper holds copies of the VM and vhost fds. MEASURED: exit = status + 0.03-0.06 ms. This is the v2 close helper that round 2 asked for, and it now works with vhost.
- **I/O** (MEASURED, `out/io-1.txt`, medians of 5, load ~4.7, final build):

| Measure | vhost | in-VMM vsock | Note |
|---|---|---|---|
| 100 MB guest stdout -> host pipe | 3.25 GB/s | 2.60 GB/s | host `gen \| cat`: 5.8 GB/s |
| same, payload writes to the socket itself (`--direct`) | 3.37 GB/s | 3.34 GB/s | the guest pipe copy costs the device more |
| 100 MB host file -> guest `cat` -> host pipe | 1.78 GB/s | 1.05 GB/s | the guest RX buffers are 3.7 KB each |
| same, `--direct` | 2.10 GB/s | 1.42 GB/s | |
| Ctrl-C (0x03 byte on the tty) -> status 130 at the host | 0.092 ms | 0.134 ms | n=10, medians |
| `echo hi`: spawn to "hi" + status at the host | 8.6-10.0 ms | 9.3-10.7 ms | bench rows zctl-echo* |

- **Stdout order:** each stream keeps its own order. The order between stdout and stderr is kept only when they share an open file description (for example `2>&1` or `2>&1 | cat`). Then the host finds this with `kcmp` and the guest gives the payload one pipe for both. Tested with 20,000 lines. With two separate files there is no order to keep, as on the host.

## Start bench (bench.sh)

All rows: 1 vCPU, 256 MiB, `--irq nopit` (vsock needs an IOAPIC, so every row uses it), round 2's kernel, stdin /dev/null.

MEASURED: 2 passes (`out/bench-1.txt`, `out/bench-2.txt`), 20 runs + 2 warm-ups each, load1 4.3-4.7 (load5 about 7). Each cell gives the range of the two pass values. Round 2's numbers are from its quieter host.

| Scenario | status median | status p90 | exit median | exit p90 |
|---|---|---|---|---|
| r2-true-port (round 2 init, reference) | 8.47-9.39 | 11.33-11.46 | 26.4-30.8 | 31.3-35.4 |
| r2-true-vsock (round 2 init, reference) | 8.65-9.15 | 10.18-12.08 | 40.8-40.9 | 47.4-48.3 |
| **zctl-true-port** | **8.22-8.67** | 11.20-11.39 | 23.3-24.4 | 27.4-29.7 |
| **zctl-true-vsock** (vhost, 4 streams) | **9.22-9.23** | 12.32-12.39 | 45.8-45.9 | 50.3-53.5 |
| **zctl-true-vsock-novhost** | **9.53-9.93** | 12.13-12.42 | **26.4-30.3** | 31.4-32.4 |
| **zctl-echo** (vhost, "hi\n" checked) | 8.58-9.97 | 9.84-12.66 | 43.3-43.4 | 51.2 |
| zctl-echo-novhost | 9.30-10.73 | 12.51-12.69 | 28.3-29.3 | 32.3-33.4 |
| zctl-true-vsock-deferclose | 8.85-9.76 | 10.23-12.88 | 25.8-26.4 | 29.3-33.3 |
| **zctl-true-vsock-ownerhelper** | 9.01-9.32 | 10.52-12.15 | **9.05-9.36** | 10.6-12.2 |
| **zctl-true-vsock-novhost-deferclose** | 9.07-9.37 | 10.97-11.60 | **9.19-9.44** | 11.1-11.7 |

Points:
- **vsock status against port status:** the full channel over vhost (4 streams, EXIT after EOFs) takes 9.2 ms. The agent on port 0xf4 takes 8.2-8.7 ms. The difference is about 0.6-1.0 ms, which matches round 2's 4-byte vsock status (+0.7-1 ms). The phase data shows only 0.1-0.3 ms in the channel itself. The rest is noise or guest boot work for the virtio-mmio device (not split out). The pass-to-pass noise is about 1 ms, so differences between the vsock modes under 1 ms are not significant.
- The agent costs no more than round 2's init: zctl-true-port is 8.2-8.7 ms, r2-true-port is 8.5-9.4 ms. That includes /start, devtmpfs and PATH search.
- **`echo hi` round trip** (spawn until "hi\n" is in the host pipe and the status is known): 8.6-10.0 ms over vhost, 9.3-10.7 ms without vhost. That is the same as `true`.
- **Exit under v1 rules (no helper):** novhost 26-30 ms, the same as the port rows (KVM close only). vhost is 41-46 ms.
- **Exit with a helper:** the owner helper (vhost) and the defer-close helper (novhost) both give exit = status + 0.04-0.12 ms.
- Every run returned guest status 0. For the echo rows every run also returned 3 stdout bytes.

## Protocol (src/proto.zig)

1. **Start info has no round trip.** The VMM appends a second newc cpio archive with one file, `/start`, to the initramfs in guest RAM. The file holds a 64-byte header (magic, flags, port, argc, envc, window size, kernel termios), then cwd, argv and env as NUL-terminated strings. The guest reads it at boot.
2. **One vsock stream connection per stream.** The guest connects all of them at once (non-blocking) and sends one id byte first on each. Each stream gets vsock credit flow control and shutdown(SHUT_WR) as its EOF, so a payload that does not read stdin cannot block signals or output.
   - Pipe mode: CTL, IN, OUT, ERR. ERR is left out when fd 1 and fd 2 are one open file.
   - Tty mode: CTL and TTY (both directions, on the guest pty master). ERR is added only when the host's stderr is not the terminal (tty.zig quirk 43).
3. **CTL frames** have a 4-byte header (type u16, len u16).
   - Host to guest: SIG {signo}, WINSZ {4 x u16}.
   - Guest to host: EXIT {code}, sent after OUT, ERR and TTY are at EOF.
4. **Port:** the vhost mode listens on `VMADDR_PORT_ANY`, so there is no host-wide port to agree on. It accepts only the guest's CID, which vhost sets and the guest cannot forge. The in-VMM mode has no host socket at all.

## Guest agent (src/agent.zig, 21 KB static, PID 1)

- It mounts devtmpfs on /dev. In tty mode it also mounts devpts. With `--proc` it mounts /proc.
- It starts the stream connects, makes the pipes or the pty (caller's termios and window size, TIOCSCTTY, setsid), and forks the payload at once. The pipes buffer the payload's output until the streams are up.
- It finds the command in PATH. When exec fails it writes "zkagent: cannot run X: ENOENT" to stderr and exits 127 (126 for EACCES or ENOEXEC).
- It relays streams to pipes or the pty in one poll loop with one buffer per direction, as flong's tty.zig.
- SIG frames go to kill(-pgid) of the payload, as `tini -g`. WINSZ frames go to TIOCSWINSZ on the master, and the guest kernel then sends SIGWINCH.
- When the payload exits, the agent SIGKILLs every other process (as at the end of a PID namespace). It drains the output to EOF, shuts the streams down and sends EXIT. The code is 128+n for a signal death.
- It never shuts the guest down: the VMM exits when it has the status. This avoids a race that round 2 has (see "Surprises").
- Port mode (`--ctl port`): the same agent and /start, but stdio is /dev/null and the status goes to port 0xf4.

## Host relay (src/relay.zig), as flong tty.zig and sig.zig need

- `prepare` runs before boot:
  - It blocks TERM, HUP, INT, QUIT, WINCH and CONT before any thread starts, and reads them from a signalfd (sig.zig).
  - It uses tty mode when fd 0 and fd 1 are terminals, and copies the termios and window size into /start.
  - It finds whether fd 1 and fd 2 are one open file (merged stderr).
- `run` is a thread with one poll loop and no timeout. It polls the signalfd, the accept source, CTL and the pumps.
  - Each output fd is opened again through /proc/self/fd when it is a pipe or a tty, as tty.zig's reopenOut. The loop can then write without blocking, and the caller's file flags do not change.
  - Socket output is written with MSG_DONTWAIT. Regular files are written as they are.
  - TERM, HUP, INT and QUIT go to the guest as SIG frames. WINCH sends a WINSZ frame. CONT puts raw mode back.
  - ^]^]^] sends SIGKILL, and the status is then 137.
  - stdin EOF shuts the IN or TTY stream down. In tty mode the guest then closes the pty master and the session hangs up, as tty.zig's closeMaster.
- The status is ready when EXIT has come and every output stream is at EOF and written. The relay then puts the terminal modes back, writes the status to fd 3 and exits with it.
- Not ported:
  - the watchdog that puts the modes back when the launcher is killed
  - the SIGTTOU handling for a background job
  - a queue for signals that come before CTL is up (they are dropped now)
  - the OSC 666 container mark

## In-VMM virtio-vsock device (src/vsockdev.zig, 547 lines of code)

- It does virtio-mmio v2 with VERSION_1 only: no event idx, no indirect descriptors, no seqpacket.
- TX is handled on the vCPU thread at the QueueNotify MMIO exit. The vCPU thread replies (RESPONSE, credit updates) into the RX ring at once.
  - The payload goes from guest memory to the AF_UNIX socketpair with `writev`.
  - Bytes the socketpair does not take wait in a per-connection buffer the size of the credit we gave (256 KiB).
- RX is a device thread. It polls the socketpairs and a wake eventfd. It reads up to the guest's credit (64 KiB at most) and spreads it over the guest's 3.7 KB RX buffers. The interrupt goes through the irqfd on GSI 5.
- Each guest connection becomes a socketpair. The relay gets its end through a pipe, so the relay code is the same as with AF_VSOCK.
  - Cost: one more copy on each byte (guest -> socketpair -> relay -> host fd).
  - ESTIMATE: a relay that reads the device's buffers directly would remove the copy and the socketpair.
- It checks the bounds of every guest address and length. It answers unknown ports with RST, and an overrun of the given credit with RST.
- Gains against vhost:
  - no `synchronize_rcu` at exit
  - no host-wide CID or port
  - nothing on the host can connect to the guest
  - no /dev/vhost-vsock access needed
- Costs: 20% less stdout throughput (equal with `--direct`), 40% less stdin throughput, and about +0.1 ms in the channel phases (each TX kick is an exit to userspace). The start bench cannot tell the start cost apart from the noise: status 9.5-9.9 ms against 9.2 ms for vhost.

## Code size (lines of code, without comments or blank lines)

| File | Code | What |
|---|---|---|
| src/proto.zig | 210 | start info, streams, frames, Pump (shared) |
| src/agent.zig | 387 | guest agent |
| src/relay.zig | 280 | host relay |
| src/zigkvm.zig | 765 (round 2: 594) | +171: options, /start cpio, wiring, owner helper |
| src/vsockdev.zig | 547 | in-VMM vsock device |
| src/vsock.zig | 163 | round 2's vhost-vsock device (owner hook, backlog 16) |

- The channel is about 1,050 lines without the device, and about 1,550 with it. Round 2's ESTIMATE was 500-1000 lines for the protocol and the agent.

## Surprises

1. **Round 2's vsock status path has a race.** Its init writes the 4-byte status and reboots at once. When the host is loaded, the reboot can stop the device before the vhost worker sends the packet. The VMM then says "guest stopped before it sent a status". MEASURED: 4 of 6 runs at load ~26, and 2 of 3 in the smoke bench. The QEMU vsock failures in round 2 (2 of 20) may have the same cause. This was not checked. The agent here waits on CTL and never shuts down.
2. **Typed-ahead input is cooked.** Bytes typed before the relay sets raw mode are cooked by the caller's terminal. A ^D becomes a NUL when the mode changes (n_tty keeps EOF as a disabled char). flong has the same behavior. The test waits for "ready" first.
3. The vhost listen backlog of 1 in round 2's vsock.zig refuses parallel connects. It is 16 here.
4. `--direct` (the payload writes to the vsock socket) is only about 10% faster for stdout. It breaks `/dev/stdout` (a socket gives ENXIO on open), so it is not the default.
5. My first `--direct` build set O_NONBLOCK on the sockets it shares with the payload. The payload's writes then failed with EAGAIN, and `gen` exited 0 after 655 KB. The fix: only CTL and TTY become non-blocking.

## Files

| Path | What |
|---|---|
| `bench.sh` | Start bench: 2 warm-ups + 20 runs per scenario. `RUNS`, `WARMUP`, `ONLY=<regex>`. Builds if needed. |
| `tests.sh` | Functional tests (36). `MODES`, `VMM`. |
| `io.sh` | 100 MB stdout and stdin rates, `--direct`, host reference, Ctrl-C latency. `N`. |
| `build.sh` | Builds zigkvm, tlaunch, ptydrive, agent, tbox, round 2's init, and `out/initramfs.cpio` (round 2) and `out/ctl.cpio` (agent). |
| `src/` | VMM (`zigkvm.zig`), `vsock.zig` (vhost), `vsockdev.zig` (no vhost), `proto.zig`, `relay.zig`, `agent.zig`. |
| `init/tbox.zig` | Guest test tools: echo, cat, rcat, gen, ord, tty, sigwait, exit, killme, env. |
| `tools/tlaunch.zig` | Timer (round 2) + `--stdout-pipe` (first byte, byte count) + `--stdin FILE`. |
| `tools/ptydrive.zig` | Pty driver: wait, send, winch, mark and sig steps; status on fd 3. |
| `tools/phases.sh N INITRD ARGS` | Phase medians, guest marks 1-8 (see the header). |
| `out/` | Build outputs; `kernel` -> round 2's Nix store kernel; `bench-*.txt`, `io-*.txt`. |

## Fit with flong (ESTIMATE)

- The host relay maps onto tty.zig almost one to one. `prepare` picks the mode and gives the guest the slave's modes and size. The poll loop is `wait` with the pty master replaced by the TTY or OUT/ERR/IN streams. `finish` restores the modes. flong's launcher can run the relay in its own process, in place of bwrap's pidfd plus the master. The VMM then only needs to hand the stream fds over, either AF_VSOCK sockets or the device's socketpair ends.
- Recommendation for v1: the in-VMM device (`novhost`).
  - Its status is within the noise of vhost.
  - Its exit is about 15 ms shorter under v1 rules.
  - It has no host-wide CID or port and is not reachable from the host.
  - It needs no /dev/vhost-vsock.
  - It costs about 500 more lines than vhost.
- Use vhost only if stdin throughput matters, or keep vhost with the owner helper for v2.
- Still open:
  - a queue for signals that come before CTL is up
  - the watchdog and SIGTTOU parts of tty.zig
  - fewer streams (lazy IN for a /dev/null stdin)
  - removing the socketpair copy in the device
  - status-time variance on a quiet host (the measure agent's rerun)
