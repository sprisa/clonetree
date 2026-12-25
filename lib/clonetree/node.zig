//! libclonetree for Node, as the @clonetree/clonetree package's addon. Its
//! functions return promises, and run c.zig's functions on threads of their
//! own. Those report progress through napi.Operation, and stop when the cancel
//! flag, a byte in a shared typed array, becomes 1. JavaScript sets it once the
//! AbortSignal aborts, and the addon does if the progress callback throws.

const std = @import("std");
const napi = @import("napi");
const c = @import("c.zig");
const clonetree = @import("clonetree.zig");

const allocator = std.heap.c_allocator;

const exports = struct {
    /// new(project, id, dir, onProgress, cancel)
    pub fn new(env: napi.Env, cb: napi.CallbackInfo) callconv(.c) napi.Value {
        const argv = napi.args(5, env, cb);
        var job: New = .{};
        if (!job.init(env, argv)) {
            job.deinit(env);
            return null;
        }
        return napi.Operation(New).start(env, job, argv[3]);
    }

    /// list(dir)
    pub fn list(env: napi.Env, cb: napi.CallbackInfo) callconv(.c) napi.Value {
        const argv = napi.args(1, env, cb);
        const dir = napi.path(env, argv[0]) orelse return null;
        return napi.Operation(List).start(env, .{ .dir = dir }, null);
    }

    /// usage(dir, id)
    pub fn usage(env: napi.Env, cb: napi.CallbackInfo) callconv(.c) napi.Value {
        const argv = napi.args(2, env, cb);
        const dir = napi.path(env, argv[0]) orelse return null;
        const id = napi.cString(env, argv[1], "InvalidId") orelse {
            allocator.free(dir);
            return null;
        };
        return napi.Operation(Usage).start(env, .{ .dir = dir, .id = id }, null);
    }

    /// compact(dir, dryRun)
    pub fn compact(env: napi.Env, cb: napi.CallbackInfo) callconv(.c) napi.Value {
        const argv = napi.args(2, env, cb);
        var dry_run = true;
        _ = napi.napi_get_value_bool(env, argv[1], &dry_run);
        const dir = napi.path(env, argv[0]) orelse return null;
        return napi.Operation(Compact).start(env, .{ .dir = dir, .dry_run = dry_run }, null);
    }

    /// info(dir, sizeOnly, onProgress, cancel)
    pub fn info(env: napi.Env, cb: napi.CallbackInfo) callconv(.c) napi.Value {
        const argv = napi.args(4, env, cb);
        var job: Info = .{};
        if (!job.init(env, argv)) {
            job.deinit(env);
            return null;
        }
        return napi.Operation(Info).start(env, job, argv[2]);
    }

    /// delete(dir, id, onProgress, cancel)
    pub fn delete(env: napi.Env, cb: napi.CallbackInfo) callconv(.c) napi.Value {
        const argv = napi.args(4, env, cb);
        var job: Delete = .{};
        if (!job.init(env, argv)) {
            job.deinit(env);
            return null;
        }
        return napi.Operation(Delete).start(env, job, argv[2]);
    }

    /// The names of the errors that the functions can reject with, for the
    /// tests.
    pub fn errorNames(env: napi.Env, _: napi.CallbackInfo) callconv(.c) napi.Value {
        return napi.errorNames(env, clonetree.Error);
    }
};

/// What every job but List has: a cancel flag, and what c.zig fails with.
const Common = struct {
    cancel: ?*c.Cancel = null,
    cancel_ref: napi.Ref = null,
    code: c_int = 0,
    d: c.Diagnostics = std.mem.zeroes(c.Diagnostics),

    fn initCancel(common: *Common, env: napi.Env, value: napi.Value) bool {
        common.cancel = napi.cancelFlag(env, value, &common.cancel_ref) catch {
            _ = napi.napi_throw_type_error(env, null, "expected the cancel flag, a Uint8Array");
            return false;
        };
        return true;
    }

    fn stop(common: *Common) void {
        if (common.cancel) |flag| flag.store(true, .monotonic);
    }

    /// Rejects with the error, or resolves with value.
    fn settle(common: *Common, env: napi.Env, value: napi.Value) napi.Settled {
        if (common.code == 0) return .{ .resolve = value };
        return .{ .reject = failure(env, common.code, &common.d) };
    }

    fn deinit(common: *Common, env: napi.Env) void {
        if (env != null and common.cancel_ref != null) _ = napi.napi_delete_reference(env, common.cancel_ref);
    }
};

