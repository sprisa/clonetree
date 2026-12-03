//! What the Node addons share: the Node-API functions they call, from
//! node_api.h, which the runtime that loads an addon provides, and Operation,
//! which runs a job on a thread of its own and settles a promise with it.

const std = @import("std");

const allocator = std.heap.c_allocator;

pub const Env = ?*opaque {};
pub const Value = ?*opaque {};
pub const CallbackInfo = ?*opaque {};
pub const Deferred = ?*opaque {};
pub const Tsfn = ?*opaque {};
pub const Ref = ?*opaque {};
pub const Status = c_int;
pub const ok: Status = 0;

pub const ValueType = enum(c_int) { undefined, null, boolean, number, string, symbol, object, function, external, bigint, _ };

pub const Callback = *const fn (Env, CallbackInfo) callconv(.c) Value;
pub const CallJs = *const fn (Env, Value, ?*anyopaque, ?*anyopaque) callconv(.c) void;
pub const Finalize = *const fn (Env, ?*anyopaque, ?*anyopaque) callconv(.c) void;

pub extern fn napi_create_function(env: Env, name: [*]const u8, len: usize, cb: Callback, data: ?*anyopaque, result: *Value) Status;
pub extern fn napi_get_cb_info(env: Env, info: CallbackInfo, argc: *usize, argv: [*]Value, this: ?*Value, data: ?*?*anyopaque) Status;
pub extern fn napi_set_named_property(env: Env, object: Value, name: [*:0]const u8, value: Value) Status;
pub extern fn napi_create_array_with_length(env: Env, length: usize, result: *Value) Status;
pub extern fn napi_set_element(env: Env, array: Value, index: u32, value: Value) Status;
pub extern fn napi_get_value_string_utf8(env: Env, value: Value, buf: ?[*]u8, bufsize: usize, result: ?*usize) Status;
pub extern fn napi_create_string_utf8(env: Env, str: [*]const u8, len: usize, result: *Value) Status;
pub extern fn napi_get_undefined(env: Env, result: *Value) Status;
pub extern fn napi_get_null(env: Env, result: *Value) Status;
pub extern fn napi_get_boolean(env: Env, value: bool, result: *Value) Status;
pub extern fn napi_get_value_bool(env: Env, value: Value, result: *bool) Status;
pub extern fn napi_create_double(env: Env, value: f64, result: *Value) Status;
pub extern fn napi_create_object(env: Env, result: *Value) Status;
pub extern fn napi_typeof(env: Env, value: Value, result: *ValueType) Status;
pub extern fn napi_get_typedarray_info(env: Env, typedarray: Value, type: ?*c_int, length: ?*usize, data: ?*?*anyopaque, arraybuffer: ?*Value, byte_offset: ?*usize) Status;
pub extern fn napi_create_error(env: Env, code: Value, msg: Value, result: *Value) Status;
pub extern fn napi_throw_error(env: Env, code: ?[*:0]const u8, msg: [*:0]const u8) Status;
pub extern fn napi_throw_type_error(env: Env, code: ?[*:0]const u8, msg: [*:0]const u8) Status;
pub extern fn napi_get_and_clear_last_exception(env: Env, result: *Value) Status;
pub extern fn napi_call_function(env: Env, recv: Value, func: Value, argc: usize, argv: [*]const Value, result: ?*Value) Status;
pub extern fn napi_create_promise(env: Env, deferred: *Deferred, promise: *Value) Status;
pub extern fn napi_resolve_deferred(env: Env, deferred: Deferred, value: Value) Status;
pub extern fn napi_reject_deferred(env: Env, deferred: Deferred, value: Value) Status;
pub extern fn napi_create_reference(env: Env, value: Value, initial: u32, result: *Ref) Status;
pub extern fn napi_get_reference_value(env: Env, ref: Ref, result: *Value) Status;
pub extern fn napi_delete_reference(env: Env, ref: Ref) Status;
pub extern fn napi_create_threadsafe_function(
    env: Env,
    func: Value,
    async_resource: Value,
    async_resource_name: Value,
    max_queue_size: usize,
    initial_thread_count: usize,
    thread_finalize_data: ?*anyopaque,
    thread_finalize_cb: ?Finalize,
    context: ?*anyopaque,
    call_js_cb: ?CallJs,
    result: *Tsfn,
) Status;
pub extern fn napi_call_threadsafe_function(func: Tsfn, data: ?*anyopaque, mode: c_int) Status;
pub extern fn napi_release_threadsafe_function(func: Tsfn, mode: c_int) Status;

/// The Node-API version that the addons need, which has threadsafe functions
/// without a JavaScript function.
pub const version = 8;

/// Exports the functions in Module, which take a callback's env and info, as
/// properties of exports with the same names.
pub fn register(comptime Module: type, env: Env, exports: Value) Value {
    inline for (@typeInfo(Module).@"struct".decl_names) |name| {
        var f: Value = null;
        _ = napi_create_function(env, name.ptr, name.len, @field(Module, name), null, &f);
        _ = napi_set_named_property(env, exports, name, f);
    }
    return exports;
}

