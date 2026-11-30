//! Snapshot IDs, and the directories that snapshots are in.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const FailedPath = @import("FailedPath.zig");
const os = sys.os;
const Allocator = std.mem.Allocator;
const Error = sys.Error;
const Path = clonefile.Path;

/// Ends the name of every snapshot's directory. The rest is its ID.
pub const suffix = ".clonetree";

/// The directory in a project that holds its snapshots.
pub const project_dir = "clonetree";

/// Longer IDs would make names too long for any filesystem.
const max_id = 255 - suffix.len;

/// A Snapshot is where a snapshot is.
pub const Snapshot = struct {
    id: []const u8,
    /// This starts with the path that a function was given.
    path: []const u8,

    /// The name of its directory.
    pub fn name(snapshot: Snapshot) []const u8 {
        return snapshot.path[snapshot.path.len - snapshot.id.len - suffix.len ..];
    }
};

/// Whether id can name a new snapshot. Letters and digits are ASCII only.
fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id) return false;
    for (id, 0..) |byte, i| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9' => {},
        '-', '_' => if (i == 0) return false,
        else => return false,
    };
    return true;
}

pub const NameBuf = [max_id + suffix.len + 1]u8;

/// The name of the directory for the snapshot with this ID.
pub fn nameFor(id: []const u8, buf: *NameBuf) error{InvalidId}!Path {
    if (!validId(id)) return error.InvalidId;
    return std.fmt.bufPrintSentinel(buf, "{s}" ++ suffix, .{id}, 0) catch unreachable;
}

/// Where a snapshot is, or will be.
pub const Found = struct {
    /// The open directory that it is in.
    parent: os.fd_t,
    /// Whether that is the project's clonetree directory, in the given one.
    nested: bool,
};

/// Finds the snapshot called name, which ends with the suffix. dir can be the
/// directory it is in, or the project.
pub fn find(dir: Path, name: Path, failed: *FailedPath) Error!Found {
    const parent = os.openDir(os.cwd, dir) catch |err| return failed.fail(err, &.{ dir, name });
    errdefer os.close(parent);
    const direct = os.typeOf(parent, name) catch |err| {
        const nested = os.openDir(parent, project_dir) catch return failed.fail(err, &.{ dir, name });
        errdefer os.close(nested);
        const t = os.typeOf(nested, name) catch return failed.fail(err, &.{ dir, name });
        if (t != .directory) return failed.fail(error.NotDir, &.{ dir, project_dir, name });
        os.close(parent);
        return .{ .parent = nested, .nested = true };
    };
    if (direct != .directory) return failed.fail(error.NotDir, &.{ dir, name });
    return .{ .parent = parent, .nested = false };
}

/// Opens the directory at path in base, to create a snapshot in. Creates it,
/// and those that it is in, if necessary.
pub fn openOrCreate(base: os.fd_t, path: Path) os.SystemError!os.fd_t {
    if (os.openDir(base, path)) |fd| return fd else |err| if (err != error.FileNotFound) return err;
    var buf: [clonefile.max_path]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    // If the last cannot be created, this is why.
    var reason: ?os.SystemError = null;
    for (1..path.len + 1) |end| {
        // Only where a name ends.
        if (path[end - 1] == '/' or end < path.len and path[end] != '/') continue;
        buf[end] = 0;
        if (os.mkdir(base, buf[0..end :0], 0o755)) |_| {
            reason = null;
        } else |err| {
            if (err == error.PathAlreadyExists) reason = null else if (reason == null) reason = err;
        }
        buf[end] = '/';
    }
    return os.openDir(base, path) catch |err| (reason orelse err);
}

pub const All = struct {
    snapshots: []const Snapshot,
    /// Whether they are in the project's clonetree directory, in the given
    /// one.
    nested: bool,
};

/// Finds the snapshots in dir or, if it has none, in its clonetree directory.
///
/// They are in order of their directories' names, which is not quite the order
/// of their IDs: a-b.clonetree is before a.clonetree. A missing directory has
/// none. Only reads those directories, and not the snapshots.
pub fn findAll(arena: Allocator, dir: Path) Error!All {
    var names: std.ArrayList([]const u8) = .empty;
    if (os.openDir(os.cwd, dir)) |fd| {
        try readNames(arena, fd, &names);
    } else |err| {
        if (err != error.FileNotFound) return err;
    }
    const nested = names.items.len == 0 and findNested(arena, dir, &names);
    std.mem.sortUnstable([]const u8, names.items, {}, lessThan);
    const snapshots = try arena.alloc(Snapshot, names.items.len);
    for (snapshots, names.items) |*snapshot, name| snapshot.* = .{
        .id = name[0 .. name.len - suffix.len],
        .path = try std.fs.path.join(arena, &.{ dir, if (nested) project_dir else "", name }),
    };
    return .{ .snapshots = snapshots, .nested = nested };
}

/// Any failure means that they are not there either.
fn findNested(arena: Allocator, dir: Path, names: *std.ArrayList([]const u8)) bool {
    const fd = openNested(dir) catch return false;
    readNames(arena, fd, names) catch names.clearRetainingCapacity();
    return names.items.len > 0;
}

/// Opens the clonetree directory in dir.
pub fn openNested(dir: Path) os.SystemError!os.fd_t {
    const parent = try os.openDir(os.cwd, dir);
    defer os.close(parent);
    return os.openDir(parent, project_dir);
}

/// Adds the names of the snapshots' directories in fd, and closes it.
fn readNames(arena: Allocator, fd: os.fd_t, names: *std.ArrayList([]const u8)) Error!void {
    var entries: os.Entries = undefined;
    try entries.init(fd);
    defer entries.deinit();
    while (try entries.next()) |entry| {
        if (entry.type == .directory and std.mem.endsWith(u8, entry.name, suffix))
            try names.append(arena, try arena.dupe(u8, entry.name));
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
