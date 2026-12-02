//! Tests of measuring snapshots.

const std = @import("std");
const builtin = @import("builtin");
const clonefile = @import("clonefile");
const sandbox = @import("sandbox");
const clonetree = @import("../clonetree.zig");
const sys = @import("../sys.zig");
const helpers = @import("helpers.zig");
const c = std.c;
const testing = std.testing;
const io = testing.io;
const Dir = std.Io.Dir;
const Error = clonetree.Error;
const Measured = clonetree.Measured;
const Measurer = clonetree.Measurer;

const format = sandbox.format;
const mkdir = sandbox.mkdir;
const must = sandbox.must;
const put = sandbox.put;

const macos = builtin.os.tag == .macos;
const size_only: clonetree.MeasureOptions = .{ .size_only = true };

/// The last measurer, which tests can look at until the next.
var op: *Measurer = undefined;
var made = false;

fn inSandbox(body: *const fn () anyerror!void) !void {
    defer free();
    try sandbox.inSandbox(body);
}

fn free() void {
    if (made) op.destroy();
    made = false;
}

/// Creates the next measurer.
fn create() !*Measurer {
    free();
    op = try .create();
    made = true;
    helpers.diagnostics = .{ .path = "from before", .left_behind = true };
    return op;
}

/// Measures with up to this many workers at once.
fn measure(dir: []const u8, options: clonetree.MeasureOptions, workers: usize) Error!void {
    var limited: helpers.Workers = undefined;
    limited.init(workers);
    defer limited.deinit();
    const m = create() catch return error.OutOfMemory;
    return m.measure(limited.io(), dir, options, &helpers.diagnostics);
}

/// Measures the only snapshot in dir.
fn measureOne(dir: []const u8, options: clonetree.MeasureOptions) !Measured {
    try helpers.expectResult(null, measure(dir, options, 4));
    try testing.expectEqual(1, op.found().len);
    const m = op.measured(0);
    try testing.expectEqual(.done, m.state);
    return m;
}

/// Runs measure as a task.
const Running = struct {
    workers: helpers.Workers,
    future: std.Io.Future(Error!void),

    /// It cannot be moved afterwards.
    fn start(running: *Running, dir: []const u8, workers: usize) !void {
        running.workers.init(workers);
        errdefer running.workers.deinit();
        const io_ = running.workers.io();
        running.future = try io_.concurrent(Measurer.measure, .{ try create(), io_, dir, .{}, &helpers.diagnostics });
    }

    fn cancel(running: *Running) Error!void {
        defer running.workers.deinit();
        return running.future.cancel(running.workers.io());
    }

    fn wait(running: *Running) Error!void {
        defer running.workers.deinit();
        return running.future.await(running.workers.io());
    }
};

const Sizes = struct { logical: u64 = 0, entries: u64 = 0 };

/// A simple version of the same thing, to compare with.
fn walk(dir: Dir, sizes: *Sizes) !void {
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        sizes.entries += 1;
        switch (entry.kind) {
            .file => sizes.logical += (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).size,
            .directory => {
                var child = try dir.openDir(io, entry.name, .{ .iterate = true });
                defer child.close(io);
                try walk(child, sizes);
            },
            else => {},
        }
    }
}

fn walkPath(path: []const u8) !Sizes {
    var dir = try Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var sizes: Sizes = .{};
    try walk(dir, &sizes);
    return sizes;
}

fn fill(path: []const u8, width: usize, depth: usize) !void {
    var buf: [1024]u8 = undefined;
    try mkdir(try format(&buf, "{s}", .{path}));
    for (0..width) |i| {
        const data: [64]u8 = @splat('x');
        try put(try format(&buf, "{s}/file-{d}", .{ path, i }), data[0 .. i + depth]);
        if (depth > 0) try fill(try format(&buf, "{s}/dir-{d}", .{ path, i }), width, depth - 1);
    }
}

test "info matches a simple walk" {
    try inSandbox(testMatches);
}

