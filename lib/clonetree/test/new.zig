//! Tests of creating snapshots.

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
const Creator = clonetree.Creator;
const Error = clonetree.Error;
const Progress = clonetree.Progress;

const exists = sandbox.exists;
const expectHolds = sandbox.expectHolds;
const expectMissing = sandbox.expectMissing;
const format = sandbox.format;
const info = sandbox.info;
const mkdir = sandbox.mkdir;
const mode = sandbox.mode;
const must = sandbox.must;
const put = sandbox.put;

const macos = builtin.os.tag == .macos;

extern "c" fn lchflags(path: [*:0]const u8, flags: c_uint) c_int;
extern "c" fn setxattr(path: [*:0]const u8, name: [*:0]const u8, value: [*]const u8, size: usize, position: u32, options: c_int) c_int;
extern "c" fn getxattr(path: [*:0]const u8, name: [*:0]const u8, value: ?[*]u8, size: usize, position: u32, options: c_int) isize;

/// The last creator, which tests can look at until the next.
var op: *Creator = undefined;
var made = false;

fn inSandbox(body: *const fn () anyerror!void) !void {
    defer free();
    try sandbox.inSandbox(body);
}

fn free() void {
    if (made) op.destroy();
    made = false;
}

/// Creates the next creator.
fn create() !*Creator {
    free();
    op = try .create();
    made = true;
    helpers.diagnostics = .{ .path = "from before", .left_behind = true };
    return op;
}

/// dir is empty for the project's clonetree directory.
fn options(dir: []const u8, count: bool) clonetree.CreateOptions {
    return .{ .dir = if (dir.len == 0) null else dir, .count = count };
}

/// Without the current directory's name, which needs somewhere to be.
fn getProgress(n: *Creator) Progress {
    var buf: [Creator.max_current]u8 = undefined;
    var progress = n.progress(&buf);
    progress.current = "";
    return progress;
}

/// The progress of the last one, at the end.
var last: Progress = undefined;
var last_current: [Creator.max_current]u8 = undefined;

fn setLast() void {
    last = op.progress(&last_current);
}

/// Clones with up to this many workers at once, which only remove it.
fn run(src: []const u8, dir: []const u8, id: []const u8, count: bool, workers: usize) Error!void {
    var limited: helpers.Workers = undefined;
    limited.init(workers);
    defer limited.deinit();
    const n = create() catch return error.OutOfMemory;
    defer setLast();
    return n.clone(limited.io(), src, id, options(dir, count), &helpers.diagnostics);
}

fn expectNotStarted(want: Error, src: []const u8, dir: []const u8, id: []const u8) !void {
    try testing.expectError(want, run(src, dir, id, false, 4));
    try testing.expect(!helpers.diagnostics.left_behind);
    try testing.expectEqual(0, last.cloned + last.removed);
}

fn expectNew(want: ?Error, src: []const u8, dir: []const u8, id: []const u8, workers: usize) !void {
    try helpers.expectResult(want, run(src, dir, id, true, workers));
    try testing.expect(!helpers.diagnostics.left_behind);
}

/// Runs clone as a task, while a test watches its progress.
const Running = struct {
    workers: helpers.Workers,
    future: std.Io.Future(Error!void),

    /// Whether it has returned, after which there is no more progress.
    var returned: std.atomic.Value(bool) = .init(false);

    /// It cannot be moved afterwards.
    fn start(running: *Running, src: []const u8, dir: []const u8, id: []const u8, count: bool, workers: usize) !void {
        returned.store(false, .monotonic);
        running.workers.init(workers);
        errdefer running.workers.deinit();
        const io_ = running.workers.io();
        running.future = try io_.concurrent(cloneThenSay, .{ try create(), io_, src, id, options(dir, count) });
    }

    fn cloneThenSay(n: *Creator, io_: std.Io, src: []const u8, id: []const u8, o: clonetree.CreateOptions) Error!void {
        defer returned.store(true, .release);
        return n.clone(io_, src, id, o, &helpers.diagnostics);
    }

    fn working() bool {
        return !returned.load(.acquire);
    }

    fn cancel(running: *Running) Error!void {
        defer running.workers.deinit();
        defer setLast();
        return running.future.cancel(running.workers.io());
    }

    fn wait(running: *Running) Error!void {
        defer running.workers.deinit();
        defer setLast();
        return running.future.await(running.workers.io());
    }
};

fn setTime(path: [:0]const u8, seconds: i64) !void {
    const time: c.timespec = .{ .sec = @intCast(seconds), .nsec = 123456789 };
    try must(c.utimensat(c.AT.FDCWD, path, &.{ time, time }, c.AT.SYMLINK_NOFOLLOW));
}

const Sizes = struct { entries: u64 = 0, size: u64 = 0 };

/// Checks that dst is a copy of src, without its snapshots.
fn expectSame(src: Dir, dst: Dir, sizes: *Sizes) !void {
    var count: usize = 0;
    var entries = src.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind == .directory and std.mem.endsWith(u8, entry.name, ".clonetree")) {
            try testing.expectError(error.FileNotFound, dst.statFile(io, entry.name, .{ .follow_symlinks = false }));
            continue;
        }
        errdefer std.debug.print("in {s}\n", .{entry.name});
        count += 1;
        sizes.entries += 1;
        const a = try src.statFile(io, entry.name, .{ .follow_symlinks = false });
        const b = try dst.statFile(io, entry.name, .{ .follow_symlinks = false });
        try testing.expectEqual(a.kind, b.kind);
        try testing.expect(a.inode != b.inode);
        if (entry.kind != .sym_link) {
            try testing.expectEqual(a.permissions.toMode() & 0o7777, b.permissions.toMode() & 0o7777);
            try testing.expectEqual(a.mtime, b.mtime);
        }
        var bufs: [2][1024]u8 = undefined;
        switch (entry.kind) {
            .file => {
                sizes.size += a.size;
                try testing.expectEqual(a.size, b.size);
                // Some cannot be read, which root can.
                const want = src.readFile(io, entry.name, &bufs[0]) catch continue;
                try testing.expectEqualStrings(want, try dst.readFile(io, entry.name, &bufs[1]));
            },
            .sym_link => {
                const len = try src.readLink(io, entry.name, &bufs[0]);
                const dst_len = try dst.readLink(io, entry.name, &bufs[1]);
                try testing.expectEqualStrings(bufs[0][0..len], bufs[1][0..dst_len]);
            },
            .directory => {
                var from = try src.openDir(io, entry.name, .{ .iterate = true });
                defer from.close(io);
                var to = try dst.openDir(io, entry.name, .{ .iterate = true });
                defer to.close(io);
                try expectSame(from, to, sizes);
            },
            else => return error.UnexpectedType,
        }
    }
    // There is nothing else.
    var others = dst.iterate();
    while (try others.next(io)) |_| count -= 1;
    try testing.expectEqual(0, count);
}

