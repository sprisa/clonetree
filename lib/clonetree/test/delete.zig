//! Tests of listing and deleting snapshots.

const std = @import("std");
const builtin = @import("builtin");
const clonefile = @import("clonefile");
const sandbox = @import("sandbox");
const clonetree = @import("../clonetree.zig");
const helpers = @import("helpers.zig");
const c = std.c;
const testing = std.testing;
const io = testing.io;
const Dir = std.Io.Dir;

const expectDelete = helpers.expectDelete;
const expectList = helpers.expectList;
const expectListError = helpers.expectListError;
const expectNotStarted = helpers.expectNotStarted;
const expectResult = helpers.expectResult;
const failedPath = helpers.failedPath;
const Remover = clonetree.Remover;

const exists = sandbox.exists;
const expectHolds = sandbox.expectHolds;
const expectMissing = sandbox.expectMissing;
const format = sandbox.format;
const inSandbox = sandbox.inSandbox;
const mkdir = sandbox.mkdir;
const mode = sandbox.mode;
const must = sandbox.must;
const put = sandbox.put;

extern "c" fn chflags(path: [*:0]const u8, flags: c_uint) c_int;

test "list" {
    defer helpers.finish();
    try inSandbox(testList);
}

fn testList() !void {
    try expectList("", false, "missing");
    try mkdir("s");
    try expectList("", false, "s");
    for ([_][:0]const u8{
        "s/b.clonetree",         "s/a.clonetree", "s/a-b.clonetree", "s/a_b.clonetree", "s/C.clonetree",
        "s/not valid.clonetree", "s/.clonetree",  "s/other",         "s/clonetree",     "s/b.clonetree/inner.clonetree",
    }) |path| try mkdir(path);
    try put("s/file.clonetree", "x");
    try must(c.symlink("a.clonetree", "s/link.clonetree"));
    // Sorted by directory name, so a-b is before a. Names that cannot be
    // created, but exist, are listed too.
    try expectList(",C,a-b,a,a_b,b,not valid,", false, "s");
    try expectList(",C,a-b,a,a_b,b,not valid,", false, "s/");
    try must(c.symlink("s", "linked"));
    try expectList(",C,a-b,a,a_b,b,not valid,", false, "linked");

    // Only reads the directory itself.
    if (c.geteuid() != 0) {
        try must(c.chmod("s/a.clonetree", 0));
        try expectList(",C,a-b,a,a_b,b,not valid,", false, "s");
    }

    try expectListError(error.NotDir, "s/file.clonetree");
    try expectListError(error.BadPathName, "a\x00b");
    const long: [clonefile.max_path]u8 = @splat('a');
    try expectListError(error.NameTooLong, &long);
}

test "list a project" {
    defer helpers.finish();
    try inSandbox(testListProject);
}

fn testListProject() !void {
    try mkdir("p");
    try mkdir("p/clonetree");
    try expectList("", false, "p");
    try mkdir("p/clonetree/one.clonetree");
    try mkdir("p/clonetree/two.clonetree");
    try expectList("one,two,", true, "p");
    try expectList("one,two,", false, "p/clonetree");
    // Its own come first.
    try mkdir("p/direct.clonetree");
    try expectList("direct,", false, "p");
    try mkdir("q");
    try put("q/clonetree", "a file");
    try expectList("", false, "q");
}

test "list many" {
    defer helpers.finish();
    try inSandbox(testListMany);
}

fn testListMany() !void {
    try mkdir("s");
    var buf: [128]u8 = undefined;
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    for (0..2000) |i| {
        try mkdir(try format(&buf, "s/snapshot-{d:0>4}.clonetree", .{i}));
        try want.print(testing.allocator, "snapshot-{d:0>4},", .{i});
    }
    try expectList(want.items, false, "s");
    // Running out of memory does not leave anything open.
    var memory: [4096]u8 = undefined;
    var small: std.heap.FixedBufferAllocator = .init(&memory);
    try testing.expectError(error.OutOfMemory, clonetree.list(small.allocator(), "s", null));
}