fn testMatches() !void {
    try mkdir("p");
    try mkdir("p/clonetree");
    const names = [_][]const u8{ "a-b", "a", "deep", "empty", "small", "wide" };
    try fill("p/clonetree/a-b.clonetree", 3, 2);
    try fill("p/clonetree/a.clonetree", 1, 0);
    try fill("p/clonetree/deep.clonetree", 2, 6);
    try fill("p/clonetree/empty.clonetree", 0, 0);
    try fill("p/clonetree/small.clonetree", 2, 1);
    try fill("p/clonetree/wide.clonetree", 6, 3);
    // Links are counted but not followed, like other special files.
    try must(c.symlink("..", "p/clonetree/small.clonetree/loop"));
    try must(c.symlink("file-0", "p/clonetree/small.clonetree/link"));
    try must(sandbox.mkfifo("p/clonetree/small.clonetree/fifo", 0o644));
    try put("p/clonetree/small.clonetree/h\xc3\xa9llo w\xc3\xb6rld", "unicode");
    // More than one read of the directory, and than one update.
    var buf: [300]u8 = undefined;
    for (0..3000) |i| {
        const padding: [200]u8 = @splat('n');
        try put(try format(&buf, "p/clonetree/wide.clonetree/{d}-{s}", .{ i, padding[0 .. i % 200] }), "abc");
    }
    for ([_]clonetree.MeasureOptions{ .{}, size_only }) |options| for ([_]usize{ 1, 3, 6, 16 }) |workers| {
        try helpers.expectResult(null, measure("p", options, workers));
        try testing.expectEqual(names.len, op.found().len);
        for (names, 0..) |name, i| {
            errdefer std.debug.print("{s}, {d} workers, {any}\n", .{ name, workers, options });
            try testing.expectEqualStrings(name, op.found()[i].id);
            const path = try format(&buf, "p/clonetree/{s}.clonetree", .{name});
            try testing.expectEqualStrings(path, op.found()[i].path);
            const want = try walkPath(path);
            const m = op.measured(i);
            try testing.expectEqual(.done, m.state);
            try testing.expectEqual(want.logical, m.size);
            try testing.expectEqual(want.entries, m.entries);
            try testing.expect(m.elapsed_ns > 0);
            try testing.expectEqual(options.size_only, m.private_size == null);
            // It has stopped counting.
            try testing.expectEqual(m, op.measured(i));
        }
    };
}

test "info's other results" {
    try inSandbox(testOther);
}

fn testOther() !void {
    // Nothing to measure is fine.
    try mkdir("s");
    for ([_][]const u8{ "s", "missing" }) |dir| for ([_]usize{ 1, 2 }) |workers| {
        try helpers.expectResult(null, measure(dir, .{}, workers));
        try testing.expectEqual(0, op.found().len);
    };
    try put("file", "x");
    try testing.expectError(error.NotDir, measure("file", .{}, 4));
    try testing.expectEqualStrings("file", helpers.failedPath());
    try testing.expectError(error.BadPathName, measure("s\x00", .{}, 4));
    try testing.expectEqualStrings("s\x00", helpers.failedPath());
    try testing.expectEqual(0, op.found().len);
    // The details are optional.
    try testing.expectError(error.NotDir, (try create()).measure(io, "file", .{}, null));

    // An ID can be empty.
    try mkdir("s/.clonetree");
    try mkdir("s/abc.clonetree");
    try (try create()).measure(io, "s", .{}, null);
    try testing.expectEqualStrings("", op.found()[0].id);
    try testing.expectEqualStrings("abc", op.found()[1].id);
}

test "info shows what is not shared" {
    try inSandbox(testPrivate);
}

const mib = 1 << 20;

fn writeMib(path: []const u8, seed: u64) !void {
    const data = try testing.allocator.alloc(u8, 2 * mib);
    defer testing.allocator.free(data);
    var random: std.Random.DefaultPrng = .init(seed);
    random.random().bytes(data);
    try put(path, data);
}

