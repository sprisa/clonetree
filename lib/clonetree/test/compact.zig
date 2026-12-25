//! Tests of compacting snapshots.

const std = @import("std");
const builtin = @import("builtin");
const clonefile = @import("clonefile");
const sandbox = @import("sandbox");
const clonetree = @import("../clonetree.zig");
const sys = @import("../sys.zig");
const c = std.c;
const testing = std.testing;
const Dir = std.Io.Dir;

const format = sandbox.format;
const mkdir = sandbox.mkdir;
const must = sandbox.must;
const mib = 1 << 20;
const macos = builtin.os.tag == .macos;

/// The same seed gives the same data, which is not shared.
fn write(path: []const u8, size: usize, seed: u64) !void {
    const data = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(data);
    var random: std.Random.DefaultPrng = .init(seed);
    random.random().bytes(data);
    try sandbox.put(path, data);
}

/// want has a line for each snapshot: its ID, how many files, its MiB, and then
/// the entries with their MiB, and a slash after a directory's path.
fn expectCompact(dir: []const u8, dry_run: bool, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: clonetree.Diagnostics = .{};
    errdefer std.debug.print("path {s}\n", .{d.path});
    const results = try clonetree.compact(arena.allocator(), testing.io, dir, .{ .dry_run = dry_run }, &d);
    var got: std.ArrayList(u8) = .empty;
    for (results) |snapshot| {
        try got.print(arena.allocator(), "{s} {} {}:", .{ snapshot.id, snapshot.files, rounded(snapshot.size) });
        for (snapshot.entries) |entry|
            try got.print(arena.allocator(), " {s}{s} {}", .{ entry.path, if (entry.directory) "/" else "", rounded(entry.size) });
        try got.append(arena.allocator(), '\n');
    }
    try testing.expectEqualStrings(want, got.items);
}

fn setTimes(path: [*:0]const u8, modified: c.time_t) c_int {
    var times = [2]c.timeval{ .{ .sec = 1000, .usec = 5 }, .{ .sec = modified, .usec = 7 } };
    return c.utimes(path, &times);
}

fn rounded(size: u64) u64 {
    return (size + mib / 2) / mib;
}

fn privateMib(dir: []const u8) !u64 {
    c.sync();
    const m: *clonetree.Measurer = try .create();
    defer m.destroy();
    try m.measure(testing.io, dir, .{}, null);
    var total: u64 = 0;
    for (0..m.found().len) |i| total += m.measured(i).private_size.?;
    return rounded(total);
}

/// A hash of everything in a directory: names, types, contents, modes and
/// modification times.
fn hashOf(path: []const u8) !u64 {
    var dir = try Dir.cwd().openDir(testing.io, path, .{ .iterate = true });
    defer dir.close(testing.io);
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var sum: u64 = 0; // In any order.
    while (try walker.next(testing.io)) |entry| {
        var hash: std.hash.Wyhash = .init(0);
        hash.update(entry.path);
        const stat = try dir.statFile(testing.io, entry.path, .{ .follow_symlinks = false });
        hash.update(std.mem.asBytes(&stat.permissions));
        // Temporary files are created in this one.
        if (!std.mem.eql(u8, entry.path, "clonetree")) hash.update(std.mem.asBytes(&stat.mtime.nanoseconds));
        hash.update(@tagName(stat.kind));
        if (stat.kind == .file) {
            const data = try dir.readFileAlloc(testing.io, entry.path, testing.allocator, .unlimited);
            defer testing.allocator.free(data);
            hash.update(data);
        }
        sum +%= hash.final();
    }
    return sum;
}

fn makeProject() !void {
    for ([_][:0]const u8{ "p", "p/src", "p/clonetree", "p/clonetree/x.clonetree" }) |path| try mkdir(path);
    try write("p/src/shared", mib, 1);
    c.sync();
    try clonefile.clone("p/src", "p/clonetree/x.clonetree/src");
}

test "compact" {
    try sandbox.inSandbox(testCompact);
}

