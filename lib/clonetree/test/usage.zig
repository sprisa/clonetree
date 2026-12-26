//! Tests of finding what uses the most in a snapshot.

const std = @import("std");
const builtin = @import("builtin");
const clonefile = @import("clonefile");
const sandbox = @import("sandbox");
const clonetree = @import("../clonetree.zig");
const helpers = @import("helpers.zig");
const c = std.c;
const testing = std.testing;

const format = sandbox.format;
const mkdir = sandbox.mkdir;
const must = sandbox.must;
const mib = 1 << 20;

fn write(path: []const u8, size: usize) !void {
    const data = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(data);
    @memset(data, 'x');
    try sandbox.put(path, data);
}

/// want has a line for each entry: its path, with a slash after a directory's,
/// its MiB, and how many of those the project does not have, or null.
fn expectUsage(dir: []const u8, want_mib: u64, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const usage = try clonetree.usage(arena.allocator(), testing.io, dir, "x", &helpers.diagnostics);
    var got: std.ArrayList(u8) = .empty;
    var sum: u64 = 0;
    for (usage.entries) |entry| {
        sum += entry.private_size;
        const missing = if (entry.missing_size) |size| rounded(size) else null;
        try got.print(arena.allocator(), "{s}{s} {} {?}\n", .{
            entry.path, if (entry.directory) "/" else "", rounded(entry.private_size), missing,
        });
    }
    try testing.expectEqualStrings(want, got.items);
    try testing.expectEqual(want_mib, rounded(usage.private_size));
    try testing.expect(sum <= usage.private_size);
}

fn rounded(size: u64) u64 {
    return (size + mib / 2) / mib;
}

fn expectFailure(want: clonetree.Error, dir: []const u8, id: []const u8, path: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d: clonetree.Diagnostics = .{};
    try testing.expectError(want, clonetree.usage(arena.allocator(), testing.io, dir, id, &d));
    try testing.expectEqualStrings(path, d.path);
}

test "usage" {
    try sandbox.inSandbox(testUsage);
}

fn testUsage() !void {
    try mkdir("p");
    try mkdir("p/src");
    try write("p/src/changed", 2 * mib);
    try write("p/src/same", 9 * mib);
    c.sync();
    try mkdir("p/clonetree");
    try mkdir("p/clonetree/x.clonetree");
    try expectUsage("p", 0, "");
    try clonefile.clone("p/src", "p/clonetree/x.clonetree/src");
    c.sync();

    // Files, and a directory with too many of them to show.
    try write("p/clonetree/x.clonetree/src/changed", 3 * mib);
    try write("p/clonetree/x.clonetree/src/new", 4 * mib);
    try mkdir("p/clonetree/x.clonetree/out");
    try mkdir("p/clonetree/x.clonetree/out/cache");
    var buf: [64]u8 = undefined;
    for (0..12) |i| try write(try format(&buf, "p/clonetree/x.clonetree/out/cache/{}", .{i}), mib);
    try write("p/clonetree/x.clonetree/tiny", 1);
    c.sync();
    // From the project, or the directory in it that has the snapshot.
    for ([_][]const u8{ "p", "p/clonetree", "p/clonetree/" }) |dir|
        try expectUsage(dir, 19, "out/cache/ 12 12\nsrc/new 4 4\nsrc/changed 3 0\n");

    // Not deeper than this.
    try must(c.rename("p/clonetree/x.clonetree/out", "p/out"));
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    try deep.appendSlice(testing.allocator, "p/clonetree/x.clonetree");
    for (1..9) |i| {
        try deep.print(testing.allocator, "/{}", .{i});
        try mkdir(try format(&buf, "{s}", .{deep.items}));
    }
    try deep.appendSlice(testing.allocator, "/f");
    try write(deep.items, 20 * mib);
    c.sync();
    try expectUsage("p", 27, "1/2/3/4/5/6/ 20 20\nsrc/new 4 4\nsrc/changed 3 0\n");

    // Elsewhere, it is not known where the project is.
    try must(c.rename("p/clonetree", "p/other"));
    try expectUsage("p/other", 27, "1/2/3/4/5/6/ 20 null\nsrc/new 4 null\nsrc/changed 3 null\n");
    try expectFailure(error.FileNotFound, "p/other", "missing", "p/other/missing.clonetree");
    try expectFailure(error.InvalidId, "p/other", "not valid", "not valid");
    try expectFailure(error.FileNotFound, "nowhere", "x", "nowhere/x.clonetree");
}

