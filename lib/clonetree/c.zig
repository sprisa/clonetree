//! libclonetree for C, which Rust and other languages can call, and which the
//! Node addon, node.zig, calls from Zig. Functions that can fail return 0, or a
//! code for an error, which clonetree_error_name names, and fill in their
//! diagnostics. Paths that they take end in a 0 byte. Strings that they pass to
//! callbacks do not, and are only valid during the call.
//!
//! clonetree_new, clonetree_info and clonetree_delete run on threads of their
//! own, and return once they are done. Meanwhile, from the thread that called
//! them, they call their progress callback about 20 times a second, and stop
//! if cancel becomes true or the callback returns false.

const std = @import("std");
const clonetree = @import("clonetree.zig");

comptime {
    _ = @import("stack_probe");
}

const Io = std.Io;
const Error = clonetree.Error;
const allocator = std.heap.c_allocator;

const errors = @typeInfo(Error).error_set.error_names.?;

fn code(err: Error) c_int {
    inline for (errors, 1..) |name, i| {
        if (err == @field(Error, name)) return i;
    }
    unreachable;
}

/// The name of an error's code, such as "FileNotFound", or null if there is no
/// such code.
pub export fn clonetree_error_name(c: c_int) ?[*:0]const u8 {
    inline for (errors, 1..) |name, i| {
        if (c == i) return name;
    }
    return null;
}

pub const String = extern struct {
    ptr: [*]const u8,
    len: usize,

    fn of(s: []const u8) String {
        return .{ .ptr = s.ptr, .len = s.len };
    }
};

pub const Snapshot = extern struct {
    id: String,
    path: String,

    fn of(s: clonetree.Snapshot) Snapshot {
        return .{ .id = .of(s.id), .path = .of(s.path) };
    }
};

pub const Diagnostics = extern struct {
    /// What it failed on, or an invalid ID, cut off if it is longer.
    path: [4096]u8,
    path_len: usize,
    /// Whether part of a snapshot remains. Deleting it again removes the rest.
    left_behind: bool,

    fn set(d: *Diagnostics, from: clonetree.Diagnostics) void {
        d.path_len = @min(from.path.len, d.path.len);
        @memcpy(d.path[0..d.path_len], from.path[0..d.path_len]);
        d.left_behind = from.left_behind;
    }
};

pub const Cancel = std.atomic.Value(bool);

/// Lists the snapshots in dir or its clonetree directory, as clonetree.list
/// does, calling each with every one.
pub export fn clonetree_list(
    dir: [*:0]const u8,
    each: *const fn (*const Snapshot, ?*anyopaque) callconv(.c) void,
    context: ?*anyopaque,
    diagnostics: *Diagnostics,
) c_int {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var d: clonetree.Diagnostics = .{};
    defer diagnostics.set(d);
    const snapshots = clonetree.list(arena.allocator(), std.mem.span(dir), &d) catch |err| return code(err);
    for (snapshots) |s| each(&.of(s), context);
    return 0;
}

pub const UsageEntry = extern struct {
    path: String,
    directory: bool,
    private_size: u64,
    missing_size: u64,
    missing_size_known: bool,
};

/// Finds what uses the most in the snapshot with this ID, as clonetree.usage
/// does, calling each with every entry, and setting private_size to the
/// snapshot's. It reads the whole snapshot, on the thread that called it.
pub export fn clonetree_usage(
    dir: [*:0]const u8,
    id: [*:0]const u8,
    each: *const fn (*const UsageEntry, ?*anyopaque) callconv(.c) void,
    context: ?*anyopaque,
    private_size: *u64,
    diagnostics: *Diagnostics,
) c_int {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var d: clonetree.Diagnostics = .{};
    defer diagnostics.set(d);
    const io = Io.Threaded.global_single_threaded.io();
    const usage = clonetree.usage(arena.allocator(), io, std.mem.span(dir), std.mem.span(id), &d) catch |err| return code(err);
    for (usage.entries) |entry| each(&.{
        .path = .of(entry.path),
        .directory = entry.directory,
        .private_size = entry.private_size,
        .missing_size = entry.missing_size orelse 0,
        .missing_size_known = entry.missing_size != null,
    }, context);
    private_size.* = usage.private_size;
    return 0;
}

pub const CompactedEntry = extern struct {
    path: String,
    directory: bool,
    size: u64,
};

pub const CompactedSnapshot = extern struct {
    id: String,
    files: u64,
    size: u64,
    entries: [*]const CompactedEntry,
    entries_len: usize,
};

