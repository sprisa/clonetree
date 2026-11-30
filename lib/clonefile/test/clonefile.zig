//! Tests of libclonefile.
//!
//! They work in .zig-cache/tmp in the current directory, which has to be on a
//! filesystem that can clone. CLONEFILE_TEST_OTHER can name a directory on
//! another filesystem, which cannot.

const std = @import("std");
const builtin = @import("builtin");
const clonefile = @import("clonefile");
const c = std.c;
const testing = std.testing;
const io = testing.io;
const Dir = std.Io.Dir;
const Error = clonefile.Error;

const sys = @import("sys");
const sandbox = @import("sandbox");
const exists = sandbox.exists;
const expectMissing = sandbox.expectMissing;
const info = sandbox.info;
const mode = sandbox.mode;
const put = sandbox.put;
const expectHolds = sandbox.expectHolds;
const must = sandbox.must;
const mkdir = sandbox.mkdir;
const format = sandbox.format;
const countEntries = sandbox.countEntries;
const inSandbox = sandbox.inSandbox;

const macos = builtin.os.tag == .macos;

/// want is null if it is not to fail.
fn expectClone(want: ?Error, src: []const u8, dst: []const u8) !void {
    errdefer std.debug.print("clone {s} to {s}\n", .{ src, dst });
    const result = clonefile.clone(src, dst);
    if (want) |err| try testing.expectError(err, result) else try result;
}

/// Like expectClone, for a clone that fails and so must not have created dst.
fn expectFailure(want: Error, src: []const u8, dst: []const u8) !void {
    try expectClone(want, src, dst);
    if (want != error.PathAlreadyExists) try expectMissing(dst);
}

fn expectSameTime(a: []const u8, b: []const u8) !void {
    try testing.expectEqual((try info(a)).mtime.nanoseconds, (try info(b)).mtime.nanoseconds);
}

fn age(path: [:0]const u8, seconds: isize) !void {
    const times = [2]c.timespec{ .{ .sec = seconds, .nsec = 0 }, .{ .sec = seconds, .nsec = 123456789 } };
    try must(c.utimensat(c.AT.FDCWD, path, &times, c.AT.SYMLINK_NOFOLLOW));
}

test "file" {
    try inSandbox(testFile);
}

fn testFile() !void {
    try put("a", "hello");
    try must(c.chmod("a", 0o640));
    try age("a", 1000000000);
    try expectClone(null, "a", "b");
    try expectHolds("b", "hello");
    try testing.expectEqual(0o640, try mode("b"));
    try expectSameTime("a", "b");
    try testing.expect((try info("a")).inode != (try info("b")).inode);
    // Changes stay apart, both ways.
    try put("b", "changed");
    try expectHolds("a", "hello");
    try put("a", "other");
    try expectHolds("b", "changed");

    try put("empty", "");
    try expectClone(null, "empty", "empty2");
    try testing.expectEqual(0, (try info("empty2")).size);

    try must(c.chmod("a", 0o400));
    try expectClone(null, "a", "readonly");
    try testing.expectEqual(0o400, try mode("readonly"));

    const umask = c.umask(0o077);
    defer _ = c.umask(umask);
    try must(c.chmod("a", 0o666));
    try expectClone(null, "a", "masked");
    try testing.expectEqual(0o666, try mode("masked"));

    // APFS only takes names that are UTF-8.
    try expectClone(if (macos) error.BadPathName else null, "a", "\xff\xfe-not-utf8");
}

test "shares data" {
    try inSandbox(testSharesData);
}

fn testSharesData() !void {
    const data = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(data);
    var random: std.Random.DefaultPrng = .init(1);
    random.random().bytes(data);
    try mkdir("src");
    try put("src/big", data);
    try put("copy", data);
    c.sync();
    try expectClone(null, "src/big", "big");
    try expectClone(null, "src", "dst");
    c.sync();
    // What each uses that nothing else does. Free space would include what
    // other programs do.
    for ([_][:0]const u8{ "src/big", "big", "dst/big" }) |path| {
        try testing.expectEqual(data.len, (try info(path)).size);
        try testing.expect(sys.os.privateSize(sys.os.cwd, path).? < 1 << 20);
    }
    try testing.expect(sys.os.privateSize(sys.os.cwd, "copy").? >= data.len);
}