fn testCompact() !void {
    try makeProject();
    // The same in both, but not shared.
    for ([_][]const u8{ "p", "p/clonetree/x.clonetree" }, 0..) |dir, i| {
        var buf: [128]u8 = undefined;
        try mkdir(try format(&buf, "{s}/new", .{dir}));
        try write(try format(&buf, "{s}/new/a", .{dir}), 5 * mib + 123, 2);
        try write(try format(&buf, "{s}/new/b", .{dir}), 2 * mib, 3);
        try write(try format(&buf, "{s}/src/c", .{dir}), 4 * mib, 4);
        // Under the smallest size, only in one, and different in the last byte.
        try write(try format(&buf, "{s}/small", .{dir}), 60 << 10, 5);
        try write(try format(&buf, "{s}/only-{}", .{ dir, i }), mib, 6);
        try write(try format(&buf, "{s}/differs", .{dir}), 3 * mib, 7);
    }
    const file = c.open("p/differs", .{ .ACCMODE = .WRONLY });
    try must(file);
    try testing.expectEqual(1, c.pwrite(file, "\x00", 1, 3 * mib - 1));
    _ = c.close(file);
    // Its own mode and times.
    try must(c.chmod("p/clonetree/x.clonetree/new/a", 0o640));
    try must(setTimes("p/clonetree/x.clonetree/new/a", 2000));
    try must(setTimes("p/clonetree/x.clonetree/new", 3000));
    // Snapshots that share it only free it together.
    c.sync();
    try mkdir("p/clonetree/y.clonetree");
    try clonefile.clone("p/clonetree/x.clonetree/new", "p/clonetree/y.clonetree/new");
    c.sync();

    const before = try hashOf("p");
    const want = "x 3 11: new/a 5 src/c 4 new/b 2\ny 2 0:\n";
    for ([_][]const u8{ "p", "p/clonetree" }) |dir| {
        try expectCompact(dir, true, want);
        try testing.expectEqual(before, try hashOf("p"));
    }
    try testing.expectEqual(8, try privateMib("p")); // What x does not share with y.
    try expectCompact("p", false, want);
    try testing.expectEqual(before, try hashOf("p"));
    try testing.expectEqual(4, try privateMib("p"));
    try expectCompact("p", true, "");
    try expectCompact("p", false, "");
    // Changing one still does not change the other.
    try write("p/new/a", 5 * mib + 123, 9);
    try write("p/clonetree/x.clonetree/src/c", 4 * mib, 9);
    try testing.expect(before != try hashOf("p"));
    try expectCompact("p", true, "");
}

test "compact leaves alone what it cannot keep" {
    if (!macos) return error.SkipZigTest; // Linux does not replace files.
    try sandbox.inSandbox(testSpecial);
}

extern "c" fn setxattr([*:0]const u8, [*:0]const u8, [*]const u8, usize, u32, c_int) c_int;
extern "c" fn chflags([*:0]const u8, c_uint) c_int;

fn testSpecial() !void {
    try makeProject();
    for ([_][]const u8{ "p", "p/clonetree/x.clonetree" }) |dir| {
        var buf: [128]u8 = undefined;
        for ([_][]const u8{ "attribute", "linked", "flagged", "set-id", "link", "plain" }) |name|
            try write(try format(&buf, "{s}/{s}", .{ dir, name }), mib, 2);
        try write(try format(&buf, "{s}/theirs", .{dir}), mib, 3);
    }
    try must(setxattr("p/clonetree/x.clonetree/attribute", "user.test", "1", 1, 0, 0));
    try must(setxattr("p/theirs", "user.test", "1", 1, 0, 0));
    try must(c.link("p/clonetree/x.clonetree/linked", "p/clonetree/x.clonetree/linked-2"));
    try must(chflags("p/clonetree/x.clonetree/flagged", 0x8000)); // UF_HIDDEN
    try must(c.chmod("p/clonetree/x.clonetree/set-id", 0o4755));
    try must(c.unlink("p/clonetree/x.clonetree/link"));
    try must(c.symlink("../../plain", "p/clonetree/x.clonetree/link"));
    c.sync();
    const before = try hashOf("p");
    for ([_]bool{ true, false }) |dry_run| {
        // The dry run does not look at the project's attributes.
        try expectCompact("p", dry_run, if (dry_run) "x 2 2: plain 1 theirs 1\n" else "x 1 1: plain 1\n");
        try testing.expectEqual(before, try hashOf("p"));
    }
    try expectNothingLeft();
}

/// No temporary files.
fn expectNothingLeft() !void {
    var dir = try Dir.cwd().openDir(testing.io, "p/clonetree", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    while (try iterator.next(testing.io)) |entry| try testing.expect(std.mem.endsWith(u8, entry.name, ".clonetree"));
}

test "compact what cannot be read or replaced" {
    if (c.geteuid() == 0) return error.SkipZigTest; // Root can do anything.
    try sandbox.inSandbox(testUnreadable);
}

fn testUnreadable() !void {
    try makeProject();
    for ([_][]const u8{ "p", "p/clonetree/x.clonetree" }) |dir| {
        var buf: [128]u8 = undefined;
        try mkdir(try format(&buf, "{s}/read-only", .{dir}));
        for ([_][]const u8{ "secret", "read-only/f", "plain" }) |name|
            try write(try format(&buf, "{s}/{s}", .{ dir, name }), mib, 2);
    }
    c.sync();
    try must(c.chmod("p/clonetree/x.clonetree/secret", 0));
    try must(c.chmod("p/clonetree/x.clonetree/read-only", 0o555));
    // Linux does not have to replace the file.
    try expectCompact("p", false, if (macos) "x 1 1: plain 1\n" else "x 2 2: read-only/f 1 plain 1\n");
    try expectNothingLeft();
    try must(c.chmod("p/clonetree/x.clonetree/read-only", 0o755));
}

test "compact random trees" {
    try sandbox.inSandbox(testRandom);
}

fn testRandom() !void {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..10) |_| {
        try makeProject();
        try mkdir("p/clonetree/y.clonetree");
        // Often the same file, size and contents in several of them.
        for (0..120) |_| {
            var buf: [128]u8 = undefined;
            const dirs = [_][]const u8{ "p", "p/src", "p/clonetree/x.clonetree", "p/clonetree/x.clonetree/src", "p/clonetree/y.clonetree" };
            const path = try format(&buf, "{s}/f{}", .{ dirs[random.uintLessThan(usize, dirs.len)], random.uintLessThan(u8, 6) });
            try write(path, @as(usize, 50 << 10) * random.intRangeAtMost(usize, 1, 3), random.uintLessThan(u64, 2));
            try must(c.chmod(path, if (random.boolean()) 0o600 else 0o755));
        }
        c.sync();
        const before = try hashOf("p");
        const private = try privateMib("p");
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const planned = try clonetree.compact(arena.allocator(), testing.io, "p", .{ .dry_run = true }, null);
        const done = try clonetree.compact(arena.allocator(), testing.io, "p", .{}, null);
        try testing.expectEqualDeep(planned, done);
        try testing.expectEqual(before, try hashOf("p"));
        try testing.expect(try privateMib("p") <= private);
        try expectCompact("p", true, "");
        try expectNothingLeft();
        try Dir.cwd().deleteTree(testing.io, "p");
    }
}

