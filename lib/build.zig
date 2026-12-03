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

    // The Rust crates' static libraries, with what each library's c.zig
    // exports, which their build.rs builds in a clone of the repository. They
    // link libc, for its threads, and are position-independent, as Rust's
    // executables are by default. Rust provides what compiler_rt would, except
    // stack_probe.zig's.
    const rust = b.step("rust", "Build the Rust crates' static libraries");
    const import_stack_probe: std.Build.Module.Import = .{
        .name = "stack_probe",
        .module = b.createModule(.{ .root_source_file = b.path("stack_probe.zig") }),
    };
    for ([_]Crate{
        .{ .dir = "clonefile", .lib = "clonefile", .root = "clonefile/c.zig", .imports = &.{import_stack_probe} },
        .{ .dir = "libclonetree", .lib = "clonetree", .root = "clonetree/c.zig", .imports = &.{ import_clonefile, import_stack_probe } },
    }) |crate| {
        const step = b.step(b.fmt("rust-{s}", .{crate.dir}), b.fmt("Build the {s} crate's static libraries", .{crate.dir}));
        rust.dependOn(step);
        const update = b.addUpdateSourceFiles();
        step.dependOn(&update.step);
        for (rust_targets) |t| {
            const lib = b.addLibrary(.{
                .name = crate.lib,
                .linkage = .static,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(crate.root),
                    .imports = crate.imports,
                    .target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = t.zig }) catch unreachable),
                    .optimize = .ReleaseSafe,
                    .link_libc = true,
                    .pic = true,
                    .strip = true,
                }),
            });
            lib.bundle_compiler_rt = false;
            update.addCopyFileToSource(lib.getEmittedBin(), b.fmt("rust/{s}/native/{s}/lib{s}.a", .{ crate.dir, t.rust, crate.lib }));
        }
    }

    // The Node packages' addons, from each library's node.zig, in
    // node/<package>/prebuilds/<platform>/. The runtime that loads one provides
    // the Node-API functions that it calls.
    const node = b.step("node", "Build the Node packages' addons");
    const import_napi: std.Build.Module.Import = .{
        .name = "napi",
        .module = b.createModule(.{ .root_source_file = b.path("node/napi.zig") }),
    };
    for ([_]NodePackage{
        .{ .name = "clonefile", .root = "clonefile/node.zig", .imports = &.{import_napi} },
        .{ .name = "clonetree", .root = "clonetree/node.zig", .imports = &.{ import_napi, import_clonefile, import_stack_probe } },
    }) |package| {
        const step = b.step(b.fmt("node-{s}", .{package.name}), b.fmt("Build the {s} Node package's addons", .{package.name}));
        node.dependOn(step);
        const update = b.addUpdateSourceFiles();
        step.dependOn(&update.step);
        for (node_targets) |t| {
            const addon = b.addLibrary(.{
                .name = package.name,
                .linkage = .dynamic,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(package.root),
                    .imports = package.imports,
                    .target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = t.zig }) catch unreachable),
                    .optimize = .ReleaseSafe,
                    .link_libc = true,
                    .strip = true,
                }),
            });
            addon.linker_allow_shlib_undefined = true;
            update.addCopyFileToSource(addon.getEmittedBin(), b.fmt("node/{s}/prebuilds/{s}/{s}.node", .{ package.name, t.node, package.name }));
        }
    }

    // The Python packages' shared libraries, with what each library's c.zig
    // exports, which they call with ctypes, in
    // python/<package>/libs/<wheel tag>/. python/wheels.py packs each into the
    // wheel for its platform.
    const python = b.step("python", "Build the Python packages' libraries");
    for ([_]Crate{
        .{ .dir = "clonefile", .lib = "clonefile", .root = "clonefile/c.zig", .imports = &.{import_stack_probe} },
        .{ .dir = "clonetree", .lib = "clonetree", .root = "clonetree/c.zig", .imports = &.{ import_clonefile, import_stack_probe } },
    }) |package| {
        const step = b.step(b.fmt("python-{s}", .{package.dir}), b.fmt("Build the {s} Python package's libraries", .{package.dir}));
        python.dependOn(step);
        const update = b.addUpdateSourceFiles();
        step.dependOn(&update.step);
        for (python_targets) |t| {
            const lib = b.addLibrary(.{
                .name = package.lib,
                .linkage = .dynamic,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(package.root),
                    .imports = package.imports,
                    .target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = t.zig }) catch unreachable),
                    .optimize = .ReleaseSafe,
                    .link_libc = true,
                    .strip = true,
                }),
            });
            const ext = if (std.mem.indexOf(u8, t.zig, "macos") != null) "dylib" else "so";
            update.addCopyFileToSource(lib.getEmittedBin(), b.fmt("python/{s}/libs/{s}/lib{s}.{s}", .{ package.dir, t.wheel, package.lib, ext }));
        }
    }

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