test "only clones files and directories" {
    try inSandbox(testTypes);
}

fn testTypes() !void {
    try put("a", "hello");
    try mkdir("d");
    try put("d/inner", "inner");
    try must(c.symlink("a", "link"));
    try must(c.symlink("d", "dirlink"));
    try must(c.symlink("missing", "dangling"));
    try must(sandbox.mkfifo("fifo", 0o644));
    const socket = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    try must(socket);
    defer _ = c.close(socket);
    var address: c.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(address.path[0..6], "socket");
    try must(c.bind(socket, @ptrCast(&address), @sizeOf(c.sockaddr.un)));

    for ([_][]const u8{ "link", "dirlink", "dangling", "fifo", "socket", "/dev/null" }) |src| {
        try expectFailure(error.UnsupportedFileType, src, "b");
    }
    // Links are followed elsewhere in a path, as a slash after one makes it.
    try expectClone(null, "dirlink/inner", "through");
    try expectHolds("through", "inner");
    try expectClone(null, "dirlink/", "followed");
    try testing.expectEqual(.directory, (try info("followed")).kind);
    try expectHolds("followed/inner", "inner");
}

test "failures" {
    try inSandbox(testFailures);
}

fn testFailures() !void {
    try put("a", "hello");
    try put("taken", "keep");
    try makeTree();
    try mkdir("empty");
    try must(c.symlink("missing", "dangling"));
    for ([_][]const u8{ "a", "src" }) |src| {
        for ([_][]const u8{ "a", "src", "taken", "empty", "dangling" }) |dst| {
            try expectFailure(error.PathAlreadyExists, src, dst);
        }
        try expectFailure(error.FileNotFound, src, "missing/b");
        try expectFailure(error.NotDir, src, "taken/b");
    }
    try expectMissing("missing");
    try expectHolds("a", "hello");
    try expectHolds("taken", "keep");
    try testing.expectEqual(0, try countEntries("empty"));
    try expectFailure(error.FileNotFound, "missing", "b");
    try expectFailure(error.NotDir, "a/", "b");
    try expectFailure(error.NotDir, "a/b", "b");

    try expectFailure(error.FileNotFound, "", "b");
    try expectClone(error.FileNotFound, "a", "");
    try expectClone(error.BadPathName, "a\x00x", "b");
    try expectClone(error.BadPathName, "a", "b\x00x");
    try expectMissing("b");
    const long: [3 * clonefile.max_path]u8 = @splat('x');
    for (clonefile.max_path - 2..clonefile.max_path + 2) |n| try expectClone(error.NameTooLong, "a", long[0..n]);
    try expectClone(error.NameTooLong, &long, "b");
    try expectMissing("b");
}

test "permission failures" {
    if (c.geteuid() == 0) return error.SkipZigTest; // Root can do anything.
    try inSandbox(testPermissionFailures);
}

fn testPermissionFailures() !void {
    try put("a", "hello");
    try mkdir("d");
    try must(c.chmod("a", 0));
    try expectFailure(error.AccessDenied, "a", "b");
    try must(c.chmod("a", 0o644));
    try must(c.chmod("d", 0o555));
    try expectFailure(error.AccessDenied, "a", "d/b");
    try must(c.chmod("d", 0));
    try expectFailure(error.AccessDenied, "d", "b");
}

fn makeTree() !void {
    for ([_][:0]const u8{ "src", "src/sub", "src/sub/readonly", "src/empty" }) |path| try mkdir(path);
    try put("src/a", "a");
    try put("src/.hidden", "hidden");
    try put("src/sub/b", "b");
    try put("src/sub/readonly/c", "c");
    try put("src/sub/héllo wörld", "unicode");
    try must(c.symlink("../a", "src/sub/link"));
    try must(c.symlink("/nowhere/at/all", "src/dangling"));
    try must(c.symlink("sub", "src/dirlink"));
    try must(c.link("src/a", "src/hardlink"));
    try must(c.chmod("src/a", 0o751));
    try must(c.chmod("src/sub", 0o750));
    try must(c.chmod("src/empty", 0o1777));
    try must(c.chmod("src/sub/readonly/c", 0o444));
    try must(c.chmod("src/sub/readonly", 0o555));
    for ([_][:0]const u8{ "src/a", "src/sub/b", "src/sub/readonly", "src/sub", "src/empty", "src" }, 1..) |path, i| {
        try age(path, 1000000000 + @as(isize, @intCast(i)));
    }
}