test "usage of files in both" {
    try sandbox.inSandbox(testBoth);
}

fn testBoth() !void {
    try mkdir("p");
    try mkdir("p/clonetree");
    try mkdir("p/clonetree/x.clonetree");
    try mkdir("elsewhere");
    try write("elsewhere/f", 4 * mib);
    // Each is something else in the project, or is there in part.
    for ([_][:0]const u8{ "p/mixed", "p/was-directory", "p/clonetree/x.clonetree/mixed", "p/clonetree/x.clonetree/was-file", "p/clonetree/x.clonetree/was-link" }) |path| try mkdir(path);
    try must(c.symlink("../elsewhere", "p/was-link"));
    try write("p/was-file", 1);
    var buf: [64]u8 = undefined;
    // Too many for the directory not to be an entry.
    for (0..12) |i| {
        try write(try format(&buf, "p/clonetree/x.clonetree/mixed/{}", .{i}), mib);
        if (i < 3) try write(try format(&buf, "p/mixed/{}", .{i}), 1);
    }
    try write("p/clonetree/x.clonetree/was-directory", 7 * mib);
    try write("p/clonetree/x.clonetree/was-file/f", 6 * mib);
    try write("p/clonetree/x.clonetree/was-link/f", 5 * mib);
    // What links lead to is not in the snapshot.
    try must(c.symlink("../../../elsewhere", "p/clonetree/x.clonetree/link"));
    c.sync();
    const want = "mixed/ 12 9\nwas-directory 7 0\nwas-file/f 6 6\nwas-link/f 5 5\n";
    try expectUsage("p", 30, want);

    // The clonetree directory can be a link to another place.
    try must(c.rename("p/clonetree", "elsewhere/clonetree"));
    try must(c.symlink("../elsewhere/clonetree", "p/clonetree"));
    try expectUsage("p", 30, want);
    try expectUsage("p/clonetree", 30, want);
    const top = c.open(".", .{ .DIRECTORY = true, .CLOEXEC = true });
    try must(top);
    defer _ = c.close(top);
    defer _ = c.fchdir(top);
    try must(c.chdir("p"));
    try expectUsage("clonetree", 30, want);
    try expectUsage(".", 30, want);
}

test "usage of many" {
    try sandbox.inSandbox(testMany);
}

fn testMany() !void {
    try mkdir("s");
    try mkdir("s/x.clonetree");
    var buf: [64]u8 = undefined;
    for (0..14) |i| try write(try format(&buf, "s/x.clonetree/{c}", .{'a' + @as(u8, @intCast(i))}), (1 + i / 2) * mib);
    // Under 2% of the snapshot's.
    try write("s/x.clonetree/small", mib / 2);
    c.sync();
    try expectUsage("s", 57, "m 7 null\nn 7 null\nk 6 null\nl 6 null\ni 5 null\nj 5 null\ng 4 null\nh 4 null\ne 3 null\nf 3 null\n");
}

/// Measures the snapshot too, which has to agree.
fn expectMeasured(dir: []const u8) !void {
    const m: *clonetree.Measurer = try .create();
    defer m.destroy();
    try m.measure(testing.io, dir, .{}, null);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const usage = try clonetree.usage(arena.allocator(), testing.io, dir, "x", null);
    try testing.expectEqual(m.measured(0).private_size.?, usage.private_size);
    try testing.expect(usage.entries.len <= 10);
    var sum: u64 = 0;
    for (usage.entries, 0..) |entry, i| {
        sum += entry.private_size;
        try testing.expect(entry.private_size >= @max(1, usage.private_size / 50));
        try testing.expect((entry.missing_size orelse 0) <= entry.private_size);
        try testing.expect(std.mem.count(u8, entry.path, "/") < 6);
        if (i > 0) try testing.expect(entry.private_size <= usage.entries[i - 1].private_size);
        for (usage.entries, 0..) |other, j| {
            if (i == j) continue;
            // None is in another.
            const inside = std.mem.startsWith(u8, entry.path, other.path) and
                (entry.path.len == other.path.len or entry.path[other.path.len] == '/');
            try testing.expect(!inside);
        }
    }
    try testing.expect(sum <= usage.private_size);
}

