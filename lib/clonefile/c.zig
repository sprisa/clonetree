//! libclonefile for C, which Rust and other languages can call. Functions
//! return 0, or a code for an error, which clonefile_error_name names.

const std = @import("std");
const clonefile = @import("clonefile.zig");

comptime {
    _ = @import("stack_probe");
}

const errors = @typeInfo(clonefile.Error).error_set.error_names.?;

fn code(err: clonefile.Error) c_int {
    inline for (errors, 1..) |name, i| {
        if (err == @field(clonefile.Error, name)) return i;
    }
    unreachable;
}

/// clonefile.clone, with paths that end in a 0 byte.
export fn clonefile_clone(src: [*:0]const u8, dst: [*:0]const u8) c_int {
    clonefile.clone(std.mem.span(src), std.mem.span(dst)) catch |err| return code(err);
    return 0;
}

/// The name of an error's code, such as "FileNotFound", or null if there is no
/// such code.
export fn clonefile_error_name(c: c_int) ?[*:0]const u8 {
    inline for (errors, 1..) |name, i| {
        if (c == i) return name;
    }
    return null;
}