test "directory" {
    try inSandbox(testDirectory);
}

fn testDirectory() !void {
    try makeTree();
    try expectClone(null, "src", "dst");
    for ([_][]const u8{
        "",          "/a",            "/.hidden",        "/sub", "/sub/b",
        "/empty",    "/sub/readonly", "/sub/readonly/c",
        "/sub/héllo wörld",
        "/hardlink",
    }) |entry| {
        errdefer std.debug.print("at {s}\n", .{entry});
        var a_buf: [256]u8 = undefined;
        var b_buf: [256]u8 = undefined;
        const a = try format(&a_buf, "src{s}", .{entry});
        const b = try format(&b_buf, "dst{s}", .{entry});
        try testing.expectEqual((try info(a)).kind, (try info(b)).kind);
        try testing.expectEqual(try mode(a), try mode(b));
        try testing.expect((try info(a)).inode != (try info(b)).inode);
        if (!macos or (try info(a)).kind != .directory) try expectSameTime(a, b);
    }
    try expectHolds("dst/a", "a");
    try expectHolds("dst/.hidden", "hidden");
    try expectHolds("dst/sub/readonly/c", "c");
    for ([_][2][]const u8{
        .{ "dst/sub/link", "../a" },
        .{ "dst/dangling", "/nowhere/at/all" },
        .{ "dst/dirlink", "sub" },
    }) |link| {
        var buf: [256]u8 = undefined;
        try testing.expectEqualStrings(link[1], buf[0..try Dir.cwd().readLink(io, link[0], &buf)]);
    }
    try testing.expectEqual(7, try countEntries("dst"));
    try testing.expectEqual(4, try countEntries("dst/sub"));
    // Hard links become separate files.
    try testing.expectEqual(1, (try info("dst/a")).nlink);
    try put("dst/a", "changed");
    try expectHolds("src/a", "a");
    try expectHolds("dst/hardlink", "a");

    try expectClone(null, "src/", "slash///");
    try expectHolds("slash/sub/b", "b");
    try mkdir("nothing");
    try expectClone(null, "nothing", "nothing2");
    try testing.expectEqual(0, try countEntries("nothing2"));
    var cwd_buf: [clonefile.max_path]u8 = undefined;
    if (c.getcwd(&cwd_buf, cwd_buf.len) == null) return error.SetupFailed;
    var to_buf: [clonefile.max_path]u8 = undefined;
    const absolute = try format(&to_buf, "{s}/absolute", .{std.mem.sliceTo(&cwd_buf, 0)});
    try expectClone(null, "./src/sub/..", absolute);
    try expectHolds("absolute/sub/b", "b");
    try must(c.chdir("src/sub"));
    try expectClone(null, ".", "../../from-dot");
    try must(c.chdir("../.."));
    try expectHolds("from-dot/b", "b");
}

test "set-ID" {
    try inSandbox(testSetId);
}

fn testSetId() !void {
    try mkdir("src");
    try put("src/f", "x");
    // Set-group-ID needs a group the user is in, and /tmp's on macOS is not.
    if (c.chmod("src/f", 0o6755) != 0 or try mode("src/f") != 0o6755) try must(c.chmod("src/f", 0o4755));
    try testing.expect(try mode("src/f") & 0o4000 != 0);
    try expectClone(null, "src/f", "f");
    try testing.expectEqual(0o755, try mode("f"));
    try expectClone(null, "src", "dst");
    try testing.expectEqual(0o755, try mode("dst/f"));
}

test "inside itself" {
    try inSandbox(testInsideItself);
}