/// What Go's removal tests use. Returns how many entries it has.
fn makeSnapshot() !u64 {
    var buf: [128]u8 = undefined;
    var entries: u64 = 1;
    try mkdir("s/x.clonetree");
    for (0..8) |i| {
        try mkdir(try format(&buf, "s/x.clonetree/d{d}", .{i}));
        for (0..5) |j| {
            try mkdir(try format(&buf, "s/x.clonetree/d{d}/e{d}", .{ i, j }));
            try put(try format(&buf, "s/x.clonetree/d{d}/e{d}/file", .{ i, j }), "x");
        }
        entries += 11;
    }
    for ([_][:0]const u8{ "s/x.clonetree/locked", "s/x.clonetree/locked/inner", "s/x.clonetree/closed" }) |path| try mkdir(path);
    for ([_][:0]const u8{ "s/x.clonetree/locked/inner/file", "s/x.clonetree/readonly", "s/x.clonetree/closed/file" }) |path| try put(path, "x");
    try must(c.symlink("../../keep", "s/x.clonetree/link"));
    try must(c.symlink("../../../keep", "s/x.clonetree/d0/link"));
    try must(sandbox.mkfifo("s/x.clonetree/fifo", 0o644));
    try must(c.chmod("s/x.clonetree/readonly", 0o444));
    try must(c.chmod("s/x.clonetree/locked/inner", 0o555));
    try must(c.chmod("s/x.clonetree/locked", 0o555));
    // Cannot even be opened.
    try must(c.chmod("s/x.clonetree/closed", 0));
    return entries + 9;
}

test "delete" {
    defer helpers.finish();
    try inSandbox(testDelete);
}

fn testDelete() !void {
    try mkdir("keep");
    try put("keep/important", "do not delete");
    try mkdir("s");
    try mkdir("s/x-other.clonetree");
    for ([_]usize{ 1, 4, 16 }) |workers| {
        const entries = try makeSnapshot();
        try expectDelete(null, "s", "x", workers);
        try expectMissing("s/x.clonetree");
        try testing.expectEqual(entries, helpers.removed);
        try expectHolds("keep/important", "do not delete");
        try expectList("x-other,", false, "s");
    }
}

test "what cannot be deleted" {
    defer helpers.finish();
    try inSandbox(testNotDeleted);
}

fn testNotDeleted() !void {
    try mkdir("s");
    try mkdir("s/real");
    try put("s/real/f", "keep");
    try put("s/file.clonetree", "x");
    try must(c.symlink("real", "s/link.clonetree"));
    const long: [300]u8 = @splat('a');
    for ([_][]const u8{
        "",             ".",   "..", "-a", "_a", "a/b", "../x", "a.b", "a b", "a\x00b",
        "é",
        "real/../link", &long,
    }) |id| {
        try expectNotStarted(error.InvalidId, "s", id);
        try testing.expectEqualStrings(id, failedPath());
    }
    try expectNotStarted(error.FileNotFound, "s", "missing");
    try testing.expectEqualStrings("s/missing.clonetree", failedPath());
    try expectNotStarted(error.FileNotFound, "missing", "x");
    try testing.expectEqualStrings("missing/x.clonetree", failedPath());
    try expectNotStarted(error.FileNotFound, "s/", "missing");
    try testing.expectEqualStrings("s/missing.clonetree", failedPath());
    try expectNotStarted(error.NotDir, "s", "file");
    try expectNotStarted(error.NotDir, "s", "link");
    try testing.expectEqualStrings("s/link.clonetree", failedPath());
    try expectNotStarted(error.NotDir, "s/file.clonetree", "x");
    try expectNotStarted(error.BadPathName, "s\x00", "x");
    try expectHolds("s/real/f", "keep");
    try testing.expect(exists("s/link.clonetree") and exists("s/file.clonetree"));
    // The longest ID that can exist.
    var buf: [300]u8 = undefined;
    const id = long[0 .. 255 - ".clonetree".len];
    try mkdir(try format(&buf, "s/{s}.clonetree", .{id}));
    try expectDelete(null, "s", id, 1);
}

