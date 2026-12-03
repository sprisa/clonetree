//! libclonefile for Node, as the @clonetree/clonefile package's addon. Its
//! functions return promises, and run on threads of their own.

const std = @import("std");
const napi = @import("napi");
const clonefile = @import("clonefile.zig");

const allocator = std.heap.c_allocator;

const exports = struct {
    /// clone(src, dst): clonefile.clone.
    pub fn clone(env: napi.Env, info: napi.CallbackInfo) callconv(.c) napi.Value {
        const argv = napi.args(2, env, info);
        const src = napi.path(env, argv[0]) orelse return null;
        const dst = napi.path(env, argv[1]) orelse {
            allocator.free(src);
            return null;
        };
        return napi.Operation(Clone).start(env, .{ .src = src, .dst = dst }, null);
    }

    /// The names of the errors that clone can reject with, for the tests.
    pub fn errorNames(env: napi.Env, _: napi.CallbackInfo) callconv(.c) napi.Value {
        return napi.errorNames(env, clonefile.Error);
    }
};

const Clone = struct {
    src: [:0]u8,
    dst: [:0]u8,
    result: clonefile.Error!void = {},

    pub const Progress = void;

    pub fn run(c: *Clone, _: anytype) void {
        c.result = clonefile.clone(c.src, c.dst);
    }

    pub fn settle(c: *Clone, env: napi.Env) napi.Settled {
        c.result catch |err| return .{ .reject = napi.errorValue(env, @errorName(err)) };
        return .{ .resolve = napi.undefinedValue(env) };
    }

    pub fn deinit(c: *Clone, _: napi.Env) void {
        allocator.free(c.src);
        allocator.free(c.dst);
    }
};

export fn napi_register_module_v1(env: napi.Env, module_exports: napi.Value) napi.Value {
    return napi.register(exports, env, module_exports);
}

export fn node_api_module_get_api_version_v1() i32 {
    return napi.version;
}