fn testInsideItself() !void {
    try makeTree();
    for ([_][]const u8{
        "src/copy", "src/sub/copy", "src/empty/copy", "src/../src/sub/copy", "src/dirlink/copy",
    }) |dst| {
        try expectClone(error.DestinationInsideSource, "src", dst);
        try expectMissing(dst);
    }
    // The same start to the name is not the same directory.
    try expectClone(null, "src", "src-copy");
    try expectHolds("src-copy/sub/b", "b");
}

test "a failed clone leaves nothing" {
    if (macos and c.geteuid() == 0) return error.SkipZigTest; // Nothing is unreadable.
    try inSandbox(testCleanup);
}

fn testCleanup() !void {
    try makeTree();
    var buf: [64]u8 = undefined;
    for (0..300) |i| {
        try mkdir(try format(&buf, "src/sub/many-{d}", .{i}));
        try put(try format(&buf, "src/sub/many-{d}/f", .{i}), "x");
        try must(c.chmod(try format(&buf, "src/sub/many-{d}", .{i}), 0o555));
    }
    if (macos) {
        try put("src/sub/secret", "x");
        try must(c.chmod("src/sub/secret", 0));
        try expectFailure(error.AccessDenied, "src", "dst");
        try must(c.unlink("src/sub/secret"));
    } else {
        try mkdir("src/zz");
        try mkdir("src/zz/zz");
        for ([_][:0]const u8{ "src/pipe", "src/sub/pipe", "src/zz/zz/pipe" }) |pipe| {
            try must(sandbox.mkfifo(pipe, 0o644));
            try expectFailure(error.UnsupportedFileType, "src", "dst");
            try must(c.unlink(pipe));
        }
    }
    try expectClone(null, "src", "dst");
    try testing.expect(exists("dst/sub/many-299/f"));
}

test "a failed clone leaves no read-only directories" {
    if (macos) return error.SkipZigTest; // It clones directories in one call.
    try inSandbox(testCleanupReadOnly);
}

/// Directories are cloned in an unknown order. Swapping what two of them hold
/// means that in one of the runs, the read-only directory is finished before
/// the failure, so cleaning up has to make it writable.
fn testCleanupReadOnly() !void {
    for ([_][2][]const u8{ .{ "x", "y" }, .{ "y", "x" } }, 0..) |names, run| {
        const full, const fails = names;
        var buf: [64]u8 = undefined;
        var src_buf: [16]u8 = undefined;
        const src = try format(&src_buf, "src{d}", .{run});
        try mkdir(src);
        try mkdir(try format(&buf, "{s}/x", .{src}));
        try mkdir(try format(&buf, "{s}/y", .{src}));
        try put(try format(&buf, "{s}/{s}/f", .{ src, full }), "x");
        try mkdir(try format(&buf, "{s}/{s}/inner", .{ src, full }));
        try put(try format(&buf, "{s}/{s}/inner/f", .{ src, full }), "x");
        try must(c.chmod(try format(&buf, "{s}/{s}/inner", .{ src, full }), 0o555));
        try must(c.chmod(try format(&buf, "{s}/{s}", .{ src, full }), 0o555));
        const pipe = try format(&buf, "{s}/{s}/pipe", .{ src, fails });
        try must(sandbox.mkfifo(pipe, 0o644));
        try expectFailure(error.UnsupportedFileType, src, "dst");
    }
}

test "wide and deep directories, with few open files" {
    try inSandbox(testWideAndDeep);
}

fn testWideAndDeep() !void {
    try mkdir("src");
    try mkdir("src/wide");
    var buf: [clonefile.max_path]u8 = undefined;
    for (0..3000) |i| {
        // Names of many lengths, over many reads of the directory.
        const padding: [200]u8 = @splat('n');
        const path = try format(&buf, "src/wide/{d}-{s}", .{ i, padding[0 .. i % 200] });
        if (i % 10 == 0) try mkdir(path) else try put(path, "x");
    }
    // A directory open for each level would be too many. macOS's own limit
    // on paths is lower.
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(testing.allocator);
    try path.appendSlice(testing.allocator, "src/deep");
    for (0..if (macos) 100 else 400) |_| {
        try mkdir(try format(&buf, "{s}", .{path.items}));
        try path.appendSlice(testing.allocator, "/d");
    }
    try put(path.items, "bottom");

    var limit: c.rlimit = undefined;
    try must(c.getrlimit(.NOFILE, &limit));
    var low = limit;
    low.cur = 24;
    try must(c.setrlimit(.NOFILE, &low));
    const result = clonefile.clone("src", "dst");
    try must(c.setrlimit(.NOFILE, &limit));
    try result;
    try testing.expectEqual(3000, try countEntries("dst/wide"));
    @memcpy(path.items[0..3], "dst");
    try expectHolds(path.items, "bottom");
}

