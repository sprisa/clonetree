//! Copy-on-write snapshots of a project.
//!
//! A snapshot is a directory named after its ID, such as feature.clonetree. A
//! directory of snapshots can also be given as the project whose clonetree
//! directory it is.
//!
//! Creating, measuring and deleting snapshots use several workers, which are
//! std.Io's tasks. Each is an operation, so that other threads can get its
//! progress meanwhile:
//!
//! 1. Creator.create, Measurer.create or Remover.create returns one.
//! 2. Call its clone, measure or delete once. That does the work, and returns
//!    when it is done, it fails, or it is canceled through its std.Io.
//!    Meanwhile, other threads can get its progress.
//! 3. Call destroy, after which the path in its diagnostics is no longer
//!    valid.
//!
//! Where a failure has more to say than its error, there are optional
//! diagnostics.

const std = @import("std");
const clonefile = @import("clonefile");
const snapshots = @import("snapshots.zig");
const sys = @import("sys.zig");

const create = @import("create.zig");
const measure = @import("measure.zig");

pub const Creator = create.Creator;
pub const CreateOptions = create.Options;
pub const Phase = create.Phase;
pub const Progress = create.Progress;

pub const Measurer = measure.Measurer;
pub const MeasureOptions = measure.Options;
pub const Measured = measure.Measured;
pub const State = measure.State;

pub const Remover = @import("remove.zig").Remover;

const usage_file = @import("usage.zig");
pub const usage = usage_file.usage;
pub const SnapshotUsage = usage_file.SnapshotUsage;
pub const UsageEntry = usage_file.UsageEntry;

const compact_file = @import("compact.zig");
pub const compact = compact_file.compact;
pub const CompactOptions = compact_file.Options;
pub const CompactedSnapshot = compact_file.CompactedSnapshot;
pub const CompactedEntry = compact_file.CompactedEntry;

pub const Error = sys.Error;
pub const Snapshot = snapshots.Snapshot;

/// Diagnostics say more about a failure than its error.
pub const Diagnostics = struct {
    /// What it failed on, or an invalid ID.
    path: []const u8 = "",
    /// Whether part of a snapshot remains, because it could not be removed, or
    /// deleting it stopped partway. Deleting it again removes the rest.
    left_behind: bool = false,
};

/// Returns the snapshots in dir or, if it has none, in its clonetree
/// directory, in the order of their directories' names. That is not quite the
/// order of their IDs: a-b is before a. A missing directory has none. It does
/// not read the snapshots, so it is quick.
pub fn list(arena: std.mem.Allocator, dir: []const u8, diagnostics: ?*Diagnostics) Error![]const Snapshot {
    if (diagnostics) |d| d.* = .{};
    errdefer if (diagnostics) |d| {
        d.path = dir;
    };
    var buf: [clonefile.max_path]u8 = undefined;
    return (try snapshots.findAll(arena, try clonefile.terminate(dir, &buf))).snapshots;
}
