//! Creates a snapshot. If it fails or is canceled, several workers remove what
//! it had created, as deleting does.
//!
//! On macOS, whole directories are cloned in one call where possible, which is
//! much faster than one file at a time. It first reads all of the source, to
//! find directories that cannot be: those with snapshots or anything that is
//! not ordinary in them, at any depth, and large ones, as a call cannot be
//! canceled. Afterwards it reads each clone, as it can have been changed
//! meanwhile, and as directories' modification times can be wrong.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const snapshots = @import("snapshots.zig");
const Diagnostics = @import("clonetree.zig").Diagnostics;
const FailedPath = @import("FailedPath.zig");
const os = sys.os;
const Error = sys.Error;
const Io = std.Io;
const Remover = @import("remove.zig").Remover;
const Path = clonefile.Path;

pub const Phase = enum {
    waiting,
    /// Counting what there is to clone.
    counting,
    cloning,
    /// Reading a directory that was cloned in one call.
    checking,
    /// Removing the snapshot, as it failed or was canceled.
    removing,
};

/// Entries are files, directories and symlinks.
pub const Progress = struct {
    phase: Phase,
    /// The name of the directory that is being cloned in one call or checked,
    /// or empty.
    current: []const u8,
    /// Entries cloned so far, except that those in directories cloned in one
    /// call are added as they are checked.
    cloned: u64,
    /// The size of the cloned files.
    cloned_size: u64,
    /// How many entries there are to clone, if that is known. The source can
    /// change after they are counted.
    total: ?u64,
    /// Once it is done, how much less free space there is, if that is known.
    /// This is only an estimate, as it includes what everything else did
    /// meanwhile.
    added_size: ?u64,
    /// Whether directories may be cloned in one call, so that cloned does not
    /// increase steadily.
    whole: bool,
    /// Entries removed so far, if it failed or was canceled.
    removed: u64,
};

pub const Options = struct {
    /// The directory to create the snapshot in, if not the project's clonetree
    /// directory.
    dir: ?[]const u8 = null,
    /// Always counts what there is to clone first, for progress. It is only
    /// counted otherwise if cloning it needs that.
    count: bool = false,
};

