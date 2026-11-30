//! What the tests share.

const std = @import("std");
const clonetree = @import("../clonetree.zig");
const testing = std.testing;
const Error = clonetree.Error;
const Io = std.Io;
const Remover = clonetree.Remover;

/// The last operation's. The path is only valid until the next one.
pub var diagnostics: clonetree.Diagnostics = .{};
var last: ?*Remover = null;

/// How many entries the last delete removed.
pub var removed: u64 = 0;

pub fn failedPath() []const u8 {
    return diagnostics.path;
}

/// want is null if it is not to fail.
pub fn expectResult(want: ?Error, result: Error!void) !void {
    errdefer std.debug.print("path {s}, left behind {}\n", .{ failedPath(), diagnostics.left_behind });
    if (want) |err| return testing.expectError(err, result);
    try result;
    try testing.expectEqualStrings("", failedPath());
    try testing.expect(!diagnostics.left_behind);
}

/// want has a comma after each ID.
pub fn expectList(want: []const u8, nested: bool, dir: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: clonetree.Diagnostics = .{ .path = "from before", .left_behind = true };
    const snapshots = try clonetree.list(arena.allocator(), dir, &d);
    try testing.expectEqualStrings("", d.path);
    try testing.expect(!d.left_behind);
    var got: std.ArrayList(u8) = .empty;
    for (snapshots) |snapshot| {
        try got.print(arena.allocator(), "{s},", .{snapshot.id});
        const parent = if (nested) "clonetree/" else "";
        const path = try std.fmt.allocPrint(arena.allocator(), "{s}/{s}{s}.clonetree", .{
            std.mem.trimEnd(u8, dir, "/"), parent, snapshot.id,
        });
        try testing.expectEqualStrings(path, snapshot.path);
    }
    try testing.expectEqualStrings(want, got.items);
}

pub fn expectListError(want: Error, dir: []const u8) !void {
    var d: clonetree.Diagnostics = .{ .path = "from before", .left_behind = true };
    try testing.expectError(want, clonetree.list(testing.allocator, dir, &d));
    try testing.expectEqualStrings(dir, d.path);
    try testing.expect(!d.left_behind);
    try testing.expectError(want, clonetree.list(testing.allocator, dir, null));
}

/// Finishes the last delete, and creates the next.
pub fn create() !*Remover {
    finish();
    last = try .create();
    diagnostics = .{ .path = "from before", .left_behind = true };
    return last.?;
}

pub fn finish() void {
    if (last) |r| r.destroy();
    last = null;
}

pub fn expectNotStarted(want: Error, dir: []const u8, id: []const u8) !void {
    const r = try create();
    try testing.expectError(want, r.delete(testing.io, dir, id, &diagnostics));
    try testing.expectEqual(0, r.progress());
    try testing.expect(!diagnostics.left_behind);
}

/// Up to this many workers run at once. With 1, each runs after the last.
pub fn expectDelete(want: ?Error, dir: []const u8, id: []const u8, workers: usize) !void {
    var limited: Workers = undefined;
    limited.init(workers);
    defer limited.deinit();
    const r = try create();
    const result = r.delete(limited.io(), dir, id, &diagnostics);
    removed = r.progress();
    try expectResult(want, result);
}

/// An Io that runs up to this many workers at once, including the task that
/// starts them. With 1, each runs after the last.
pub const Workers = struct {
    threaded: Io.Threaded,

    /// It cannot be moved afterwards.
    pub fn init(w: *Workers, count: usize) void {
        w.threaded = .init(testing.allocator, .{ .async_limit = .limited(count - 1) });
    }

    pub fn deinit(w: *Workers) void {
        w.threaded.deinit();
    }

    pub fn io(w: *Workers) Io {
        return w.threaded.io();
    }
};
