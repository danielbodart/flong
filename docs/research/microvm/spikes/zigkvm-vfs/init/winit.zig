// Guest PID 1 for the workload bench on zigkvm-vfs. Static, no libc. Lives in a tiny initramfs.
// 1. Mount /dev/vda (erofs, read only) and make it the root (MS_MOVE + chroot).
// 2. Mount proc, sys, dev, /dev/shm, /run, /tmp as round 2's workspace init.c does.
// 3. Run "bash /init.sh" (round 2's workspace script in the image) with stdout and stderr on a
//    pipe. Copy the pipe to I/O port 0xf6 (the VMM writes it to its stderr).
// 4. Write the exit status to port 0xf4. The VMM exits at once.
// The kernel passes unknown cmdline words (WS_FS=..., WS_OPTS=...) to this init as env.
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
fn outsb(port: u16, p0: [*]const u8, n0: usize) void {
    var p = p0;
    var n = n0;
    asm volatile ("rep outsb"
        : [p] "+{rsi}" (p),
          [n] "+{rcx}" (n),
        : [port] "{dx}" (port),
        : .{ .memory = true });
}

fn say(s: []const u8) void {
    outsb(0xf6, s.ptr, s.len);
}

fn m(src: [*:0]const u8, dst: [*:0]const u8, typ: [*:0]const u8, flags: u32, data: ?[*:0]const u8) void {
    _ = linux.mkdir(dst, 0o755);
    const rc = linux.mount(src, dst, typ, flags, if (data) |d| @intFromPtr(d) else 0);
    if (linux.E.init(rc) != .SUCCESS) {
        say("winit: mount failed: ");
        say(std.mem.span(dst));
        say("\n");
    }
}

fn fail(code: u32) noreturn {
    outl(0xf4, code);
    while (true) {}
}

pub fn main() void {
    if (linux.E.init(linux.syscall3(.ioperm, 0xf4, 4, 1)) != .SUCCESS) linux.exit_group(90);
    outb(0xf5, 1);
    // The kernel starts PID 1 with fds 0-2 closed when there is no /dev/console. Fill them, so
    // that the pipe below does not get fds 0 and 1.
    while (true) {
        const f = linux.open("/", .{ .ACCMODE = .RDONLY }, 0);
        if (linux.E.init(f) != .SUCCESS) break;
        if (f >= 3) {
            _ = linux.close(@intCast(f));
            break;
        }
    }
    m("devtmpfs", "/dev", "devtmpfs", 0, null);
    _ = linux.mkdir("/r", 0o755);
    const MS_RDONLY = 1;
    const MS_MOVE = 8192;
    if (linux.E.init(linux.mount("/dev/vda", "/r", "erofs", MS_RDONLY, 0)) != .SUCCESS) {
        say("winit: cannot mount /dev/vda\n");
        fail(91);
    }
    _ = linux.umount2("/dev", 2);
    _ = linux.chdir("/r");
    if (linux.E.init(linux.mount(".", "/", null, MS_MOVE, 0)) != .SUCCESS) fail(92);
    if (linux.E.init(linux.chroot(".")) != .SUCCESS) fail(93);
    _ = linux.chdir("/");
    m("proc", "/proc", "proc", 0, null);
    m("sysfs", "/sys", "sysfs", 0, null);
    m("devtmpfs", "/dev", "devtmpfs", 0, null);
    m("tmpfs", "/dev/shm", "tmpfs", 0, null);
    m("tmpfs", "/run", "tmpfs", 0, null);
    m("tmpfs", "/tmp", "tmpfs", 0, "mode=1777");
    outb(0xf5, 3);
    var fds: [2]i32 = undefined;
    if (linux.E.init(linux.pipe2(&fds, .{})) != .SUCCESS) fail(94);
    const argv = [_:null]?[*:0]const u8{ "bash", "/init.sh" };
    const pid = linux.fork();
    if (pid == 0) {
        const nul = linux.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
        if (linux.E.init(nul) == .SUCCESS) _ = linux.dup2(@intCast(nul), 0);
        _ = linux.dup2(fds[1], 1);
        _ = linux.dup2(fds[1], 2);
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        _ = linux.execve("/bin/bash", &argv, @ptrCast(std.os.environ.ptr));
        linux.exit_group(127);
    }
    _ = linux.close(fds[1]);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(fds[0], &buf, buf.len);
        const e = linux.E.init(n);
        if (e == .INTR) continue;
        if (e != .SUCCESS or n == 0) break;
        say(buf[0..n]);
    }
    var st: u32 = 0;
    _ = linux.wait4(@intCast(pid), &st, 0, null);
    const code: u32 = if (st & 0x7f == 0) (st >> 8) & 0xff else 128 + (st & 0x7f);
    _ = linux.sync(); // the VMM exits at the status: flush the guest page cache first (as init.c)
    outl(0xf4, code);
    _ = linux.reboot(.MAGIC1, .MAGIC2, .RESTART, null);
    while (true) {}
}