/// Also checks the directories themselves, and the progress.
fn expectClone(src: [:0]const u8, dst: [:0]const u8) !void {
    var from = try Dir.cwd().openDir(io, src, .{ .iterate = true });
    defer from.close(io);
    var to = try Dir.cwd().openDir(io, dst, .{ .iterate = true });
    defer to.close(io);
    var sizes: Sizes = .{};
    try expectSame(from, to, &sizes);
    try testing.expectEqual(try mode(src), try mode(dst));
    try testing.expectEqual((try info(src)).mtime, (try info(dst)).mtime);
    try testing.expectEqual(sizes.entries, last.total);
    try testing.expectEqual(sizes.entries, last.cloned);
    try testing.expectEqual(sizes.size, last.cloned_size);
    try testing.expectEqual(0, last.removed);
    try testing.expectEqualStrings("", last.current);
}

fn fill(path: []const u8, width: usize, depth: usize) !void {
    var buf: [1024]u8 = undefined;
    try mkdir(try format(&buf, "{s}", .{path}));
    for (0..width) |i| {
        try put(try format(&buf, "{s}/file-{d}", .{ path, i }), path);
        if (depth > 0) try fill(try format(&buf, "{s}/dir-{d}", .{ path, i }), width, depth - 1);
    }
}

test "new clones a project" {
    try inSandbox(testNew);
}

fn makeProject() !void {
    try fill("p", 3, 3);
    try mkdir("p/empty");
    try mkdir("p/.git");
    try put("p/.git/HEAD", "ref: refs/heads/main\n");
    try put("p/h\xc3\xa9llo w\xc3\xb6rld", "unicode");
    try put("p/empty-file", "");

    // Snapshots, at any depth, but only directories.
    try mkdir("p/dir-1/old.clonetree");
    try put("p/dir-1/old.clonetree/f", "old");
    try mkdir("p/dir-2/dir-2/dir-2/.clonetree");
    try put("p/dir-1/file.clonetree", "not a snapshot");
    try must(c.symlink("old.clonetree", "p/dir-1/link.clonetree"));
    try mkdir("p/dir-0/clonetree");
    try mkdir("p/dir-0/x.clonetree.d");

    // Links are copied, wherever they lead.
    try must(c.symlink("file-0", "p/link"));
    try must(c.symlink("../..", "p/dir-0/loop"));
    try must(c.symlink("/nowhere/at/all", "p/dir-0/broken"));

    try must(c.link("p/dir-0/file-0", "p/dir-0/hard-link"));
    for ([_]struct { [:0]const u8, c.mode_t }{
        .{ "p/file-0", 0o4751 },
        .{ "p/file-1", 0o2751 },
        .{ "p/file-2", 0o440 },
        .{ "p/dir-2/dir-0/file-1", 0o6555 },
        .{ "p/dir-2/dir-1/file-1", 0o1600 },
        .{ "p/dir-2/dir-1/dir-0", 0o555 },
        .{ "p/dir-2/dir-1/dir-1", 0o1777 },
        .{ "p/dir-2/dir-2", 0o2750 },
        .{ "p/empty", 0o500 },
        .{ "p", 0o755 },
    }) |change| try must(c.chmod(change[0], change[1]));
    for ([_][:0]const u8{
        "p/file-0",             "p/dir-0/dir-0/file-2", "p/dir-0/dir-0", "p/dir-0",
        "p/dir-2/dir-1/dir-0",  "p/dir-2/dir-1",        "p/dir-2/dir-2", "p/dir-2",
        "p/dir-1/dir-1/file-1", "p/dir-1",              "p/empty",
    }, 0..) |path, i| try setTime(path, 1500000000 + @as(i64, @intCast(i)));
}

fn testNew() !void {
    try makeProject();
    for ([_]usize{ 1, 4, 16 }, 0..) |workers, i| {
        var buf: [100]u8 = undefined;
        const id = try format(&buf, "one_{d}", .{i});
        // The first creates the directory. Others change its time.
        if (i == 1) try mkdir("other");
        const fresh = try create();
        try testing.expectEqual(.waiting, getProgress(fresh).phase);
        try testing.expectEqual(null, getProgress(fresh).total);
        try helpers.expectResult(null, run("p", if (i == 1) "other" else "", id, true, workers));
        var path_buf: [100]u8 = undefined;
        const path = try format(&path_buf, "{s}/{s}.clonetree", .{ if (i == 1) "other" else "p/clonetree", id });
        try expectClone("p", path);
        var inside_buf: [200]u8 = undefined;
        try expectMissing(try format(&inside_buf, "{s}/clonetree/one_0.clonetree", .{path}));
    }
    try helpers.expectList("one_0,one_2,", true, "p");

    // Changing either does not change the other.
    try put("p/clonetree/one_0.clonetree/dir-0/file-0", "changed");
    try expectHolds("p/dir-0/file-0", "p/dir-0");
    try expectHolds("p/clonetree/one_0.clonetree/dir-0/hard-link", "p/dir-0");
    try put("p/dir-0/file-1", "changed too");
    try expectHolds("p/clonetree/one_0.clonetree/dir-0/file-1", "p/dir-0");
    for ([_][]const u8{ "one_0", "one_2" }) |id| try helpers.expectDelete(null, "p", id, 4);
    try testing.expectEqual(0, try sandbox.countEntries("p/clonetree"));
    try expectHolds("p/dir-1/old.clonetree/f", "old");
}

test "new does not always count first" {
    try inSandbox(testCounts);
}

