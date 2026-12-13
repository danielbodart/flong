// Guest PID 1 for zigkvm. Static, no libc.
// 1. ioperm for the status and marker ports.  2. Mark "init started" (port 0xf5 = 1).
// 3. fork + execve the entrypoint (/bin/true, or argv[1..] given as init args after "--").
// 4. Write the exit status to port 0xf4 (32-bit).  5. reboot (reboot=t: triple fault).
const std = @import("std");
const linux = std.os.linux;

fn outb(port: u16, v: u8) void {
    asm volatile ("outb %[v], %[p]" : : [v] "{al}" (v), [p] "{dx}" (port));
}
fn outl(port: u16, v: u32) void {
    asm volatile ("outl %[v], %[p]" : : [v] "{eax}" (v), [p] "{dx}" (port));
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

var logbuf: [1 << 18]u8 = undefined;

pub fn main() void {
    if (linux.E.init(linux.syscall3(.ioperm, 0xf4, 4, 1)) != .SUCCESS) linux.exit_group(90);
    outb(0xf5, 1);
    const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
    const argv = [_:null]?[*:0]const u8{"/bin/true"};
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.execve("/bin/true", &argv, &envp);
        linux.exit_group(127);
    }
    var st: u32 = 0;
    _ = linux.wait4(@intCast(pid), &st, 0, null);
    outb(0xf5, 2);
    const code: u32 = if (st & 0x7f == 0) (st >> 8) & 0xff else 128 + (st & 0x7f);
    if (std.posix.getenv("zk_vsock")) |ps| sendVsock(std.fmt.parseInt(u32, ps, 10) catch 0, code);
    outl(0xf4, code);
    // Debug: with zk_dmesg=1 on the kernel command line, send the kernel log to port 0xf6
    // (the VMM copies it to stderr; use --wait-shutdown so the VMM keeps running).
    if (std.posix.getenv("zk_dmesg") != null) {
        _ = linux.syscall3(.ioperm, 0xf6, 1, 1);
        const n = linux.syscall3(.syslog, 3, @intFromPtr(&logbuf), logbuf.len);
        if (linux.E.init(n) == .SUCCESS) for (logbuf[0..n]) |c| outb(0xf6, c);
    }
    _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
    while (true) {}
}
