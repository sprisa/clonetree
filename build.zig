//! clonetree's Zig package. It has two modules, clonefile and clonetree, which
//! lib/build.zig defines along with their tests. See lib/README.md.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const lib = b.dependency("lib", .{
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    for ([_][]const u8{ "clonefile", "clonetree" }) |name| {
        b.modules.put(b.graph.arena, name, lib.module(name)) catch @panic("OOM");
    }
}