/// Where the Rust crates have static libraries, as Zig and Rust name them.
const rust_targets = [_]struct { zig: []const u8, rust: []const u8 }{
    .{ .zig = "aarch64-macos.13.0", .rust = "aarch64-apple-darwin" },
    .{ .zig = "x86_64-macos.13.0", .rust = "x86_64-apple-darwin" },
    .{ .zig = "aarch64-linux-gnu", .rust = "aarch64-unknown-linux-gnu" },
    .{ .zig = "x86_64-linux-gnu", .rust = "x86_64-unknown-linux-gnu" },
    .{ .zig = "aarch64-linux-musl", .rust = "aarch64-unknown-linux-musl" },
    .{ .zig = "x86_64-linux-musl", .rust = "x86_64-unknown-linux-musl" },
};

/// Where the Node packages have addons, as Zig and Node name them. Node's are
/// process.platform-process.arch, with -musl for musl's. glibc 2.28 is in
/// Debian 10 and RHEL 8, as Node 18 needs.
const node_targets = [_]struct { zig: []const u8, node: []const u8 }{
    .{ .zig = "aarch64-macos.13.0", .node = "darwin-arm64" },
    .{ .zig = "x86_64-macos.13.0", .node = "darwin-x64" },
    .{ .zig = "aarch64-linux-gnu.2.28", .node = "linux-arm64" },
    .{ .zig = "x86_64-linux-gnu.2.28", .node = "linux-x64" },
    .{ .zig = "aarch64-linux-musl", .node = "linux-arm64-musl" },
    .{ .zig = "x86_64-linux-musl", .node = "linux-x64-musl" },
};

/// Where the Python packages have libraries, as Zig names them and as wheel
/// platform tags do: manylinux_2_28 needs glibc 2.28, and musllinux_1_2 musl
/// 1.2.
const python_targets = [_]struct { zig: []const u8, wheel: []const u8 }{
    .{ .zig = "aarch64-macos.13.0", .wheel = "macosx_13_0_arm64" },
    .{ .zig = "x86_64-macos.13.0", .wheel = "macosx_13_0_x86_64" },
    .{ .zig = "aarch64-linux-gnu.2.28", .wheel = "manylinux_2_28_aarch64" },
    .{ .zig = "x86_64-linux-gnu.2.28", .wheel = "manylinux_2_28_x86_64" },
    .{ .zig = "aarch64-linux-musl", .wheel = "musllinux_1_2_aarch64" },
    .{ .zig = "x86_64-linux-musl", .wheel = "musllinux_1_2_x86_64" },
};

const NodePackage = struct {
    /// Its directory in node/, and its addon's name.
    name: []const u8,
    root: []const u8,
    imports: []const std.Build.Module.Import,
};

const Crate = struct {
    /// Its directory in rust/.
    dir: []const u8,
    lib: []const u8,
    root: []const u8,
    imports: []const std.Build.Module.Import,
};

const Tests = struct {
    name: []const u8,
    root: []const u8,
    imports: []const std.Build.Module.Import,
};
