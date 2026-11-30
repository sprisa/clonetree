//! Tests the libraries, which are Zig modules. zigo gets them from here too,
//! to build their Go packages.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_step = b.step("test", "Run the tests");
    const build_tests = b.step("build-tests", "Build the tests, to run elsewhere");

    const clonefile = b.addModule("clonefile", .{ .root_source_file = b.path("clonefile/clonefile.zig") });
    const import_clonefile: std.Build.Module.Import = .{ .name = "clonefile", .module = clonefile };
    _ = b.addModule("clonetree", .{
        .root_source_file = b.path("clonetree/clonetree.zig"),
        .imports = &.{import_clonefile},
    });

    // zigo builds this itself, but gets its modules from here, for which it
    // has to be installed.
    b.installArtifact(b.addLibrary(.{
        .name = "clonetree-go",
        .root_module = b.createModule(.{
            .root_source_file = b.path("clonetree/go.zig"),
            .imports = &.{import_clonefile},
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    }));

    const sandbox = b.createModule(.{ .root_source_file = b.path("testing/sandbox.zig") });
    const import_sandbox: std.Build.Module.Import = .{ .name = "sandbox", .module = sandbox };
    // How libclonefile's tests check that clones share data.
    const sys = b.createModule(.{
        .root_source_file = b.path("clonetree/sys.zig"),
        .imports = &.{import_clonefile},
    });

    for ([_]Tests{
        .{
            .name = "test-clonefile",
            .root = "clonefile/test/clonefile.zig",
            .imports = &.{ import_clonefile, import_sandbox, .{ .name = "sys", .module = sys } },
        },
        .{
            .name = "test-clonetree",
            .root = "clonetree/test.zig",
            .imports = &.{ import_clonefile, import_sandbox },
        },
    }) |t| {
        const tests = b.addTest(.{
            .name = t.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(t.root),
                .imports = t.imports,
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const run = b.addRunArtifact(tests);
        // What they test is partly the filesystem, which Zig does not track.
        run.has_side_effects = true;
        test_step.dependOn(&run.step);
        build_tests.dependOn(&b.addInstallArtifact(tests, .{}).step);
    }
}

const Tests = struct {
    name: []const u8,
    root: []const u8,
    imports: []const std.Build.Module.Import,
};