test "compact more snapshots than it scans at once" {
    try sandbox.inSandbox(testMany);
}

fn testMany() !void {
    try mkdir("p");
    try mkdir("p/clonetree");
    try write("p/a", 2 * mib, 1);
    try write("p/b", mib, 2);
    // All share one copy of a, and each has its own of b.
    try write("copy", 2 * mib, 1);
    c.sync();
    var buf: [128]u8 = undefined;
    for (0..12) |i| {
        try mkdir(try format(&buf, "p/clonetree/{c}.clonetree", .{'a' + @as(u8, @intCast(i))}));
        try clonefile.clone("copy", try format(&buf, "p/clonetree/{c}.clonetree/a", .{'a' + @as(u8, @intCast(i))}));
        try write(try format(&buf, "p/clonetree/{c}.clonetree/b", .{'a' + @as(u8, @intCast(i))}), mib, 2);
    }
    c.sync();
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    try want.appendSlice(testing.allocator, "a 2 3: a 2 b 1\n");
    for (1..12) |i| try want.print(testing.allocator, "{c} 2 1: b 1\n", .{'a' + @as(u8, @intCast(i))});
    // Whichever is scanned first.
    for (0..10) |_| try expectCompact("p", true, want.items);

    if (c.geteuid() != 0) { // Root can read anything.
        try mkdir("p/clonetree/g.clonetree/secret");
        try must(c.chmod("p/clonetree/g.clonetree/secret", 0));
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var d: clonetree.Diagnostics = .{};
        try testing.expectError(error.AccessDenied, clonetree.compact(arena.allocator(), testing.io, "p", .{ .dry_run = true }, &d));
        try testing.expectEqualStrings("p/clonetree/g.clonetree/secret", d.path);
        try must(c.rmdir("p/clonetree/g.clonetree/secret"));
    }
    const before = try hashOf("p");
    try expectCompact("p", false, want.items);
    try expectCompact("p", true, "");
    try testing.expectEqual(before, try hashOf("p"));
    try expectNothingLeft();
}

test "compact while the project changes" {
    try sandbox.inSandbox(testChanging);
}

var stop: std.atomic.Value(bool) = .init(false);

/// Keeps changing the project's files, in place and by replacing them.
fn change() void {
    var buf: [64]u8 = undefined;
    var seed: u64 = 0;
    while (!stop.load(.monotonic)) for (0..20) |i| {
        const path = format(&buf, "p/f{}", .{i}) catch unreachable;
        if (seed % 3 == 0) _ = c.unlink(path);
        write(path, 200 << 10, seed % 2) catch {};
        seed += 1;
    };
}

fn testChanging() !void {
    try makeProject();
    var buf: [128]u8 = undefined;
    for (0..20) |i| {
        try write(try format(&buf, "p/f{}", .{i}), 200 << 10, 0);
        try write(try format(&buf, "p/clonetree/x.clonetree/f{}", .{i}), 200 << 10, 0);
    }
    c.sync();
    const before = try hashOf("p/clonetree/x.clonetree");
    stop.store(false, .monotonic);
    const thread: std.Thread = try .spawn(.{}, change, .{});
    defer {
        stop.store(true, .monotonic);
        thread.join();
    }
    for (0..100) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        _ = try clonetree.compact(arena.allocator(), testing.io, "p", .{}, null);
        // Whatever happens to the project, the snapshot stays as it was.
        try testing.expectEqual(before, try hashOf("p/clonetree/x.clonetree"));
    }
    try expectNothingLeft();
}

test "compact other directories" {
    try sandbox.inSandbox(testOther);
}

fn testOther() !void {
    try mkdir("p");
    try expectCompact("p", false, "");
    try expectCompact("missing", false, "");
    // It is not known where the project is.
    try mkdir("other");
    try mkdir("other/x.clonetree");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: clonetree.Diagnostics = .{};
    try testing.expectError(error.OperationUnsupported, clonetree.compact(arena.allocator(), testing.io, "other", .{}, &d));
    try testing.expectEqualStrings("other", d.path);
}