/// An Error with the error's name as its code, and the path that failed and
/// whether part of a snapshot remains, which its message says too, as Rust's
/// does.
fn failure(env: napi.Env, code: c_int, d: *const c.Diagnostics) napi.Value {
    const name = std.mem.span(c.clonetree_error_name(code) orelse "Unexpected");
    const path = d.path[0..d.path_len];
    const message = std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{
        path,
        if (path.len > 0) ": " else "",
        name,
        if (d.left_behind) "; part of the snapshot remains, which deleting it removes" else "",
    }) catch return napi.errorValue(env, "OutOfMemory");
    defer allocator.free(message);
    var err: napi.Value = null;
    _ = napi.napi_create_error(env, napi.string(env, name), napi.string(env, message), &err);
    if (path.len > 0) _ = napi.napi_set_named_property(env, err, "path", napi.string(env, path));
    _ = napi.napi_set_named_property(env, err, "leftBehind", napi.boolean(env, d.left_behind));
    return err;
}

fn free(s: ?[:0]u8) void {
    if (s) |x| allocator.free(x);
}

fn bytes(s: c.String) []const u8 {
    return if (s.len == 0) "" else s.ptr[0..s.len];
}

const New = struct {
    project: ?[:0]u8 = null,
    id: ?[:0]u8 = null,
    dir: ?[:0]u8 = null,
    progress_callback: bool = false,
    common: Common = .{},
    created: c.Created = std.mem.zeroes(c.Created),

    /// c.NewProgress, with its own copy of current.
    pub const Progress = struct {
        p: c.NewProgress,
        current: [256]u8,

        fn of(p: *const c.NewProgress) Progress {
            var copy: Progress = .{ .p = p.*, .current = undefined };
            const current = bytes(p.current);
            copy.p.current.len = @min(current.len, copy.current.len);
            @memcpy(copy.current[0..copy.p.current.len], current[0..copy.p.current.len]);
            return copy;
        }
    };

    fn init(job: *New, env: napi.Env, argv: [5]napi.Value) bool {
        job.project = napi.path(env, argv[0]) orelse return false;
        job.id = napi.cString(env, argv[1], "InvalidId") orelse return false;
        if (napi.typeOf(env, argv[2]) != .undefined) job.dir = napi.path(env, argv[2]) orelse return false;
        job.progress_callback = napi.typeOf(env, argv[3]) == .function;
        return job.common.initCancel(env, argv[4]);
    }

    pub fn run(job: *New, op: anytype) void {
        const Op = @TypeOf(op.*);
        const report = struct {
            fn call(p: *const c.NewProgress, context: ?*anyopaque) callconv(.c) bool {
                const o: *Op = @ptrCast(@alignCast(context));
                return o.report(.of(p));
            }
        }.call;
        // Without a callback, it does not count what there is to clone first.
        job.common.code = c.clonetree_new(
            job.project.?.ptr,
            job.id.?.ptr,
            if (job.dir) |d| d.ptr else null,
            if (job.progress_callback) &report else null,
            op,
            job.common.cancel,
            &job.created,
            &job.common.d,
        );
    }

    pub fn progress(_: *New, env: napi.Env, copy: *const Progress) napi.Value {
        const p = copy.p;
        return napi.object(env, .{
            .phase = napi.string(env, @tagName(@as(clonetree.Phase, @fromBackingInt(@intCast(p.phase))))),
            .current = napi.string(env, copy.current[0..p.current.len]),
            .cloned = napi.number(env, p.cloned),
            .clonedSize = napi.number(env, p.cloned_size),
            .total = napi.maybeNumber(env, p.total, p.total_known),
            .addedSize = napi.maybeNumber(env, p.added_size, p.added_size_known),
            .whole = napi.boolean(env, p.whole),
            .removed = napi.number(env, p.removed),
        });
    }

    pub fn stop(job: *New) void {
        job.common.stop();
    }

    pub fn settle(job: *New, env: napi.Env) napi.Settled {
        const created = job.created;
        return job.common.settle(env, napi.object(env, .{
            .entries = napi.number(env, created.entries),
            .size = napi.number(env, created.size),
            .addedSize = napi.maybeNumber(env, created.added_size, created.added_size_known),
        }));
    }

    pub fn deinit(job: *New, env: napi.Env) void {
        free(job.project);
        free(job.id);
        free(job.dir);
        job.common.deinit(env);
    }
};

