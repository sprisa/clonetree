//! Linux clones one file at a time, with FICLONE, so cloning a directory
//! means walking it.

const std = @import("std");
const linux = std.os.linux;
const clonefile = @import("clonefile.zig");
const Error = clonefile.Error;
const FileError = clonefile.FileError;
const SystemError = clonefile.SystemError;
const Path = clonefile.Path;

const fd_t = linux.fd_t;
const cwd = linux.AT.FDCWD;
const ficlone = 0x40049409; // _IOW(0x94, 9, int)

const open_dir: linux.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };

/// Permissions, without set-user-ID and set-group-ID, as macOS clones files.
const safe_mode = 0o1777;

pub fn clone(src: Path, dst: Path) Error!void {
    // Cloning what is open means that what was checked is what is cloned.
    const fd = try openSource(cwd, src);
    defer close(fd);
    const stat = try statFd(fd);
    switch (stat.mode & linux.S.IFMT) {
        linux.S.IFREG => try cloneFile(fd, stat, cwd, dst, safe_mode),
        linux.S.IFDIR => try cloneDir(fd, dst),
        else => return error.UnsupportedFileType,
    }
}

fn cloneDir(src_fd: fd_t, dst: Path) Error!void {
    // From here on dst is this call's own, so failing can remove it. Others
    // cannot use it until its permissions are set, at the end.
    try check(linux.mkdirat(cwd, dst, 0o700));
    const dst_fd = open(cwd, dst, open_dir, 0) catch |err| {
        _ = linux.unlinkat(cwd, dst, linux.AT.REMOVEDIR);
        return err;
    };
    defer close(dst_fd);
    errdefer removeTree(dst_fd, dst) catch {};
    try cloneTree(src_fd, dst_fd);
}

/// Returns a system call's error.
fn check(result: usize) SystemError!void {
    const e = linux.errno(result);
    if (e != .SUCCESS) return clonefile.systemError(e);
}

/// Opens something to clone, without following it if it is a symlink.
fn openSource(dir: fd_t, path: Path) FileError!fd_t {
    // NONBLOCK keeps a FIFO from blocking until it has a writer.
    return open(dir, path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
        // A symlink, and a socket.
        error.SymLinkLoop, error.NoDevice => error.UnsupportedFileType,
        else => |e| e,
    };
}

/// Clones one directory entry, a regular file, with the parts of its mode that
/// are in mask. Returns its size.
pub fn cloneEntry(src_dir: fd_t, dst_dir: fd_t, name: Path, mask: u32) FileError!u64 {
    const fd = try openSource(src_dir, name);
    defer close(fd);
    const stat = try statFd(fd);
    // It may have been replaced since the directory was read.
    if (!linux.S.ISREG(stat.mode)) return error.UnsupportedFileType;
    try cloneFile(fd, stat, dst_dir, name, mask);
    return stat.size;
}