/// Gets up to n arguments; missing ones are undefined.
pub fn args(comptime n: usize, env: Env, info: CallbackInfo) [n]Value {
    var argc: usize = n;
    var argv: [n]Value = @splat(null);
    _ = napi_get_cb_info(env, info, &argc, &argv, null, null);
    for (argv[argc..]) |*arg| arg.* = undefinedValue(env);
    return argv;
}

/// A JavaScript string, as a path that ends in a 0 byte. Throws BadPathName if
/// it has a 0 byte in it, and a TypeError if it is not a string.
pub fn path(env: Env, value: Value) ?[:0]u8 {
    return cString(env, value, "BadPathName");
}

/// A JavaScript string that ends in a 0 byte. Throws the error named zero if it
/// has a 0 byte in it, and a TypeError if it is not a string.
pub fn cString(env: Env, value: Value, zero: [*:0]const u8) ?[:0]u8 {
    var len: usize = 0;
    if (napi_get_value_string_utf8(env, value, null, 0, &len) != ok) {
        _ = napi_throw_type_error(env, null, "expected a string");
        return null;
    }
    const s = allocator.allocSentinel(u8, len, 0) catch {
        _ = throw(env, "OutOfMemory");
        return null;
    };
    _ = napi_get_value_string_utf8(env, value, s.ptr, len + 1, null);
    if (std.mem.indexOfScalar(u8, s, 0) != null) {
        allocator.free(s);
        _ = throw(env, zero);
        return null;
    }
    return s;
}

/// Throws an Error with this name as its message and code.
pub fn throw(env: Env, name: [*:0]const u8) Value {
    _ = napi_throw_error(env, name, name);
    return null;
}

/// An Error with this name as its message and code.
pub fn errorValue(env: Env, name: []const u8) Value {
    const s = string(env, name);
    var err: Value = null;
    _ = napi_create_error(env, s, s, &err);
    return err;
}

pub fn string(env: Env, s: []const u8) Value {
    var value: Value = null;
    _ = napi_create_string_utf8(env, s.ptr, s.len, &value);
    return value;
}

pub fn undefinedValue(env: Env) Value {
    var value: Value = null;
    _ = napi_get_undefined(env, &value);
    return value;
}

pub fn nullValue(env: Env) Value {
    var value: Value = null;
    _ = napi_get_null(env, &value);
    return value;
}

pub fn boolean(env: Env, b: bool) Value {
    var value: Value = null;
    _ = napi_get_boolean(env, b, &value);
    return value;
}

/// A number. Integers up to 2^53 are exact, which is 8 PiB in bytes.
pub fn number(env: Env, n: anytype) Value {
    var value: Value = null;
    _ = napi_create_double(env, switch (@typeInfo(@TypeOf(n))) {
        .float, .comptime_float => n,
        else => @floatFromInt(n),
    }, &value);
    return value;
}

/// The number n, or null if it is not known.
pub fn maybeNumber(env: Env, n: anytype, known: bool) Value {
    return if (known) number(env, n) else nullValue(env);
}

/// An object with the fields of fields, which are values.
pub fn object(env: Env, fields: anytype) Value {
    var value: Value = null;
    _ = napi_create_object(env, &value);
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        _ = napi_set_named_property(env, value, name, @field(fields, name));
    }
    return value;
}

pub fn typeOf(env: Env, value: Value) ValueType {
    var t: ValueType = .undefined;
    _ = napi_typeof(env, value, &t);
    return t;
}

/// The first byte of a typed array, which JavaScript sets with Atomics.store,
/// as a cancel flag; null if value is undefined. ref keeps the array while the
/// job runs, until deinit deletes it.
pub fn cancelFlag(env: Env, value: Value, ref: *Ref) error{TypeError}!?*std.atomic.Value(bool) {
    if (typeOf(env, value) == .undefined) return null;
    var data: ?*anyopaque = null;
    var length: usize = 0;
    if (napi_get_typedarray_info(env, value, null, &length, &data, null, null) != ok or length == 0) return error.TypeError;
    _ = napi_create_reference(env, value, 1, ref);
    return @ptrCast(data);
}

/// An array of values, from each item of items with value(env, item).
pub fn array(env: Env, items: anytype, comptime value: anytype) Value {
    var result: Value = null;
    _ = napi_create_array_with_length(env, items.len, &result);
    for (items, 0..) |*item, i| _ = napi_set_element(env, result, @intCast(i), value(env, item));
    return result;
}

/// An array of the names of the errors in E.
pub fn errorNames(env: Env, comptime E: type) Value {
    const names = @typeInfo(E).error_set.error_names.?;
    var result: Value = null;
    _ = napi_create_array_with_length(env, names.len, &result);
    inline for (names, 0..) |name, i| _ = napi_set_element(env, result, i, string(env, name));
    return result;
}

/// What an operation settles its promise with.
pub const Settled = union(enum) { resolve: Value, reject: Value };

