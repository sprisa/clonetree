//! Makes files in snapshots share the project's data again, where they have come
//! to be the same as the project's but use space of their own. That happens when
//! both get the same change, such as the same commit or new dependencies.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const snapshots = @import("snapshots.zig");
const tree = @import("tree.zig");
const Diagnostics = @import("clonetree.zig").Diagnostics;
const FailedPath = @import("FailedPath.zig");
const os = sys.os;
const Allocator = std.mem.Allocator;
const Error = sys.Error;

pub const Options = struct {
    /// Changes nothing, and returns what it would do.
    dry_run: bool = false,
};

/// What compacting did in a snapshot, or would do.
pub const CompactedSnapshot = struct {
    id: []const u8,
    /// How many files share the project's data that did not.
    files: u64,
    /// About how much space that frees. What several snapshots share is only in
    /// the first one's, as they free it together.
    size: u64,
    /// The files and directories that free most of it, up to 10, with the
    /// largest first. None is in another, so what they do not add up to is
    /// elsewhere.
    entries: []const CompactedEntry,
};

/// A file or directory in a snapshot.
pub const CompactedEntry = struct {
    /// Its path in the snapshot.
    path: []const u8,
    /// If so, its size includes everything in it.
    directory: bool,
    size: u64,
};

/// Smaller files are most of the files, but little of the space.
const min_size = 64 << 10;

/// Compacts every snapshot in dir, or in its clonetree directory, and returns
/// those that it did something in. It compares all of each file's contents
/// before it shares them, and leaves alone those that it cannot share without
/// losing something, such as extended attributes.
///
/// It fails with OperationUnsupported if the snapshots are not in a project's
/// clonetree directory, as it is not known what to compare them with.
///
/// On macOS, it replaces files. So a program that has one open keeps the old
/// one, and what it writes there is lost. If this fails or is canceled, every
/// file is as it was or shares the project's data, and calling it again does the
/// rest.
pub fn compact(arena: Allocator, io: std.Io, dir: []const u8, options: Options, diagnostics: ?*Diagnostics) Error![]const CompactedSnapshot {
    if (diagnostics) |d| d.* = .{};
    var failed: FailedPath = .{};
    defer failed.deinit();
    errdefer if (diagnostics) |d| {
        d.path = arena.dupe(u8, failed.bytes) catch "";
    };
    var temporary: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer temporary.deinit();
    const gpa = temporary.allocator();

    var buf: [clonefile.max_path]u8 = undefined;
    const path = clonefile.terminate(dir, &buf) catch |err| return failed.fail(err, &.{dir});
    const all = snapshots.findAll(gpa, path) catch |err| return failed.fail(err, &.{dir});
    if (all.snapshots.len == 0) return &.{};
    const base = (if (all.nested) snapshots.openNested(path) else os.openDir(os.cwd, path)) catch |err|
        return failed.fail(err, &.{dir});
    defer os.close(base);
    const project = tree.openProject(path, all.nested) orelse return failed.fail(error.OperationUnsupported, &.{dir});
    defer os.close(project);

    const visitor = try gpa.create(Visitor);
    visitor.* = .{ .gpa = gpa, .io = io, .base = base, .dry_run = options.dry_run };
    var results: std.ArrayList(CompactedSnapshot) = .empty;
    for (all.snapshots) |snapshot| {
        visitor.files = 0;
        const nodes = try tree.walk(gpa, io, base, std.fs.path.dirname(snapshot.path) orelse "", try gpa.dupeSentinel(u8, snapshot.name(), 0), project, visitor, &failed);
        if (visitor.files == 0) continue;
        const picked = try tree.largest(gpa, nodes);
        const entries = try arena.alloc(CompactedEntry, picked.len);
        for (entries, picked) |*entry, index| entry.* = .{
            .path = try tree.pathIn(arena, nodes, index),
            .directory = nodes[index].directory,
            .size = nodes[index].sizes.size,
        };
        try results.append(arena, .{
            .id = try arena.dupe(u8, snapshot.id),
            .files = visitor.files,
            .size = nodes[0].sizes.size,
            .entries = entries,
        });
    }
    return results.items;
}