test "a directory too deep to name" {
    if (macos) return error.SkipZigTest; // It clones directories in one call.
    try inSandbox(testTooDeep);
}

fn testTooDeep() !void {
    const name: [200:0]u8 = @splat('n');
    const start = c.open(".", .{ .DIRECTORY = true, .CLOEXEC = true });
    try must(start);
    defer _ = c.close(start);
    {
        defer _ = c.fchdir(start);
        try mkdir("src");
        try must(c.chdir("src"));
        for (0..25) |_| {
            try put("f", "x");
            try mkdir(&name);
            try must(c.chdir(&name));
        }
    }
    try expectFailure(error.NameTooLong, "src", "dst");
}

test "threads" {
    try inSandbox(testThreads);
}

const Worker = struct {
    ok: usize = 0,
    exists: usize = 0,
    other: usize = 0,

    /// Every worker wants the same names, so one can win each.
    fn run(worker: *Worker) void {
        for (0..200) |i| {
            var buf: [16]u8 = undefined;
            const dst = format(&buf, "race-{d}", .{i}) catch unreachable;
            const src = if (i % 4 == 0) "src" else "src/a";
            if (clonefile.clone(src, dst)) |_| {
                worker.ok += 1;
            } else |err| {
                if (err == error.PathAlreadyExists) worker.exists += 1 else worker.other += 1;
            }
        }
    }
};

fn testThreads() !void {
    try makeTree();
    var workers: [8]Worker = @splat(.{});
    var threads: [8]std.Thread = undefined;
    for (&threads, &workers) |*thread, *worker| thread.* = try .spawn(.{}, Worker.run, .{worker});
    var total: Worker = .{};
    for (threads, &workers) |thread, *worker| {
        thread.join();
        total.ok += worker.ok;
        total.exists += worker.exists;
        total.other += worker.other;
    }
    try testing.expectEqual(Worker{ .ok = 200, .exists = 7 * 200 }, total);
    for (0..200) |i| {
        var buf: [64]u8 = undefined;
        if (i % 4 == 0)
            try expectHolds(try format(&buf, "race-{d}/sub/readonly/c", .{i}), "c")
        else
            try expectHolds(try format(&buf, "race-{d}", .{i}), "a");
    }
}

test "other filesystems" {
    if (c.getenv("CLONEFILE_TEST_OTHER") == null) return error.SkipZigTest;
    try inSandbox(testOtherFilesystems);
}

fn testOtherFilesystems() !void {
    const other = std.mem.span(c.getenv("CLONEFILE_TEST_OTHER").?);
    var src_buf: [clonefile.max_path]u8 = undefined;
    var file_buf: [clonefile.max_path]u8 = undefined;
    var dst_buf: [clonefile.max_path]u8 = undefined;
    const src = try format(&src_buf, "{s}/clonefile-test-src", .{other});
    const file = try format(&file_buf, "{s}/f", .{src});
    const dst = try format(&dst_buf, "{s}/clonefile-test-dst", .{other});
    try makeTree();
    for ([_][]const u8{ "src", "src/a" }) |from| {
        try expectClone(error.CrossDevice, from, dst);
        try expectMissing(dst);
    }
    try mkdir(src);
    defer Dir.cwd().deleteTree(io, src) catch {};
    try put(file, "x");
    for ([_][]const u8{ src, file }) |from| {
        try expectClone(error.OperationUnsupported, from, dst);
        try expectMissing(dst);
    }
}