fn testCounts() !void {
    try fill("p", 2, 1);
    try helpers.expectResult(null, run("p", "", "x", false, 1));
    // Cloning directories in one call needs that.
    try testing.expectEqual(macos, last.total != null);
    try testing.expectEqual(macos, last.whole);
    // With the clonetree directory.
    try testing.expectEqual(9, last.cloned);
    try testing.expectEqual(2 + 2 * 2 * "p/dir-0".len, last.cloned_size);

    // An empty one still has a total.
    try mkdir("empty");
    try expectNew(null, "empty", "s", "x", 2);
    try expectClone("empty", "s/x.clonetree");
    try testing.expectEqual(0, last.total);
}

test "new estimates how much space it used" {
    try inSandbox(testSpace);
}

/// struct statvfs, whose counts are 32-bit on macOS.
const Statvfs = extern struct {
    block_size: c_ulong,
    fragment_size: c_ulong,
    blocks: Count,
    free: Count,
    available: Count,
    others: [32]u64,

    const Count = if (macos) c_uint else c_ulong;
};

extern "c" fn statvfs(path: [*:0]const u8, stat: *Statvfs) c_int;

fn testSpace() !void {
    const fd = try sys.os.openDir(sys.os.cwd, ".");
    defer sys.os.close(fd);
    var stat: Statvfs = undefined;
    // Other programs can change it meanwhile, but not every time.
    for (0..100) |_| {
        var around: [2]u64 = undefined;
        var got: u64 = 0;
        for (&around, 0..) |*space, i| {
            try must(statvfs(".", &stat));
            space.* = @as(u64, stat.available) * stat.fragment_size;
            if (i == 0) got = sys.os.freeSpace(fd).?;
        }
        const margin = 1 << 20;
        if (got + margin >= @min(around[0], around[1]) and got <= @max(around[0], around[1]) + margin) break;
    } else return error.WrongSize;

    // It is not known if there is more space than before, which other
    // programs can also cause.
    try fill("p", 2, 1);
    for (0..100) |_| {
        try expectNew(null, "p", "s", "x", 1);
        try helpers.expectDelete(null, "s", "x", 1);
        if (last.added_size != null) return;
    }
    return error.NeverKnown;
}

test "where new snapshots go" {
    try inSandbox(testWhere);
}

fn testWhere() !void {
    try fill("p", 1, 1);
    for ([_][]const u8{ "a", "b/c//d", "./e/f/", "p", "p/clones", "g/../h" }, 0..) |dir, i| {
        errdefer std.debug.print("in {s}\n", .{dir});
        var id_buf: [10]u8 = undefined;
        const id = try format(&id_buf, "x{d}", .{i});
        try expectNew(null, "p", dir, id, 2);
        var buf: [100]u8 = undefined;
        try expectClone("p", try format(&buf, "{s}/{s}.clonetree", .{ dir, id }));
    }
    try testing.expectEqual(0o755 & ~currentUmask(), try mode("b/c"));
    // The source's path can be a link, and so can the directory's. An
    // absolute one works too.
    try must(c.symlink("p", "to-p"));
    try must(c.symlink("a", "to-a"));
    try expectNew(null, "to-p", "to-a", "linked", 1);
    try expectClone("p", "a/linked.clonetree");
    var cwd_buf: [clonefile.max_path]u8 = undefined;
    const cwd = std.mem.span(@as([*:0]u8, @ptrCast(c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NoPath)));
    var buf: [clonefile.max_path]u8 = undefined;
    try expectNew(null, "./p/", try format(&buf, "{s}/new/dir", .{cwd}), "x", 1);
    try expectClone("p", "new/dir/x.clonetree");

    // Both are opened at the start, so this makes no difference.
    var running: Running = undefined;
    try running.start("p", "", "moved", true, 1);
    while (Running.working() and getProgress(op).phase == .waiting) {}
    try must(c.chdir("p/dir-0"));
    const result = running.wait();
    try must(c.chdir("../.."));
    try helpers.expectResult(null, result);
    try expectClone("p", "p/clonetree/moved.clonetree");
}

fn currentUmask() c.mode_t {
    const mask = c.umask(0);
    _ = c.umask(mask);
    return mask;
}

test "what cannot be created" {
    try inSandbox(testCannot);
}

fn testCannot() !void {
    try fill("p", 1, 0);
    for ([_][]const u8{ "", ".", "..", "../x", "a/b", "-a", "_a", "two words", "a.b", "a\x00", "\xc3\xa9" }) |id| {
        errdefer std.debug.print("ID \"{s}\"\n", .{id});
        try expectNotStarted(error.InvalidId, "p", "s", id);
        try testing.expectEqualStrings(id, helpers.failedPath());
    }
    const long: [246]u8 = @splat('a');
    try expectNotStarted(error.InvalidId, "p", "s", &long);
    try expectNotStarted(error.FileNotFound, "", "s", "x");
    try expectNotStarted(error.BadPathName, "p\x00", "s", "x");
    try expectNotStarted(error.BadPathName, "p", "s\x00", "x");
    // Nothing is created for a source that does not exist.
    try expectNotStarted(error.FileNotFound, "missing", "missing/s", "x");
    try testing.expectEqualStrings("missing", helpers.failedPath());
    try expectNotStarted(error.FileNotFound, "missing", "", "x");
    try expectMissing("missing");
    try expectMissing("s");
    try expectNotStarted(error.NotDir, "p/file-0", "s", "x");
    try expectNotStarted(error.NotDir, "p", "p/file-0", "x");
    try testing.expectEqualStrings("p/file-0", helpers.failedPath());
    try expectNotStarted(error.NotDir, "p", "p/file-0/s", "x");
    try must(c.symlink("nowhere", "broken"));
    try expectNotStarted(error.FileNotFound, "p", "broken", "x");
    try expectMissing("nowhere");
    if (c.geteuid() != 0) {
        try mkdir("locked");
        try must(c.chmod("locked", 0o555));
        try expectNotStarted(error.AccessDenied, "p", "locked/a/b", "x");
        // The directory exists, but nothing can be created in it.
        try expectNew(error.AccessDenied, "p", "locked", "x", 1);
        try testing.expectEqualStrings("locked/x.clonetree", helpers.failedPath());
    }
    // A file called that is in the way.
    try put("p/clonetree", "file");
    try expectNotStarted(error.NotDir, "p", "", "x");
    try testing.expectEqualStrings("p/clonetree", helpers.failedPath());
    try must(c.unlink("p/clonetree"));

    // Nothing that is there already is changed, even if it is canceled.
    try mkdir("s");
    try mkdir("s/dir.clonetree");
    try put("s/dir.clonetree/f", "keep");
    try put("s/file.clonetree", "keep");
    try mkdir("outside");
    try must(c.symlink("../outside", "s/link.clonetree"));
    try must(c.symlink("nowhere", "s/broken.clonetree"));
    for ([_][]const u8{ "dir", "file", "link", "broken" }) |id| for ([_]bool{ false, true }) |cancel| {
        const result = if (cancel) cloneCanceled("p", "s", id) else run("p", "s", id, true, 4);
        try helpers.expectResult(error.PathAlreadyExists, result);
        try testing.expect(!helpers.diagnostics.left_behind);
        var buf: [100]u8 = undefined;
        try testing.expectEqualStrings(try format(&buf, "s/{s}.clonetree", .{id}), helpers.failedPath());
        try testing.expectEqual(0, last.cloned + last.removed);
    };
    try expectHolds("s/dir.clonetree/f", "keep");
    try expectHolds("s/file.clonetree", "keep");
    try testing.expectEqual(0, try sandbox.countEntries("outside"));
    try testing.expectEqual(4, try sandbox.countEntries("s"));

    // The details are optional.
    try testing.expectError(error.FileNotFound, (try create()).clone(io, "no", "x", .{}, null));
    try (try create()).clone(io, "p", "x", .{}, null);
    try helpers.expectDelete(null, "p", "x", 1);
}