fn testPrivate() !void {
    try mkdir("s");
    try mkdir("src");
    try mkdir("src/sub");
    try writeMib("src/sub/a", 1);
    try writeMib("src/sub/b", 2);
    c.sync();
    try clonefile.clone("src", "s/x.clonetree");
    c.sync();
    const fresh = try measureOne("s", .{});
    const fresh_private = fresh.private_size.?;
    try testing.expectEqual(4 * mib, fresh.size);
    try testing.expect(fresh_private < mib);

    // Changing the clone's copy, or the original's, stops them sharing it.
    try writeMib("s/x.clonetree/sub/a", 3);
    c.sync();
    const changed = try measureOne("s", .{});
    const changed_private = changed.private_size.?;
    try testing.expect(changed_private >= fresh_private + 2 * mib);
    try testing.expect(changed_private < fresh_private + 3 * mib);
    try must(c.unlink("src/sub/b"));
    c.sync();
    // XFS frees what a removed file used a little later.
    for (0..500) |_| {
        const removed = try measureOne("s", .{});
        try testing.expectEqual(4 * mib, removed.size);
        if (removed.private_size.? >= changed_private + 2 * mib) break;
        const pause: c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = c.nanosleep(&pause, null);
    } else return error.StillShared;

    const only = try measureOne("s", size_only);
    try testing.expectEqual(null, only.private_size);
    try testing.expectEqual(4 * mib, only.size);
}

test "info without some sizes" {
    // Linux has to open files to measure what they share, and root always can.
    if (macos or c.geteuid() == 0) return error.SkipZigTest;
    try inSandbox(testUnknown);
}

fn testUnknown() !void {
    try mkdir("s");
    try fill("s/x.clonetree", 3, 2);
    try must(c.chmod("s/x.clonetree/dir-1/dir-1/file-2", 0));
    const want = try walkPath("s/x.clonetree");
    const m = try measureOne("s", .{});
    try testing.expectEqual(null, m.private_size);
    try testing.expectEqual(want.logical, m.size);
    try testing.expectEqual(want.entries, m.entries);
}

test "info on a filesystem without clones" {
    if (c.getenv("CLONEFILE_TEST_OTHER") == null) return error.SkipZigTest;
    try inSandbox(testNoClones);
}

fn testNoClones() !void {
    const other = std.mem.span(c.getenv("CLONEFILE_TEST_OTHER").?);
    var buf: [clonefile.max_path]u8 = undefined;
    const dir = try testing.allocator.dupe(u8, try format(&buf, "{s}/clonetree-test", .{other}));
    defer testing.allocator.free(dir);
    defer Dir.cwd().deleteTree(io, dir) catch {};
    try mkdir(try format(&buf, "{s}", .{dir}));
    const snapshot = try testing.allocator.dupe(u8, try format(&buf, "{s}/x.clonetree", .{dir}));
    defer testing.allocator.free(snapshot);
    try fill(snapshot, 3, 2);
    c.sync();
    const want = try walkPath(snapshot);
    const m = try measureOne(dir, .{});
    try testing.expectEqual(want.logical, m.size);
    try testing.expectEqual(want.entries, m.entries);
    // ext4 says that nothing is shared. HFS+ does not say.
    try testing.expectEqual(macos, m.private_size == null);
}

test "info fails if part of one cannot be read" {
    if (c.geteuid() == 0) return error.SkipZigTest; // Root can read anything.
    try inSandbox(testUnreadable);
}

fn testUnreadable() !void {
    try mkdir("s");
    try fill("s/a.clonetree", 1, 0);
    try fill("s/b.clonetree", 3, 2);
    try must(c.chmod("s/b.clonetree/dir-1/dir-2", 0));
    for ([_]usize{ 1, 4, 16 }) |workers| {
        try helpers.expectResult(error.AccessDenied, measure("s", .{}, workers));
        try testing.expectEqual(.failed, op.measured(1).state);
        try testing.expect(op.measured(0).state != .failed);
        try testing.expectEqualStrings("s/b.clonetree/dir-1/dir-2", helpers.failedPath());
        try testing.expect(!helpers.diagnostics.left_behind);
    }
}

test "info fails while other workers wait" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    try inSandbox(testFailsWaiting);
}

fn testFailsWaiting() !void {
    try mkdir("s");
    // One directory at a time, so the others wait for the one that fails.
    for ([_][:0]const u8{ "s/x.clonetree", "s/x.clonetree/a", "s/x.clonetree/a/b", "s/x.clonetree/a/b/closed" }) |path| try mkdir(path);
    var buf: [100]u8 = undefined;
    for (0..2000) |i| try put(try format(&buf, "s/x.clonetree/a/b/{d}", .{i}), "");
    try must(c.chmod("s/x.clonetree/a/b/closed", 0));
    for (0..20) |_| try helpers.expectResult(error.AccessDenied, measure("s", .{}, 6));
}

