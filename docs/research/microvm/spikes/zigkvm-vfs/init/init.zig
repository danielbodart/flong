// Guest PID 1 for zigkvm-vfs. Static, no libc.
// Env from the kernel command line (all optional):
//   zk_ws=TAG       mount virtio-fs TAG on /ws and run the entrypoint with cwd /ws
//   zk_wsopts=OPTS  mount data for the virtio-fs mount
//   zk_entry=PATH   entrypoint (default /bin/true), e.g. /ws/true (exec from the share)
//   zk_uid=N        the entrypoint runs as uid N, gid N (setgroups none)
//   zk_probe=PATH   no entrypoint: the child probes PATH; status = errno (0 = ok)
//   zk_probe_op=OP  read (default: open + read 1 byte) | create (O_CREAT|O_EXCL + write) |
//                   chmodread (chmod 0644, then read; a chmod error gives 100 + errno)
//   zk_vsock=PORT   also send the status over vsock
//   zk_dmesg=1      after the status, send the kernel log to port 0xf6
// 1. ioperm for the ports.  2. Mark "init started" (port 0xf5 = 1).  3. Mount (port 0xf5 = 3).
// 4. fork + execve the entrypoint.  5. Status to port 0xf4.  6. reboot (reboot=t: triple fault).
const std = @import("std");
const linux = std.os.linux;

fn outb(port: u16, v: u8) void {
    asm volatile ("outb %[v], %[p]"
        :
        : [v] "{al}" (v),
          [p] "{dx}" (port),
    );
}
fn outl(port: u16, v: u32) void {
    asm volatile ("outl %[v], %[p]"
        :
        : [v] "{eax}" (v),
          [p] "{dx}" (port),
    );
}

fn sendVsock(port: u32, code: u32) void {
    const s = linux.socket(40, linux.SOCK.STREAM, 0); // AF_VSOCK
    if (linux.E.init(s) != .SUCCESS) return;
    const Addr = extern struct { family: u16 = 40, rsv: u16 = 0, port: u32, cid: u32 = 2, zero: [4]u8 = .{ 0, 0, 0, 0 } };
    const a = Addr{ .port = port };
    if (linux.E.init(linux.connect(@intCast(s), @ptrCast(&a), @sizeOf(Addr))) != .SUCCESS) return;
    const b = std.mem.toBytes(code);
    _ = linux.write(@intCast(s), &b, 4);
}

fn status(code: u32) noreturn {
    outb(0xf5, 2);
    if (std.posix.getenv("zk_vsock")) |ps| sendVsock(std.fmt.parseInt(u32, ps, 10) catch 0, code);
    outl(0xf4, code);
    if (std.posix.getenv("zk_dmesg") != null) {
        _ = linux.syscall3(.ioperm, 0xf6, 1, 1);
        const n = linux.syscall3(.syslog, 3, @intFromPtr(&logbuf), logbuf.len);
        if (linux.E.init(n) == .SUCCESS) for (logbuf[0..n]) |c| outb(0xf6, c);
    }
    _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
    while (true) {}
}

var logbuf: [1 << 18]u8 = undefined;
var pathbuf: [256]u8 = undefined;

fn z(s: []const u8, buf: []u8) [*:0]const u8 {
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

pub fn main() void {
    if (linux.E.init(linux.syscall3(.ioperm, 0xf4, 4, 1)) != .SUCCESS) linux.exit_group(90);
    outb(0xf5, 1);
    if (std.posix.getenv("zk_ws")) |tag| {
        var tb: [64]u8 = undefined;
        var ob: [256]u8 = undefined;
        _ = linux.mkdir("/ws", 0o755);
        const opt = std.posix.getenv("zk_wsopts");
        const data: usize = if (opt) |o| @intFromPtr(z(o, &ob)) else 0;
        const rc = linux.mount(z(tag, &tb), "/ws", "virtiofs", 0, data);
        if (linux.E.init(rc) != .SUCCESS) status(200 + @as(u32, @intFromEnum(linux.E.init(rc))));
        _ = linux.chdir("/ws");
        outb(0xf5, 3);
    }
    const entry = std.posix.getenv("zk_entry") orelse "/bin/true";
    const probe = std.posix.getenv("zk_probe");
    const uid: ?u32 = if (std.posix.getenv("zk_uid")) |u| std.fmt.parseInt(u32, u, 10) catch null else null;
    const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
    const ep = z(entry, &pathbuf);
    const argv = [_:null]?[*:0]const u8{ep};
    const pid = linux.fork();
    if (pid == 0) {
        if (uid) |u| {
            _ = linux.setgroups(0, &[_]u32{});
            if (linux.E.init(linux.setgid(u)) != .SUCCESS) linux.exit_group(126);
            if (linux.E.init(linux.setuid(u)) != .SUCCESS) linux.exit_group(126);
        }
        if (probe) |p| {
            var pb: [256]u8 = undefined;
            const op = std.posix.getenv("zk_probe_op") orelse "read";
            if (std.mem.eql(u8, op, "create")) {
                const cfd = linux.open(z(p, &pb), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
                if (linux.E.init(cfd) != .SUCCESS) linux.exit_group(@intFromEnum(linux.E.init(cfd)));
                const wn = linux.write(@intCast(cfd), "x", 1);
                if (linux.E.init(wn) != .SUCCESS) linux.exit_group(@intFromEnum(linux.E.init(wn)));
                linux.exit_group(0);
            }
            if (std.mem.eql(u8, op, "chmodread")) {
                const crc = linux.chmod(z(p, &pb), 0o644);
                if (linux.E.init(crc) != .SUCCESS) linux.exit_group(100 + @as(u8, @intCast(@intFromEnum(linux.E.init(crc)))));
            }
            const fd = linux.open(z(p, &pb), .{ .ACCMODE = .RDONLY }, 0);
            if (linux.E.init(fd) != .SUCCESS) linux.exit_group(@intFromEnum(linux.E.init(fd)));
            var b: [1]u8 = undefined;
            const n = linux.read(@intCast(fd), &b, 1);
            if (linux.E.init(n) != .SUCCESS) linux.exit_group(@intFromEnum(linux.E.init(n)));
            linux.exit_group(0);
        }
        _ = linux.execve(ep, &argv, &envp);
        linux.exit_group(127);
    }
    var st: u32 = 0;
    _ = linux.wait4(@intCast(pid), &st, 0, null);
    const code: u32 = if (st & 0x7f == 0) (st >> 8) & 0xff else 128 + (st & 0x7f);
    status(code);
}
