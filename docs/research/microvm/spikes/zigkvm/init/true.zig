// /bin/true for the guest: exit(0), static, no libc.
const linux = @import("std").os.linux;
pub fn main() void {
    linux.exit_group(0);
}
