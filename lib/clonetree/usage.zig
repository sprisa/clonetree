//! Finds what in a snapshot uses the space that only it uses.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const snapshots = @import("snapshots.zig");
const Diagnostics = @import("clonetree.zig").Diagnostics;
const FailedPath = @import("FailedPath.zig");
const os = sys.os;
const tree = @import("tree.zig");
const Allocator = std.mem.Allocator;
const Error = sys.Error;

/// What a snapshot uses that nothing else does.
pub const SnapshotUsage = struct {
    /// What deleting it would free, roughly. It does not include the
    /// filesystem's own data.
    private_size: u64,
    /// The files and directories that use most of it, up to 10, with the largest
    /// first. None is in another, so what they do not add up to is elsewhere.
    entries: []const UsageEntry,
};

/// A file or directory in a snapshot, and what only the snapshot uses in it.
pub const UsageEntry = struct {
    /// Its path in the snapshot.
    path: []const u8,
    /// If so, its sizes include everything in it.
    directory: bool,
    private_size: u64,
    /// How much of it is in files that the project does not have at the same
    /// path. The rest is in files that differ from the project's. It is null if
    /// it is not known where the project is, as the snapshot is not in its
    /// clonetree directory.
    missing_size: ?u64,
};

/// Finds what uses the most in the snapshot with this ID, which can be in dir or
/// in its clonetree directory. It fails with OperationUnsupported if it cannot
/// find out what a file shares: the filesystem does not say or, on Linux, the
/// file cannot be opened.
pub fn usage(arena: Allocator, io: std.Io, dir: []const u8, id: []const u8, diagnostics: ?*Diagnostics) Error!SnapshotUsage {
    if (diagnostics) |d| d.* = .{};
    var failed: FailedPath = .{};
    defer failed.deinit();
    errdefer if (diagnostics) |d| {
        d.path = arena.dupe(u8, failed.bytes) catch "";
    };
    var path_buf: [clonefile.max_path]u8 = undefined;
    const path = clonefile.terminate(dir, &path_buf) catch |err| return failed.fail(err, &.{dir});
    var name_buf: snapshots.NameBuf = undefined;
    const name = snapshots.nameFor(id, &name_buf) catch |err| return failed.fail(err, &.{id});
    const found = try snapshots.find(path, name, &failed);
    defer os.close(found.parent);
    const project = tree.openProject(path, found.nested);
    defer if (project) |fd| os.close(fd);

    var temporary: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer temporary.deinit();
    const parent = try std.fs.path.join(temporary.allocator(), &.{ dir, if (found.nested) snapshots.project_dir else "" });
    // Where the filesystem does not say, files can seem to use nothing.
    if (os.privateSize(found.parent, name) == null) return failed.fail(error.OperationUnsupported, &.{ parent, name });
    const nodes = try tree.walk(temporary.allocator(), io, found.parent, parent, name, project, &Visitor{}, &failed);
    const picked = try tree.largest(temporary.allocator(), nodes);
    const entries = try arena.alloc(UsageEntry, picked.len);
    for (entries, picked) |*entry, index| {
        const node = nodes[index];
        entry.* = .{
            .path = try tree.pathIn(arena, nodes, index),
            .directory = node.directory,
            .private_size = node.sizes.size,
            .missing_size = if (project != null) node.sizes.missing else null,
        };
    }
    return .{ .private_size = nodes[0].sizes.size, .entries = entries };
}

const Visitor = struct {
    pub const want: os.Files.Want = .private_sizes;

    pub fn visit(_: *const Visitor, _: os.fd_t, file: os.Files.File, original: *tree.Original) Error!tree.Sizes {
        const private = file.private orelse return error.OperationUnsupported;
        return .{ .size = private, .missing = if (private > 0 and original.lacks(file.name)) private else 0 };
    }
};