test "delete from a project" {
    defer helpers.finish();
    try inSandbox(testDeleteProject);
}

fn testDeleteProject() !void {
    for ([_][:0]const u8{ "p", "p/clonetree", "p/clonetree/a.clonetree", "p/a.clonetree" }) |path| try mkdir(path);
    // Its own come first.
    try expectDelete(null, "p", "a", 2);
    try expectMissing("p/a.clonetree");
    try testing.expect(exists("p/clonetree/a.clonetree"));
    try expectDelete(null, "p", "a", 2);
    try expectMissing("p/clonetree/a.clonetree");
    try expectNotStarted(error.FileNotFound, "p", "a");
    try testing.expectEqualStrings("p/a.clonetree", failedPath());
    try put("p/clonetree/f.clonetree", "x");
    try expectNotStarted(error.NotDir, "p", "f");
    try testing.expectEqualStrings("p/clonetree/f.clonetree", failedPath());
}

test "cancel before any work" {
    defer helpers.finish();
    try inSandbox(testCancelFirst);
}

fn testCancelFirst() !void {
    try mkdir("s");
    _ = try makeSnapshot();
    // Its own request, which is still there when it starts. Workers that
    // started anyway could have removed something before it awaited them.
    for (0..50) |_| {
        const r = try helpers.create();
        var begin: std.Io.Event = .unset;
        var future = try io.concurrent(deleteAfter, .{ r, &begin });
        try expectResult(error.Canceled, future.cancel(io));
        try testing.expectEqualStrings("s/x.clonetree", failedPath());
        try testing.expectEqual(0, r.progress());
        try testing.expect(!helpers.diagnostics.left_behind);
    }
    try testing.expectEqual(0o555, try mode("s/x.clonetree/locked"));

    // The details are optional.
    try testing.expectError(error.FileNotFound, (try helpers.create()).delete(io, "s", "missing", null));
    try (try helpers.create()).delete(io, "s", "x", null);
    try expectMissing("s/x.clonetree");
}

fn deleteAfter(r: *Remover, begin: *std.Io.Event) clonetree.Error!void {
    begin.wait(io) catch io.recancel();
    return r.delete(io, "s", "x", &helpers.diagnostics);
}

test "cancel partway, even in one directory" {
    defer helpers.finish();
    try inSandbox(testCancelPartway);
}

fn testCancelPartway() !void {
    // With 0, the workers run one at a time, in the task that is canceled.
    for ([_]usize{ 0, 1, 3 }) |limit| {
        errdefer std.debug.print("limit {d}\n", .{limit});
        var workers: helpers.Workers = undefined;
        workers.init(limit + 1);
        defer workers.deinit();
        const other = workers.io();
        try mkdir("s");
        try mkdir("s/x.clonetree");
        var buf: [128]u8 = undefined;
        const files = 20000;
        for (0..files) |i| try put(try format(&buf, "s/x.clonetree/{d}", .{i}), "");
        const r = try helpers.create();
        // All but one have nothing to do but wait, as there is one directory.
        var future = try other.concurrent(Remover.delete, .{ r, other, "s", "x", &helpers.diagnostics });
        while (r.progress() == 0) {}
        try expectResult(error.Canceled, future.cancel(other));
        const before = r.progress();
        try testing.expect(before > 0 and before < files);
        try testing.expect(helpers.diagnostics.left_behind);
        try testing.expectEqualStrings("s/x.clonetree", failedPath());
        try testing.expectEqual(files - before, try sandbox.countEntries("s/x.clonetree"));

        try expectDelete(null, "s", "x", 4);
        try testing.expectEqual(files - before + 1, helpers.removed);
        try expectMissing("s/x.clonetree");
        try Dir.cwd().deleteTree(io, "s");
    }
}

test "cancel once everything is gone" {
    defer helpers.finish();
    try inSandbox(testCancelLate);
}

