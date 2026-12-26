//! Makes files in snapshots share the project's data again, where they have come
//! to be the same as the project's but use space of their own. That happens when
//! both get the same change, such as the same commit or new dependencies.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const snapshots = @import("snapshots.zig");
const trees = @import("tree.zig");
const Tree = trees.Tree;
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

/// How many snapshots to scan at once. More are hardly faster, and use more CPU.
const max_workers = 4;

const allocator = std.heap.page_allocator;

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
    var buf: [clonefile.max_path]u8 = undefined;
    const path = clonefile.terminate(dir, &buf) catch |err| return failed.fail(err, &.{dir});
    const all = snapshots.findAll(arena, path) catch |err| return failed.fail(err, &.{dir});
    if (all.snapshots.len == 0) return &.{};
    const base = (if (all.nested) snapshots.openNested(path) else os.openDir(os.cwd, path)) catch |err|
        return failed.fail(err, &.{dir});
    defer os.close(base);
    const project = trees.openProject(path, all.nested) orelse return failed.fail(error.OperationUnsupported, &.{dir});
    defer os.close(project);

    const scans = try arena.alloc(Scan, all.snapshots.len);
    @memset(scans, .{});
    defer for (scans) |*scan| scan.deinit();
    var job: Job = .{ .base = base, .project = project, .dry_run = options.dry_run, .snapshots = all.snapshots, .scans = scans, .failed = &failed };
    defer job.compared.deinit(allocator);
    var group: std.Io.Group = .init;
    for (0..@min(scans.len, max_workers)) |_| group.async(io, Job.work, .{ &job, io });
    group.await(io) catch |err| return failed.fail(err, &.{dir});
    if (job.err) |err| return err;
    return report(arena, &job);
}

/// Adds up what was found, in the order of the snapshots.
fn report(arena: Allocator, job: *const Job) error{OutOfMemory}![]const CompactedSnapshot {
    const scans = job.scans;
    var count: usize = 0;
    for (scans) |scan| count += scan.places.items.len;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(allocator);
    try seen.ensureTotalCapacity(allocator, std.math.cast(u32, count) orelse return error.OutOfMemory);

    var results: std.ArrayList(CompactedSnapshot) = try .initCapacity(arena, scans.len);
    for (job.snapshots, scans) |snapshot, scan| {
        const tree = scan.tree.?;
        const sizes = tree.nodes.items(.size);
        var file: usize = 0;
        var done: u64 = 0;
        for (tree.nodes.items(.directory), sizes) |directory, *size| {
            if (directory) continue;
            const places = scan.places.items[file];
            file += 1;
            const same = !job.dry_run or job.compared.get(places).?;
            if (same) done += 1;
            // Only the first to free it counts.
            if (!same or seen.getOrPutAssumeCapacity(places.ours).found_existing) size.* = 0;
        }
        if (done == 0) continue;
        tree.addUp();
        const picked = tree.largest();
        const entries = try arena.alloc(CompactedEntry, picked.len);
        for (entries, picked.slice()) |*entry, index| entry.* = .{
            .path = try tree.pathIn(arena, index),
            .directory = tree.nodes.items(.directory)[index],
            .size = sizes[index],
        };
        results.appendAssumeCapacity(.{ .id = snapshot.id, .files = done, .size = sizes[0], .entries = entries });
    }
    return results.items;
}

/// Where the starts of a snapshot's file and the project's are on disk.
const Places = struct { ours: u64, theirs: u64 };

/// What was found in a snapshot.
const Scan = struct {
    tree: ?*Tree = null,
    /// Where each file in tree was, in the same order.
    places: std.ArrayList(Places) = .empty,

    fn deinit(scan: *Scan) void {
        if (scan.tree) |tree| tree.destroy();
        scan.places.deinit(allocator);
    }
};