/// Clones with a cancelation request that is there from the start.
fn cloneCanceled(src: []const u8, dir: []const u8, id: []const u8) Error!void {
    var future = io.concurrent(cloneAfter, .{ create() catch return error.OutOfMemory, src, dir, id }) catch
        return error.OutOfMemory;
    defer setLast();
    return future.cancel(io);
}

fn cloneAfter(n: *Creator, src: []const u8, dir: []const u8, id: []const u8) Error!void {
    var begin: std.Io.Event = .unset;
    begin.wait(io) catch io.recancel();
    return n.clone(io, src, id, options(dir, true), &helpers.diagnostics);
}

test "new removes what it created if it fails" {
    try inSandbox(testFails);
}

fn testFails() !void {
    try makeProject();
    try mkdir("s");
    try mkdir("s/keep.clonetree");
    try put("s/keep.clonetree/f", "keep");
    // Each is the only entry that is not fine.
    try must(sandbox.mkfifo("p/dir-2/dir-2/dir-1/fifo", 0o644));
    for ([_]bool{ false, true }) |count| for ([_]usize{ 1, 4 }) |workers| {
        try helpers.expectResult(error.UnsupportedFileType, run("p", "s", "x", count, workers));
        try testing.expectEqualStrings("p/dir-2/dir-2/dir-1/fifo", helpers.failedPath());
        try testing.expect(!helpers.diagnostics.left_behind);
        try testing.expectEqual(.removing, last.phase);
        try testing.expect(last.removed > 0);
        try testing.expectEqual(null, last.added_size);
        try testing.expectEqual(1, try sandbox.countEntries("s"));
    };
    try must(c.unlink("p/dir-2/dir-2/dir-1/fifo"));
    try must(sandbox.mkfifo("p/fifo.clonetree", 0o644));
    try expectNew(error.UnsupportedFileType, "p", "s", "x", 4);
    try testing.expectEqualStrings("p/fifo.clonetree", helpers.failedPath());
    try must(c.unlink("p/fifo.clonetree"));
    if (c.geteuid() != 0) {
        for ([_][:0]const u8{ "p/dir-0/dir-1/dir-1", "p/dir-1" }) |path| {
            const before = try mode(path);
            try must(c.chmod(path, 0));
            try expectNew(error.AccessDenied, "p", "s", "x", 4);
            try testing.expectEqualStrings(path, helpers.failedPath());
            try must(c.chmod(path, @intCast(before)));
        }
        if (!macos) { // Which can clone files that cannot be read.
            try must(c.chmod("p/dir-1/dir-1/file-1", 0o200));
            try expectNew(error.AccessDenied, "p", "s", "x", 4);
            try testing.expectEqualStrings("p/dir-1/dir-1/file-1", helpers.failedPath());
            try must(c.chmod("p/dir-1/dir-1/file-1", 0o600));
        }
    }
    try testing.expectEqual(1, try sandbox.countEntries("s"));
    try expectHolds("s/keep.clonetree/f", "keep");
    try expectNew(null, "p", "s", "x", 4);
    try expectClone("p", "s/x.clonetree");
}

test "new to a filesystem without clones, or another one" {
    if (c.getenv("CLONEFILE_TEST_OTHER") == null) return error.SkipZigTest;
    try inSandbox(testOther);
}

fn testOther() !void {
    var buf: [clonefile.max_path]u8 = undefined;
    const other = try testing.allocator.dupeSentinel(u8, try format(&buf, "{s}/clonetree-new", .{
        std.mem.span(c.getenv("CLONEFILE_TEST_OTHER").?),
    }), 0);
    defer testing.allocator.free(other);
    defer Dir.cwd().deleteTree(io, other) catch {};
    try fill("p", 2, 2);
    try expectNew(error.CrossDevice, "p", other, "x", 4);
    try testing.expectEqual(0, try sandbox.countEntries(other));
    const src = try testing.allocator.dupeSentinel(u8, try format(&buf, "{s}/p", .{other}), 0);
    defer testing.allocator.free(src);
    try fill(src, 2, 2);
    try expectNew(error.CrossDevice, src, "s", "x", 4);
    try testing.expectEqual(0, try sandbox.countEntries("s"));
    try expectNew(error.OperationUnsupported, src, "", "x", 4);
    try testing.expect(!last.whole);
    const dir = try testing.allocator.dupeSentinel(u8, try format(&buf, "{s}/clonetree", .{src}), 0);
    defer testing.allocator.free(dir);
    try testing.expectEqual(0, try sandbox.countEntries(dir));
}

test "cancel new" {
    try inSandbox(testCancel);
}