fn testCancelLate() !void {
    try mkdir("s");
    for (0..300) |_| {
        try mkdir("s/x.clonetree");
        try mkdir("s/x.clonetree/d");
        const r = try helpers.create();
        var future = try io.concurrent(Remover.delete, .{ r, io, "s", "x", &helpers.diagnostics });
        while (r.progress() < 2) {}
        try expectResult(null, future.cancel(io));
        try expectMissing("s/x.clonetree");
    }
}

test "files added meanwhile" {
    defer helpers.finish();
    try inSandbox(testAdded);
}

fn testAdded() !void {
    try mkdir("s");
    try mkdir("s/x.clonetree");
    try mkdir("s/x.clonetree/big");
    var buf: [128]u8 = undefined;
    const files = 20000;
    for (0..files) |i| try put(try format(&buf, "s/x.clonetree/big/{d}", .{i}), "");
    const op = try helpers.create();
    var future = try io.concurrent(Remover.delete, .{ op, io, "s", "x", &helpers.diagnostics });
    // All of the files are in big, so once one of them has been removed, the
    // snapshot's own directory has been read. It has to be read again.
    while (op.progress() == 0) {}
    const late_file = put("s/x.clonetree/late", "x");
    const late_dir = mkdir("s/x.clonetree/late-dir");
    const inner = put("s/x.clonetree/late-dir/f", "x");
    const progress = op.progress();
    try expectResult(null, future.await(io));
    helpers.removed = op.progress();
    try late_file;
    try late_dir;
    try inner;
    // Otherwise it was too late to test anything.
    try testing.expect(progress < files);
    try testing.expectEqual(files + 5, helpers.removed);
    try expectMissing("s/x.clonetree");
}

test "a failed delete" {
    if (c.geteuid() == 0) return error.SkipZigTest; // Root can remove anything.
    defer helpers.finish();
    try inSandbox(testFailed);
}

fn testFailed() !void {
    try mkdir("s");
    const entries = try makeSnapshot();
    // Its own directory's permissions are not the library's to change.
    try must(c.chmod("s", 0o555));
    try expectDelete(error.AccessDenied, "s", "x", 4);
    try testing.expectEqualStrings("s/x.clonetree", failedPath());
    try testing.expect(helpers.diagnostics.left_behind);
    try testing.expectEqual(entries - 1, helpers.removed);
    try testing.expectEqual(0o555, try mode("s"));
    try must(c.chmod("s", 0o755));
    try expectDelete(null, "s", "x", 4);
    try testing.expectEqual(1, helpers.removed);
}

test "a file that cannot be removed" {
    // Only root can make one on Linux.
    if (builtin.os.tag == .linux and c.geteuid() != 0) return error.SkipZigTest;
    defer helpers.finish();
    try inSandbox(testImmutable);
}

fn setImmutable(path: [:0]const u8, immutable: bool) !void {
    if (builtin.os.tag == .macos) {
        const uf_immutable = 2;
        return must(chflags(path, if (immutable) uf_immutable else 0));
    }
    const set_flags = 0x40086602; // FS_IOC_SETFLAGS
    const fs_immutable: c_long = 0x10;
    const flags: c_long = if (immutable) fs_immutable else 0;
    const fd = c.open(path, .{ .CLOEXEC = true });
    try must(fd);
    defer _ = c.close(fd);
    if (std.os.linux.errno(std.os.linux.ioctl(fd, set_flags, @intFromPtr(&flags))) != .SUCCESS)
        return error.SetupFailed;
}