test "usage of random trees agrees with info" {
    try sandbox.inSandbox(testRandom);
}

fn testRandom() !void {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..20) |_| {
        try mkdir("p");
        try mkdir("p/src");
        try mkdir("p/clonetree");
        try mkdir("p/clonetree/x.clonetree");
        try fill(random, "p/src", 0);
        c.sync();
        try clonefile.clone("p/src", "p/clonetree/x.clonetree/src");
        try fill(random, "p/clonetree/x.clonetree", 0);
        try fill(random, "p/clonetree/x.clonetree/src", 0);
        c.sync();
        try expectMeasured("p");
        try std.Io.Dir.cwd().deleteTree(testing.io, "p");
    }
}

/// Adds files to a directory, or replaces those there, and the same in
/// directories in it.
fn fill(random: std.Random, dir: []const u8, depth: usize) !void {
    var buf: [256]u8 = undefined;
    for (0..random.uintLessThan(usize, 6)) |_|
        try write(try format(&buf, "{s}/f{}", .{ dir, random.uintLessThan(u8, 9) }), random.uintLessThan(usize, 200 << 10));
    if (depth == 8) return;
    for (0..random.uintLessThan(usize, 3)) |_| {
        const inner = try testing.allocator.dupeSentinel(u8, try format(&buf, "{s}/d{}", .{ dir, random.uintLessThan(u8, 4) }), 0);
        defer testing.allocator.free(inner);
        if (!sandbox.exists(inner)) try mkdir(inner);
        try fill(random, inner, depth + 1);
    }
}

test "usage of hard links agrees with info" {
    try sandbox.inSandbox(testHardLinks);
}

fn testHardLinks() !void {
    try mkdir("s");
    try mkdir("s/x.clonetree");
    try write("s/x.clonetree/a", mib);
    try must(c.link("s/x.clonetree/a", "s/x.clonetree/b"));
    c.sync();
    try expectMeasured("s");
}

test "usage of deep directories, with few open files" {
    try sandbox.inSandbox(testDeep);
}

fn testDeep() !void {
    try mkdir("p");
    try mkdir("p/clonetree");
    try mkdir("p/clonetree/x.clonetree");
    // Far deeper than a path can be.
    const name: [200:0]u8 = @splat('d');
    const top = c.open(".", .{ .DIRECTORY = true, .CLOEXEC = true });
    try must(top);
    defer _ = c.close(top);
    // In the project too, except the last file.
    for ([_][:0]const u8{ "p", "p/clonetree/x.clonetree" }, 0..) |dir, i| {
        defer _ = c.fchdir(top);
        try must(c.chdir(dir));
        for (0..60) |_| {
            try mkdir(&name);
            try must(c.chdir(&name));
        }
        if (i == 1) try write("missing", 3 * mib);
        try write("differs", mib);
    }
    c.sync();
    var limit: c.rlimit = undefined;
    try must(c.getrlimit(.NOFILE, &limit));
    var low = limit;
    low.cur = 32;
    try must(c.setrlimit(.NOFILE, &low));
    // The most names that an entry has.
    const names: [6][:0]const u8 = @splat(&name);
    const path = try std.mem.join(testing.allocator, "/", &names);
    defer testing.allocator.free(path);
    const want = try std.mem.concat(testing.allocator, u8, &.{ path, "/ 4 3\n" });
    defer testing.allocator.free(want);
    const result = expectUsage("p", 4, want);
    try must(c.setrlimit(.NOFILE, &limit));
    try result;
}