test "cancel info" {
    try inSandbox(testCancel);
}

fn testCancel() !void {
    try mkdir("s");
    try mkdir("s/x.clonetree");
    var buf: [100]u8 = undefined;
    const files = 20000;
    for (0..files) |i| try put(try format(&buf, "s/x.clonetree/{d}", .{i}), "");

    // Before it starts, as it has its own request. Workers that started
    // anyway could have measured something before it awaited them.
    var running: Running = undefined;
    for (0..50) |_| {
        running.workers.init(7);
        defer running.workers.deinit();
        var future = try running.workers.io().concurrent(measureAfter, .{ try create(), running.workers.io() });
        try helpers.expectResult(error.Canceled, future.cancel(running.workers.io()));
        try testing.expectEqual(.waiting, op.measured(0).state);
        try testing.expectEqualStrings("s", helpers.failedPath());
    }

    // Partway through a directory, while the other workers wait for another
    // one. Its sizes are updated on the way. With 7, every worker is a task,
    // and it is only canceled through awaiting them.
    for ([_]usize{ 1, 2, 7 }) |workers| {
        try running.start("s", workers);
        while (op.found().len == 0 or op.measured(0).entries == 0) {}
        try helpers.expectResult(error.Canceled, running.cancel());
        const m = op.measured(0);
        try testing.expectEqual(.measuring, m.state);
        try testing.expect(m.entries > 0 and m.entries < files);
        try testing.expect(m.elapsed_ns > 0);
        try testing.expectEqualStrings("s", helpers.failedPath());
        try testing.expect(!helpers.diagnostics.left_behind);
    }
    try testing.expectEqual(files, (try measureOne("s", .{})).entries);

    // Too late to make a difference, once it is done.
    try Dir.cwd().deleteTree(io, "s");
    try mkdir("s");
    try fill("s/x.clonetree", 1, 0);
    for (0..300) |_| {
        try running.start("s", 2);
        while (op.found().len == 0 or op.measured(0).state != .done) {}
        try helpers.expectResult(null, running.cancel());
    }
}

fn measureAfter(m: *Measurer, io_: std.Io) Error!void {
    var begin: std.Io.Event = .unset;
    begin.wait(io_) catch io_.recancel();
    return m.measure(io_, "s", .{}, &helpers.diagnostics);
}

test "info works in order" {
    try inSandbox(testOrder);
}

fn testOrder() !void {
    try mkdir("s");
    var buf: [100]u8 = undefined;
    const count = 8;
    for (0..count) |i| try fill(try format(&buf, "s/{d}.clonetree", .{i}), 5, 3);
    const total = (try walkPath("s/0.clonetree")).entries;
    var running: Running = undefined;
    try running.start("s", 1);
    while (op.found().len == 0) {}
    var seen: usize = 0;
    var complete = true;
    var in_order = true;
    while (true) {
        // It is all there as soon as it is done.
        for (0..count) |i| {
            const m = op.measured(i);
            if (m.state == .done and m.entries != total) complete = false;
            if (m.state == .failed) in_order = false;
        }
        if (!in_order or !complete) break;
        // With one worker, the one before is done when the next one starts.
        // Looking at the later one first means that cannot change meanwhile.
        var i: usize = count;
        while (i > 1) {
            i -= 1;
            const later = op.measured(i);
            const before = op.measured(i - 1);
            if (later.state != .waiting) {
                if (before.state != .done) in_order = false;
                if (later.state == .measuring) seen += 1;
            }
        }
        if (op.measured(count - 1).state == .done) break;
    }
    try helpers.expectResult(null, running.wait());
    try testing.expect(in_order and complete);
    try testing.expect(seen > 0);
}

test "info of deep directories, with few open files" {
    try inSandbox(testDeep);
}

