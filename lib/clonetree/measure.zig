//! Measures snapshots with several tasks, which are its workers. Each takes a
//! directory, adds up the files in it, and adds its subdirectories for any of
//! them to take.
//!
//! Workers take directories from the first snapshot that has any. So results
//! come in order, more or less, but no worker waits while there is work.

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
const Snapshot = snapshots.Snapshot;

pub const State = enum(u8) { waiting, measuring, done, failed };

/// A snapshot's sizes, so far or, once it is done, in full.
pub const Measured = struct {
    state: State,
    /// The size of its files, as copying them would take.
    size: u64,
    /// What only it uses, and so what deleting it would free, roughly. It
    /// does not include the filesystem's own data. It is null if it is not
    /// known, which it can become while measuring.
    private_size: ?u64,
    /// Files, directories and others found in it.
    entries: u64,
    /// How long it has been measured for, or took.
    elapsed_ns: u64,
};

pub const Options = struct {
    /// Leaves out private sizes, which is faster.
    size_only: bool = false,
};

/// Measures snapshots. Other threads can get their sizes meanwhile.
pub const Measurer = struct {
    /// How many snapshots there are, once measure has found them. Until then,
    /// it is 0, and then snapshots and jobs do not change.
    count: std.atomic.Value(usize) = .init(0),
    /// In the same order as list returns them.
    snapshots: []const Snapshot = &.{},
    jobs: []Job = &.{},
    /// Has the snapshots.
    arena: std.heap.ArenaAllocator = .init(allocator),
    failed_path: FailedPath = .{},

    // The rest is only for measure.

    /// The open directory that the snapshots are in.
    base: os.fd_t = undefined,
    want_private: bool = undefined,
    /// Whether a worker failed or was canceled. Changed with the lock, so that
    /// waiting workers notice.
    stopped: std.atomic.Value(bool) = .init(false),

    mutex: Io.Mutex = .init,
    /// Waiting workers have something to look at.
    changed: Io.Condition = .init,
    // Guarded by mutex, like failed_path.
    nodes: sys.Pool = .{},
    /// Directories that are ready or being read, in every snapshot.
    active: usize = 0,
    /// The snapshots before this one are done.
    first: usize = 0,
    /// The first error, unless it is that it was canceled.
    err: ?Error = null,

    /// APFS does much of reading metadata one at a time. More workers are no
    /// faster, and use more CPU. See PERFORMANCE.md.
    const workers = 6;

    const allocator = std.heap.page_allocator;

    /// How many entries to read between updates of a snapshot's sizes, so
    /// that large directories show progress too.
    const update_interval = 1024;

    /// A snapshot.
    const Job = struct {
        // Guarded by mutex.
        ready: std.ArrayList(*Node) = .empty,
        /// Directories that are ready or being read.
        active: usize = 0,

        state: std.atomic.Value(State) = .init(.waiting),
        logical: std.atomic.Value(u64) = .init(0),
        private: std.atomic.Value(u64) = .init(0),
        private_known: std.atomic.Value(bool),
        entries: std.atomic.Value(u64) = .init(0),
        started: std.atomic.Value(u64) = .init(0),
        finished: std.atomic.Value(u64) = .init(0),

        fn start(job: *Job) void {
            job.started.store(os.now(), .monotonic);
            job.state.store(.measuring, .release);
        }

        fn end(job: *Job, state: State) void {
            job.finished.store(os.now(), .monotonic);
            job.state.store(state, .release);
        }
    };

    /// What each worker uses. It is too large for some threads' stacks.
    const Worker = struct {
        files: os.Files,
        /// The subdirectories of the one it is reading, each with a zero
        /// after it.
        names: std.ArrayList(u8),
        path: std.ArrayList(u8),
    };

    pub fn create() error{OutOfMemory}!*Measurer {
        const m = try allocator.create(Measurer);
        m.* = .{};
        return m;
    }

    /// Frees m, its snapshots, and the path in measure's diagnostics.
    pub fn destroy(m: *Measurer) void {
        allocator.free(m.jobs);
        m.arena.deinit();
        m.failed_path.deinit();
        allocator.destroy(m);
    }

    /// The snapshots that it has found so far. This can be called at any time
    /// before destroy.
    pub fn found(m: *const Measurer) []const Snapshot {
        const count = m.count.load(.acquire);
        return if (count == 0) &.{} else m.snapshots[0..count];
    }

    /// Measures the snapshots that list returns, in that order. They are
    /// mostly done in order too. If measuring one fails, all of them stop. Call
    /// this only once.
    pub fn measure(m: *Measurer, io: Io, dir: []const u8, options: Options, diagnostics: ?*Diagnostics) Error!void {
        if (diagnostics) |d| d.* = .{};
        errdefer if (diagnostics) |d| {
            d.path = m.failed_path.bytes;
        };
        var buf: [clonefile.max_path]u8 = undefined;
        const path = clonefile.terminate(dir, &buf) catch |err| return m.failed_path.fail(err, &.{dir});
        const all = snapshots.findAll(m.arena.allocator(), path) catch |err| return m.failed_path.fail(err, &.{dir});
        if (all.snapshots.len == 0) return;
        m.base = (if (all.nested) snapshots.openNested(path) else os.openDir(os.cwd, path)) catch |err|
            return m.failed_path.fail(err, &.{ dir, if (all.nested) snapshots.project_dir else "" });
        defer os.close(m.base);
        m.want_private = !options.size_only;
        defer m.nodes.deinit();
        defer for (m.jobs) |*job| job.ready.deinit(allocator);
        try m.prepare(all.snapshots);

        // Workers would only see a request once they are awaited.
        io.checkCancel() catch |err|
            return m.failed_path.fail(err, &.{std.fs.path.dirname(m.snapshots[0].path) orelse ""});
        var group: Io.Group = .init;
        for (0..workers) |_| group.async(io, work, .{ m, io });
        const canceled = if (group.await(io)) |_| false else |_| true;
        if (m.active == 0 and m.err == null) return;
        if (!canceled) if (m.err) |err| return err;
        return m.failed_path.fail(error.Canceled, &.{std.fs.path.dirname(m.snapshots[0].path) orelse ""});
    }

    /// Prepares the jobs, and then lets other threads see the snapshots.
    fn prepare(m: *Measurer, all: []const Snapshot) error{OutOfMemory}!void {
        m.jobs = try allocator.alloc(Job, all.len);
        for (m.jobs) |*job| job.* = .{ .private_known = .init(m.want_private) };
        for (m.jobs, all, 0..) |*job, snapshot, i| {
            const root: *Node = try .create(&m.nodes, null, snapshot.name());
            root.data = @intCast(i);
            try job.ready.append(allocator, root);
            job.active = 1;
            m.active += 1;
        }
        m.snapshots = all;
        m.count.store(all.len, .release);
    }

    /// Works until there is nothing left to do.
    fn work(m: *Measurer, io: Io) void {
        const worker = allocator.create(Worker) catch |err| return m.stop(io, null, err);
        defer allocator.destroy(worker);
        worker.names = .empty;
        worker.path = .empty;
        defer worker.names.deinit(allocator);
        defer worker.path.deinit(allocator);
        while (true) {
            const node = (m.take(io) catch |err| return m.stop(io, null, err)) orelse return;
            const job = &m.jobs[node.data];
            m.process(io, worker, job, node) catch |err| return m.stop(io, job, err);
        }
    }

    /// Gets a snapshot's sizes, from those that found returns. This can be
    /// called at any time before destroy.
    pub fn measured(m: *const Measurer, index: usize) Measured {
        const job = &m.jobs[index];
        // Loaded first, so that if it is done, so is everything after.
        const state = job.state.load(.acquire);
        const known = job.private_known.load(.monotonic);
        return .{
            .state = state,
            .size = job.logical.load(.monotonic),
            .private_size = if (known) job.private.load(.monotonic) else null,
            .entries = job.entries.load(.monotonic),
            .elapsed_ns = switch (state) {
                .waiting => 0,
                .measuring => os.now() -| job.started.load(.monotonic),
                .done, .failed => job.finished.load(.monotonic) -| job.started.load(.monotonic),
            },
        };
    }

    /// Stops every worker, because of what this one got, in job if it is not
    /// null. That includes those that have not started, if they run one at a
    /// time.
    fn stop(m: *Measurer, io: Io, job: ?*Job, err: Error) void {
        // Unless failAt recorded it, it is not about a path.
        if (err != error.Canceled) m.record(io, job, err, &.{});
        m.mutex.lockUncancelable(io);
        m.stopped.store(true, .release);
        m.mutex.unlock(io);
        m.changed.broadcast(io);
    }

    /// Records an error, if it is the first.
    fn record(m: *Measurer, io: Io, job: ?*Job, err: Error, parts: []const []const u8) void {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        if (m.err != null) return;
        m.err = m.failed_path.fail(err, parts);
        if (job) |j| j.end(.failed);
    }

    /// Waits for a directory to read. Returns null when there are no more.
    fn take(m: *Measurer, io: Io) Io.Cancelable!?*Node {
        try io.checkCancel();
        try m.mutex.lock(io);
        defer m.mutex.unlock(io);
        while (!m.stopped.load(.acquire)) {
            if (m.nextReady()) |node| return node;
            if (m.active == 0) return null;
            try m.changed.wait(io, &m.mutex);
        }
        return null;
    }

    /// Needs the mutex.
    fn nextReady(m: *Measurer) ?*Node {
        while (m.first < m.jobs.len and m.jobs[m.first].active == 0) m.first += 1;
        for (m.jobs[m.first..]) |*job| {
            const node = job.ready.pop() orelse continue;
            if (job.state.load(.monotonic) == .waiting) job.start();
            return node;
        }
        return null;
    }

    /// Records that err is about the directory at path, which starts with
    /// its snapshot's name, and returns err. The worker must then return it.
    fn failAt(m: *Measurer, io: Io, err: Error, node: *const Node, path: []const u8) Error {
        const parent = std.fs.path.dirname(m.snapshots[node.data].path) orelse "";
        m.record(io, &m.jobs[node.data], err, &.{ parent, path });
        return err;
    }

    fn process(m: *Measurer, io: Io, worker: *Worker, job: *Job, node: *Node) Error!void {
        worker.names.clearRetainingCapacity();
        try worker.path.resize(allocator, node.pathLen() + 1);
        const path = node.writePath(worker.path.items);
        if (node.parent == null and m.want_private) {
            const private = os.privateSize(m.base, node.name());
            if (private) |size| _ = job.private.fetchAdd(size, .monotonic) else job.private_known.store(false, .monotonic);
        }
        if (sys.openBeneath(m.base, path)) |fd| {
            // If one size is not known, neither is the total, so there is no
            // need for any more of them.
            const want: os.Files.Want = if (job.private_known.load(.monotonic)) .private_sizes else .sizes;
            worker.files.init(fd, want) catch |err| return m.failAt(io, err, node, path);
            defer worker.files.deinit();
            try m.addFiles(io, worker, job, node, path);
        } else |err| switch (err) {
            // It was removed or replaced, so it uses no space.
            error.FileNotFound, error.NotDir, error.SymLinkLoop => if (node.parent == null)
                return m.failAt(io, err, node, path),
            else => return m.failAt(io, err, node, path),
        }
        try m.addDirectories(io, worker, job, node);
        m.release(io, node);
    }

    /// Adds up the files in the open directory, and adds its subdirectories
    /// to worker.names.
    fn addFiles(m: *Measurer, io: Io, worker: *Worker, job: *Job, node: *const Node, path: []const u8) Error!void {
        const want_private = worker.files.want == .private_sizes;
        var known = want_private;
        var more = true;
        while (more) {
            var logical: u64 = 0;
            var private: u64 = 0;
            var entries: u64 = 0;
            while (entries < update_interval) {
                try io.checkCancel();
                if (m.stopped.load(.monotonic)) return error.Canceled;
                const next = worker.files.next() catch |err| return m.failAt(io, err, node, path);
                const file = next orelse {
                    more = false;
                    break;
                };
                entries += 1;
                logical +|= file.size;
                if (known) {
                    if (file.private) |size| private +|= size else known = false;
                }
                if (file.type == .directory)
                    try worker.names.appendSlice(allocator, file.name[0 .. file.name.len + 1]);
            }
            _ = job.logical.fetchAdd(logical, .monotonic);
            _ = job.private.fetchAdd(private, .monotonic);
            _ = job.entries.fetchAdd(entries, .monotonic);
            if (want_private and !known) job.private_known.store(false, .monotonic);
        }
    }

    /// Makes the directories in worker.names ready to read, which are in node,
    /// and ends node's own reading.
    fn addDirectories(m: *Measurer, io: Io, worker: *Worker, job: *Job, node: *Node) Error!void {
        const bytes = worker.names.items;
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        var at: usize = 0;
        while (at < bytes.len) {
            const name = std.mem.sliceTo(bytes[at..], 0);
            at += name.len + 1;
            const child: *Node = try .create(&m.nodes, node, name);
            child.data = node.data;
            try job.ready.append(allocator, child);
            _ = node.pending.fetchAdd(1, .monotonic);
            job.active += 1;
            m.active += 1;
        }
        job.active -= 1;
        m.active -= 1;
        if (job.active == 0) job.end(.done);
        if (bytes.len > 0 or m.active == 0) m.changed.broadcast(io);
    }

    /// Ends one of the things that node was kept for. Its subdirectories need
    /// it, for their paths.
    fn release(m: *Measurer, io: Io, first: *Node) void {
        var next: ?*Node = first;
        while (next) |node| {
            if (node.pending.fetchSub(1, .acq_rel) != 1) return;
            next = node.parent;
            m.mutex.lockUncancelable(io);
            defer m.mutex.unlock(io);
            node.destroy(&m.nodes);
        }
    }
};