fn testCancel() !void {
    // Large enough to take a while, with directories that macOS clones in one
    // call and some that it cannot.
    try fill("p", 6, 3);
    for ([_][:0]const u8{ "p/dir-0/x.clonetree", "p/dir-1/dir-2/x.clonetree", "p/dir-4/x.clonetree" }) |path| try mkdir(path);
    try must(c.chmod("p/dir-2/dir-1", 0o555));
    try mkdir("s");
    try mkdir("s/keep.clonetree");

    // Before it starts, it creates the snapshot's directory, and removes it.
    try helpers.expectResult(error.Canceled, cloneCanceled("p", "s", "x"));
    try testing.expectEqualStrings("s/x.clonetree", helpers.failedPath());
    try testing.expect(!helpers.diagnostics.left_behind);
    try testing.expectEqual(0, last.cloned);
    try testing.expectEqual(1, last.removed);
    try testing.expectEqual(1, try sandbox.countEntries("s"));

    // Too late to make a difference.
    var running: Running = undefined;
    try running.start("p", "s", "x", true, 2);
    while (Running.working()) {}
    try helpers.expectResult(null, running.cancel());
    try expectClone("p", "s/x.clonetree");
    try helpers.expectDelete(null, "s", "x", 4);
    const total = last.total.?;

    // Partway through cloning it, from start to end.
    var partway: usize = 0;
    for (0..30) |i| {
        const workers = 1 + i % 4;
        try running.start("p", "s", "x", true, workers);
        while (Running.working() and getProgress(op).cloned < total * i / 30) {}
        running.cancel() catch |err| {
            try testing.expectEqual(error.Canceled, err);
            try testing.expect(!helpers.diagnostics.left_behind);
            try testing.expectEqual(.removing, last.phase);
            try testing.expectEqual(1, try sandbox.countEntries("s"));
            if (last.cloned > 0 and last.cloned < total) partway += 1;
            continue;
        };
        try helpers.expectDelete(null, "s", "x", 4);
    }
    try testing.expect(partway > 5);
}

test "new finishes removing what it created, even if canceled meanwhile" {
    try inSandbox(testCancelCleanup);
}

fn testCancelCleanup() !void {
    try mkdir("p");
    var buf: [100]u8 = undefined;
    for (0..4000) |i| try put(try format(&buf, "p/{d}", .{i}), "");
    // Cloned after the files, and on macOS one entry at a time, as it has a
    // snapshot in it.
    try mkdir("p/z");
    try mkdir("p/z/x.clonetree");
    var during: usize = 0;
    for (0..10) |_| {
        var running: Running = undefined;
        try running.start("p", "s", "x", true, 4);
        // Added after counting, so that it fails once it has cloned the rest.
        while (Running.working() and getProgress(op).total == null) {}
        try must(sandbox.mkfifo("p/z/fifo", 0o644));
        while (Running.working() and getProgress(op).phase != .removing) {}
        const before = getProgress(op).removed;
        const result = running.cancel();
        try must(c.unlink("p/z/fifo"));
        try helpers.expectResult(error.UnsupportedFileType, result);
        try testing.expect(!helpers.diagnostics.left_behind);
        try testing.expectEqual(0, try sandbox.countEntries("s"));
        if (before < last.removed) during += 1;
    }
    try testing.expect(during > 0);
}

test "new stops soon, even in one directory" {
    try inSandbox(testStops);
}

fn testStops() !void {
    try mkdir("p");
    var buf: [100]u8 = undefined;
    const files = 3000;
    for (0..files) |i| try put(try format(&buf, "p/{d}", .{i}), "");
    var running: Running = undefined;
    try running.start("p", "s", "x", true, 1);
    while (Running.working() and getProgress(op).cloned == 0) {}
    try helpers.expectResult(error.Canceled, running.cancel());
    try testing.expect(last.cloned > 0 and last.cloned < files);
    try testing.expectEqual(files, last.total);
    // And itself, as everything that was cloned.
    try testing.expectEqual(last.cloned + 1, last.removed);
    try testing.expectEqual(0, try sandbox.countEntries("s"));
}

test "new cannot always remove what it created" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    try inSandbox(testLeftBehind);
}

fn testLeftBehind() !void {
    try fill("p", 4, 3);
    try mkdir("s");
    for ([_]usize{ 1, 4 }) |workers| {
        var running: Running = undefined;
        try running.start("p", "s", "x", true, workers);
        while (Running.working() and getProgress(op).cloned == 0) {}
        const changed = c.chmod("s", 0o555);
        const result = running.cancel();
        try must(changed);
        try must(c.chmod("s", 0o755));
        try helpers.expectResult(error.Canceled, result);
        try testing.expect(helpers.diagnostics.left_behind);
        try helpers.expectList("x,", false, "s");
        try helpers.expectDelete(null, "s", "x", workers);
        try testing.expectEqual(0, try sandbox.countEntries("s"));
    }
}

test "new twice at once" {
    try inSandbox(testTwice);
}

fn testTwice() !void {
    try fill("p", 3, 3);
    for (0..10) |_| {
        var creators: [2]*Creator = undefined;
        for (&creators) |*n| n.* = try .create();
        defer for (creators) |n| n.destroy();
        var diagnostics: [2]clonetree.Diagnostics = undefined;
        var first = try io.concurrent(Creator.clone, .{ creators[0], io, "p", "x", options("s", true), &diagnostics[0] });
        const second = creators[1].clone(io, "p", "x", options("s", true), &diagnostics[1]);
        // Only one creates it, and the other leaves it alone.
        var created: usize = 0;
        for ([_]Error!void{ first.await(io), second }, creators, diagnostics) |result, n, d| {
            if (result) |_| {
                created += 1;
                last = n.progress(&last_current);
            } else |err| try testing.expectEqual(error.PathAlreadyExists, err);
            try testing.expect(!d.left_behind);
        }
        try testing.expectEqual(1, created);
        try expectClone("p", "s/x.clonetree");
        try helpers.expectDelete(null, "s", "x", 4);
    }
}

test "new with deep directories, and few open files" {
    try inSandbox(testDeep);
}