fn testImmutable() !void {
    try mkdir("s");
    for (0..10) |_| {
        // One directory at a time, so the other workers wait for the one
        // that fails.
        for ([_][:0]const u8{ "s/x.clonetree", "s/x.clonetree/a", "s/x.clonetree/a/b" }) |path| try mkdir(path);
        try put("s/x.clonetree/a/b/held", "x");
        try setImmutable("s/x.clonetree/a/b/held", true);
        errdefer setImmutable("s/x.clonetree/a/b/held", false) catch {};
        try put("s/x.clonetree/a/removed", "x");
        try must(c.chmod("s/x.clonetree/a", 0o575));
        try expectDelete(error.PermissionDenied, "s", "x", 4);
        try testing.expectEqualStrings("s/x.clonetree/a/b/held", failedPath());
        try testing.expectEqual(1, helpers.removed);
        try testing.expect(helpers.diagnostics.left_behind);
        // To remove the other file, its directory had to be made writable.
        // Others' permissions stay the same.
        const want: u32 = if (c.geteuid() == 0) 0o575 else 0o775;
        try testing.expectEqual(want, try mode("s/x.clonetree/a"));
        try setImmutable("s/x.clonetree/a/b/held", false);
        try expectDelete(null, "s", "x", 4);
    }
}

test "a failure stops busy workers" {
    // Only root can make one on Linux.
    if (builtin.os.tag == .linux and c.geteuid() != 0) return error.SkipZigTest;
    defer helpers.finish();
    try inSandbox(testFailureStops);
}

fn testFailureStops() !void {
    try mkdir("s");
    for (0..20) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var buf: [128]u8 = undefined;
        try mkdir("s/x.clonetree");
        for (0..8) |i| {
            try mkdir(try format(&buf, "s/x.clonetree/{d}", .{i}));
            for (0..100) |j| try put(try format(&buf, "s/x.clonetree/{d}/{d}", .{ i, j }), "");
            try setImmutable(try format(&buf, "s/x.clonetree/{d}/50", .{i}), true);
        }
        const result = expectDelete(error.PermissionDenied, "s", "x", round % 4 + 1);
        for (0..8) |i| try setImmutable(try format(&buf, "s/x.clonetree/{d}/50", .{i}), false);
        try result;
        try testing.expectEqualStrings("50", std.fs.path.basename(failedPath()));
        try testing.expect(helpers.diagnostics.left_behind);
        try expectDelete(null, "s", "x", 4);
    }
}

test "wide and deep directories, with few open files" {
    defer helpers.finish();
    try inSandbox(testWideAndDeep);
}

fn testWideAndDeep() !void {
    try mkdir("s");
    try mkdir("s/x.clonetree");
    var buf: [clonefile.max_path]u8 = undefined;
    var entries: u64 = 1;
    for (0..3000) |i| {
        const padding: [200]u8 = @splat('n');
        const path = try format(&buf, "s/x.clonetree/{d}-{s}", .{ i, padding[0 .. i % 200] });
        if (i % 3 == 0) try mkdir(path) else try put(path, "x");
        entries += 1;
    }
    // Two branches, each far deeper than a path can be. In one, nothing can
    // be changed until its permissions are.
    const name: [200:0]u8 = @splat('d');
    const depth = 60;
    const top = c.open(".", .{ .DIRECTORY = true, .CLOEXEC = true });
    try must(top);
    defer _ = c.close(top);
    for ([_][:0]const u8{ "s/x.clonetree/open", "s/x.clonetree/locked" }, 0..) |branch, locked| {
        defer _ = c.fchdir(top);
        try mkdir(branch);
        try must(c.chdir(branch));
        for (0..depth) |_| {
            try put("f", "x");
            try mkdir(&name);
            if (locked == 1) {
                const parent = c.open(".", .{ .DIRECTORY = true, .CLOEXEC = true });
                try must(parent);
                defer _ = c.close(parent);
                try must(c.chdir(&name));
                try must(c.fchmod(parent, 0o555));
            } else try must(c.chdir(&name));
        }
        entries += 1 + 2 * depth;
    }
    // Names that moving a directory up would otherwise use. Files would be
    // gone by then, unlike directories.
    for (0..40) |i| {
        try mkdir(try format(&buf, "s/x.clonetree/.moved-{d}", .{i}));
        try put(try format(&buf, "s/x.clonetree/.moved-{d}/f", .{i}), "x");
        entries += 2;
    }

    const op = try helpers.create();
    var limit: c.rlimit = undefined;
    try must(c.getrlimit(.NOFILE, &limit));
    var low = limit;
    low.cur = 32;
    try must(c.setrlimit(.NOFILE, &low));
    const result = op.delete(io, "s", "x", &helpers.diagnostics);
    try must(c.setrlimit(.NOFILE, &limit));
    try expectResult(null, result);
    helpers.removed = op.progress();
    try testing.expectEqual(entries, helpers.removed);
    try expectMissing("s/x.clonetree");
}