/// A snapshot's ID and path, copied.
const Snapshot = struct {
    id: []u8,
    path: []u8,

    fn of(s: *const c.Snapshot) error{OutOfMemory}!Snapshot {
        const id = try allocator.dupe(u8, bytes(s.id));
        errdefer allocator.free(id);
        return .{ .id = id, .path = try allocator.dupe(u8, bytes(s.path)) };
    }

    fn value(env: napi.Env, s: anytype) napi.Value {
        return napi.object(env, .{ .id = napi.string(env, s.id), .path = napi.string(env, s.path) });
    }

    fn deinit(s: Snapshot) void {
        allocator.free(s.id);
        allocator.free(s.path);
    }
};

const List = struct {
    dir: [:0]u8,
    code: c_int = 0,
    d: c.Diagnostics = std.mem.zeroes(c.Diagnostics),
    snapshots: std.ArrayList(Snapshot) = .empty,
    out_of_memory: bool = false,

    pub const Progress = void;

    pub fn run(job: *List, _: anytype) void {
        job.code = c.clonetree_list(job.dir.ptr, each, job, &job.d);
    }

    fn each(s: *const c.Snapshot, context: ?*anyopaque) callconv(.c) void {
        const job: *List = @ptrCast(@alignCast(context));
        const snapshot = Snapshot.of(s) catch {
            job.out_of_memory = true;
            return;
        };
        job.snapshots.append(allocator, snapshot) catch {
            snapshot.deinit();
            job.out_of_memory = true;
        };
    }

    pub fn settle(job: *List, env: napi.Env) napi.Settled {
        if (job.code != 0) return .{ .reject = failure(env, job.code, &job.d) };
        if (job.out_of_memory) return .{ .reject = napi.errorValue(env, "OutOfMemory") };
        return .{ .resolve = napi.array(env, job.snapshots.items, Snapshot.value) };
    }

    pub fn deinit(job: *List, _: napi.Env) void {
        allocator.free(job.dir);
        for (job.snapshots.items) |s| s.deinit();
        job.snapshots.deinit(allocator);
    }
};

const Usage = struct {
    dir: [:0]u8,
    id: [:0]u8,
    arena: std.heap.ArenaAllocator = .init(allocator),
    code: c_int = 0,
    d: c.Diagnostics = std.mem.zeroes(c.Diagnostics),
    private_size: u64 = 0,
    /// Their paths are in arena.
    entries: std.ArrayList(c.UsageEntry) = .empty,
    out_of_memory: bool = false,

    pub const Progress = void;

    pub fn run(job: *Usage, _: anytype) void {
        job.code = c.clonetree_usage(job.dir.ptr, job.id.ptr, each, job, &job.private_size, &job.d);
    }

    fn each(e: *const c.UsageEntry, context: ?*anyopaque) callconv(.c) void {
        const job: *Usage = @ptrCast(@alignCast(context));
        job.add(e.*) catch {
            job.out_of_memory = true;
        };
    }

    fn add(job: *Usage, e: c.UsageEntry) error{OutOfMemory}!void {
        var entry = e;
        entry.path.ptr = (try job.arena.allocator().dupe(u8, bytes(e.path))).ptr;
        try job.entries.append(job.arena.allocator(), entry);
    }

    pub fn settle(job: *Usage, env: napi.Env) napi.Settled {
        if (job.code != 0) return .{ .reject = failure(env, job.code, &job.d) };
        if (job.out_of_memory) return .{ .reject = napi.errorValue(env, "OutOfMemory") };
        return .{ .resolve = napi.object(env, .{
            .privateSize = napi.number(env, job.private_size),
            .entries = napi.array(env, job.entries.items, entryValue),
        }) };
    }

    fn entryValue(env: napi.Env, e: *const c.UsageEntry) napi.Value {
        return napi.object(env, .{
            .path = napi.string(env, bytes(e.path)),
            .directory = napi.boolean(env, e.directory),
            .privateSize = napi.number(env, e.private_size),
            .missingSize = napi.maybeNumber(env, e.missing_size, e.missing_size_known),
        });
    }

    pub fn deinit(job: *Usage, _: napi.Env) void {
        allocator.free(job.dir);
        allocator.free(job.id);
        job.arena.deinit();
    }
};