fn testDeep() !void {
    try mkdir("s");
    try mkdir("s/x.clonetree");
    // Far deeper than a path can be. Each level has others to go back to.
    const name: [200:0]u8 = @splat('d');
    const depth = 60;
    const top = c.open(".", .{ .DIRECTORY = true, .CLOEXEC = true });
    try must(top);
    defer _ = c.close(top);
    {
        defer _ = c.fchdir(top);
        try must(c.chdir("s/x.clonetree"));
        for (0..depth) |_| {
            for ([_][:0]const u8{ "a", "z", &name }) |path| try mkdir(path);
            try put("a/f", "12");
            try put("z/f", "345");
            try must(c.chdir(&name));
        }
        try put("f", "bottom");
    }
    var limit: c.rlimit = undefined;
    try must(c.getrlimit(.NOFILE, &limit));
    var low = limit;
    low.cur = 32;
    try must(c.setrlimit(.NOFILE, &low));
    const result = measure("s", .{}, 6);
    try must(c.setrlimit(.NOFILE, &limit));
    try helpers.expectResult(null, result);
    const m = op.measured(0);
    try testing.expectEqual(5 * depth + "bottom".len, m.size);
    try testing.expectEqual(5 * depth + 1, m.entries);
    try testing.expect(m.private_size != null);
}

test "info while directories are removed" {
    try inSandbox(testRemoved);
}

const Changer = struct {
    var stop: std.atomic.Value(bool) = .init(false);

    /// Removes directories, in the opposite order to how most are read.
    fn remove() void {
        var buf: [100]u8 = undefined;
        for (0..200) |i| {
            const path = format(&buf, "s/x.clonetree/d{d}", .{i}) catch unreachable;
            Dir.cwd().deleteTree(io, path) catch {};
        }
    }

    /// Keeps replacing directories by links to one with a huge file.
    fn replace() void {
        var buf: [100]u8 = undefined;
        var aside: [100]u8 = undefined;
        while (!stop.load(.monotonic)) for (0..200) |i| {
            const path = format(&buf, "s/x.clonetree/d{d}", .{i}) catch unreachable;
            const to = format(&aside, "aside/d{d}", .{i}) catch unreachable;
            if (c.rename(path, to) == 0) {
                _ = c.symlink("../../outside", path);
            } else {
                _ = c.unlink(path);
                _ = c.rename(to, path);
            }
        };
    }
};

fn makeDirectories() !void {
    var buf: [100]u8 = undefined;
    try mkdir("s");
    try mkdir("s/x.clonetree");
    for (0..200) |i| {
        try mkdir(try format(&buf, "s/x.clonetree/d{d}", .{i}));
        for (0..8) |j| {
            try mkdir(try format(&buf, "s/x.clonetree/d{d}/e{d}", .{ i, j }));
            try put(try format(&buf, "s/x.clonetree/d{d}/e{d}/file", .{ i, j }), "x");
        }
    }
}

fn testRemoved() !void {
    for (0..5) |_| {
        try makeDirectories();
        const thread: std.Thread = try .spawn(.{}, Changer.remove, .{});
        // However much is left, what is gone is not an error.
        const result = measure("s", .{}, 4);
        thread.join();
        try helpers.expectResult(null, result);
        try testing.expectEqual(.done, op.measured(0).state);
        try Dir.cwd().deleteTree(io, "s");
    }
    // Unlike a snapshot itself, once it has been found. With one worker, the
    // last is measured long after that.
    try mkdir("s");
    var buf: [100]u8 = undefined;
    for (0..2000) |i| try mkdir(try format(&buf, "s/{d:0>4}.clonetree", .{i}));
    var running: Running = undefined;
    try running.start("s", 1);
    while (op.found().len == 0) {}
    try must(c.rmdir("s/1999.clonetree"));
    try helpers.expectResult(error.FileNotFound, running.wait());
    try testing.expectEqual(.failed, op.measured(1999).state);
    try testing.expectEqualStrings("s/1999.clonetree", helpers.failedPath());
}

test "info while files are removed and added" {
    try inSandbox(testChurn);
}

fn churn() void {
    var buf: [100]u8 = undefined;
    while (!Changer.stop.load(.monotonic)) for (0..1000) |i| {
        const path = format(&buf, "s/x.clonetree/file-{d}", .{i}) catch unreachable;
        _ = c.unlink(path);
        put(path, "x") catch {};
    };
}

fn testChurn() !void {
    try mkdir("s");
    try mkdir("s/x.clonetree");
    var buf: [100]u8 = undefined;
    for (0..1000) |i| try put(try format(&buf, "s/x.clonetree/file-{d}", .{i}), "x");
    Changer.stop.store(false, .monotonic);
    var threads: [3]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try .spawn(.{}, churn, .{});
    defer {
        Changer.stop.store(true, .monotonic);
        for (threads) |thread| thread.join();
    }
    // Some files are gone between reading their names and measuring them.
    for (0..100) |i| {
        try helpers.expectResult(null, measure("s", if (i % 2 == 0) .{} else size_only, 2));
        try testing.expectEqual(.done, op.measured(0).state);
    }
}

