// tlaunch: time one VMM run with CLOCK_MONOTONIC.
// Usage: tlaunch [--timeout-ms N] [--phases] -- VMM ARGS...
// The VMM gets a pipe as fd 3. "status" is the time from just before fork until the
// helper has read the 4-byte exit status from that pipe. "exit" is the time until
// the VMM process has exited (pidfd poll). With --phases, env ZIGKVM_T0 = t0 (ns).
// Output on stdout: "<status_us> <exit_us> <guest_status> <vmm_exit_code>".
// guest_status is -1 if the VMM exited without sending one.
const std = @import("std");
const linux = std.os.linux;

fn nowNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}

fn die(msg: []const u8) noreturn {
    std.debug.print("tlaunch: {s}\n", .{msg});
    linux.exit_group(2);
}

pub fn main() void {
    const argv = std.os.argv;
    var timeout_ms: i32 = 10000;
    var phases = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        if (std.mem.eql(u8, a, "--timeout-ms")) {
            i += 1;
            timeout_ms = std.fmt.parseInt(i32, std.mem.span(argv[i]), 10) catch die("bad timeout");
        } else if (std.mem.eql(u8, a, "--phases")) {
            phases = true;
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
    }
    if (i >= argv.len) die("usage: tlaunch [--timeout-ms N] [--phases] -- VMM ARGS...");
    const vargv: [*:null]const ?[*:0]const u8 = @ptrCast(argv.ptr + i);
    const quiet = std.posix.getenv("LAUNCH_VERBOSE") == null;

    // Environment for the child: ours, plus ZIGKVM_T0 when --phases.
    var envbuf: [512]?[*:0]const u8 = undefined;
    var n: usize = 0;
    for (std.os.environ) |e| {
        if (n >= envbuf.len - 2) break;
        envbuf[n] = e;
        n += 1;
    }
    var t0buf: [64]u8 = undefined;
    var fds: [2]i32 = undefined;
    if (linux.E.init(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) die("pipe2");

    const t0 = nowNs();
    if (phases) {
        const s = std.fmt.bufPrintZ(&t0buf, "ZIGKVM_T0={d}", .{t0}) catch unreachable;
        envbuf[n] = s.ptr;
        n += 1;
    }
    envbuf[n] = null;
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.dup2(fds[1], 3); // dup2 clears CLOEXEC on fd 3
        if (quiet) {
            const nul: i32 = @intCast(linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0));
            _ = linux.dup2(nul, 0);
            _ = linux.dup2(nul, 1);
            _ = linux.dup2(nul, 2);
        }
        _ = linux.execve(vargv[0].?, vargv, @ptrCast(&envbuf));
        linux.exit_group(127);
    }
    _ = linux.close(fds[1]);
    const pidfd: i32 = @intCast(linux.pidfd_open(@intCast(pid), 0));

    var pfd = [1]linux.pollfd{.{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 }};
    var guest: i64 = -1;
    var t_status: i128 = 0;
    if (linux.poll(&pfd, 1, timeout_ms) == 1) {
        var b: [4]u8 = undefined;
        const r = linux.read(fds[0], &b, 4);
        t_status = nowNs();
        if (r == 4) guest = std.mem.readInt(u32, &b, .little);
    }
    var ppfd = [1]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&ppfd, 1, timeout_ms) != 1) _ = linux.kill(@intCast(pid), linux.SIG.KILL);
    var st: u32 = 0;
    _ = linux.wait4(@intCast(pid), &st, 0, null);
    const t_exit = nowNs();
    if (guest < 0) t_status = t_exit;
    const code: u32 = if (st & 0x7f == 0) (st >> 8) & 0xff else 128 + (st & 0x7f);
    var out: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&out, "{d} {d} {d} {d}\n", .{ @divTrunc(t_status - t0, 1000), @divTrunc(t_exit - t0, 1000), guest, code }) catch unreachable;
    _ = linux.write(1, line.ptr, line.len);
}