const Compact = struct {
    dir: [:0]u8,
    dry_run: bool,
    arena: std.heap.ArenaAllocator = .init(allocator),
    code: c_int = 0,
    d: c.Diagnostics = std.mem.zeroes(c.Diagnostics),
    /// What they point to is in arena.
    snapshots: std.ArrayList(c.CompactedSnapshot) = .empty,
    out_of_memory: bool = false,

    pub const Progress = void;

    pub fn run(job: *Compact, _: anytype) void {
        job.code = c.clonetree_compact(job.dir.ptr, job.dry_run, each, job, &job.d);
    }

    fn each(s: *const c.CompactedSnapshot, context: ?*anyopaque) callconv(.c) void {
        const job: *Compact = @ptrCast(@alignCast(context));
        job.add(s.*) catch {
            job.out_of_memory = true;
        };
    }

    fn add(job: *Compact, s: c.CompactedSnapshot) error{OutOfMemory}!void {
        const arena = job.arena.allocator();
        var snapshot = s;
        snapshot.id.ptr = (try arena.dupe(u8, bytes(s.id))).ptr;
        const entries = try arena.dupe(c.CompactedEntry, s.entries[0..s.entries_len]);
        for (entries) |*entry| entry.path.ptr = (try arena.dupe(u8, bytes(entry.path))).ptr;
        snapshot.entries = entries.ptr;
        try job.snapshots.append(arena, snapshot);
    }

    pub fn settle(job: *Compact, env: napi.Env) napi.Settled {
        if (job.code != 0) return .{ .reject = failure(env, job.code, &job.d) };
        if (job.out_of_memory) return .{ .reject = napi.errorValue(env, "OutOfMemory") };
        return .{ .resolve = napi.array(env, job.snapshots.items, snapshotValue) };
    }

    fn snapshotValue(env: napi.Env, s: *const c.CompactedSnapshot) napi.Value {
        return napi.object(env, .{
            .id = napi.string(env, bytes(s.id)),
            .files = napi.number(env, s.files),
            .size = napi.number(env, s.size),
            .entries = napi.array(env, s.entries[0..s.entries_len], entryValue),
        });
    }

    fn entryValue(env: napi.Env, e: *const c.CompactedEntry) napi.Value {
        return napi.object(env, .{
            .path = napi.string(env, bytes(e.path)),
            .directory = napi.boolean(env, e.directory),
            .size = napi.number(env, e.size),
        });
    }

    pub fn deinit(job: *Compact, _: napi.Env) void {
        allocator.free(job.dir);
        job.arena.deinit();
    }
};

const Info = struct {
    dir: ?[:0]u8 = null,
    size_only: bool = false,
    common: Common = .{},
    /// The final report: the result.
    last: ?Infos = null,

    pub const Progress = Infos;

    fn init(job: *Info, env: napi.Env, argv: [4]napi.Value) bool {
        job.dir = napi.path(env, argv[0]) orelse return false;
        _ = napi.napi_get_value_bool(env, argv[1], &job.size_only);
        return job.common.initCancel(env, argv[3]);
    }

    pub fn run(job: *Info, op: anytype) void {
        const Op = @TypeOf(op.*);
        const report = struct {
            fn call(measured: [*]const c.Measured, len: usize, last: bool, context: ?*anyopaque) callconv(.c) bool {
                const o: *Op = @ptrCast(@alignCast(context));
                const all = if (len == 0) &[_]c.Measured{} else measured[0..len];
                if (last) o.job.last = Infos.of(all) catch null;
                if (!o.callback) return !o.stopped.load(.monotonic);
                return o.report(Infos.of(all) catch return true);
            }
        }.call;
        job.common.code = c.clonetree_info(job.dir.?.ptr, job.size_only, &report, op, job.common.cancel, &job.common.d);
    }

    pub fn progress(_: *Info, env: napi.Env, infos: *const Infos) napi.Value {
        return infos.value(env);
    }

    pub fn stop(job: *Info) void {
        job.common.stop();
    }

    pub fn settle(job: *Info, env: napi.Env) napi.Settled {
        const last = job.last orelse if (job.common.code == 0)
            return .{ .reject = napi.errorValue(env, "OutOfMemory") }
        else
            Infos{ .items = &.{}, .bytes = &.{} };
        return job.common.settle(env, last.value(env));
    }

    pub fn deinit(job: *Info, env: napi.Env) void {
        free(job.dir);
        if (job.last) |*last| last.deinit();
        job.common.deinit(env);
    }
};