test "usage fails if something cannot be read" {
    if (c.geteuid() == 0) return error.SkipZigTest; // Root can read anything.
    try sandbox.inSandbox(testUnreadable);
}

fn testUnreadable() !void {
    try mkdir("p");
    try mkdir("p/clonetree");
    try mkdir("p/clonetree/x.clonetree");
    try mkdir("p/clonetree/x.clonetree/dir");
    try write("p/clonetree/x.clonetree/dir/f", mib);
    c.sync();
    // In the project, it is only not known whether it has the file.
    try mkdir("p/dir");
    try must(c.chmod("p/dir", 0));
    try expectUsage("p", 1, "dir/f 1 0\n");

    try must(c.chmod("p/clonetree/x.clonetree/dir/f", 0));
    if (builtin.os.tag == .macos)
        try expectUsage("p", 1, "dir/f 1 0\n")
    else // It has to open files to find out what they share.
        try expectFailure(error.OperationUnsupported, "p", "x", "p/clonetree/x.clonetree/dir/f");
    try must(c.chmod("p/clonetree/x.clonetree/dir", 0));
    try expectFailure(error.AccessDenied, "p", "x", "p/clonetree/x.clonetree/dir");
}

test "usage on a filesystem without clones" {
    if (c.getenv("CLONEFILE_TEST_OTHER") == null) return error.SkipZigTest;
    const other = std.mem.span(c.getenv("CLONEFILE_TEST_OTHER").?);
    var buf: [clonefile.max_path]u8 = undefined;
    const dir = try testing.allocator.dupeSentinel(u8, try format(&buf, "{s}/clonetree-usage", .{other}), 0);
    defer testing.allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    try mkdir(dir);
    try mkdir(try format(&buf, "{s}/x.clonetree", .{dir}));
    try write(try format(&buf, "{s}/x.clonetree/f", .{dir}), 2 * mib);
    c.sync();
    // ext4 says that nothing is shared. HFS+ does not say.
    if (builtin.os.tag != .macos) return expectUsage(dir, 2, "f 2 null\n");
    try expectFailure(error.OperationUnsupported, dir, "x", try format(&buf, "{s}/x.clonetree", .{dir}));
}

test "usage of what is not a snapshot" {
    try sandbox.inSandbox(testNotSnapshot);
}

fn testNotSnapshot() !void {
    try mkdir("s");
    try mkdir("outside");
    try write("s/x.clonetree", 1);
    try expectFailure(error.NotDir, "s", "x", "s/x.clonetree");
    try must(c.unlink("s/x.clonetree"));
    try must(c.symlink("../outside", "s/x.clonetree"));
    try expectFailure(error.NotDir, "s", "x", "s/x.clonetree");
}

test "usage while files change" {
    try sandbox.inSandbox(testChanging);
}

var stop: std.atomic.Value(bool) = .init(false);

/// Keeps removing and creating files and directories, and replacing directories
/// by links to one with a large file.
fn change() void {
    var buf: [64]u8 = undefined;
    var buf2: [64]u8 = undefined;
    while (!stop.load(.monotonic)) for (0..50) |i| {
        const dir = format(&buf, "s/x.clonetree/{}", .{i}) catch unreachable;
        const file = format(&buf2, "s/x.clonetree/{}/f", .{i}) catch unreachable;
        _ = c.unlink(file);
        _ = c.rmdir(dir);
        _ = c.symlink("../../outside", dir);
        _ = c.unlink(dir);
        mkdir(dir) catch {};
        sandbox.put(file, "x") catch {};
    };
}

fn testChanging() !void {
    try mkdir("s");
    try mkdir("s/x.clonetree");
    try mkdir("outside");
    try write("outside/f", 64 * mib);
    c.sync();
    stop.store(false, .monotonic);
    const thread: std.Thread = try .spawn(.{}, change, .{});
    defer {
        stop.store(true, .monotonic);
        thread.join();
    }
    for (0..200) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const usage = try clonetree.usage(arena.allocator(), testing.io, "s", "x", &helpers.diagnostics);
        try testing.expect(usage.private_size < 32 * mib);
    }
}
