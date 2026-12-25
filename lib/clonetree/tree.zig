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

/// A directory, or a file that counts for something. The snapshot's own
/// directory is first. What is in a directory is after it, all together.
const Node = struct {
    /// The index of the directory that it is in.
    parent: u32,
    /// Where its name is in names, which ends in a 0 byte.
    name: u32,
    /// The index of the first thing in it, if it is a directory.
    first: u32 = 0,
    depth: u16,
    directory: bool,
    // A directory's include everything in it, once they are added up.
    size: u64 = 0,
    missing: u64 = 0,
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

/// What walk finds. Its memory is reused for one directory after another.
pub const Tree = struct {
    gpa: Allocator,
    nodes: std.MultiArrayList(Node) = .empty,
    names: std.ArrayList(u8) = .empty,
    /// The path of the directory that is being read.
    path: std.ArrayList(u8) = .empty,
    files: os.Files = undefined,

    /// This doubles as needed. It is not large, as safe builds write to all of
    /// what they allocate, so that it would take memory even if it is not used.
    const initial_nodes = 4 << 10;

    pub fn create(gpa: Allocator) error{OutOfMemory}!*Tree {
        const tree = try gpa.create(Tree);
        errdefer gpa.destroy(tree);
        tree.* = .{ .gpa = gpa };
        errdefer tree.nodes.deinit(gpa);
        try tree.nodes.ensureTotalCapacity(gpa, initial_nodes);
        try tree.names.ensureTotalCapacity(gpa, initial_nodes * 16);
        return tree;
    }

    pub fn destroy(tree: *Tree) void {
        tree.nodes.deinit(tree.gpa);
        tree.names.deinit(tree.gpa);
        tree.path.deinit(tree.gpa);
        tree.gpa.destroy(tree);
    }

    fn add(tree: *Tree, name: []const u8, node: Node) error{OutOfMemory}!void {
        var new = node;
        new.name = std.math.cast(u32, tree.names.items.len) orelse return error.OutOfMemory;
        if (tree.nodes.len == std.math.maxInt(u32)) return error.OutOfMemory;
        try tree.names.appendSlice(tree.gpa, name);
        try tree.names.append(tree.gpa, 0);
        try tree.nodes.append(tree.gpa, new);
    }

    pub fn nameOf(tree: *const Tree, index: usize) [:0]const u8 {
        const rest = tree.names.items[tree.nodes.items(.name)[index]..];
        return rest[0..std.mem.indexOfScalar(u8, rest, 0).? :0];
    }

    /// Reads the snapshot called name in base, whose path is parent. visitor
    /// points to something whose want is what to read about files, and whose
    /// visit returns the sizes of one that is not a directory.
    pub fn walk(tree: *Tree, io: std.Io, base: os.fd_t, parent: []const u8, name: clonefile.Path, project: ?os.fd_t, visitor: anytype, failed: *FailedPath) Error!void {
        try tree.add(name, .{ .parent = 0, .name = 0, .depth = 0, .directory = true });
        var index: usize = 0;
        while (index < tree.nodes.len) : (index += 1) {
            const node = tree.nodes.get(index);
            if (!node.directory) continue;
            io.checkCancel() catch |err| return failed.fail(err, &.{ parent, name });
            const path = try tree.pathOf(index);
            const fd = sys.openBeneath(base, path) catch |err| switch (err) {
                // It was removed or replaced, so it uses no space.
                error.FileNotFound, error.NotDir, error.SymLinkLoop => if (index == 0) return failed.fail(err, &.{ parent, path }) else continue,
                else => return failed.fail(err, &.{ parent, path }),
            };
            tree.files.init(fd, @TypeOf(visitor.*).want) catch |err| return failed.fail(err, &.{ parent, path });
            defer tree.files.deinit();
            var original: Original = .{ .project = project, .path = path[name.len..] };
            defer original.deinit();
            tree.nodes.items(.first)[index] = @intCast(tree.nodes.len);
            while (tree.files.next() catch |err| return failed.fail(err, &.{ parent, path })) |file| {
                const directory = file.type == .directory;
                const sizes: Sizes = if (directory) .{} else visitor.visit(fd, file, &original) catch |err|
                    return failed.fail(err, &.{ parent, path, file.name });
                if (sizes.size == 0 and !directory) continue;
                try tree.add(file.name, .{
                    .parent = @intCast(index),
                    .name = undefined,
                    .depth = node.depth +| 1,
                    .directory = directory,
                    .size = sizes.size,
                    .missing = sizes.missing,
                });
            }
        }
    }

    /// Adds what is in directories to their sizes.
    pub fn addUp(tree: *Tree) void {
        const parents = tree.nodes.items(.parent);
        for ([_][]u64{ tree.nodes.items(.size), tree.nodes.items(.missing) }) |sizes| {
            var index = tree.nodes.len;
            while (index > 1) {
                index -= 1;
                sizes[parents[index]] +|= sizes[index];
            }
        }
    }

    /// The path of a node, which starts with the snapshot's name. It is valid
    /// until the next call.
    fn pathOf(tree: *Tree, index: usize) error{OutOfMemory}![:0]u8 {
        const parents = tree.nodes.items(.parent);
        var len = tree.nameOf(index).len;
        var i = index;
        while (i != 0) {
            i = parents[i];
            len += tree.nameOf(i).len + 1;
        }
        try tree.path.resize(tree.gpa, len + 1);
        const path = tree.path.items;
        path[len] = 0;
        var end = len;
        i = index;
        while (true) : (i = parents[i]) {
            const name = tree.nameOf(i);
            @memcpy(path[end - name.len .. end], name);
            if (i == 0) return path[0..len :0];
            end -= name.len + 1;
            path[end] = '/';
        }
    }

    /// Where a node is in the snapshot.
    pub fn pathIn(tree: *Tree, arena: Allocator, index: usize) error{OutOfMemory}![]const u8 {
        return arena.dupe(u8, (try tree.pathOf(index))[tree.nameOf(0).len + 1 ..]);
    }

    pub const Largest = struct {
        indexes: [max_entries]u32 = undefined,
        len: usize = 0,

        pub fn slice(found: *const Largest) []const u32 {
            return found.indexes[0..found.len];
        }
    };

    /// Picks the entries that best show where the space is, once it is added up.
    /// It starts with what is in the snapshot, and replaces a directory with what
    /// is in it as long as a few large things account for most of it. So a cache
    /// with thousands of small files is one entry, while the directories that it
    /// is in are not. The largest is first, and none is in another.
    pub fn largest(tree: *const Tree) Largest {
        var picked: Largest = .{};
        _ = tree.addLarge(&picked, 0, true);
        const sizes = tree.nodes.items(.size);
        var i: usize = 0;
        while (i < picked.len) {
            const index = picked.indexes[i];
            var next = picked;
            next.len -= 1;
            std.mem.copyForwards(u32, next.indexes[i..next.len], picked.indexes[i + 1 .. picked.len]);
            const node = tree.nodes.get(index);
            const added = if (node.directory and node.depth < max_depth) tree.addLarge(&next, index, false) else null;
            if (added == null or added.? < sizes[index] / 5 * 4 or added.? == 0) {
                i += 1;
                continue;
            }
            picked = next;
            i = 0;
        }
        return picked;
    }

    /// Adds what is directly in a directory, except what has under 2% of the
    /// snapshot's size, and returns their size. If there are too many, it keeps
    /// the largest, or returns null.
    fn addLarge(tree: *const Tree, picked: *Largest, directory: u32, keep_largest: bool) ?u64 {
        const parents = tree.nodes.items(.parent);
        const sizes = tree.nodes.items(.size);
        const least = @max(1, sizes[0] / 50);
        var added: u64 = 0;
        var index = tree.nodes.items(.first)[directory];
        if (index == 0) return 0;
        while (index < tree.nodes.len and parents[index] == directory) : (index += 1) {
            if (sizes[index] < least) continue;
            added += sizes[index];
            // Where it belongs among them.
            var at = picked.len;
            while (at > 0 and tree.before(index, picked.indexes[at - 1])) at -= 1;
            if (picked.len == max_entries) {
                if (!keep_largest) return null;
                if (at == max_entries) continue;
                picked.len -= 1;
            }
            std.mem.copyBackwards(u32, picked.indexes[at + 1 .. picked.len + 1], picked.indexes[at..picked.len]);
            picked.indexes[at] = index;
            picked.len += 1;
        }
        return added;
    }

    fn before(tree: *const Tree, a: usize, b: usize) bool {
        const sizes = tree.nodes.items(.size);
        if (sizes[a] != sizes[b]) return sizes[a] > sizes[b];
        return std.mem.lessThan(u8, tree.nameOf(a), tree.nameOf(b));
    }
};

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
