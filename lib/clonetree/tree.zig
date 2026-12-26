//! Walks a snapshot to find where something is in it, such as the space that it
//! uses. This reads one directory at a time. Unlike measuring every snapshot, it
//! is quick enough without workers.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const snapshots = @import("snapshots.zig");
const FailedPath = @import("FailedPath.zig");
const os = sys.os;
const Allocator = std.mem.Allocator;
const Error = sys.Error;

const max_entries = 10;
/// How many names an entry's path can have. Build tools nest directories much
/// deeper, which says little more.
const max_depth = 6;

/// What a file counts for.
pub const Sizes = struct {
    /// Entries are those with the most.
    size: u64 = 0,
    /// How much of it is in files that the project does not have.
    missing: u64 = 0,
};

/// A directory, or a file that counts for something.
pub const Node = struct {
    /// The index of the directory that it is in. The snapshot's own is 0.
    parent: usize,
    name: clonefile.Path,
    directory: bool,
    depth: usize,
    /// A directory's include everything in it.
    sizes: Sizes = .{},
};

/// Opens the project whose clonetree directory has the snapshots, given the
/// directory to find them in, and whether they are in its clonetree directory
/// instead. Returns null if it is not known where it is.
pub fn openProject(dir: clonefile.Path, nested: bool) ?os.fd_t {
    // By its path, as its clonetree directory can be a link to another place.
    var buf: [clonefile.max_path]u8 = undefined;
    const path = if (nested)
        dir
    else if (std.mem.eql(u8, std.fs.path.basename(dir), snapshots.project_dir))
        clonefile.terminate(std.fs.path.dirname(dir) orelse ".", &buf) catch return null
    else
        return null;
    return os.openDir(os.cwd, path) catch null;
}

/// Reads the snapshot called name in base, whose path is parent. Directories are
/// before what is in them. visitor points to something whose want is what to read about files, and
/// whose visit returns the sizes of one that is not a directory.
pub fn walk(gpa: Allocator, io: std.Io, base: os.fd_t, parent: []const u8, name: clonefile.Path, project: ?os.fd_t, visitor: anytype, failed: *FailedPath) Error![]Node {
    var nodes: std.ArrayList(Node) = .empty;
    try nodes.append(gpa, .{ .parent = 0, .name = name, .directory = true, .depth = 0 });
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
        files.init(fd, @TypeOf(visitor.*).want) catch |err| return failed.fail(err, &.{ parent, path });
        defer files.deinit();
        var original: Original = .{ .project = project, .path = path[name.len..] };
        defer original.deinit();
        while (files.next() catch |err| return failed.fail(err, &.{ parent, path })) |file| {
            const directory = file.type == .directory;
            const sizes: Sizes = if (directory) .{} else visitor.visit(fd, file, &original) catch |err|
                return failed.fail(err, &.{ parent, path, file.name });
            if (sizes.size == 0 and !directory) continue;
            try nodes.append(gpa, .{
                .parent = index,
                .name = try gpa.dupeSentinel(u8, file.name, 0),
                .directory = directory,
                .depth = nodes.items[index].depth + 1,
                .sizes = sizes,
            });
        }
    }
    while (index > 1) {
        index -= 1;
        const node = nodes.items[index];
        nodes.items[node.parent].sizes.size +|= node.sizes.size;
        nodes.items[node.parent].sizes.missing +|= node.sizes.missing;
    }
    return nodes.items;
}

/// The project's directory at the same path, opened once there is a file to look
/// for in it.
pub const Original = struct {
    project: ?os.fd_t,
    /// In the snapshot, starting with a slash, or empty.
    path: [:0]u8,
    state: union(enum) { unopened, missing, unknown, open: os.fd_t } = .unopened,

    fn deinit(original: *Original) void {
        if (original.state == .open) os.close(original.state.open);
    }

    /// The open directory, or null if there is none.
    pub fn open(original: *Original) ?os.fd_t {
        const project = original.project orelse return null;
        if (original.state == .unopened) {
            const path = original.path;
            const result = if (path.len > 0) sys.openBeneath(project, path[1..]) else os.openDir(project, ".");
            original.state = if (result) |fd| .{ .open = fd } else |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => .missing,
                else => .unknown,
            };
        }
        return if (original.state == .open) original.state.open else null;
    }

    /// Whether the project does not have name there. If that cannot be found
    /// out, it is false.
    pub fn lacks(original: *Original, name: clonefile.Path) bool {
        const fd = original.open() orelse return original.state == .missing;
        _ = os.typeOf(fd, name) catch |err| return err == error.FileNotFound;
        return false;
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
/// is one entry, while the directories that it is in are not. Returns up to 10 of
/// their indexes, with the largest first. None is in another.
pub fn largest(gpa: Allocator, nodes: []const Node) error{OutOfMemory}![]const usize {
    var picked = try largeIn(gpa, nodes, 0);
    std.mem.sortUnstable(usize, picked.items, nodes, before);
    picked.shrinkRetainingCapacity(@min(picked.items.len, max_entries));
    var i: usize = 0;
    while (i < picked.items.len) {
        const node = nodes[picked.items[i]];
        const inside = try largeIn(gpa, nodes, picked.items[i]);
        var size: u64 = 0;
        for (inside.items) |index| size += nodes[index].sizes.size;
        if (inside.items.len == 0 or node.depth == max_depth or size < node.sizes.size / 5 * 4 or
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

    return picked.items;
}

/// Where a node is in the snapshot.
pub fn pathIn(arena: Allocator, nodes: []const Node, index: usize) error{OutOfMemory}![]const u8 {
    return (try pathOf(arena, nodes, index))[nodes[0].name.len + 1 ..];
}

/// What is directly in a directory, except what has under 2% of the
/// snapshot's size.
fn largeIn(gpa: Allocator, nodes: []const Node, parent: usize) error{OutOfMemory}!std.ArrayList(usize) {
    var found: std.ArrayList(usize) = .empty;
    for (nodes[1..], 1..) |node, index| {
        if (node.parent == parent and node.sizes.size >= @max(1, nodes[0].sizes.size / 50)) try found.append(gpa, index);
    }
    return found;
}

fn before(nodes: []const Node, a: usize, b: usize) bool {
    if (nodes[a].sizes.size != nodes[b].sizes.size) return nodes[a].sizes.size > nodes[b].sizes.size;
    return std.mem.lessThan(u8, nodes[a].name, nodes[b].name);
}
