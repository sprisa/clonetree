//! The path that a failure is about.

const std = @import("std");
const FailedPath = @This();

bytes: []const u8 = "",

const allocator = std.heap.page_allocator;

pub fn deinit(p: *FailedPath) void {
    allocator.free(p.bytes);
    p.* = undefined;
}

/// Records what path err is about, and returns err. Without enough memory for
/// the path, it is empty.
pub fn fail(p: *FailedPath, err: anytype, parts: []const []const u8) @TypeOf(err) {
    const old = p.bytes;
    p.bytes = ""; // In case of a panic, after which it is still freed.
    allocator.free(old);
    p.bytes = std.fs.path.join(allocator, parts) catch "";
    return err;
}
