// ptydrive: run a command on a new pty and drive it with a script; time each step.
// Usage: ptydrive [--rows R] [--cols C] [STEP...] -- CMD ARGS...
// The command gets the pty slave as fd 0-2 (controlling terminal, own session) and a
// status pipe as fd 3 (as tlaunch). Steps run in order:
//   wait:TEXT     wait until the output so far contains TEXT (after the previous wait's match)
//   send:HEX      write the bytes (hex) to the master
//   winch:R,C     set the window size on the master (the kernel sends SIGWINCH)
//   mark:NAME     record the time as NAME
//   sig:N         send signal N to the command (its pid)
// At the end it waits for the status and the exit. Output (stdout):
//   one line per mark "mark NAME us", then "status_us S exit_us E guest G code C",
//   then the output as a quoted string.
// Times are microseconds from just before the fork. Every wait has a 10 s limit (a test tool).
const std = @import("std");
const linux = std.os.linux;

fn nowNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}

fn die(m: []const u8) noreturn {
    std.debug.print("ptydrive: {s}\n", .{m});
    linux.exit_group(2);
}

var outbuf: [1 << 20]u8 = undefined;
var outlen: usize = 0;
var t0: i128 = 0;
var master: i32 = -1;
var status_fd: i32 = -1;
var guest: i64 = -1;
var t_status: i128 = 0;

/// Read what is there (up to `ms`); records the status when it comes.
fn pump(ms: i32) void {
    var pf = [2]linux.pollfd{
        .{ .fd = master, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = status_fd, .events = linux.POLL.IN, .revents = 0 },
    };
    if (linux.poll(&pf, 2, ms) <= 0) return;
    if (pf[0].revents != 0) {
        const r = linux.read(master, outbuf[outlen..].ptr, outbuf.len - outlen);
        if (linux.E.init(r) == .SUCCESS) outlen += r;
    }
    if (pf[1].revents != 0) {
        var b: [4]u8 = undefined;
        const r = linux.read(status_fd, &b, 4);
        if (r == 4) {
            t_status = nowNs();
            guest = std.mem.readInt(u32, &b, .little);
        }
        status_fd = -1;
    }
}

