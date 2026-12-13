// tbox: guest test tools for zigkvm-ctl, one static binary, applet by argv[0] basename
// or by argv[1] when argv[0] is "tbox".
//   echo ARGS...     print ARGS
//   cat              stdin -> stdout until EOF (rcat: print "ready" first)
//   gen N            write N bytes ('x', 64 KiB writes)
//   ord N            N numbered lines; odd ones to stdout, even ones to stderr
//   tty              print isatty(0,1,2) and the window size
//   sigwait          print "ready", then report each SIGWINCH; die by SIGINT/SIGTERM
//                    (default action, so the status is 128+n)
//   exit N           exit with N
//   killme N         kill itself with signal N
//   env              print the environment and the cwd
const std = @import("std");
const linux = std.os.linux;

fn out(fd: i32, b: []const u8) void {
    var off: usize = 0;
    while (off < b.len) {
        const n = linux.write(fd, b[off..].ptr, b.len - off);
        if (linux.E.init(n) != .SUCCESS) return;
        off += n;
    }
}

var big: [65536]u8 = undefined;

pub fn main() void {
    const argv = std.os.argv;
    var a: []const [*:0]u8 = argv;
    var name = std.fs.path.basename(std.mem.span(a[0]));
    if (std.mem.eql(u8, name, "tbox") and a.len > 1) {
        a = a[1..];
        name = std.mem.span(a[0]);
    }
    var buf: [256]u8 = undefined;
    if (std.mem.eql(u8, name, "echo")) {
        for (a[1..], 0..) |s, i| {
            if (i > 0) out(1, " ");
            out(1, std.mem.span(s));
        }
        out(1, "\n");
    } else if (std.mem.eql(u8, name, "cat") or std.mem.eql(u8, name, "rcat")) {
        if (name[0] == 'r') out(1, "ready\n");
        while (true) {
            const n = linux.read(0, &big, big.len);
            if (linux.E.init(n) != .SUCCESS or n == 0) break;
            out(1, big[0..n]);
        }
    } else if (std.mem.eql(u8, name, "gen")) {
        var left = std.fmt.parseInt(u64, std.mem.span(a[1]), 10) catch 0;
        @memset(&big, 'x');
        while (left > 0) {
            const n = @min(left, big.len);
            out(1, big[0..n]);
            left -= n;
        }
    } else if (std.mem.eql(u8, name, "ord")) {
        const n = std.fmt.parseInt(u64, std.mem.span(a[1]), 10) catch 0;
        var i: u64 = 1;
        while (i <= n) : (i += 1) {
            const s = std.fmt.bufPrint(&buf, "{d}\n", .{i}) catch unreachable;
            out(if (i % 2 == 1) 1 else 2, s);
        }
    } else if (std.mem.eql(u8, name, "tty")) {
        var ws: [4]u16 = .{ 0, 0, 0, 0 };
        _ = linux.ioctl(0, 0x5413, @intFromPtr(&ws));
        var t: [36]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "isatty {d}{d}{d} rows {d} cols {d}\n", .{
            @intFromBool(linux.E.init(linux.ioctl(0, 0x5401, @intFromPtr(&t))) == .SUCCESS),
            @intFromBool(linux.E.init(linux.ioctl(1, 0x5401, @intFromPtr(&t))) == .SUCCESS),
            @intFromBool(linux.E.init(linux.ioctl(2, 0x5401, @intFromPtr(&t))) == .SUCCESS),
            ws[0], ws[1],
        }) catch unreachable;
        out(1, s);
    } else if (std.mem.eql(u8, name, "sigwait")) {
        // SIGWINCH through a signalfd; SIGINT/SIGTERM keep the default action.
        var set: u64 = @as(u64, 1) << (linux.SIG.WINCH - 1);
        _ = linux.syscall4(.rt_sigprocmask, linux.SIG.BLOCK, @intFromPtr(&set), 0, 8);
        const sfd: i32 = @intCast(linux.syscall4(.signalfd4, @bitCast(@as(isize, -1)), @intFromPtr(&set), 8, 0));
        out(1, "ready\n");
        while (true) {
            var si: linux.signalfd_siginfo = undefined;
            if (linux.E.init(linux.read(sfd, @ptrCast(&si), @sizeOf(linux.signalfd_siginfo))) != .SUCCESS) break;
            var ws: [4]u16 = .{ 0, 0, 0, 0 };
            _ = linux.ioctl(0, 0x5413, @intFromPtr(&ws));
            const s = std.fmt.bufPrint(&buf, "winch rows {d} cols {d}\n", .{ ws[0], ws[1] }) catch unreachable;
            out(1, s);
        }
    } else if (std.mem.eql(u8, name, "exit")) {
        linux.exit_group(std.fmt.parseInt(u8, std.mem.span(a[1]), 10) catch 1);
    } else if (std.mem.eql(u8, name, "killme")) {
        const s = std.fmt.parseInt(i32, std.mem.span(a[1]), 10) catch 9;
        _ = linux.kill(linux.getpid(), s);
        while (true) _ = linux.pause();
    } else if (std.mem.eql(u8, name, "env")) {
        for (std.os.environ) |e| {
            out(1, std.mem.span(e));
            out(1, "\n");
        }
        var cwd: [256]u8 = undefined;
        const r = linux.getcwd(&cwd, cwd.len);
        if (linux.E.init(r) == .SUCCESS) {
            out(1, "cwd ");
            out(1, std.mem.sliceTo(&cwd, 0));
            out(1, "\n");
        }
    } else {
        out(2, "tbox: unknown applet\n");
        linux.exit_group(2);
    }
}