/// Creates a snapshot. Other threads can get its progress meanwhile.
pub const Creator = struct {
    cloned: std.atomic.Value(u64) = .init(0),
    cloned_size: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),
    total_known: std.atomic.Value(bool) = .init(false),
    added: std.atomic.Value(u64) = .init(0),
    added_known: std.atomic.Value(bool) = .init(false),
    /// Whether whole directories are cloned in one call.
    whole: std.atomic.Value(bool) = .init(false),

    /// Only for phase and current, which have to match. progress cannot wait
    /// through a std.Io, and only waits while setPhase copies a name.
    progress_lock: std.atomic.Mutex = .unlocked,
    phase: Phase = .waiting,
    /// The directory that is being cloned in one call or checked.
    current: [max_current]u8 = undefined,
    current_len: usize = 0,

    /// Removes the snapshot, if necessary. Until then, it has the directory
    /// that the snapshot is in, and its name. Preparing it later could fail,
    /// and leave a snapshot that is not complete.
    remover: Remover = .{},
    failed_path: FailedPath = .{},

    // The rest is only for clone.

    io: Io = undefined,
    /// The open source directory, and its path.
    src: os.fd_t = undefined,
    src_path: []const u8 = undefined,
    /// See Options.
    count: bool = undefined,
    /// Why it failed.
    err: Error = undefined,

    /// The longest name on APFS is one byte less.
    pub const max_current = 256;

    const allocator = std.heap.page_allocator;

    /// Larger directories are not cloned in one call.
    const max_whole_entries = 64 << 10;

    const Outcome = enum { done, failed, remove };

    /// Too large for some threads' stacks.
    const Work = struct {
        files: os.Files,
        dirs: Dirs,
        /// The same, for reading a directory's clone meanwhile.
        checked_files: if (os.clones_directories) os.Files else void,
        checked_dirs: Dirs,
        plan: Plan,

        /// Leaves the buffers undefined. Assigning .{} would copy them from the
        /// library, which would have to include them.
        fn init(work: *Work) void {
            work.dirs = .{};
            work.checked_dirs = .{};
            work.plan = .{};
        }
    };

    /// Where something is, for diagnostics: an entry called name, in the
    /// directory at the path below, in the source or the snapshot.
    const Location = struct {
        n: *Creator,
        /// Parts of the path before below.
        above: [2][]const u8 = .{ "", "" },
        below: []const u8 = "",
        name: []const u8 = "",

        const Side = enum { src, dst };

        /// Records that err is about this, and returns err.
        fn fail(at: Location, side: Side, err: Error) Error {
            const n = at.n;
            const root: [3][]const u8 = switch (side) {
                .src => .{ n.src_path, "", "" },
                .dst => .{ n.remover.dir, n.remover.subdir, n.remover.root.name() },
            };
            return n.failed_path.fail(err, &(root ++ at.above ++ .{ at.below, at.name }));
        }

        fn in(parent: Location, name: []const u8) Location {
            var at = parent;
            at.name = name;
            return at;
        }
    };

    pub fn create() error{OutOfMemory}!*Creator {
        const n = try allocator.create(Creator);
        n.* = .{};
        return n;
    }

    /// Frees n, and the path in clone's diagnostics.
    pub fn destroy(n: *Creator) void {
        n.remover.failed_path.deinit();
        n.failed_path.deinit();
        allocator.destroy(n);
    }

    /// Clones everything in project, except snapshots, to a new one with this
    /// ID. Creates the directory that it goes in if necessary. If it fails or is
    /// canceled, it removes the new snapshot, which it cannot be canceled
    /// from. If that fails too, left_behind is set. Call this only once.
    pub fn clone(
        n: *Creator,
        io: Io,
        project: []const u8,
        id: []const u8,
        options: Options,
        diagnostics: ?*Diagnostics,
    ) Error!void {
        if (diagnostics) |d| d.* = .{};
        var left_behind = false;
        errdefer if (diagnostics) |d| {
            d.* = .{ .path = n.failed_path.bytes, .left_behind = left_behind };
        };
        const fail = &n.failed_path;
        var name_buf: snapshots.NameBuf = undefined;
        const name = snapshots.nameFor(id, &name_buf) catch |err| return fail.fail(err, &.{id});
        var src_buf: [clonefile.max_path]u8 = undefined;
        const src_path = clonefile.terminate(project, &src_buf) catch |err| return fail.fail(err, &.{project});
        var dir_buf: [clonefile.max_path]u8 = undefined;
        const dir = if (options.dir) |dir|
            clonefile.terminate(dir, &dir_buf) catch |err| return fail.fail(err, &.{dir})
        else
            null;

        n.src = os.openDir(os.cwd, src_path) catch |err| return fail.fail(err, &.{project});
        defer os.close(n.src);
        const parent = if (dir) |path|
            snapshots.openOrCreate(os.cwd, path) catch |err| return fail.fail(err, &.{path})
        else
            snapshots.openOrCreate(n.src, snapshots.project_dir) catch |err|
                return fail.fail(err, &.{ project, snapshots.project_dir });
        n.io = io;
        n.src_path = project;
        n.count = options.count;
        try n.remover.init(dir orelse project, .{ .parent = parent, .nested = dir == null }, name);
        defer n.remover.deinit();

        const outcome = n.createSnapshot();
        if (outcome == .done) return;
        if (outcome == .remove) {
            n.setPhase(.removing, "");
            // So that it is not left behind. Even its workers are not canceled.
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            // What stopped it from being removed is not reported, but
            // deleting it will.
            n.remover.run(io) catch {};
            left_behind = !n.remover.done.load(.acquire);
        }
        if (n.err == error.Canceled)
            return fail.fail(error.Canceled, &.{ n.remover.dir, n.remover.subdir, name });
        return n.err;
    }

    /// Gets its progress. This can be called at any time before destroy.
    /// current_buf is for the name of the current directory, which is cut off
    /// if it does not fit. max_current is always enough.
    pub fn progress(n: *Creator, current_buf: []u8) Progress {
        n.lockProgress();
        const phase = n.phase;
        const current = current_buf[0..@min(n.current_len, current_buf.len)];
        @memcpy(current, n.current[0..current.len]);
        n.progress_lock.unlock();
        return .{
            .phase = phase,
            .current = current,
            .cloned = n.cloned.load(.monotonic),
            .cloned_size = n.cloned_size.load(.monotonic),
            .total = if (n.total_known.load(.acquire)) n.total.load(.monotonic) else null,
            .added_size = if (n.added_known.load(.acquire)) n.added.load(.monotonic) else null,
            .whole = n.whole.load(.monotonic),
            .removed = n.remover.progress(),
        };
    }

    fn lockProgress(n: *Creator) void {
        while (!n.progress_lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn setPhase(n: *Creator, phase: Phase, name: []const u8) void {
        n.lockProgress();
        defer n.progress_lock.unlock();
        n.phase = phase;
        n.current_len = @min(name.len, n.current.len);
        @memcpy(n.current[0..n.current_len], name[0..n.current_len]);
    }

    fn add(n: *Creator, size: u64) void {
        _ = n.cloned.fetchAdd(1, .monotonic);
        _ = n.cloned_size.fetchAdd(size, .monotonic);
    }

    fn checkCanceled(n: *const Creator) error{Canceled}!void {
        try n.io.checkCancel();
    }

    /// Returns remove, rather than failed, once there is something to remove.
    fn createSnapshot(n: *Creator) Outcome {
        const work = allocator.create(Work) catch |err| {
            n.err = err;
            return .failed;
        };
        work.init();
        defer {
            work.dirs.deinit();
            work.checked_dirs.deinit();
            work.plan.deinit();
            allocator.destroy(work);
        }
        const parent = n.remover.base;
        const name = n.remover.root.name();

        const before = os.freeSpace(parent);
        // Others cannot use it until its mode is set, at the end.
        os.mkdir(parent, name, 0o700) catch |err| {
            n.err = n.location().fail(.dst, err);
            return .failed;
        };
        n.fill(work, parent, name) catch |err| {
            n.err = err;
            return .remove;
        };
        const after = os.freeSpace(parent);
        if (before != null and after != null and before.? >= after.?) {
            n.added.store(before.? - after.?, .monotonic);
            n.added_known.store(true, .release);
        }
        return .done;
    }

    fn fill(n: *Creator, work: *Work, parent: os.fd_t, name: Path) Error!void {
        const dst = os.openBeneath(parent, name) catch |err| return n.location().fail(.dst, err);
        defer os.close(dst);
        work.plan.whole = os.clones_directories and os.clonesDirectories(n.src);
        n.whole.store(work.plan.whole, .monotonic);
        if (work.plan.whole or n.count) {
            n.setPhase(.counting, "");
            try n.scan(work);
        }
        n.setPhase(.cloning, "");
        try n.cloneAll(work, dst);
    }

    fn location(n: *Creator) Location {
        return .{ .n = n };
    }

    /// Opens the directory at index in dirs, beneath base, and sets at.below
    /// to its path, which is valid until this is called again.
    fn open(base: os.fd_t, dirs: *Dirs, index: usize, side: Location.Side, at: *Location) Error!os.fd_t {
        const path = try dirs.path(index);
        at.below = if (index == 0) "" else path;
        return sys.openBeneath(base, path) catch |err| at.fail(side, err);
    }

    /// The returned name is valid until the next call.
    fn next(n: *Creator, files: *os.Files, side: Location.Side, at: Location) Error!?os.Files.File {
        try n.checkCanceled();
        return files.next() catch |err| at.fail(side, err);
    }

    /// Counts what there is to clone, and plans how to.
    fn scan(n: *Creator, work: *Work) Error!void {
        const dirs = &work.dirs;
        const files = &work.files;
        var total: u64 = 0;
        try dirs.push(0, "");
        while (dirs.last()) |index| {
            if (dirs.at(index).entered) {
                const dir = dirs.at(index).*;
                if (dir.entries > max_whole_entries) work.plan.exclude(dirs, index);
                if (index > 0) dirs.at(dir.parent).entries += dir.entries;
                dirs.pop();
                continue;
            }
            dirs.at(index).entered = true;
            var at = n.location();
            const fd = try open(n.src, dirs, index, .src, &at);
            files.init(fd, .types) catch |err| return at.fail(.src, err);
            defer files.deinit();
            while (try n.next(files, .src, at)) |file| {
                if (isSnapshot(file)) {
                    work.plan.exclude(dirs, index);
                    continue;
                }
                total += 1;
                dirs.at(index).entries += 1;
                var affected = index;
                switch (file.type) {
                    .regular, .link => {},
                    .directory => {
                        try dirs.push(index, file.name);
                        affected = dirs.last().?;
                    },
                    .other => return at.in(file.name).fail(.src, error.UnsupportedFileType),
                }
                if (!file.ordinary) work.plan.exclude(dirs, affected);
            }
        }
        n.total.store(total, .monotonic);
        n.total_known.store(true, .release);
    }

    /// Clones everything in the source into dst.
    fn cloneAll(n: *Creator, work: *Work, dst: os.fd_t) Error!void {
        const dirs = &work.dirs;
        try dirs.push(0, "");
        while (dirs.last()) |index| {
            try n.checkCanceled();
            var at = n.location();
            if (dirs.at(index).entered) {
                // Adding what is in it changed its modification time, and its
                // mode may not allow that.
                const fd = try open(dst, dirs, index, .dst, &at);
                defer os.close(fd);
                dirs.at(index).attributes.set(fd) catch |err| return at.fail(.dst, err);
                if (index > 0) n.add(0);
                dirs.pop();
                continue;
            }
            const src_fd = try open(n.src, dirs, index, .src, &at);
            work.files.init(src_fd, .types) catch |err| return at.fail(.src, err);
            defer work.files.deinit();
            const dst_fd = try open(dst, dirs, index, .dst, &at);
            defer os.close(dst_fd);
            dirs.at(index).attributes = os.Attributes.of(src_fd) catch |err| return at.fail(.src, err);
            dirs.at(index).entered = true;
            try n.cloneEntries(work, index, src_fd, dst_fd, at);
        }
    }

    fn cloneEntries(
        n: *Creator,
        work: *Work,
        index: usize,
        src_fd: os.fd_t,
        dst_fd: os.fd_t,
        parent: Location,
    ) Error!void {
        while (try n.next(&work.files, .src, parent)) |file| {
            if (isSnapshot(file)) continue;
            const at = parent.in(file.name);
            switch (file.type) {
                .regular => n.add(os.cloneFile(src_fd, dst_fd, file) catch |err| return at.fail(.src, err)),
                .link => {
                    os.cloneLink(src_fd, dst_fd, file.name) catch |err| return at.fail(.src, err);
                    n.add(0);
                },
                .directory => {
                    if (os.clones_directories and
                        work.plan.allows(&work.dirs, index, file.name) and
                        try n.cloneWhole(work, src_fd, dst_fd, file.name, at)) continue;
                    os.mkdir(dst_fd, file.name, 0o700) catch |err| return at.fail(.dst, err);
                    try work.dirs.push(index, file.name);
                },
                .other => return parent.in(file.name).fail(.src, error.UnsupportedFileType),
            }
        }
    }

    /// Clones a directory in one call. Returns false if it cannot be, and
    /// nothing was created.
    fn cloneWhole(
        n: *Creator,
        work: *Work,
        src_dir: os.fd_t,
        dst_dir: os.fd_t,
        name: Path,
        at: Location,
    ) Error!bool {
        const src = os.openBeneath(src_dir, name) catch |err| return at.fail(.src, err);
        defer os.close(src);
        const attributes = os.Attributes.of(src) catch |err| return at.fail(.src, err);
        if (!attributes.ordinary) return false;
        n.setPhase(.cloning, name);
        defer n.setPhase(.cloning, "");
        if (!(os.cloneDirectory(src, dst_dir, name) catch |err| return at.fail(.src, err))) {
            // Others would not be either.
            work.plan.whole = false;
            return false;
        }
        n.setPhase(.checking, name);
        n.add(0);
        const dst = os.openBeneath(dst_dir, name) catch |err| return at.fail(.dst, err);
        defer os.close(dst);
        try n.check(work, src, dst, at);
        return true;
    }

    /// Adds up what is in a directory that was cloned in one call. Removes
    /// snapshots that were added to it since planning, and corrects the
    /// attributes of directories.
    fn check(n: *Creator, work: *Work, src: os.fd_t, dst: os.fd_t, whole: Location) Error!void {
        const dirs = &work.checked_dirs;
        const files = &work.checked_files;
        try dirs.push(0, "");
        while (dirs.last()) |index| {
            try n.checkCanceled();
            var at = whole;
            at.above = .{ whole.below, whole.name };
            at.name = "";
            if (dirs.at(index).entered) {
                if (dirs.at(index).unfinished) {
                    const fd = try open(dst, dirs, index, .dst, &at);
                    defer os.close(fd);
                    dirs.at(index).attributes.set(fd) catch |err| return at.fail(.dst, err);
                }
                dirs.pop();
                continue;
            }
            if (dirs.at(index).excluded) {
                try removeSnapshot(dirs, index, dst, &at);
                dirs.pop();
                continue;
            }
            const dst_fd = try open(dst, dirs, index, .dst, &at);
            files.init(dst_fd, .sizes) catch |err| return at.fail(.dst, err);
            defer files.deinit();
            const wanted = try attributesBeneath(src, dirs, index, at);
            dirs.at(index).attributes = wanted;
            dirs.at(index).entered = true;
            while (try n.next(files, .dst, at)) |file| {
                if (isSnapshot(file)) {
                    try dirs.push(index, file.name);
                    dirs.at(dirs.last().?).excluded = true;
                    dirs.at(index).unfinished = true;
                    continue;
                }
                n.add(file.size);
                switch (file.type) {
                    .regular, .link => {},
                    .directory => try dirs.push(index, file.name),
                    .other => return at.in(file.name).fail(.dst, error.UnsupportedFileType),
                }
            }
            if (dirs.at(index).unfinished) continue;
            // Nothing else changes its time, so this saves opening it again.
            const current = os.Attributes.of(dst_fd) catch |err| return at.fail(.dst, err);
            if (current.mode != wanted.mode) {
                dirs.at(index).unfinished = true;
            } else if (!current.sameTime(wanted)) {
                wanted.setTime(dst_fd) catch |err| return at.fail(.dst, err);
            }
        }
    }

    /// The attributes of the directory at index in dirs, beneath the source's
    /// base. at is where it is.
    fn attributesBeneath(base: os.fd_t, dirs: *Dirs, index: usize, at: Location) Error!os.Attributes {
        const path = try dirs.path(index);
        if (path.len < os.max_path)
            return os.Attributes.ofBeneath(base, path) catch |err| at.fail(.src, err);
        var here = at;
        const fd = try open(base, dirs, index, .src, &here);
        defer os.close(fd);
        return os.Attributes.of(fd) catch |err| here.fail(.src, err);
    }

    /// Removes the directory at index, beneath dst. Its parent's attributes
    /// have to be corrected afterwards.
    fn removeSnapshot(dirs: *Dirs, index: usize, dst: os.fd_t, at: *Location) Error!void {
        const parent = try open(dst, dirs, dirs.at(index).parent, .dst, at);
        os.makeWritable(parent) catch |err| {
            os.close(parent);
            return at.fail(.dst, err);
        };
        var remover: Remover = .{};
        defer remover.failed_path.deinit();
        try remover.init("", .{ .parent = parent, .nested = false }, dirs.name(index));
        defer remover.deinit();
        // Its path starts with the snapshot's name.
        remover.run(at.n.io) catch |err| return at.in(remover.failed_path.bytes).fail(.dst, err);
    }
};

/// Snapshots are left out, at any depth. This includes the new one, if it is
/// in its own source.
fn isSnapshot(file: os.Files.File) bool {
    return file.type == .directory and std.mem.endsWith(u8, file.name, snapshots.suffix);
}

/// Which directories cannot be cloned in one call.
const Plan = struct {
    /// Whether any can be.
    whole: bool = false,
    /// Their hashes. If two directories have the same one, at worst one of
    /// them is cloned a file at a time too, which gives the same result.
    excluded: std.AutoHashMapUnmanaged(u64, void) = .empty,

    const allocator = std.heap.page_allocator;

    /// If there are more, none are cloned in one call.
    const max_excluded = 4096;

    fn deinit(plan: *Plan) void {
        plan.excluded.deinit(allocator);
    }

    /// Excludes a directory and all that it is in.
    fn exclude(plan: *Plan, dirs: *Dirs, first: usize) void {
        if (!plan.whole) return;
        var index = first;
        while (!plan.excluded.contains(dirs.at(index).hash)) {
            if (plan.excluded.count() == max_excluded) {
                plan.whole = false;
                return;
            }
            plan.excluded.put(allocator, dirs.at(index).hash, {}) catch {
                plan.whole = false;
                return;
            };
            // If it was already excluded, so is the rest.
            if (index == 0) return;
            index = dirs.at(index).parent;
        }
    }

    fn allows(plan: *const Plan, dirs: *Dirs, parent: usize, name: []const u8) bool {
        return plan.whole and !plan.excluded.contains(hashOf(dirs.at(parent).hash, name));
    }
};

/// Identifies a directory by the names in its path.
fn hashOf(parent: u64, name: []const u8) u64 {
    return std.hash.Wyhash.hash(parent, name);
}

/// Directories left to handle, starting with the last. Each is after the one
/// that it is in, which stays until everything in it has been handled. Keeping
/// them here rather than in nested calls and open directories means that deep
/// trees cannot overflow the stack or use up the process's files.
const Dirs = struct {
    items: std.ArrayList(Dir) = .empty,
    /// Each with a zero after it.
    names: std.ArrayList(u8) = .empty,
    path_buf: std.ArrayList(u8) = .empty,

    const allocator = std.heap.page_allocator;

    const Dir = struct {
        /// The directory that it is in. The root's is itself.
        parent: usize,
        name_start: usize,
        hash: u64,
        /// How many entries are in it, at any depth, when planning.
        entries: u64 = 0,
        /// Whether it was read, which leaves only finishing it.
        entered: bool = false,
        /// Whether it is to be removed instead.
        excluded: bool = false,
        /// Whether its attributes have to be set once it is done, when
        /// checking.
        unfinished: bool = false,
        attributes: os.Attributes = undefined,
    };

    fn deinit(dirs: *Dirs) void {
        dirs.items.deinit(allocator);
        dirs.names.deinit(allocator);
        dirs.path_buf.deinit(allocator);
    }

    /// The first is the root, whose name is not used.
    fn push(dirs: *Dirs, parent: usize, bytes: []const u8) error{OutOfMemory}!void {
        const hash = if (dirs.items.items.len == 0) 0 else hashOf(dirs.at(parent).hash, bytes);
        try dirs.names.ensureUnusedCapacity(allocator, bytes.len + 1);
        try dirs.items.append(allocator, .{
            .parent = parent,
            .name_start = dirs.names.items.len,
            .hash = hash,
        });
        dirs.names.appendSliceAssumeCapacity(bytes);
        dirs.names.appendAssumeCapacity(0);
    }

    fn pop(dirs: *Dirs) void {
        const dir = dirs.items.pop().?;
        dirs.names.shrinkRetainingCapacity(dir.name_start);
    }

    fn last(dirs: *const Dirs) ?usize {
        return if (dirs.items.items.len == 0) null else dirs.items.items.len - 1;
    }

    /// Valid until the next push.
    fn at(dirs: *Dirs, index: usize) *Dir {
        return &dirs.items.items[index];
    }

    /// Valid until the next push.
    fn name(dirs: *Dirs, index: usize) Path {
        const bytes = dirs.names.items[dirs.at(index).name_start..];
        return bytes[0..std.mem.indexOfScalar(u8, bytes, 0).? :0];
    }

    /// Its path in the root, which is "." for the root itself. Valid until the
    /// next call.
    fn path(dirs: *Dirs, index: usize) error{OutOfMemory}![:0]u8 {
        var len: usize = 0;
        var i = index;
        while (i > 0) : (i = dirs.at(i).parent) len += dirs.name(i).len + 1;
        try dirs.path_buf.resize(allocator, @max(len, 2));
        const buf = dirs.path_buf.items;
        if (index == 0) buf[0] = '.';
        var end = buf.len - 1;
        buf[end] = 0;
        i = index;
        while (i > 0) : (i = dirs.at(i).parent) {
            if (i != index) {
                end -= 1;
                buf[end] = '/';
            }
            const bytes = dirs.name(i);
            end -= bytes.len;
            @memcpy(buf[end..][0..bytes.len], bytes);
        }
        return buf[0 .. buf.len - 1 :0];
    }
};