/// Compacts the snapshots in dir, as clonetree.compact does, on threads of its
/// own, and then calls each with every one that it did something in. If dry_run
/// is true, it changes nothing.
pub export fn clonetree_compact(
    dir: [*:0]const u8,
    dry_run: bool,
    each: *const fn (*const CompactedSnapshot, ?*anyopaque) callconv(.c) void,
    context: ?*anyopaque,
    diagnostics: *Diagnostics,
) c_int {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var d: clonetree.Diagnostics = .{};
    defer diagnostics.set(d);
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const compacted = clonetree.compact(arena.allocator(), threaded.io(), std.mem.span(dir), .{ .dry_run = dry_run }, &d) catch |err| return code(err);
    for (compacted) |snapshot| {
        var entries: [10]CompactedEntry = undefined; // It never has more.
        for (snapshot.entries, entries[0..snapshot.entries.len]) |entry, *e|
            e.* = .{ .path = .of(entry.path), .directory = entry.directory, .size = entry.size };
        each(&.{
            .id = .of(snapshot.id),
            .files = snapshot.files,
            .size = snapshot.size,
            .entries = &entries,
            .entries_len = snapshot.entries.len,
        }, context);
    }
    return 0;
}

pub const NewProgress = extern struct {
    /// Waiting, counting, cloning, checking or removing, from 0.
    phase: u8,
    current: String,
    cloned: u64,
    cloned_size: u64,
    total: u64,
    total_known: bool,
    added_size: u64,
    added_size_known: bool,
    whole: bool,
    removed: u64,

    fn of(p: clonetree.Progress) NewProgress {
        return .{
            .phase = @backingInt(p.phase),
            .current = .of(p.current),
            .cloned = p.cloned,
            .cloned_size = p.cloned_size,
            .total = p.total orelse 0,
            .total_known = p.total != null,
            .added_size = p.added_size orelse 0,
            .added_size_known = p.added_size != null,
            .whole = p.whole,
            .removed = p.removed,
        };
    }
};

pub const Created = extern struct {
    /// How many files, directories and symlinks are in it.
    entries: u64,
    /// The size of its files.
    size: u64,
    added_size: u64,
    added_size_known: bool,
};

/// Clones project, except snapshots, to a new snapshot with this ID, as
/// clonetree.Creator.clone does. dir, if not null, is the directory to create
/// it in. If progress is not null, it counts what there is to clone first.
pub export fn clonetree_new(
    project: [*:0]const u8,
    id: [*:0]const u8,
    dir: ?[*:0]const u8,
    progress: ?*const fn (*const NewProgress, ?*anyopaque) callconv(.c) bool,
    context: ?*anyopaque,
    cancel: ?*const Cancel,
    created: *Created,
    diagnostics: *Diagnostics,
) c_int {
    const creator = clonetree.Creator.create() catch return code(error.OutOfMemory);
    defer creator.destroy();
    var d: clonetree.Diagnostics = .{};
    defer diagnostics.set(d);
    var current: [256]u8 = undefined; // The longest name is shorter.
    const options: clonetree.CreateOptions = .{ .dir = if (dir) |s| std.mem.span(s) else null, .count = progress != null };
    const Report = struct {
        creator: *clonetree.Creator,
        current: []u8,
        progress: ?*const fn (*const NewProgress, ?*anyopaque) callconv(.c) bool,
        context: ?*anyopaque,

        fn call(r: @This(), _: bool) bool {
            const f = r.progress orelse return true;
            return f(&.of(r.creator.progress(r.current)), r.context);
        }
    };
    const Job = struct {
        creator: *clonetree.Creator,
        project: []const u8,
        id: []const u8,
        options: clonetree.CreateOptions,
        d: *clonetree.Diagnostics,

        fn go(j: @This(), io: Io) Error!void {
            return j.creator.clone(io, j.project, j.id, j.options, j.d);
        }
    };
    const job: Job = .{ .creator = creator, .project = std.mem.span(project), .id = std.mem.span(id), .options = options, .d = &d };
    const report: Report = .{ .creator = creator, .current = &current, .progress = progress, .context = context };
    run(job, cancel, report) catch |err| return code(err);
    const last = creator.progress(&current);
    created.* = .{
        .entries = last.cloned,
        .size = last.cloned_size,
        .added_size = last.added_size orelse 0,
        .added_size_known = last.added_size != null,
    };
    return 0;
}

pub const Measured = extern struct {
    snapshot: Snapshot,
    /// Waiting, measuring, done or failed, from 0.
    state: u8,
    size: u64,
    private_size: u64,
    private_size_known: bool,
    entries: u64,
    elapsed_ns: u64,
};