test "info while directories are replaced by symlinks" {
    try inSandbox(testReplaced);
}

fn testReplaced() !void {
    var buf: [100]u8 = undefined;
    const huge = 1 << 40;
    try mkdir("outside");
    for (0..8) |j| {
        try mkdir(try format(&buf, "outside/e{d}", .{j}));
        const fd = c.open(try format(&buf, "outside/e{d}/huge", .{j}), .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(c_uint, 0o644));
        try must(fd);
        defer _ = c.close(fd);
        try must(c.ftruncate(fd, huge)); // It has no data, so takes no space.
    }
    try mkdir("aside");
    try makeDirectories();
    Changer.stop.store(false, .monotonic);
    const thread: std.Thread = try .spawn(.{}, Changer.replace, .{});
    defer {
        Changer.stop.store(true, .monotonic);
        thread.join();
    }
    for (0..40) |_| {
        try helpers.expectResult(null, measure("s", size_only, 6));
        const m = op.measured(0);
        try testing.expect(m.size < huge);
    }
}

const Files = sys.os.Files;

/// What macOS returns for a directory: its length, the attributes returned,
/// an error, where its name is, its type, its mode, its flags, its mount
/// status, its private size, and its name.
fn record(buf: *[72]u8) void {
    buf.* = @splat(0);
    set(buf, 0, buf.len);
    set(buf, 4, 0xa0060009); // Returned, error, flags, mode, type and name.
    set(buf, 12, 0x4); // Mount status.
    set(buf, 20, 0x8); // Private size.
    set(buf, 28, 60 - 28);
    set(buf, 32, "entry".len + 1);
    set(buf, 36, 2); // VDIR
    set(buf, 40, 0o40755);
    set(buf, 52, 4096);
    @memcpy(buf[60..65], "entry");
}

fn set(buf: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, buf[at..][0..4], value, .little);
}