test "directories replaced by symlinks meanwhile" {
    defer helpers.finish();
    try inSandbox(testReplaced);
}

const Replacer = struct {
    const count = 150;
    var stop: std.atomic.Value(bool) = .init(false);

    /// Keeps replacing each directory by a link to one that must be kept.
    fn run() void {
        var buf: [128]u8 = undefined;
        var aside: [128]u8 = undefined;
        while (!stop.load(.monotonic)) for (0..count) |i| {
            const path = format(&buf, "s/x.clonetree/d{d}", .{i}) catch unreachable;
            const to = format(&aside, "aside/d{d}", .{i}) catch unreachable;
            if (c.rename(path, to) != 0) continue;
            _ = c.symlink("../../keep", path);
        };
    }
};

fn testReplaced() !void {
    var buf: [128]u8 = undefined;
    try mkdir("keep");
    for (0..10) |j| {
        try mkdir(try format(&buf, "keep/e{d}", .{j}));
        try put(try format(&buf, "keep/e{d}/important", .{j}), "do not delete");
    }
    for (0..6) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        try mkdir("s");
        try mkdir("aside");
        try mkdir("s/x.clonetree");
        for (0..Replacer.count) |i| {
            try mkdir(try format(&buf, "s/x.clonetree/d{d}", .{i}));
            for (0..10) |j| {
                try mkdir(try format(&buf, "s/x.clonetree/d{d}/e{d}", .{ i, j }));
                try put(try format(&buf, "s/x.clonetree/d{d}/e{d}/important", .{ i, j }), "");
            }
        }
        const op = try helpers.create();
        Replacer.stop.store(false, .monotonic);
        const replacer: std.Thread = try .spawn(.{}, Replacer.run, .{});
        // Whether that can work depends on the timing. What matters is that
        // nothing else is ever removed.
        op.delete(io, "s", "x", &helpers.diagnostics) catch {};
        Replacer.stop.store(true, .monotonic);
        replacer.join();
        for (0..10) |j| try expectHolds(try format(&buf, "keep/e{d}/important", .{j}), "do not delete");
        try Dir.cwd().deleteTree(io, "s");
        try Dir.cwd().deleteTree(io, "aside");
    }
}

test "deleting the same snapshot twice at once" {
    defer helpers.finish();
    try inSandbox(testTwice);
}

fn testTwice() !void {
    try mkdir("s");
    for (0..10) |_| {
        const entries = try makeSnapshot();
        var removers: [2]*Remover = undefined;
        for (&removers) |*r| r.* = try .create();
        defer for (removers) |r| r.destroy();
        var diagnostics: [2]clonetree.Diagnostics = undefined;
        var first = try io.concurrent(Remover.delete, .{ removers[0], io, "s", "x", &diagnostics[0] });
        const second = removers[1].delete(io, "s", "x", &diagnostics[1]);
        const first_result = first.await(io);
        // One can be done before the other looks for it.
        var missing: usize = 0;
        for ([_]clonetree.Error!void{ first_result, second }) |result| result catch |err| {
            try testing.expectEqual(error.FileNotFound, err);
            missing += 1;
        };
        try testing.expect(missing < 2);
        const by_first = removers[0].progress();
        helpers.removed = removers[1].progress();
        // When two threads remove the same file at once, macOS can tell both
        // that they did.
        if (builtin.os.tag == .macos)
            try testing.expect(by_first + helpers.removed >= entries)
        else
            try testing.expectEqual(entries, by_first + helpers.removed);
        try expectMissing("s/x.clonetree");
    }
}
