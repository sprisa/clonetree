//! Finds what in a snapshot uses the space that only it uses.
//!
//! This reads one directory at a time. Unlike measuring every snapshot, it is
//! quick enough without workers.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const snapshots = @import("snapshots.zig");
const Diagnostics = @import("clonetree.zig").Diagnostics;
const FailedPath = @import("FailedPath.zig");
const os = sys.os;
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

const max_entries = 10;
/// How many names an entry's path can have. Build tools nest directories much
/// deeper, which says little more.
const max_depth = 6;

/// A directory, or a file that uses something.
const Node = struct {
    /// The index of the directory that it is in. The snapshot's own is 0.
    parent: usize,
    name: clonefile.Path,
    directory: bool,
    depth: usize,
    private: u64 = 0,
    missing: u64 = 0,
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
    var temporary: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer temporary.deinit();
    // By its path, as its clonetree directory can be a link to another place.
    const project_path = if (found.nested)
        path
    else if (std.mem.eql(u8, std.fs.path.basename(path), snapshots.project_dir))
        std.fs.path.dirname(path) orelse "."
    else
        null;
    const project = if (project_path) |p| os.openDir(os.cwd, try temporary.allocator().dupeSentinel(u8, p, 0)) catch null else null;
    defer if (project) |fd| os.close(fd);

    const parent = try std.fs.path.join(temporary.allocator(), &.{ dir, if (found.nested) snapshots.project_dir else "" });
    // Where the filesystem does not say, files can seem to use nothing.
    if (os.privateSize(found.parent, name) == null) return failed.fail(error.OperationUnsupported, &.{ parent, name });
    const nodes = try walk(temporary.allocator(), io, found.parent, parent, name, project, &failed);
    return .{ .private_size = nodes[0].private, .entries = try largest(arena, temporary.allocator(), nodes, project != null) };
}

/// Reads the snapshot called name in base, whose path is parent. Directories are
/// before what is in them, and have the sizes of everything in them.
fn walk(gpa: Allocator, io: std.Io, base: os.fd_t, parent: []const u8, name: clonefile.Path, project: ?os.fd_t, failed: *FailedPath) Error![]Node {
    var nodes: std.ArrayList(Node) = .empty;
    try nodes.append(gpa, .{ .parent = 0, .name = name, .directory = true, .depth = 0 });
    nodes.items[0].private = os.privateSize(base, name) orelse 0;
    const files = try gpa.create(os.Files);
    var index: usize = 0;
    while (index < nodes.items.len) : (index += 1) {
        if (!nodes.items[index].directory) continue;
        io.checkCancel() catch |err| return failed.fail(err, &.{ parent, name });
        const path = try pathOf(gpa, nodes.items, index);
        const fd = sys.openBeneath(base, path) catch |err| switch (err) {
            // It was removed or replaced, so it uses no space.
            error.FileNotFound, error.NotDir, error.SymLinkLoop => if (index == 0) return failed.fail(err, &.{ parent, path }) else continue,
            else => return failed.fail(err, &.{ parent, path }),
        };
        files.init(fd, .private_sizes) catch |err| return failed.fail(err, &.{ parent, path });
        defer files.deinit();
        var original: Original = .{ .project = project, .path = path[name.len..] };
        defer original.deinit();
        while (files.next() catch |err| return failed.fail(err, &.{ parent, path })) |file| {
            const private = file.private orelse return failed.fail(error.OperationUnsupported, &.{ parent, path, file.name });
            const directory = file.type == .directory;
            if (private == 0 and !directory) continue;
            try nodes.append(gpa, .{
                .parent = index,
                .name = try gpa.dupeSentinel(u8, file.name, 0),
                .directory = directory,
                .depth = nodes.items[index].depth + 1,
                .private = private,
                .missing = if (!directory and original.lacks(file.name)) private else 0,
            });
        }
    }
    while (index > 1) {
        index -= 1;
        const node = nodes.items[index];
        nodes.items[node.parent].private +|= node.private;
        nodes.items[node.parent].missing +|= node.missing;
    }
    return nodes.items;
}

