//! A project that uses clonetree's Zig package, as others would after
//! `zig fetch --save git+https://github.com/sprisa/clonetree#v<version>`. CI
//! builds and runs it with `zig build run`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const clonetree = b.dependency("clonetree", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "package-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "clonefile", .module = clonetree.module("clonefile") },
                .{ .name = "clonetree", .module = clonetree.module("clonetree") },
            },
        }),
    });
    b.installArtifact(exe);
    b.step("run", "Run it").dependOn(&b.addRunArtifact(exe).step);
}