const Visitor = struct {
    gpa: Allocator,
    io: std.Io,
    /// The directory that the snapshots are in.
    base: os.fd_t,
    dry_run: bool,
    /// How many files it has done in this snapshot.
    files: u64 = 0,
    /// Where the data of files was, with whether it is the same as the project's
    /// at the other place. Snapshots can share it.
    seen: std.AutoHashMapUnmanaged([2]u64, bool) = .empty,
    /// For comparing files.
    buffers: [2][1 << 20]u8 = undefined,

    pub const want: os.Files.Want = .sizes;

    pub fn visit(v: *Visitor, dir: os.fd_t, file: os.Files.File, original: *tree.Original) Error!tree.Sizes {
        if (file.type != .regular or file.size < min_size) return .{};
        const project = original.open() orelse return .{};
        return v.compactFile(dir, project, file.name) catch |err| switch (err) {
            // It cannot be read or replaced, or it was removed.
            error.AccessDenied, error.PermissionDenied, error.FileNotFound, error.SymLinkLoop, error.OperationUnsupported => .{},
            else => err,
        };
    }

    fn compactFile(v: *Visitor, dir: os.fd_t, project: os.fd_t, name: clonefile.Path) Error!tree.Sizes {
        const theirs = try os.openFile(project, name);
        defer os.close(theirs);
        const ours = try os.openFile(dir, name);
        defer os.close(ours);
        const status: os.Status = try .of(ours);
        const their_status: os.Status = try .of(theirs);
        if (status.size != their_status.size or status.device != their_status.device) return .{};
        // Files share everything or, almost always, nothing at the start.
        const place = [2]u64{ os.firstBlock(ours) orelse return .{}, os.firstBlock(theirs) orelse return .{} };
        if (place[0] == place[1] or !os.isPlain(ours)) return .{};

        const known = v.seen.get(place);
        const done = if (!v.dry_run)
            if (os.shares_in_place) os.share(theirs, ours, status.size) else try v.replace(dir, project, name, ours, status)
        else
            known orelse try v.same(ours, theirs);
        // Only the first to free it counts.
        if (known == null or !known.? and done) try v.seen.put(v.gpa, place, done);
        if (!done) return .{};
        v.files += 1;
        return .{ .size = if (known orelse false) 0 else @min(status.size, status.allocated) };
    }

    /// Replaces a file, which is open as fd, with a clone of the project's, if
    /// they are the same. It compares the clone, as nothing else changes that.
    fn replace(v: *Visitor, dir: os.fd_t, project: os.fd_t, name: clonefile.Path, fd: os.fd_t, status: os.Status) Error!bool {
        var buf: [64]u8 = undefined;
        // Not in the snapshot, for which it is left behind if this is killed.
        const temporary = std.fmt.bufPrintSentinel(&buf, ".compact-{x}-{x}", .{ os.getpid(), os.now() }, 0) catch unreachable;
        try os.cloneAs(project, name, v.base, temporary);
        var replaced = false;
        defer if (!replaced) os.unlink(v.base, temporary) catch {};
        const clone = try os.openFile(v.base, temporary);
        defer os.close(clone);
        const clone_status: os.Status = try .of(clone);
        if (!os.isPlain(clone) or clone_status.owner != status.owner or clone_status.group != status.group) return false;
        if (!try v.same(fd, clone)) return false;
        try os.Attributes.set(try .of(fd), clone);

        const dir_attributes: os.Attributes = try .of(dir);
        // Whether anything has changed it since it was opened.
        if (!status.eql(try .ofBeneath(dir, name))) return false;
        try os.rename(v.base, temporary, dir, name);
        replaced = true;
        dir_attributes.setTime(dir) catch {};
        return true;
    }

    fn same(v: *Visitor, a: os.fd_t, b: os.fd_t) Error!bool {
        var offset: u64 = 0;
        while (true) {
            try v.io.checkCancel();
            const x = try os.readAll(a, &v.buffers[0], offset);
            const y = try os.readAll(b, &v.buffers[1], offset);
            if (!std.mem.eql(u8, x, y)) return false;
            if (x.len < v.buffers[0].len) return true;
            offset += x.len;
        }
    }
};