/// Measured snapshots, with their own copies of their IDs and paths.
const Infos = struct {
    items: []Item,
    bytes: []u8,

    const Item = struct { id: []const u8, path: []const u8, m: c.Measured };

    fn of(measured: []const c.Measured) error{OutOfMemory}!Infos {
        var size: usize = 0;
        for (measured) |m| size += m.snapshot.id.len + m.snapshot.path.len;
        const all = try allocator.alloc(u8, size);
        errdefer allocator.free(all);
        const items = try allocator.alloc(Item, measured.len);
        var rest = all;
        for (measured, items) |m, *item| {
            item.* = .{ .id = take(&rest, bytes(m.snapshot.id)), .path = take(&rest, bytes(m.snapshot.path)), .m = m };
        }
        return .{ .items = items, .bytes = all };
    }

    fn take(rest: *[]u8, s: []const u8) []const u8 {
        const copy = rest.*[0..s.len];
        @memcpy(copy, s);
        rest.* = rest.*[s.len..];
        return copy;
    }

    fn value(infos: *const Infos, env: napi.Env) napi.Value {
        return napi.array(env, infos.items, itemValue);
    }

    fn itemValue(env: napi.Env, item: *const Item) napi.Value {
        const m = item.m;
        return napi.object(env, .{
            .snapshot = Snapshot.value(env, item),
            .state = napi.string(env, @tagName(@as(clonetree.State, @fromBackingInt(@intCast(m.state))))),
            .size = napi.number(env, m.size),
            .privateSize = napi.maybeNumber(env, m.private_size, m.private_size_known),
            .entries = napi.number(env, m.entries),
            .elapsedMs = napi.number(env, @as(f64, @floatFromInt(m.elapsed_ns)) / std.time.ns_per_ms),
        });
    }

    pub fn deinit(infos: *Infos) void {
        allocator.free(infos.items);
        allocator.free(infos.bytes);
    }
};

const Delete = struct {
    dir: ?[:0]u8 = null,
    id: ?[:0]u8 = null,
    progress_callback: bool = false,
    common: Common = .{},

    /// How many files, directories and others it has removed.
    pub const Progress = u64;

    fn init(job: *Delete, env: napi.Env, argv: [4]napi.Value) bool {
        job.dir = napi.path(env, argv[0]) orelse return false;
        job.id = napi.cString(env, argv[1], "InvalidId") orelse return false;
        job.progress_callback = napi.typeOf(env, argv[2]) == .function;
        return job.common.initCancel(env, argv[3]);
    }

    pub fn run(job: *Delete, op: anytype) void {
        const Op = @TypeOf(op.*);
        const report = struct {
            fn call(removed: u64, context: ?*anyopaque) callconv(.c) bool {
                const o: *Op = @ptrCast(@alignCast(context));
                return o.report(removed);
            }
        }.call;
        job.common.code = c.clonetree_delete(
            job.dir.?.ptr,
            job.id.?.ptr,
            if (job.progress_callback) &report else null,
            op,
            job.common.cancel,
            &job.common.d,
        );
    }

    pub fn progress(_: *Delete, env: napi.Env, removed: *const u64) napi.Value {
        return napi.number(env, removed.*);
    }

    pub fn stop(job: *Delete) void {
        job.common.stop();
    }

    pub fn settle(job: *Delete, env: napi.Env) napi.Settled {
        return job.common.settle(env, napi.undefinedValue(env));
    }

    pub fn deinit(job: *Delete, env: napi.Env) void {
        free(job.dir);
        free(job.id);
        job.common.deinit(env);
    }
};

export fn napi_register_module_v1(env: napi.Env, module_exports: napi.Value) napi.Value {
    return napi.register(exports, env, module_exports);
}

export fn node_api_module_get_api_version_v1() i32 {
    return napi.version;
}