/// Runs a job on a thread of its own, and settles a promise on the JavaScript
/// thread once it is done. Job has:
///
/// - `Progress`, the type of what it reports, or void;
/// - `fn run(job: *Job, op: anytype) void`, which runs on the job's thread,
///   and can call `op.report(progress)`;
/// - `fn progress(job: *Job, env: Env, p: *const Progress) Value`, if Progress
///   is not void, which makes the value to call the progress callback with.
///   If Progress has a deinit method, the operation calls it once it has used
///   p;
/// - `fn settle(job: *Job, env: Env) Settled`;
/// - `fn deinit(job: *Job, env: Env) void`. env is null if the runtime is
///   shutting down, in which case it cannot use it;
/// - optionally, `fn stop(job: *Job) void`, which tells the job to stop soon.
///
/// If the progress callback throws, the operation stops reporting, `stopped`
/// becomes true, it calls stop, and the promise rejects with what it threw.
pub fn Operation(comptime Job: type) type {
    return struct {
        const Op = @This();

        job: Job,
        deferred: Deferred = null,
        tsfn: Tsfn = null,
        /// Whether the progress callback threw. The job should stop.
        stopped: std.atomic.Value(bool) = .init(false),
        /// What it threw.
        thrown: Ref = null,
        /// Whether there is a progress callback.
        callback: bool = false,

        /// Starts the job, and returns a promise of its result. progress is the
        /// callback, or undefined. If it cannot start the job, it throws.
        pub fn start(env: Env, job: Job, progress: Value) Value {
            var j = job;
            const op = allocator.create(Op) catch {
                j.deinit(env);
                return throw(env, "OutOfMemory");
            };
            const has_callback = Job.Progress != void and typeOf(env, progress) == .function;
            op.* = .{ .job = job, .callback = has_callback };
            var promise: Value = null;
            const name = string(env, @typeName(Job));
            const callback = if (has_callback) progress else null;
            if (napi_create_promise(env, &op.deferred, &promise) != ok or
                napi_create_threadsafe_function(env, callback, null, name, 0, 1, null, null, op, callJs, &op.tsfn) != ok)
            {
                op.destroy(env);
                return throw(env, "Unexpected");
            }
            const thread = std.Thread.spawn(.{}, work, .{op}) catch {
                _ = napi_release_threadsafe_function(op.tsfn, 0);
                op.destroy(env);
                return throw(env, "SystemResources");
            };
            thread.detach();
            return promise;
        }

        /// From the job's thread: queues p for the progress callback, if there
        /// is one, and returns whether to go on. The operation owns p.
        pub fn report(op: *Op, p: Job.Progress) bool {
            var progress = p;
            if (!op.callback or op.stopped.load(.monotonic)) {
                free(&progress);
                return !op.stopped.load(.monotonic);
            }
            const message = allocator.create(Job.Progress) catch {
                free(&progress);
                return true;
            };
            message.* = progress;
            if (napi_call_threadsafe_function(op.tsfn, message, 1) != ok) {
                free(message);
                allocator.destroy(message);
            }
            return !op.stopped.load(.monotonic);
        }

        fn free(p: *Job.Progress) void {
            if (@typeInfo(Job.Progress) == .@"struct" and @hasDecl(Job.Progress, "deinit")) p.deinit();
        }

        fn work(op: *Op) void {
            op.job.run(op);
            // Once callJs has the null that says it is done, it frees op.
            const tsfn = op.tsfn;
            if (napi_call_threadsafe_function(tsfn, null, 1) != ok) {
                // The runtime is shutting down.
                op.destroy(null);
                return;
            }
            _ = napi_release_threadsafe_function(tsfn, 0);
        }

        fn callJs(env: Env, callback: Value, context: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
            const op: *Op = @ptrCast(@alignCast(context));
            if (data == null) return op.finish(env);
            if (Job.Progress == void) unreachable;
            const p: *Job.Progress = @ptrCast(@alignCast(data));
            defer {
                free(p);
                allocator.destroy(p);
            }
            if (env == null or op.thrown != null) return;
            const arg = op.job.progress(env, p);
            if (napi_call_function(env, undefinedValue(env), callback, 1, &.{arg}, null) != ok) {
                var exception: Value = null;
                _ = napi_get_and_clear_last_exception(env, &exception);
                _ = napi_create_reference(env, exception, 1, &op.thrown);
                op.stopped.store(true, .monotonic);
                if (@hasDecl(Job, "stop")) op.job.stop();
            }
        }

        fn finish(op: *Op, env: Env) void {
            defer op.destroy(env);
            if (env == null) return;
            if (op.thrown != null) {
                var thrown: Value = null;
                _ = napi_get_reference_value(env, op.thrown, &thrown);
                _ = napi_reject_deferred(env, op.deferred, thrown);
                return;
            }
            switch (op.job.settle(env)) {
                .resolve => |value| _ = napi_resolve_deferred(env, op.deferred, value),
                .reject => |value| _ = napi_reject_deferred(env, op.deferred, value),
            }
        }

        fn destroy(op: *Op, env: Env) void {
            if (env != null and op.thrown != null) _ = napi_delete_reference(env, op.thrown);
            op.job.deinit(env);
            allocator.destroy(op);
        }
    };
}
