//! __zig_probe_stack for the C libraries, which do not bundle compiler_rt, as
//! their callers, such as Rust, provide the rest of it. On x86_64, Zig's code
//! calls it before using a stack frame larger than a page, to touch each page
//! in turn, so that a stack overflow hits the guard page.
//!
//! It is compiler_rt's own, from Zig 0.17.1's lib/compiler_rt/stack_probe.zig
//! (MIT license). It is weak, so that a program can link both libraries, or
//! compiler_rt too.

const builtin = @import("builtin");

comptime {
    if (builtin.cpu.arch == .x86_64) {
        @export(&probe, .{ .name = "__zig_probe_stack", .linkage = .weak });
    }
}

fn probe() callconv(.naked) void {
    @setRuntimeSafety(false);
    // %rax = probe length, %rsp = stack pointer
    asm volatile (
        \\        push   %%rcx
        \\        mov    %%rax, %%rcx
        \\        cmp    $0x1000,%%rcx
        \\        jb     2f
        \\ 1:
        \\        sub    $0x1000,%%rsp
        \\        orl    $0,16(%%rsp)
        \\        sub    $0x1000,%%rcx
        \\        cmp    $0x1000,%%rcx
        \\        ja     1b
        \\ 2:
        \\        sub    %%rcx, %%rsp
        \\        orl    $0,16(%%rsp)
        \\        add    %%rax,%%rsp
        \\        pop    %%rcx
        \\        ret
    );
}