test "macOS directory records" {
    if (!macos) return error.SkipZigTest;
    var buf: [72]u8 align(8) = undefined;
    record(&buf);
    const good = (try Files.decode(&buf, true)).file;
    try testing.expectEqualStrings("entry", good.name);
    try testing.expectEqual(.directory, good.type);
    try testing.expectEqual(0o755, good.mode);
    try testing.expect(good.ordinary);
    try testing.expectEqual(4096, good.private.?);
    try testing.expectEqual(null, (try Files.decode(&buf, false)).file.private);
    set(&buf, 20, 0);
    try testing.expectEqual(null, (try Files.decode(&buf, true)).file.private);

    // Regular files have an 8-byte size where directories have a status.
    record(&buf);
    set(&buf, 28, 64 - 28);
    @memcpy(buf[64..70], "entry\x00");
    set(&buf, 16, 0x200);
    set(&buf, 36, 1); // VREG
    std.mem.writeInt(u64, buf[48..56], 5 << 32, .little);
    std.mem.writeInt(u64, buf[56..64], 7 << 32, .little);
    const file = (try Files.decode(&buf, true)).file;
    try testing.expectEqual(5 << 32, file.size);
    try testing.expectEqual(7 << 32, file.private.?);
    set(&buf, 16, 0);
    try testing.expectEqualStrings("entry", (try Files.decode(&buf, true)).look_up);

    const Change = struct { at: usize, value: u32 };
    // These describe something else, or not enough.
    for ([_]Change{
        .{ .at = 48, .value = 1 }, // A mount point.
        .{ .at = 44, .value = 0x00800000 }, // A firmlink.
        .{ .at = 12, .value = 0 }, // No mount status.
        .{ .at = 4, .value = 0xa0020009 }, // No flags.
        .{ .at = 4, .value = 0xa0060001 }, // No type.
        .{ .at = 4, .value = 0xa0040009 }, // No mode.
    }) |change| {
        record(&buf);
        set(&buf, change.at, change.value);
        try testing.expectEqualStrings("entry", (try Files.decode(&buf, true)).look_up);
    }
    // Cloning a directory with these in it would change them.
    for ([_]Change{
        .{ .at = 44, .value = 1 }, // UF_NODUMP
        .{ .at = 40, .value = 0o44755 },
        .{ .at = 40, .value = 0o42755 },
    }) |change| {
        record(&buf);
        set(&buf, change.at, change.value);
        try testing.expect(!(try Files.decode(&buf, true)).file.ordinary);
    }
    // Nor may links be, if their flags are not known.
    record(&buf);
    set(&buf, 36, 5); // VLNK
    set(&buf, 28, 64 - 28);
    @memcpy(buf[64..70], "entry\x00");
    try testing.expectEqual(.link, (try Files.decode(&buf, true)).file.type);
    try testing.expect((try Files.decode(&buf, true)).file.ordinary);
    set(&buf, 4, 0xa0020009);
    try testing.expect(!(try Files.decode(&buf, true)).file.ordinary);

    record(&buf);
    set(&buf, 4, 0x80000000);
    try testing.expectEqual(.unsupported, std.meta.activeTag(try Files.decode(&buf, true)));
    record(&buf);
    set(&buf, 24, @backingInt(c.E.ACCES));
    try testing.expectError(error.AccessDenied, Files.decode(&buf, true));

    for ([_]Change{
        .{ .at = 28, .value = std.math.maxInt(u32) }, // The name is before it.
        .{ .at = 28, .value = 0x7fffffff }, // Or after it,
        .{ .at = 28, .value = 0x80000000 }, // or far before it,
        .{ .at = 28, .value = 52 - 28 }, // or in its private size.
        .{ .at = 32, .value = 1000 }, // It is too long,
        .{ .at = 32, .value = 1 }, // or too short,
        .{ .at = 32, .value = 5 }, // or has no zero after it,
        .{ .at = 64, .value = '/' << 8 | 'y' }, // or a slash there instead,
        .{ .at = 32, .value = 8 }, // or has more than one.
        .{ .at = 60, .value = 0x652f2e2e }, // "../e"
        .{ .at = 24, .value = 100000 }, // An impossible error.
    }) |change| {
        errdefer std.debug.print("{d} at {d}\n", .{ change.value, change.at });
        record(&buf);
        set(&buf, change.at, change.value);
        try testing.expectError(error.InputOutput, Files.decode(&buf, true));
    }
    for ([_][]const u8{ ".\x00", "..\x00" }) |name| {
        record(&buf);
        set(&buf, 32, @intCast(name.len));
        @memcpy(buf[60..][0..name.len], name);
        try testing.expectError(error.InputOutput, Files.decode(&buf, true));
    }
    record(&buf);
    for (0..36) |len| try testing.expectError(error.InputOutput, Files.decode(buf[0..len], true));

    // Nothing else is read outside a record, which would stop the test.
    var random: std.Random.DefaultPrng = .init(testing.random_seed);
    for (0..200000) |_| {
        record(&buf);
        for (0..random.random().uintLessThan(usize, 6)) |_| {
            const at = 4 * random.random().uintLessThan(usize, buf.len / 4);
            set(&buf, at, if (random.random().boolean()) random.random().int(u32) else random.random().uintLessThan(u32, 80));
        }
        const len = random.random().uintAtMost(usize, buf.len);
        std.mem.doNotOptimizeAway(Files.decode(buf[0..len], random.random().boolean()) catch continue);
    }
}

test "macOS reads directories another way if it has to" {
    if (!macos) return error.SkipZigTest;
    try inSandbox(testSlow);
}

fn testSlow() !void {
    try mkdir("d");
    try mkdir("d/sub");
    try put("d/one", "1");
    try put("d/two", "22");
    const files = try testing.allocator.create(Files);
    defer testing.allocator.destroy(files);
    for ([_]bool{ false, true }) |want_private| {
        try files.init(try sys.os.openDir(sys.os.cwd, "d"), if (want_private) .private_sizes else .sizes);
        defer files.deinit();
        try testing.expect(files.startSlow());
        var count: usize = 0;
        var size: u64 = 0;
        while (try files.next()) |file| {
            count += 1;
            size += file.size;
            try testing.expectEqual(std.mem.eql(u8, file.name, "sub"), file.type == .directory);
            try testing.expectEqual(want_private, file.private != null);
        }
        try testing.expectEqual(3, count);
        try testing.expectEqual(3, size);
    }
    // But not once it has returned something, which it would return again.
    try files.init(try sys.os.openDir(sys.os.cwd, "d"), .types);
    defer files.deinit();
    try testing.expect(try files.next() != null);
    try testing.expect(!files.startSlow());
}