/// Clones an open regular file, with its modification time.
fn cloneFile(src_fd: fd_t, stat: linux.Statx, dst_dir: fd_t, dst: Path, mask: u32) SystemError!void {
    const dst_fd = try open(dst_dir, dst, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    errdefer _ = linux.unlinkat(dst_dir, dst, 0);
    {
        errdefer close(dst_fd);
        try cloneData(src_fd, dst_fd);
        try setModeAndTime(dst_fd, stat.mode & mask, stat.mtime);
    }
    // close reports delayed write errors on some filesystems. Linux closes
    // the file even when it returns EINTR.
    const closed = linux.close(dst_fd);
    if (linux.errno(closed) != .INTR) try check(closed);
}

fn cloneData(src_fd: fd_t, dst_fd: fd_t) SystemError!void {
    while (true) switch (linux.errno(linux.ioctl(dst_fd, ficlone, @intCast(src_fd)))) {
        .SUCCESS => return,
        .INTR => {},
        // The second is for files that cannot be shared, such as swap files.
        .NOTTY, .INVAL => return error.OperationUnsupported,
        else => |e| return clonefile.systemError(e),
    };
}

pub fn setModeAndTime(fd: fd_t, mode: u32, mtime: linux.statx_timestamp) SystemError!void {
    const times = [2]linux.timespec{
        linux.UTIME.OMIT,
        .{ .sec = @intCast(mtime.sec), .nsec = @intCast(mtime.nsec) },
    };
    try check(linux.futimens(fd, &times));
    try check(linux.fchmod(fd, mode));
}

/// Directories left to handle, deepest last. Their paths, relative to the
/// root, are kept end to end in one buffer. Keeping them here rather than in
/// nested calls and open directories means that deep trees cannot overflow
/// the stack or use up the process's files.
const Pending = struct {
    items: std.ArrayList(Item) = .empty,
    paths: std.ArrayList(u8) = .empty,

    const allocator = std.heap.page_allocator;

    const Item = struct {
        start: usize,
        /// Whether its entries were handled, which leaves only finishing it.
        entered: bool = false,
        attempts: u8 = 0,
        mode: u32 = 0,
        mtime: linux.statx_timestamp = undefined,
    };

    fn deinit(p: *Pending) void {
        p.items.deinit(allocator);
        p.paths.deinit(allocator);
    }

    /// Adds the directory called name in parent. Both are empty for the root.
    fn push(p: *Pending, parent: []const u8, name: []const u8) error{ OutOfMemory, NameTooLong }!void {
        const separator = @intFromBool(parent.len > 0);
        const len = parent.len + separator + name.len;
        if (len >= clonefile.max_path) return error.NameTooLong;
        try p.items.ensureUnusedCapacity(allocator, 1);
        try p.paths.ensureUnusedCapacity(allocator, len);
        p.items.appendAssumeCapacity(.{ .start = p.paths.items.len });
        p.paths.appendSliceAssumeCapacity(parent);
        if (separator == 1) p.paths.appendAssumeCapacity('/');
        p.paths.appendSliceAssumeCapacity(name);
    }

    fn last(p: *Pending) ?*Item {
        if (p.items.items.len == 0) return null;
        return &p.items.items[p.items.items.len - 1];
    }

    /// Copies the last directory's path to buf, as push can move it.
    fn lastPath(p: *Pending, buf: *[clonefile.max_path]u8) Path {
        const path = p.paths.items[p.last().?.start..];
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return buf[0..path.len :0];
    }

    fn pop(p: *Pending) void {
        const item = p.items.pop().?;
        p.paths.shrinkRetainingCapacity(item.start);
    }
};

/// The root's relative path is empty, which system calls do not accept.
fn orDot(path: Path) Path {
    return if (path.len == 0) "." else path;
}

fn cloneTree(src_root: fd_t, dst_root: fd_t) Error!void {
    const clone_root = try statFd(dst_root);
    var pending: Pending = .{};
    defer pending.deinit();
    try pending.push("", "");
    var buf: [clonefile.max_path]u8 = undefined;
    while (pending.last()) |item| {
        const path = pending.lastPath(&buf);
        if (item.entered) {
            // Its entries are done, and they would have changed its
            // modification time. Its permissions may not allow writing.
            const fd = try openBeneath(dst_root, orDot(path));
            defer close(fd);
            try setModeAndTime(fd, item.mode, item.mtime);
            pending.pop();
            continue;
        }
        const src_fd = try openBeneath(src_root, orDot(path));
        defer close(src_fd);
        const stat = try statFd(src_fd);
        // Without this, a clone inside its own source would clone itself
        // until its path grew too long.
        if (sameFile(stat, clone_root)) return error.DestinationInsideSource;
        item.entered = true;
        item.mode = stat.mode & 0o7777;
        item.mtime = stat.mtime;
        if (path.len > 0) try check(linux.mkdirat(dst_root, path, 0o700));
        const dst_fd = try openBeneath(dst_root, orDot(path));
        defer close(dst_fd);
        try cloneEntries(src_fd, dst_fd, &pending, path);
    }
}

fn cloneEntries(src_fd: fd_t, dst_fd: fd_t, pending: *Pending, path: Path) Error!void {
    var entries: Entries = .{ .fd = src_fd };
    while (try entries.next()) |entry| {
        const kind = if (entry.type == linux.DT.UNKNOWN) try typeOf(src_fd, entry.name) else entry.type;
        switch (kind) {
            linux.DT.REG => _ = try cloneEntry(src_fd, dst_fd, entry.name, safe_mode),
            linux.DT.LNK => try cloneLink(src_fd, dst_fd, entry.name),
            linux.DT.DIR => try pending.push(path, entry.name),
            else => return error.UnsupportedFileType,
        }
    }
}

pub fn cloneLink(src_dir: fd_t, dst_dir: fd_t, name: Path) SystemError!void {
    // Linux limits a link's target to one byte less than this.
    var buf: [clonefile.max_path]u8 = undefined;
    const len = linux.readlinkat(src_dir, name, &buf, buf.len - 1);
    try check(len);
    buf[len] = 0;
    try check(linux.symlinkat(buf[0..len :0], dst_dir, name));
}

/// Removes everything in root, whose path is dst, and root itself.
fn removeTree(root: fd_t, dst: Path) Error!void {
    var pending: Pending = .{};
    defer pending.deinit();
    try pending.push("", "");
    var buf: [clonefile.max_path]u8 = undefined;
    while (pending.last()) |item| {
        const path = pending.lastPath(&buf);
        if (item.entered) {
            const result = if (path.len == 0)
                linux.unlinkat(cwd, dst, linux.AT.REMOVEDIR)
            else
                linux.unlinkat(root, path, linux.AT.REMOVEDIR);
            if (check(result)) |_| {
                pending.pop();
            } else |err| switch (err) {
                error.FileNotFound => pending.pop(),
                // Some filesystems skip entries when others are removed
                // while reading a directory, so read it again.
                error.DirNotEmpty, error.PathAlreadyExists => {
                    if (item.attempts == 3) return err;
                    item.entered = false;
                },
                else => return err,
            }
            continue;
        }
        item.entered = true;
        item.attempts += 1;
        // Finished directories can have permissions that prevent this.
        _ = linux.fchmodat(root, orDot(path), 0o700);
        const fd = try openBeneath(root, orDot(path));
        defer close(fd);
        var entries: Entries = .{ .fd = fd };
        while (try entries.next()) |entry| {
            check(linux.unlinkat(fd, entry.name, 0)) catch |err| switch (err) {
                error.FileNotFound => {},
                // Linux's answer for a directory, and POSIX's.
                error.IsDir, error.PermissionDenied => try pending.push(path, entry.name),
                else => return err,
            };
        }
    }
}

/// Reads a directory's entries, except "." and "..".
const Entries = struct {
    fd: fd_t,
    start: usize = 0,
    end: usize = 0,
    buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined,

    const Entry = struct { name: Path, type: u8 };

    fn next(e: *Entries) SystemError!?Entry {
        while (true) {
            if (e.start == e.end) {
                const result = linux.getdents64(e.fd, &e.buf, e.buf.len);
                try check(result);
                if (result == 0) return null;
                e.start = 0;
                e.end = result;
            }
            const entry: *align(1) linux.dirent64 = @ptrCast(&e.buf[e.start]);
            const name_at = e.start + @offsetOf(linux.dirent64, "name");
            e.start += entry.reclen;
            // The name ends with a zero, and padding can follow it.
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&e.buf[name_at])));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return .{ .name = name, .type = entry.type };
        }
    }
};