fn testDeep() !void {
    try mkdir("p");
    // Far deeper than a path can be. Each level has others to go back to, and
    // the snapshots keep macOS from cloning them in one call.
    const name: [200:0]u8 = @splat('d');
    const depth = 40;
    const top = c.open(".", .{ .DIRECTORY = true, .CLOEXEC = true });
    try must(top);
    defer _ = c.close(top);
    {
        defer _ = c.fchdir(top);
        try must(c.chdir("p"));
        for (0..depth) |i| {
            for ([_][:0]const u8{ "a", "z", &name }) |path| try mkdir(path);
            try put("a/f", "12");
            try put("z/f", "345");
            if (i == depth / 2) try mkdir("x.clonetree");
            try must(c.chdir(&name));
        }
        try put("f", "bottom");
    }
    var limit: c.rlimit = undefined;
    try must(c.getrlimit(.NOFILE, &limit));
    for ([_]bool{ false, true }) |fails| {
        if (fails) {
            defer _ = c.fchdir(top);
            try must(c.chdir("p"));
            for (0..depth) |_| try must(c.chdir(&name));
            try must(sandbox.mkfifo("fifo", 0o644));
        }
        var low = limit;
        low.cur = 32;
        try must(c.setrlimit(.NOFILE, &low));
        const result = run("p", "s", if (fails) "fails" else "x", true, 4);
        try must(c.setrlimit(.NOFILE, &limit));
        try helpers.expectResult(if (fails) error.UnsupportedFileType else null, result);
        try testing.expect(!helpers.diagnostics.left_behind);
        if (fails) continue;
        try testing.expectEqual(5 * depth + 1, last.total);
        try testing.expectEqual(5 * depth + 1, last.cloned);
        try testing.expectEqual(5 * depth + "bottom".len, last.cloned_size);
        defer _ = c.fchdir(top);
        try must(c.chdir("s/x.clonetree"));
        for (0..depth) |_| {
            try expectHolds("a/f", "12");
            try expectHolds("z/f", "345");
            try expectMissing("x.clonetree");
            try must(c.chdir(&name));
        }
        try expectHolds("f", "bottom");
    }
    try helpers.expectList("x,", false, "s");
}

/// Set on directories, it is only copied by cloning them in one call.
const mark = "user.clonetree-test";

fn setMark(path: [:0]const u8) !void {
    if (macos) try must(setxattr(path, mark, "1", 1, 0, 0));
}

fn expectWhole(want: bool, path: [:0]const u8) !void {
    errdefer std.debug.print("{s} should {s}be\n", .{ path, if (want) "" else "not " });
    try testing.expect(exists(path));
    try testing.expectEqual(want, getxattr(path, mark, null, 0, 0, 0) == 1);
}

test "macOS clones whole directories if it can" {
    if (!macos) return error.SkipZigTest;
    try inSandbox(testWhole);
}

fn testWhole() !void {
    const nodump = 1; // UF_NODUMP
    const dirs = [_][:0]const u8{
        "p/plain",      "p/plain/a",    "p/plain/a/b",
        "p/snapshot",   "p/snapshot/a", "p/snapshot/a/b",
        "p/snapshot/c", "p/flag",       "p/flag/a",
        "p/dirflag",    "p/dirflag/a",  "p/set-id",
        "p/set-id/a",   "p/set-id/b",   "p/dir-set-id",
        "p/linkflag",   "p/linkflag/a", "p/dir-set-id/a",
        "p/read-only",
    };
    try mkdir("p");
    for (dirs) |path| {
        var buf: [100]u8 = undefined;
        try mkdir(path);
        try setMark(path);
        try put(try format(&buf, "{s}/f", .{path}), path);
    }
    try mkdir("p/snapshot/a/b/x.clonetree");
    try must(lchflags("p/flag/f", nodump));
    try must(lchflags("p/dirflag", nodump));
    try must(c.chmod("p/set-id/a/f", 0o4755));
    // Not set-group-ID, which macOS ignores if this user is not in its group.
    try must(c.chmod("p/dir-set-id", 0o4755));
    try testing.expectEqual(0o4755, try mode("p/dir-set-id"));
    try must(c.symlink("f", "p/linkflag/link"));
    try must(lchflags("p/linkflag/link", nodump));
    // None of these matter.
    try must(c.symlink("f", "p/plain/a/link"));
    try must(c.link("p/plain/f", "p/plain/a/hard-link"));
    try put("p/plain/a/file.clonetree", "file");
    try must(c.chmod("p/plain/a/b/f", 0o1400));
    try must(c.chmod("p/plain/a/b", 0o1555));
    try must(c.chmod("p/read-only", 0o555));
    for (dirs, 0..) |path, i| try setTime(path, 1400000000 + @as(i64, @intCast(i)));

    try expectNew(null, "p", "s", "x", 4);
    try testing.expect(last.whole);
    try expectClone("p", "s/x.clonetree");
    for (dirs) |path| {
        const apart = for ([_][]const u8{
            "p/snapshot", "p/snapshot/a", "p/snapshot/a/b", "p/flag",     "p/dirflag",
            "p/set-id",   "p/set-id/a",   "p/dir-set-id",   "p/linkflag",
        }) |p| {
            if (std.mem.eql(u8, p, path)) break true;
        } else false;
        var buf: [100]u8 = undefined;
        try expectWhole(!apart, try format(&buf, "s/x.clonetree{s}", .{path[1..]}));
    }
}

test "macOS does not clone large directories whole" {
    if (!macos) return error.SkipZigTest;
    try inSandbox(testLarge);
}

fn testLarge() !void {
    // Cloning directories makes many quickly. Each a has 1024 entries, and b
    // has 64 of those, and their directories.
    try mkdir("a");
    var buf: [100]u8 = undefined;
    for (0..1024) |i| try put(try format(&buf, "a/{d}", .{i}), "");
    try setMark("a");
    try mkdir("p");
    for ([_][:0]const u8{ "p/fits", "p/large" }) |path| {
        try mkdir(path);
        try setMark(path);
        for (0..63) |i| try clonefile.clone("a", try format(&buf, "{s}/{d}", .{ path, i }));
    }
    // 65,536 entries, and one more.
    const left = (64 << 10) - 63 * 1025;
    for ([_][]const u8{ "p/fits", "p/large" }, [_]usize{ left, left + 1 }) |path, count| {
        try mkdir(try format(&buf, "{s}/rest", .{path}));
        for (0..count - 1) |i| try put(try format(&buf, "{s}/rest/{d}", .{ path, i }), "");
    }
    try expectNew(null, "p", "s", "x", 1);
    try testing.expectEqual(2 + 2 * (64 << 10) + 1, last.total);
    try testing.expectEqual(last.total.?, last.cloned);
    try expectWhole(true, "s/x.clonetree/fits");
    try expectWhole(true, "s/x.clonetree/fits/62");
    try expectWhole(false, "s/x.clonetree/large");
    for (0..63) |i| try expectWhole(true, try format(&buf, "s/x.clonetree/large/{d}", .{i}));
}