const Extent = struct { logical: u64, length: u64, flags: u32 };

fn extentMap(extents: []const Extent) sys.os.ExtentMap {
    var map = std.mem.zeroes(sys.os.ExtentMap);
    map.header.mapped = @intCast(extents.len);
    for (extents, map.extents[0..extents.len]) |extent, *e| {
        e.logical = extent.logical;
        e.length = extent.length;
        e.flags = extent.flags;
    }
    return map;
}

test "Linux extents" {
    if (macos) return error.SkipZigTest;
    const E = sys.os.ExtentMap.Extent;
    const Unshared = sys.os.ExtentMap.Unshared;
    const delayed = 0x4;
    var map = extentMap(&.{
        .{ .logical = 0, .length = 4096, .flags = E.is_shared },
        .{ .logical = 4096, .length = 8192, .flags = 0 },
        .{ .logical = 12288, .length = 4096, .flags = delayed },
        .{ .logical = 16384, .length = 4096, .flags = E.is_shared | E.last },
    });
    try testing.expectEqual(Unshared{ .size = 12288, .next = 20480, .done = true }, map.unshared(20480));

    // All that fit, so there can be more.
    var all: [64]Extent = undefined;
    for (&all, 0..) |*extent, i| extent.* = .{ .logical = i * 4096, .length = 4096, .flags = 0 };
    map = extentMap(&all);
    try testing.expectEqual(Unshared{ .size = 64 * 4096, .next = 64 * 4096, .done = false }, map.unshared(1 << 30));
    // It cannot have more than there is space for.
    map.header.mapped = 1 << 20;
    try testing.expectEqual(64 * 4096, map.unshared(1 << 30).size);

    map = extentMap(&.{});
    try testing.expectEqual(Unshared{}, map.unshared(0));
    // Only the data counts, not the rest of its block.
    map = extentMap(&.{.{ .logical = 0, .length = 4096, .flags = E.inline_data | E.last }});
    try testing.expectEqual(3, map.unshared(3).size);
    map = extentMap(&.{
        .{ .logical = 0, .length = 8192, .flags = 0 },
        .{ .logical = 8192, .length = 4096, .flags = E.tail | E.last },
    });
    try testing.expectEqual(8200, map.unshared(8200).size);
    try testing.expectEqual(8192, map.unshared(100).size); // It shrank.
    // Impossible sizes do not overflow.
    const max = std.math.maxInt(u64);
    map = extentMap(&.{ .{ .logical = max, .length = max, .flags = 0 }, .{ .logical = 1, .length = max, .flags = 0 } });
    try testing.expectEqual(Unshared{ .size = max, .next = max, .done = false }, map.unshared(0));
}

test "Linux reads every extent" {
    if (macos) return error.SkipZigTest;
    try inSandbox(testExtents);
}

/// More extents than one call returns, half of them shared.
fn testExtents() !void {
    const block = 64 << 10;
    const count = 300;
    const data: [block]u8 = @splat('x');
    for ([_][:0]const u8{ "a", "b" }, 0..) |path, second| {
        if (second == 1) try clonefile.clone("a", "b");
        const fd = c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(c_uint, 0o644));
        try must(fd);
        defer _ = c.close(fd);
        // First every second block, so that they are apart. Then, in the
        // clone, half of those.
        var i: usize = 0;
        while (i < count) : (i += 1 + second) {
            const n = c.pwrite(fd, &data, block, @intCast(2 * i * block));
            try testing.expectEqual(block, @as(usize, @intCast(n)));
        }
        try must(c.fsync(fd));
    }
    try testing.expectEqual(block * count / 2, sys.os.privateSize(sys.os.cwd, "b").?);
    try testing.expectEqual(block * count / 2, sys.os.privateSize(sys.os.cwd, "a").?);
    try testing.expectEqual(0, sys.os.privateSize(sys.os.cwd, ".").?);
    try testing.expectEqual(null, sys.os.privateSize(sys.os.cwd, "missing"));
}