pub fn main() void {
    const argv = std.os.argv;
    var rows: u16 = 24;
    var cols: u16 = 80;
    var i: usize = 1;
    var steps_start: usize = 0;
    var steps_end: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        if (std.mem.eql(u8, a, "--rows")) {
            i += 1;
            rows = std.fmt.parseInt(u16, std.mem.span(argv[i]), 10) catch die("rows");
        } else if (std.mem.eql(u8, a, "--cols")) {
            i += 1;
            cols = std.fmt.parseInt(u16, std.mem.span(argv[i]), 10) catch die("cols");
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        } else {
            if (steps_start == 0) steps_start = i;
            steps_end = i + 1;
        }
    }
    if (i >= argv.len) die("usage: ptydrive [--rows R] [--cols C] [STEP...] -- CMD...");
    const cargv: [*:null]const ?[*:0]const u8 = @ptrCast(argv.ptr + i);

    master = @intCast(linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0));
    var unlock: c_int = 0;
    _ = linux.ioctl(master, 0x40045431, @intFromPtr(&unlock));
    var n: u32 = 0;
    _ = linux.ioctl(master, 0x80045430, @intFromPtr(&n));
    var nb: [32]u8 = undefined;
    const name = std.fmt.bufPrintZ(&nb, "/dev/pts/{d}", .{n}) catch unreachable;
    var ws = [4]u16{ rows, cols, 0, 0 };
    _ = linux.ioctl(master, 0x5414, @intFromPtr(&ws));
    var sp: [2]i32 = undefined;
    _ = linux.pipe2(&sp, .{ .CLOEXEC = true });
    status_fd = sp[0];

    t0 = nowNs();
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.setsid();
        const s: i32 = @intCast(linux.open(name.ptr, .{ .ACCMODE = .RDWR }, 0));
        _ = linux.ioctl(s, 0x540e, 0);
        _ = linux.dup2(s, 0);
        _ = linux.dup2(s, 1);
        _ = linux.dup2(s, 2);
        _ = linux.dup2(sp[1], 3);
        _ = linux.execve(cargv[0].?, cargv, @ptrCast(std.os.environ.ptr));
        linux.exit_group(127);
    }
    _ = linux.close(sp[1]);
    const pidfd: i32 = @intCast(linux.pidfd_open(@intCast(pid), 0));

    var marks: [32]struct { name: []const u8, t: i128 } = undefined;
    var nm: usize = 0;
    var match_from: usize = 0;
    if (steps_start != 0) for (argv[steps_start..steps_end]) |sa| {
        const st = std.mem.span(sa);
        if (std.mem.startsWith(u8, st, "wait:")) {
            const want = st[5..];
            const limit = nowNs() + 10 * std.time.ns_per_s;
            while (std.mem.indexOf(u8, outbuf[match_from..outlen], want) == null) {
                if (nowNs() > limit) die("wait timed out");
                pump(100);
            }
            match_from += std.mem.indexOf(u8, outbuf[match_from..outlen], want).? + want.len;
        } else if (std.mem.startsWith(u8, st, "send:")) {
            var b: [256]u8 = undefined;
            const bytes = std.fmt.hexToBytes(&b, st[5..]) catch die("bad hex");
            _ = linux.write(master, bytes.ptr, bytes.len);
        } else if (std.mem.startsWith(u8, st, "winch:")) {
            var it = std.mem.splitScalar(u8, st[6..], ',');
            const r = std.fmt.parseInt(u16, it.next().?, 10) catch die("winch");
            const c = std.fmt.parseInt(u16, it.next().?, 10) catch die("winch");
            var w = [4]u16{ r, c, 0, 0 };
            _ = linux.ioctl(master, 0x5414, @intFromPtr(&w));
        } else if (std.mem.startsWith(u8, st, "mark:")) {
            marks[nm] = .{ .name = st[5..], .t = nowNs() };
            nm += 1;
        } else if (std.mem.startsWith(u8, st, "sig:")) {
            _ = linux.kill(@intCast(pid), std.fmt.parseInt(i32, st[4..], 10) catch die("sig"));
        } else die("unknown step");
    };
    // The status, then the exit (draining the output).
    const limit = nowNs() + 10 * std.time.ns_per_s;
    while (true) {
        var pf = [1]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&pf, 1, 0) == 1 and status_fd < 0) break;
        if (nowNs() > limit) {
            _ = linux.kill(@intCast(pid), linux.SIG.KILL);
            break;
        }
        pump(5);
    }
    var stw: u32 = 0;
    _ = linux.wait4(@intCast(pid), &stw, 0, null);
    const t_exit = nowNs();
    while (true) {
        var pf = [1]linux.pollfd{.{ .fd = master, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&pf, 1, 0) != 1) break;
        const r = linux.read(master, outbuf[outlen..].ptr, outbuf.len - outlen);
        if (linux.E.init(r) != .SUCCESS or r == 0) break;
        outlen += r;
    }
    const code: u32 = if (stw & 0x7f == 0) (stw >> 8) & 0xff else 128 + (stw & 0x7f);
    var w = std.fs.File.stdout().writerStreaming(&.{});
    const o = &w.interface;
    for (marks[0..nm]) |m| o.print("mark {s} {d}\n", .{ m.name, @divTrunc(m.t - t0, 1000) }) catch {};
    o.print("status_us {d} exit_us {d} guest {d} code {d}\n", .{ if (guest >= 0) @divTrunc(t_status - t0, 1000) else -1, @divTrunc(t_exit - t0, 1000), guest, code }) catch {};
    o.print("output \"{f}\"\n", .{std.zig.fmtString(outbuf[0..outlen])}) catch {};
}