test "macOS clones no directories whole if too many cannot be" {
    if (!macos) return error.SkipZigTest;
    try inSandbox(testTooMany);
}

fn testTooMany() !void {
    try mkdir("p");
    try mkdir("p/plain");
    try setMark("p/plain");
    var buf: [100]u8 = undefined;
    // p is one of them too.
    for (0..4095) |i| {
        try mkdir(try format(&buf, "p/{d}", .{i}));
        try mkdir(try format(&buf, "p/{d}/x.clonetree", .{i}));
    }
    for ([_]bool{ true, false }) |whole| {
        if (!whole) {
            try mkdir("p/another");
            try mkdir("p/another/x.clonetree");
        }
        try expectNew(null, "p", "s", "x", 4);
        try expectClone("p", "s/x.clonetree");
        try expectWhole(whole, "s/x.clonetree/plain");
        try helpers.expectDelete(null, "s", "x", 4);
    }
}

test "new shows which directory is being cloned whole" {
    if (!macos) return error.SkipZigTest;
    try inSandbox(testCurrent);
}

/// What the threads that watch the progress have seen.
const Watcher = struct {
    var mismatch: std.atomic.Value(bool) = .init(false);
    var checking: std.atomic.Value(bool) = .init(false);
    var partway: std.atomic.Value(bool) = .init(false);

    fn watch(n: *Creator) void {
        while (Running.working()) {
            // The phase and the name always match.
            var buf: [Creator.max_current]u8 = undefined;
            const progress = n.progress(&buf);
            const name = progress.current;
            const large = std.mem.eql(u8, name, "large");
            const valid = large or std.mem.startsWith(u8, name, "small-");
            const matches = switch (progress.phase) {
                .checking => valid,
                .cloning => valid or name.len == 0,
                else => name.len == 0,
            };
            if (!matches) mismatch.store(true, .monotonic);
            if (progress.phase != .checking) continue;
            checking.store(true, .monotonic);
            if (large and progress.cloned > 1) partway.store(true, .monotonic);
        }
    }
};

fn testCurrent() !void {
    try mkdir("p");
    try mkdir("p/large");
    var buf: [100]u8 = undefined;
    for (0..8000) |i| try put(try format(&buf, "p/large/{d}", .{i}), "");
    // Each changes the phase and the name several times.
    for (0..500) |i| try mkdir(try format(&buf, "p/small-{d}", .{i}));
    var running: Running = undefined;
    try running.start("p", "s", "x", false, 1);
    var result: Error!void = undefined;
    {
        defer result = running.wait();
        // With several at once, one is likely to see any that do not match.
        var watchers: [4]std.Thread = undefined;
        var count: usize = 0;
        defer for (watchers[0..count]) |thread| thread.join();
        while (count < watchers.len) : (count += 1)
            watchers[count] = try .spawn(.{}, Watcher.watch, .{op});
    }
    try helpers.expectResult(null, result);
    try testing.expect(!Watcher.mismatch.load(.monotonic));
    try testing.expect(Watcher.checking.load(.monotonic));
    try testing.expect(Watcher.partway.load(.monotonic));
    try testing.expectEqual(.cloning, last.phase);
    try testing.expectEqualStrings("", last.current);
}

