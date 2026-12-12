// Zig launcher via @cImport: krun-zig <rootdir> <exec>. Uses C main for argv (portable across Zig 0.15/0.16).
const c = @cImport(@cInclude("libkrun.h"));
pub export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    if (argc < 3) return 2;
    const ctx: u32 = @intCast(c.krun_create_ctx());
    _ = c.krun_set_vm_config(ctx, 1, 512);
    _ = c.krun_set_root(ctx, argv[1]);
    const args = [_:null]?[*:0]const u8{};
    const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
    _ = c.krun_set_exec(ctx, argv[2], &args, &envp);
    return c.krun_start_enter(ctx); // only returns on config error
}
