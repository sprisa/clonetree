//! What the libraries' tests share.

const std = @import("std");
const c = std.c;
const testing = std.testing;
const io = testing.io;
const Dir = std.Io.Dir;

pub extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;

pub fn exists(path: []const u8) bool {
    _ = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

pub fn expectMissing(path: []const u8) !void {
    if (!exists(path)) return;
    std.debug.print("{s} exists\n", .{path});
    return error.Exists;
}

pub fn info(path: []const u8) !std.Io.File.Stat {
    return Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
}

pub fn mode(path: []const u8) !u32 {
    return (try info(path)).permissions.toMode() & 0o7777;
}

pub fn put(path: []const u8, data: []const u8) !void {
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

pub fn expectHolds(path: []const u8, want: []const u8) !void {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(want, try Dir.cwd().readFile(io, path, &buf));
}

/// For system calls that set up a test.
pub fn must(result: c_int) !void {
    if (result >= 0) return;
    std.debug.print("setup failed: errno {d}\n", .{c._errno().*});
    return error.SetupFailed;
}

pub fn mkdir(path: [:0]const u8) !void {
    try must(c.mkdir(path, 0o755));
}

pub fn format(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}

pub fn countEntries(path: []const u8) !usize {
    var dir = try Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    var n: usize = 0;
    while (try entries.next(io)) |_| n += 1;
    return n;
}

fn openFiles() usize {
    var n: usize = 0;
    var fd: c_int = 0;
    while (fd < 1024) : (fd += 1) n += @intFromBool(c.fcntl(fd, c.F.GETFD) != -1);
    return n;
}

/// Tests make directories that cannot be changed, so cannot be deleted.
fn makeWritable(parent: Dir, name: [:0]const u8) void {
    _ = c.fchmodat(parent.handle, name, 0o700, 0);
    var dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch return) |entry| {
        if (entry.kind != .directory) continue;
        var buf: [256]u8 = undefined;
        makeWritable(dir, format(&buf, "{s}", .{entry.name}) catch return);
    }
}

/// Runs body in an empty directory, then checks that it left no files open.
pub fn inSandbox(body: *const fn () anyerror!void) !void {
    const start = c.open(".", .{ .DIRECTORY = true, .CLOEXEC = true });
    try must(start);
    defer _ = c.close(start);
    var tmp = testing.tmpDir(.{});
    defer {
        _ = c.fchdir(start);
        makeWritable(tmp.dir, ".");
        tmp.cleanup();
    }
    try must(c.fchdir(tmp.dir.handle));
    const before = openFiles();
    try body();
    try testing.expectEqual(before, openFiles());
}