const Changer = struct {
    var stop: std.atomic.Value(bool) = .init(false);

    /// Keeps replacing directories by links to one with a secret file.
    fn replace() void {
        var buf: [100]u8 = undefined;
        var aside: [100]u8 = undefined;
        while (!stop.load(.monotonic)) for (0..40) |i| {
            const path = format(&buf, "p/d{d}/sub", .{i}) catch unreachable;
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

test "new while directories are replaced by symlinks" {
    try inSandbox(testReplaced);
}

fn expectNoSecret(dir: Dir) !void {
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        try testing.expect(!std.mem.eql(u8, entry.name, "secret"));
        if (entry.kind != .directory) continue;
        var child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
        defer child.close(io);
        try expectNoSecret(child);
    }
}

fn testReplaced() !void {
    var buf: [100]u8 = undefined;
    try mkdir("outside");
    try mkdir("outside/e");
    try put("outside/secret", "secret");
    try put("outside/e/secret", "secret");
    try mkdir("aside");
    try mkdir("p");
    for (0..40) |i| {
        for ([_][]const u8{ "", "/sub", "/sub/e", "/sub/e/x" }) |end|
            try mkdir(try format(&buf, "p/d{d}{s}", .{ i, end }));
        try put(try format(&buf, "p/d{d}/sub/e/x/file", .{i}), "");
        // On macOS, half are not cloned in one call.
        if (i % 2 == 0) try mkdir(try format(&buf, "p/d{d}/sub/e/x/y.clonetree", .{i}));
    }
    Changer.stop.store(false, .monotonic);
    const thread: std.Thread = try .spawn(.{}, Changer.replace, .{});
    defer {
        Changer.stop.store(true, .monotonic);
        thread.join();
    }
    for (0..60) |_| {
        run("p", "s", "x", false, 2) catch {
            // It is never part of a snapshot.
            try testing.expect(!helpers.diagnostics.left_behind);
            try testing.expectEqual(0, try sandbox.countEntries("s"));
            continue;
        };
        {
            var snapshot = try Dir.cwd().openDir(io, "s/x.clonetree", .{ .iterate = true });
            defer snapshot.close(io);
            try expectNoSecret(snapshot);
        }
        try helpers.expectDelete(null, "s", "x", 4);
    }
    try expectHolds("outside/secret", "secret");
    try expectHolds("outside/e/secret", "secret");
}

test "new leaves out snapshots that are added meanwhile" {
    try inSandbox(testLate);
}

fn testLate() !void {
    var buf: [100]u8 = undefined;
    const dirs = 60;
    var found: usize = 0;
    for (0..20) |_| {
        try mkdir("p");
        for (0..400) |i| try put(try format(&buf, "p/file-{d}", .{i}), "");
        for (0..dirs) |i| {
            for ([_][]const u8{ "", "/sub" }) |end| {
                const path = try format(&buf, "p/{d}{s}", .{ i, end });
                try mkdir(path);
                try setMark(path);
            }
        }
        var running: Running = undefined;
        try running.start("p", "s", "x", true, 1);
        var joined = false;
        defer if (!joined) {
            _ = running.wait() catch {};
        };
        while (Running.working() and getProgress(op).total == null) {}
        // It has made its plan. Read-only directories have to be changed to
        // remove anything from them.
        for (0..dirs) |i| {
            for ([_][]const u8{ "/sub/x.clonetree", "/sub/x.clonetree/a", "/sub/y.clonetree" }) |end|
                _ = c.mkdir(try format(&buf, "p/{d}{s}", .{ i, end }), 0o755);
            _ = c.mkdir(try format(&buf, "p/{d}/sub/marker", .{i}), 0o755);
            try setTime(try format(&buf, "p/{d}/sub", .{i}), 1300000000);
            try must(c.chmod(try format(&buf, "p/{d}/sub", .{i}), 0o555));
        }
        joined = true;
        try helpers.expectResult(null, running.wait());
        for (0..dirs) |i| {
            for ([_][]const u8{ "x", "y" }) |id|
                try expectMissing(try format(&buf, "s/x.clonetree/{d}/sub/{s}.clonetree", .{ i, id }));
            // This was added after those.
            if (!exists(try format(&buf, "s/x.clonetree/{d}/sub/marker", .{i}))) continue;
            const sub = try format(&buf, "s/x.clonetree/{d}/sub", .{i});
            if (try mode(sub) != 0o555) continue; // It was before the last changes.
            found += 1;
            try testing.expectEqual(1300000000, @divFloor((try info(sub)).mtime.nanoseconds, std.time.ns_per_s));
        }
        try helpers.expectDelete(null, "s", "x", 4);
        for (0..dirs) |i| try must(c.chmod(try format(&buf, "p/{d}/sub", .{i}), 0o755));
        try Dir.cwd().deleteTree(io, "p");
        if (found >= 5) return;
    }
    return error.NeverAddedInTime;
}

test "workers can run one at a time" {
    try inSandbox(testOneAtATime);
}

fn testOneAtATime() !void {
    try fill("p", 2, 1);
    for ([_]bool{ false, true }) |fails| {
        if (fails) try must(sandbox.mkfifo("p/dir-1/fifo", 0o644));
        try helpers.expectResult(if (fails) error.UnsupportedFileType else null, run("p", "s", "x", true, 1));
        try testing.expect(!helpers.diagnostics.left_behind);
        try testing.expectEqual(!fails, exists("s/x.clonetree"));
        if (fails) continue;
        try expectClone("p", "s/x.clonetree");
        try helpers.expectDelete(null, "s", "x", 1);
    }
}

test "files and directories replaced by symlinks are not followed" {
    try inSandbox(testNotFollowed);
}

fn testNotFollowed() !void {
    try mkdir("outside");
    try mkdir("outside/sub");
    try put("outside/secret", "secret");
    try mkdir("src");
    try mkdir("dst");
    try must(c.symlink("../outside/secret", "src/file"));
    const src = try sys.os.openDir(sys.os.cwd, "src");
    defer sys.os.close(src);
    const dst = try sys.os.openDir(sys.os.cwd, "dst");
    defer sys.os.close(dst);

    // It was a regular file when the directory was read. macOS clones the link
    // itself, and Linux fails.
    const result = sys.os.cloneFile(src, dst, .{ .name = "file", .type = .regular });
    if (macos) {
        _ = try result;
        try testing.expectEqual(.sym_link, (try info("dst/file")).kind);
    } else {
        try testing.expectError(error.UnsupportedFileType, result);
        try expectMissing("dst/file");
    }

    if (!macos) return;
    try must(c.symlink("../outside", "src/link"));
    try mkdir("src/real");
    const Attributes = sys.os.Attributes;
    try testing.expectEqual(try mode("src/real"), (try Attributes.ofBeneath(src, "real")).mode);
    try testing.expectError(error.NotDir, Attributes.ofBeneath(src, "link"));
    try testing.expectError(error.SymLinkLoop, Attributes.ofBeneath(src, "link/sub"));
}

test "new fails if special files are added meanwhile" {
    try inSandbox(testLateSpecial);
}

fn testLateSpecial() !void {
    var buf: [100]u8 = undefined;
    const dirs = 60;
    var found: usize = 0;
    for (0..20) |_| {
        try mkdir("p");
        for (0..400) |i| try put(try format(&buf, "p/file-{d}", .{i}), "");
        for (0..dirs) |i| {
            for ([_][]const u8{ "", "/sub", "/sub/a" }) |end| try mkdir(try format(&buf, "p/{d}{s}", .{ i, end }));
        }
        var running: Running = undefined;
        try running.start("p", "s", "x", true, 2);
        var result: Error!void = undefined;
        {
            defer result = running.wait();
            while (Running.working() and getProgress(op).total == null) {}
            for (0..dirs) |i| try must(sandbox.mkfifo(try format(&buf, "p/{d}/sub/a/fifo", .{i}), 0o644));
        }
        try testing.expect(!helpers.diagnostics.left_behind);
        if (result) |_| {
            try helpers.expectDelete(null, "s", "x", 4);
        } else |err| {
            try testing.expectEqual(error.UnsupportedFileType, err);
            // macOS finds it in the clone of the whole directory.
            const matches = for (0..dirs) |i| {
                const path = try format(&buf, "{s}/{d}/sub/a/fifo", .{ if (macos) "s/x.clonetree" else "p", i });
                if (std.mem.eql(u8, path, helpers.failedPath())) break true;
            } else false;
            errdefer std.debug.print("path {s}\n", .{helpers.failedPath()});
            try testing.expect(matches);
            found += 1;
        }
        try testing.expectEqual(0, try sandbox.countEntries("s"));
        try Dir.cwd().deleteTree(io, "p");
        if (found >= 3) return;
    }
    return error.NeverAddedInTime;
}