/// Measures the snapshots that clonetree_list returns, as
/// clonetree.Measurer.measure does. If size_only is true, it leaves out private
/// sizes, which is faster. It calls report with every snapshot, once they are
/// found, about 20 times a second while it runs, and once more, with last true,
/// once it is done.
pub export fn clonetree_info(
    dir: [*:0]const u8,
    size_only: bool,
    report: *const fn ([*]const Measured, usize, bool, ?*anyopaque) callconv(.c) bool,
    context: ?*anyopaque,
    cancel: ?*const Cancel,
    diagnostics: *Diagnostics,
) c_int {
    const measurer = clonetree.Measurer.create() catch return code(error.OutOfMemory);
    defer measurer.destroy();
    var d: clonetree.Diagnostics = .{};
    defer diagnostics.set(d);
    const Report = struct {
        measurer: *clonetree.Measurer,
        report: *const fn ([*]const Measured, usize, bool, ?*anyopaque) callconv(.c) bool,
        context: ?*anyopaque,

        fn call(r: @This(), last: bool) bool {
            const found = r.measurer.found();
            if (found.len == 0 and !last) return true;
            const measured = allocator.alloc(Measured, found.len) catch return true;
            defer allocator.free(measured);
            for (found, measured, 0..) |s, *m, i| {
                const sizes = r.measurer.measured(i);
                m.* = .{
                    .snapshot = .of(s),
                    .state = @backingInt(sizes.state),
                    .size = sizes.size,
                    .private_size = sizes.private_size orelse 0,
                    .private_size_known = sizes.private_size != null,
                    .entries = sizes.entries,
                    .elapsed_ns = sizes.elapsed_ns,
                };
            }
            return r.report(measured.ptr, measured.len, last, r.context);
        }
    };
    const Job = struct {
        measurer: *clonetree.Measurer,
        dir: []const u8,
        options: clonetree.MeasureOptions,
        d: *clonetree.Diagnostics,

        fn go(j: @This(), io: Io) Error!void {
            return j.measurer.measure(io, j.dir, j.options, j.d);
        }
    };
    const job: Job = .{ .measurer = measurer, .dir = std.mem.span(dir), .options = .{ .size_only = size_only }, .d = &d };
    run(job, cancel, Report{ .measurer = measurer, .report = report, .context = context }) catch |err| return code(err);
    return 0;
}

/// Deletes the snapshot with this ID, as clonetree.Remover.delete does.
/// progress, if not null, gets how many files, directories and others it has
/// removed.
pub export fn clonetree_delete(
    dir: [*:0]const u8,
    id: [*:0]const u8,
    progress: ?*const fn (u64, ?*anyopaque) callconv(.c) bool,
    context: ?*anyopaque,
    cancel: ?*const Cancel,
    diagnostics: *Diagnostics,
) c_int {
    const remover = clonetree.Remover.create() catch return code(error.OutOfMemory);
    defer remover.destroy();
    var d: clonetree.Diagnostics = .{};
    defer diagnostics.set(d);
    const Report = struct {
        remover: *clonetree.Remover,
        progress: ?*const fn (u64, ?*anyopaque) callconv(.c) bool,
        context: ?*anyopaque,

        fn call(r: @This(), _: bool) bool {
            const f = r.progress orelse return true;
            return f(r.remover.progress(), r.context);
        }
    };
    const Job = struct {
        remover: *clonetree.Remover,
        dir: []const u8,
        id: []const u8,
        d: *clonetree.Diagnostics,

        fn go(j: @This(), io: Io) Error!void {
            return j.remover.delete(io, j.dir, j.id, j.d);
        }
    };
    const job: Job = .{ .remover = remover, .dir = std.mem.span(dir), .id = std.mem.span(id), .d = &d };
    const report: Report = .{ .remover = remover, .progress = progress, .context = context };
    run(job, cancel, report) catch |err| return code(err);
    return 0;
}

/// Runs job.go(io) on threads of its own. Meanwhile, from this thread, it calls
/// report.call(false) about every 50 ms, and cancels the job if cancel becomes
/// true or report.call returns false. Once the job has returned, it calls
/// report.call(true), and returns the job's result.
fn run(job: anytype, cancel: ?*const Cancel, report: anytype) Error!void {
    if (cancel) |c| if (c.load(.monotonic)) return error.Canceled;
    var threaded: Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var done: Io.Event = .unset;
    const Task = struct {
        fn run(j: @TypeOf(job), task_io: Io, d: *Io.Event) Error!void {
            defer d.set(task_io);
            return j.go(task_io);
        }
    };
    var future = io.concurrent(Task.run, .{ job, io, &done }) catch return error.SystemResources;

    // It wakes once the job is done, or after 10 ms, to check cancel, and
    // reports every fifth time.
    var waits: usize = 0;
    const result = while (true) {
        done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
        if (done.isSet()) break future.await(io);
        if (cancel) |c| if (c.load(.monotonic)) break future.cancel(io);
        waits += 1;
        if (waits % 5 == 0 and !report.call(false)) break future.cancel(io);
    };
    _ = report.call(true);
    return result;
}