/// The project's directory at the same path, opened once there is a file to look
/// for in it.
const Original = struct {
    project: ?os.fd_t,
    /// In the snapshot, starting with a slash, or empty.
    path: [:0]u8,
    state: union(enum) { unopened, missing, unknown, open: os.fd_t } = .unopened,

    fn deinit(original: *Original) void {
        if (original.state == .open) os.close(original.state.open);
    }

    /// Whether the project does not have name there. If that cannot be found
    /// out, it is false.
    fn lacks(original: *Original, name: clonefile.Path) bool {
        const project = original.project orelse return false;
        if (original.state == .unopened) {
            const path = original.path;
            const result = if (path.len > 0) sys.openBeneath(project, path[1..]) else os.openDir(project, ".");
            original.state = if (result) |fd| .{ .open = fd } else |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => .missing,
                else => .unknown,
            };
        }
        switch (original.state) {
            .open => |fd| _ = os.typeOf(fd, name) catch |err| return err == error.FileNotFound,
            else => {},
        }
        return original.state == .missing;
    }
};

/// The path of a node, which starts with the snapshot's name.
fn pathOf(gpa: Allocator, nodes: []const Node, index: usize) error{OutOfMemory}![:0]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var i = index;
    while (i != 0) : (i = nodes[i].parent) try names.append(gpa, nodes[i].name);
    try names.append(gpa, nodes[0].name);
    std.mem.reverse([]const u8, names.items);
    return std.mem.joinZ(gpa, "/", names.items);
}

/// Picks the entries that best show where the space is. It starts with what is
/// in the snapshot, and replaces a directory with what is in it as long as a few
/// large things account for most of it. So a cache with thousands of small files
/// is one entry, while the directories that it is in are not.
fn largest(arena: Allocator, gpa: Allocator, nodes: []const Node, compared: bool) error{OutOfMemory}![]const UsageEntry {
    var picked = try largeIn(gpa, nodes, 0);
    std.mem.sortUnstable(usize, picked.items, nodes, before);
    picked.shrinkRetainingCapacity(@min(picked.items.len, max_entries));
    var i: usize = 0;
    while (i < picked.items.len) {
        const node = nodes[picked.items[i]];
        const inside = try largeIn(gpa, nodes, picked.items[i]);
        var size: u64 = 0;
        for (inside.items) |index| size += nodes[index].private;
        if (inside.items.len == 0 or node.depth == max_depth or size < node.private / 5 * 4 or
            picked.items.len - 1 + inside.items.len > max_entries)
        {
            i += 1;
            continue;
        }
        _ = picked.swapRemove(i);
        try picked.appendSlice(gpa, inside.items);
        std.mem.sortUnstable(usize, picked.items, nodes, before);
        i = 0;
    }

    const entries = try arena.alloc(UsageEntry, picked.items.len);
    for (entries, picked.items) |*entry, index| {
        const node = nodes[index];
        entry.* = .{
            .path = (try pathOf(arena, nodes, index))[nodes[0].name.len + 1 ..],
            .directory = node.directory,
            .private_size = node.private,
            .missing_size = if (compared) node.missing else null,
        };
    }
    return entries;
}

/// What is directly in a directory, except what uses under 2% of what the
/// snapshot does.
fn largeIn(gpa: Allocator, nodes: []const Node, parent: usize) error{OutOfMemory}!std.ArrayList(usize) {
    var found: std.ArrayList(usize) = .empty;
    for (nodes[1..], 1..) |node, index| {
        if (node.parent == parent and node.private >= @max(1, nodes[0].private / 50)) try found.append(gpa, index);
    }
    return found;
}

fn before(nodes: []const Node, a: usize, b: usize) bool {
    if (nodes[a].private != nodes[b].private) return nodes[a].private > nodes[b].private;
    return std.mem.lessThan(u8, nodes[a].name, nodes[b].name);
}