/// What the workers share. Each takes the next snapshot until there are none.
const Job = struct {
    /// The directory that the snapshots are in.
    base: os.fd_t,
    project: os.fd_t,
    dry_run: bool,
    snapshots: []const snapshots.Snapshot,
    scans: []Scan,
    next: std.atomic.Value(usize) = .init(0),
    mutex: std.Io.Mutex = .init,
    // Guarded by mutex.
    /// For a dry run, whether files are the same. Snapshots often share theirs,
    /// so whoever finds two first compares them, for all.
    compared: std.AutoHashMapUnmanaged(Places, bool) = .empty,
    /// The first failure.
    err: ?Error = null,
    failed: *FailedPath,

    fn work(job: *Job, io: std.Io) void {
        var failed: FailedPath = .{};
        defer failed.deinit();
        job.scanAll(io, &failed) catch |err| {
            job.next.store(job.snapshots.len, .monotonic); // Others finish theirs.
            job.mutex.lockUncancelable(io);
            defer job.mutex.unlock(io);
            if (job.err == null) job.err = job.failed.fail(err, &.{failed.bytes});
        };
    }

    /// Whether nobody has compared these yet. Until setSame, they differ.
    fn claim(job: *Job, io: std.Io, places: Places) error{OutOfMemory}!bool {
        job.mutex.lockUncancelable(io);
        defer job.mutex.unlock(io);
        const result = try job.compared.getOrPut(allocator, places);
        if (!result.found_existing) result.value_ptr.* = false;
        return !result.found_existing;
    }

    fn setSame(job: *Job, io: std.Io, places: Places) void {
        job.mutex.lockUncancelable(io);
        defer job.mutex.unlock(io);
        job.compared.getPtr(places).?.* = true;
    }

    fn scanAll(job: *Job, io: std.Io, failed: *FailedPath) Error!void {
        const visitor = try allocator.create(Visitor);
        defer allocator.destroy(visitor);
        visitor.* = .{ .job = job, .io = io };
        while (true) {
            const index = job.next.fetchAdd(1, .monotonic);
            if (index >= job.snapshots.len) return;
            const snapshot = job.snapshots[index];
            const scan = &job.scans[index];
            scan.tree = try .create(allocator);
            visitor.index = index;
            visitor.places = &scan.places;
            const parent = std.fs.path.dirname(snapshot.path) orelse "";
            var buf: [clonefile.max_path]u8 = undefined;
            const name = clonefile.terminate(snapshot.name(), &buf) catch |err| return failed.fail(err, &.{snapshot.path});
            try scan.tree.?.walk(io, job.base, parent, name, job.project, visitor, failed);
        }
    }
};

/// What each worker uses, for one file after another.
const Visitor = struct {
    job: *Job,
    io: std.Io,
    /// The snapshot's.
    index: usize = undefined,
    places: *std.ArrayList(Places) = undefined,
    /// For comparing files.
    buffers: [2][1 << 20]u8 = undefined,

    pub const want: os.Files.Want = .sizes;

    pub fn visit(v: *Visitor, dir: os.fd_t, file: os.Files.File, original: *trees.Original) Error!trees.Sizes {
        if (file.type != .regular or file.size < min_size) return .{};
        const project = original.open() orelse return .{};
        return v.compactFile(dir, project, file.name) catch |err| switch (err) {
            // It cannot be read or replaced, or it was removed.
            error.AccessDenied, error.PermissionDenied, error.FileNotFound, error.SymLinkLoop, error.OperationUnsupported => .{},
            else => err,
        };
    }

    fn compactFile(v: *Visitor, dir: os.fd_t, project: os.fd_t, name: clonefile.Path) Error!trees.Sizes {
        const theirs = try os.openFile(project, name);
        defer os.close(theirs);
        const ours = try os.openFile(dir, name);
        defer os.close(ours);
        const status: os.Status = try .of(ours);
        const their_status: os.Status = try .of(theirs);
        if (status.size != their_status.size or status.device != their_status.device) return .{};
        // Files share everything or, almost always, nothing at the start.
        const places: Places = .{ .ours = os.firstBlock(ours) orelse return .{}, .theirs = os.firstBlock(theirs) orelse return .{} };
        if (places.ours == places.theirs or !os.isPlain(ours)) return .{};
        const size = @min(status.size, status.allocated);
        if (size == 0) return .{};
        const done = if (v.job.dry_run) done: {
            // report leaves out those that turn out to differ.
            if (try v.job.claim(v.io, places) and try v.same(ours, theirs)) v.job.setSame(v.io, places);
            break :done true;
        } else if (os.shares_in_place)
            os.share(theirs, ours, status.size)
        else
            try v.replace(dir, project, name, ours, status);
        if (!done) return .{};
        try v.places.append(allocator, places);
        return .{ .size = size };
    }

    /// Replaces a file, which is open as fd, with a clone of the project's, if
    /// they are the same. It compares the clone, as nothing else changes that.
    fn replace(v: *Visitor, dir: os.fd_t, project: os.fd_t, name: clonefile.Path, fd: os.fd_t, status: os.Status) Error!bool {
        var buf: [64]u8 = undefined;
        // Not in the snapshot, for which it is left behind if this is killed.
        const temporary = std.fmt.bufPrintSentinel(&buf, ".compact-{x}-{x}-{}", .{ os.getpid(), os.now(), v.index }, 0) catch unreachable;
        try os.cloneAs(project, name, v.job.base, temporary);
        var replaced = false;
        defer if (!replaced) os.unlink(v.job.base, temporary) catch {};
        const clone = try os.openFile(v.job.base, temporary);
        defer os.close(clone);
        const clone_status: os.Status = try .of(clone);
        if (!os.isPlain(clone) or clone_status.owner != status.owner or clone_status.group != status.group) return false;
        if (!try v.same(fd, clone)) return false;
        try os.Attributes.set(try .of(fd), clone);

        const dir_attributes: os.Attributes = try .of(dir);
        // Whether anything has changed it since it was opened.
        if (!status.eql(try .ofBeneath(dir, name))) return false;
        try os.rename(v.job.base, temporary, dir, name);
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