/// For filesystems that do not report types when reading directories.
fn typeOf(parent: fd_t, name: Path) SystemError!u8 {
    var stat: linux.Statx = undefined;
    try check(linux.statx(parent, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &stat));
    return @intCast((stat.mode & linux.S.IFMT) >> 12);
}

fn statFd(fd: fd_t) SystemError!linux.Statx {
    var stat: linux.Statx = undefined;
    try check(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .MTIME = true, .INO = true, .SIZE = true }, &stat));
    return stat;
}

fn sameFile(a: linux.Statx, b: linux.Statx) bool {
    return a.ino == b.ino and a.dev_major == b.dev_major and a.dev_minor == b.dev_minor;
}

/// Opens a directory below parent without following any symlinks. If a
/// directory in path is replaced by a link to somewhere else, this fails
/// rather than ending up there.
pub fn openBeneath(parent: fd_t, path: Path) SystemError!fd_t {
    const How = extern struct { flags: u64, mode: u64 = 0, resolve: u64 };
    const no_symlinks = 0x04;
    const beneath = 0x08;
    const how: How = .{
        .flags = @as(u32, @bitCast(open_dir)),
        .resolve = no_symlinks | beneath,
    };
    // Not forever, in case something keeps moving directories.
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        const result = linux.syscall4(
            .openat2,
            @as(u32, @bitCast(parent)),
            @intFromPtr(path.ptr),
            @intFromPtr(&how),
            @sizeOf(How),
        );
        switch (linux.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => {},
            // Something was moved meanwhile. For XDEV, that was out of
            // parent, as nothing else in these paths can lead out of it.
            .AGAIN, .XDEV => |e| if (attempts == 1000) return clonefile.systemError(e),
            // Linux before 5.6 does not have it, and sandboxes may not
            // allow it.
            .NOSYS, .PERM => return openEach(parent, path),
            else => |e| return clonefile.systemError(e),
        }
    }
}

/// What openBeneath does, one directory at a time.
fn openEach(parent: fd_t, path: Path) SystemError!fd_t {
    var name_buf: [256:0]u8 = undefined;
    var current = parent;
    var names = std.mem.splitScalar(u8, path, '/');
    while (names.next()) |name| {
        const next = openName(current, name, &name_buf);
        if (current != parent) close(current);
        current = try next;
    }
    return current;
}

fn openName(parent: fd_t, name: []const u8, buf: *[256:0]u8) SystemError!fd_t {
    if (name.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return open(parent, buf[0..name.len :0], open_dir, 0);
}

pub fn open(parent: fd_t, path: Path, flags: linux.O, mode: linux.mode_t) SystemError!fd_t {
    while (true) {
        const result = linux.openat(parent, path, flags, mode);
        switch (linux.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => {},
            else => |e| return clonefile.systemError(e),
        }
    }
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}
