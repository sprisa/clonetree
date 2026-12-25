//! Removes a directory tree with several tasks, which are its workers. Each
//! takes a directory, removes the files in it, and adds its subdirectories for
//! any of them to take. A directory is removed once everything in it has been.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const snapshots = @import("snapshots.zig");
const Diagnostics = @import("clonetree.zig").Diagnostics;
const FailedPath = @import("FailedPath.zig");
const os = sys.os;
const Error = sys.Error;
const Io = std.Io;
const Node = @import("nodes.zig").Node;
const Path = clonefile.Path;

/// Deletes one snapshot. Other threads can get its progress meanwhile.
pub const Remover = struct {
    removed: std.atomic.Value(u64) = .init(0),
    failed_path: FailedPath = .{},

    // The rest is only for delete.

    /// The open directory that the tree is in.
    base: os.fd_t = undefined,
    /// The path of base, in two parts.
    dir: []const u8 = undefined,
    subdir: []const u8 = undefined,
    root: *Node = undefined,
    /// How many directories were moved. See moveUp.
    moved: std.atomic.Value(u32) = .init(0),
    /// Whether the whole tree is gone.
    done: std.atomic.Value(bool) = .init(false),
    /// Whether a worker failed or was canceled. Changed with the lock, so that
    /// waiting workers notice.
    stopped: std.atomic.Value(bool) = .init(false),

    mutex: Io.Mutex = .init,
    /// Waiting workers have something to look at.
    changed: Io.Condition = .init,
    // Guarded by mutex, like failed_path.
    nodes: sys.Pool = .{},
    ready: std.ArrayList(*Node) = .empty,
    /// How many directories are ready or being read.
    active: usize = 0,
    /// The first error, unless it is that it was canceled.
    err: ?Error = null,

    /// APFS does much of changing directories one at a time, and more workers
    /// are slower. See PERFORMANCE.md.
    const workers = 4;

    const allocator = std.heap.page_allocator;

    /// How often to read a directory again because it was not empty. Some
    /// filesystems skip entries when others are removed during a read.
    const max_attempts = 8;

    /// What each worker uses, so that they share as little as possible.
    const Worker = struct {
        entries: os.Entries,
        /// The subdirectories of the one it is reading, each with a zero
        /// after it.
        names: std.ArrayList(u8),
        path: [clonefile.max_path]u8,
        parent_path: [clonefile.max_path]u8,
    };

    pub fn create() error{OutOfMemory}!*Remover {
        const r = try allocator.create(Remover);
        r.* = .{};
        return r;
    }

    /// Frees r, and the path in delete's diagnostics.
    pub fn destroy(r: *Remover) void {
        r.failed_path.deinit();
        allocator.destroy(r);
    }

    /// How many files, directories and others were removed so far. This can be
    /// called at any time before destroy.
    pub fn progress(r: *const Remover) u64 {
        return r.removed.load(.monotonic);
    }

    /// Deletes a snapshot, with its changes. It can be in dir, or in its
    /// clonetree directory. If it is canceled or fails partway, deleting it
    /// again removes the rest. Call this only once.
    pub fn delete(r: *Remover, io: Io, dir: []const u8, id: []const u8, diagnostics: ?*Diagnostics) Error!void {
        if (diagnostics) |d| d.* = .{};
        errdefer if (diagnostics) |d| {
            d.* = .{ .path = r.failed_path.bytes, .left_behind = r.progress() > 0 };
        };
        var name_buf: snapshots.NameBuf = undefined;
        const name = snapshots.nameFor(id, &name_buf) catch |err| return r.failed_path.fail(err, &.{id});
        var buf: [clonefile.max_path]u8 = undefined;
        const path = clonefile.terminate(dir, &buf) catch |err| return r.failed_path.fail(err, &.{dir});
        try r.init(dir, try snapshots.find(path, name, &r.failed_path), name);
        defer r.deinit();
        return r.run(io);
    }

    /// Prepares to remove the directory called name in found.parent, which it
    /// then owns, even if this fails. dir is its path, and must stay valid until
    /// deinit.
    pub fn init(r: *Remover, dir: []const u8, found: snapshots.Found, name: Path) error{OutOfMemory}!void {
        errdefer os.close(found.parent);
        r.base = found.parent;
        r.dir = dir;
        r.subdir = if (found.nested) snapshots.project_dir else "";
        errdefer r.nodes.deinit();
        r.root = try .create(&r.nodes, null, name);
        try r.ready.append(allocator, r.root);
        r.active = 1;
    }

    /// Undoes init. The rest is for destroy.
    pub fn deinit(r: *Remover) void {
        os.close(r.base);
        r.ready.deinit(allocator);
        r.nodes.deinit();
    }

    /// Removes the tree, with workers. Any number of them can run at once. If it
    /// fails, failed_path is where.
    pub fn run(r: *Remover, io: Io) Error!void {
        // Workers would only see a request once they are awaited.
        io.checkCancel() catch |err| return r.failed_path.fail(err, &.{ r.dir, r.subdir, r.root.name() });
        var group: Io.Group = .init;
        for (0..workers) |_| group.async(io, work, .{ r, io });
        const canceled = if (group.await(io)) |_| false else |_| true;
        if (r.done.load(.acquire)) return;
        if (!canceled) if (r.err) |err| return err;
        return r.failed_path.fail(error.Canceled, &.{ r.dir, r.subdir, r.root.name() });
    }

    /// Works until there is nothing left to do.
    fn work(r: *Remover, io: Io) void {
        var worker: Worker = undefined;
        worker.names = .empty;
        defer worker.names.deinit(allocator);
        while (true) {
            const node = (r.take(io) catch |err| return r.stop(io, err)) orelse return;
            r.process(io, &worker, node) catch |err| return r.stop(io, err);
        }
    }

    /// Stops every worker, because of what this one got. That includes those
    /// that have not started, if they run one at a time.
    fn stop(r: *Remover, io: Io, err: Error) void {
        // Unless failAt recorded it, it is not about a path.
        if (err != error.Canceled) r.record(io, err, &.{});
        r.mutex.lockUncancelable(io);
        r.stopped.store(true, .release);
        r.mutex.unlock(io);
        r.changed.broadcast(io);
    }

    /// Records an error, if it is the first.
    fn record(r: *Remover, io: Io, err: Error, parts: []const []const u8) void {
        r.mutex.lockUncancelable(io);
        defer r.mutex.unlock(io);
        if (r.err == null) r.err = r.failed_path.fail(err, parts);
    }

    /// Records that err is about name in node, or node itself, and returns
    /// err. The worker must then return it.
    fn failAt(r: *Remover, io: Io, err: Error, node: *const Node, name: []const u8) Error {
        var buf: [clonefile.max_path]u8 = undefined;
        r.record(io, err, &.{ r.dir, r.subdir, node.writePath(&buf), name });
        return err;
    }

    /// Waits for a directory to read. Returns null when there are no more.
    fn take(r: *Remover, io: Io) Io.Cancelable!?*Node {
        try io.checkCancel();
        try r.mutex.lock(io);
        defer r.mutex.unlock(io);
        while (!r.stopped.load(.acquire)) {
            if (r.ready.pop()) |node| return node;
            if (r.active == 0) return null;
            try r.changed.wait(io, &r.mutex);
        }
        return null;
    }

    fn process(r: *Remover, io: Io, worker: *Worker, node: *Node) Error!void {
        worker.names.clearRetainingCapacity();
        const path = node.writePath(&worker.path);
        if (try r.openToRead(io, worker, node, path)) |fd| {
            worker.entries.init(fd) catch |err| return r.failAt(io, err, node, "");
            defer worker.entries.deinit();
            try r.removeFiles(io, worker, node);
            try r.addDirectories(io, worker, node, path.len, fd);
        } else try r.addDirectories(io, worker, node, path.len, undefined);
        // Reading it is done, so remove it if it has no subdirectories.
        try r.release(io, worker, node);
    }

    /// Returns null if something else removed it.
    fn openToRead(r: *Remover, io: Io, worker: *Worker, node: *Node, path: Path) Error!?os.fd_t {
        return os.openBeneath(r.base, path) catch |err| switch (err) {
            error.FileNotFound => null,
            error.AccessDenied => {
                // Copied permissions can prevent it.
                r.inParent(worker, node, os.makeWritableAt) catch |e| {
                    if (e != error.FileNotFound) return r.failAt(io, e, node, "");
                };
                return os.openBeneath(r.base, path) catch |e|
                    if (e == error.FileNotFound) null else r.failAt(io, e, node, "");
            },
            else => r.failAt(io, err, node, ""),
        };
    }

    /// Calls function with the directory that node is in, and node's name.
    fn inParent(
        r: *Remover,
        worker: *Worker,
        node: *Node,
        function: *const fn (os.fd_t, Path) os.SystemError!void,
    ) os.SystemError!void {
        const parent = node.parent orelse return function(r.base, node.name());
        const fd = try os.openBeneath(r.base, parent.writePath(&worker.parent_path));
        defer os.close(fd);
        function(fd, node.name()) catch |err| {
            if (err != error.AccessDenied) return err;
            try os.makeWritable(fd);
            return function(fd, node.name());
        };
    }

    fn removeEmpty(r: *Remover, worker: *Worker, node: *Node) os.SystemError!void {
        // If this fails, the other way finds out why, or does what is missing.
        return os.rmdirBeneath(r.base, node.writePath(&worker.parent_path)) catch
            r.inParent(worker, node, os.rmdir);
    }

    /// Removes everything in the open directory except its subdirectories,
    /// which it adds to worker.names.
    fn removeFiles(r: *Remover, io: Io, worker: *Worker, node: *Node) Error!void {
        const fd = worker.entries.fd;
        var writable = false;
        while (true) {
            try io.checkCancel();
            if (r.stopped.load(.monotonic)) return error.Canceled;
            const entry = (worker.entries.next() catch |err| return r.failAt(io, err, node, "")) orelse return;
            if (entry.type != .directory) {
                var unlinked = os.unlink(fd, entry.name);
                if (!writable and unlinked == error.AccessDenied) {
                    writable = true;
                    os.makeWritable(fd) catch |err| return r.failAt(io, err, node, "");
                    unlinked = os.unlink(fd, entry.name);
                }
                if (unlinked) |_| {
                    _ = r.removed.fetchAdd(1, .monotonic);
                    continue;
                } else |err| {
                    if (err == error.FileNotFound) continue;
                    // It may have been replaced by a directory.
                    const now = os.typeOf(fd, entry.name) catch .other;
                    if (now != .directory) return r.failAt(io, err, node, entry.name);
                }
            }
            try worker.names.appendSlice(allocator, entry.name[0 .. entry.name.len + 1]);
        }
    }

    /// Makes the directories in worker.names ready to read, which are in node,
    /// and ends node's own reading.
    fn addDirectories(r: *Remover, io: Io, worker: *Worker, node: *Node, path_len: usize, fd: os.fd_t) Error!void {
        var names = std.mem.splitScalar(u8, std.mem.trimEnd(u8, worker.names.items, "\x00"), 0);
        var count: usize = 0;
        if (worker.names.items.len > 0) while (names.next()) |bytes| {
            const name = bytes.ptr[0..bytes.len :0];
            var buf: [32]u8 = undefined;
            const moved = if (path_len + 1 + name.len >= os.max_path)
                try r.moveUp(io, node, fd, name, &buf)
            else
                null;
            const parent = if (moved != null) r.root else node;

            r.mutex.lockUncancelable(io);
            defer r.mutex.unlock(io);
            const child: *Node = try .create(&r.nodes, parent, moved orelse name);
            try r.ready.append(allocator, child);
            // Before any worker can take it and finish. The root cannot have
            // been removed, as node is in it and still counts.
            _ = parent.pending.fetchAdd(1, .monotonic);
            r.active += 1;
            count += 1;
        };
        r.mutex.lockUncancelable(io);
        r.active -= 1;
        const active = r.active;
        r.mutex.unlock(io);
        if (count > 0 or active == 0) r.changed.broadcast(io);
    }

    /// Moves a directory, whose path would be too long, from the open one
    /// into the root. Returns its new name.
    fn moveUp(r: *Remover, io: Io, node: *Node, fd: os.fd_t, name: Path, buf: *[32]u8) Error!Path {
        const root = os.openBeneath(r.base, r.root.name()) catch |err| return r.failAt(io, err, r.root, "");
        defer os.close(root);
        while (true) {
            const n = r.moved.fetchAdd(1, .monotonic);
            const new_name = std.fmt.bufPrintSentinel(buf, ".moved-{d}", .{n}, 0) catch unreachable;
            if (os.typeOf(root, new_name)) |_| continue else |err| if (err != error.FileNotFound) continue;
            var renamed = os.rename(fd, name, root, new_name);
            if (renamed == error.AccessDenied) {
                // Moving a directory changes it, and the two that it is in.
                os.makeWritable(fd) catch {};
                os.makeWritable(root) catch {};
                os.makeWritableAt(fd, name) catch {};
                renamed = os.rename(fd, name, root, new_name);
            }
            renamed catch |err| return r.failAt(io, err, node, "");
            return new_name;
        }
    }

    /// Ends one of the things that node was waiting for. If it was the last,
    /// removes node, which can do the same for its parent, and so on.
    fn release(r: *Remover, io: Io, worker: *Worker, first: *Node) Error!void {
        var next: ?*Node = first;
        while (next) |node| {
            if (node.pending.fetchSub(1, .acq_rel) != 1) return;
            if (r.removeEmpty(worker, node)) |_| {
                _ = r.removed.fetchAdd(1, .monotonic);
            } else |err| switch (err) {
                error.FileNotFound => {},
                error.DirNotEmpty, error.PathAlreadyExists => {
                    node.data += 1;
                    if (node.data == max_attempts) return r.failAt(io, err, node, "");
                    return r.readAgain(io, node);
                },
                else => return r.failAt(io, err, node, ""),
            }
            next = node.parent;
            if (next == null) {
                r.done.store(true, .release);
                return; // run still uses the root.
            }
            r.mutex.lockUncancelable(io);
            defer r.mutex.unlock(io);
            node.destroy(&r.nodes);
        }
    }

    fn readAgain(r: *Remover, io: Io, node: *Node) Error!void {
        node.pending.store(1, .monotonic);
        {
            r.mutex.lockUncancelable(io);
            defer r.mutex.unlock(io);
            try r.ready.append(allocator, node);
            r.active += 1;
        }
        r.changed.broadcast(io);
    }
};
