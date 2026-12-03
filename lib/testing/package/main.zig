//! Calls both modules in ways that work on any filesystem, including ones that
//! cannot clone.

const std = @import("std");
const clonefile = @import("clonefile");
const clonetree = @import("clonetree");

pub fn main() !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const snapshots = try clonetree.list(arena.allocator(), ".", null);
    std.debug.print("clonetree.list: {d} snapshots\n", .{snapshots.len});

    if (clonefile.clone("does-not-exist", "copy")) |_| {
        return error.ClonedMissingFile;
    } else |err| switch (err) {
        error.FileNotFound => std.debug.print("clonefile.clone: FileNotFound, as expected\n", .{}),
        else => return err,
    }
}
