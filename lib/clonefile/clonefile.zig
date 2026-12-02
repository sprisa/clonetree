//! Copy-on-write clones of files and directories.
//!
//! A clone shares its data with the original until either changes, so cloning
//! takes almost no time or space, whatever the size. It needs APFS on macOS,
//! or a filesystem with reflinks on Linux, such as Btrfs or XFS.

const std = @import("std");
const builtin = @import("builtin");

/// What else libclonetree needs.
pub const platform = switch (builtin.os.tag) {
    .linux => @import("linux.zig"),
    .macos => @import("darwin.zig"),
    else => @compileError("libclonefile supports macOS and Linux"),
};

/// The longest path that clone takes, including the zero that system calls
/// need after it.
pub const max_path = 4096;

pub const Path = [:0]const u8;

/// What system calls can fail with, with the names that std uses.
pub const SystemError = error{
    AccessDenied,
    BadPathName,
    /// The source and destination are on different filesystems.
    CrossDevice,
    DeviceBusy,
    DirNotEmpty,
    DiskQuota,
    FileBusy,
    FileNotFound,
    FileTooBig,
    InputOutput,
    IsDir,
    LinkQuotaExceeded,
    NameTooLong,
    NoDevice,
    NoSpaceLeft,
    NotDir,
    /// When cloning, the filesystem cannot clone this.
    OperationUnsupported,
    PathAlreadyExists,
    PermissionDenied,
    ProcessFdQuotaExceeded,
    ReadOnlyFileSystem,
    SymLinkLoop,
    SystemFdQuotaExceeded,
    SystemResources,
    Unexpected,
};

/// What cloning one file can fail with.
pub const FileError = SystemError || error{
    /// The source is not a regular file or a directory, or has something in it
    /// that is not one of those or a symlink.
    UnsupportedFileType,
};

pub const Error = FileError || error{
    /// Cloning a directory into itself would never end.
    DestinationInsideSource,
    OutOfMemory,
};

/// Clones src, a regular file or a directory with everything in it, to dst.
///
/// It:
/// - never falls back to copying data;
/// - never replaces anything: dst must not exist, but its parent must;
/// - does not follow a symlink at the end of src, or clone the link itself;
/// - removes what it created if it fails, if it can;
/// - can be called from several threads at once.
///
/// Clones keep permissions, except that regular files lose set-user-ID and
/// set-group-ID. Regular files also keep their modification times. Directories
/// do on Linux, but not always on macOS. macOS also keeps extended attributes
/// and file flags, and Linux does not. Hard links become separate files.
///
/// macOS clones a whole directory in one system call. Linux clones each file
/// in turn, and fails if it finds anything other than regular files,
/// directories and symlinks. Changes made to src during a Linux clone may or
/// may not be included.
pub fn clone(src: []const u8, dst: []const u8) Error!void {
    var src_buf: [max_path]u8 = undefined;
    var dst_buf: [max_path]u8 = undefined;
    // A trailing slash on a destination that does not exist yet means
    // different things to different systems and calls.
    const end = std.mem.trimEnd(u8, dst, "/");
    return platform.clone(
        try terminate(src, &src_buf),
        try terminate(if (end.len == 0) dst else end, &dst_buf),
    );
}

/// Copies path to buf with a terminating zero, checking that it can be one.
pub fn terminate(path: []const u8, buf: *[max_path]u8) error{ BadPathName, NameTooLong }!Path {
    if (path.len >= buf.len) return error.NameTooLong;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPathName;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

pub fn systemError(e: std.posix.E) SystemError {
    return switch (e) {
        .ACCES => error.AccessDenied,
        .ILSEQ => error.BadPathName,
        .XDEV => error.CrossDevice,
        .BUSY => error.DeviceBusy,
        .NOTEMPTY => error.DirNotEmpty,
        .DQUOT => error.DiskQuota,
        .TXTBSY => error.FileBusy,
        .NOENT => error.FileNotFound,
        .FBIG => error.FileTooBig,
        .IO => error.InputOutput,
        .ISDIR => error.IsDir,
        .MLINK => error.LinkQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NODEV, .NXIO => error.NoDevice,
        .NOSPC => error.NoSpaceLeft,
        .NOTDIR => error.NotDir,
        .OPNOTSUPP, .NOSYS => error.OperationUnsupported,
        .EXIST => error.PathAlreadyExists,
        .PERM => error.PermissionDenied,
        .MFILE => error.ProcessFdQuotaExceeded,
        .ROFS => error.ReadOnlyFileSystem,
        .LOOP => error.SymLinkLoop,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}
