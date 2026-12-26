//! What libclonetree needs from Linux.

const std = @import("std");
const linux = std.os.linux;
const clonefile = @import("clonefile");
const shared = clonefile.platform;
const systemError = clonefile.systemError;
const Path = clonefile.Path;

pub const SystemError = clonefile.SystemError;

pub const fd_t = linux.fd_t;
pub const cwd: fd_t = linux.AT.FDCWD;
/// The longest path a system call takes, including its zero.
pub const max_path = linux.PATH_MAX;

/// Opens a directory, following symlinks.
pub fn openDir(parent: fd_t, path: Path) SystemError!fd_t {
    return shared.open(parent, path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
}

/// Opens a directory below parent, following none.
pub const openBeneath = shared.openBeneath;

pub const close = shared.close;

fn check(result: usize) SystemError!void {
    const e = linux.errno(result);
    if (e != .SUCCESS) return systemError(e);
}

pub fn unlink(dir: fd_t, name: Path) SystemError!void {
    return check(linux.unlinkat(dir, name, 0));
}

pub fn rmdir(dir: fd_t, name: Path) SystemError!void {
    return check(linux.unlinkat(dir, name, linux.AT.REMOVEDIR));
}

/// Linux cannot do this without following symlinks.
pub fn rmdirBeneath(_: fd_t, _: Path) SystemError!void {
    return error.OperationUnsupported;
}

pub fn rename(from: fd_t, name: Path, to: fd_t, new_name: Path) SystemError!void {
    return check(linux.renameat(from, name, to, new_name));
}

/// Gives the owner every permission for an open directory, and keeps others'.
pub fn makeWritable(dir: fd_t) SystemError!void {
    var stat: linux.Statx = undefined;
    try check(linux.statx(dir, "", linux.AT.EMPTY_PATH, .{ .MODE = true }, &stat));
    try check(linux.fchmod(dir, stat.mode & 0o7777 | 0o700));
}

/// The same for one that may not allow opening it. A symlink is an error.
pub fn makeWritableAt(parent: fd_t, name: Path) SystemError!void {
    var stat: linux.Statx = undefined;
    try check(linux.statx(parent, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true }, &stat));
    if (!linux.S.ISDIR(stat.mode)) return error.NotDir;
    const mode = stat.mode & 0o7777 | 0o700;
    const result = linux.fchmodat2(parent, name, mode, linux.AT.SYMLINK_NOFOLLOW);
    // Linux before 6.6 does not have it, and cannot refuse links.
    try check(if (linux.errno(result) == .NOSYS) linux.fchmodat(parent, name, mode) else result);
}

pub fn mkdir(dir: fd_t, path: Path, mode: linux.mode_t) SystemError!void {
    return check(linux.mkdirat(dir, path, mode));
}

/// What a clone of a directory has to be given, as cloning one does not do so.
pub const Attributes = struct {
    mode: u32,
    modified: linux.statx_timestamp,

    pub fn of(fd: fd_t) SystemError!Attributes {
        var stat: linux.Statx = undefined;
        try check(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .MODE = true, .MTIME = true }, &stat));
        return .{ .mode = stat.mode & 0o7777, .modified = stat.mtime };
    }

    pub fn set(attributes: Attributes, fd: fd_t) SystemError!void {
        return shared.setModeAndTime(fd, attributes.mode, attributes.modified);
    }
};

/// Linux has no call that clones a directory.
pub const clones_directories = false;

/// Clones a regular file, with all of its mode. Returns its size.
pub fn cloneFile(src_dir: fd_t, dst_dir: fd_t, file: Files.File) clonefile.FileError!u64 {
    return shared.cloneEntry(src_dir, dst_dir, file.name, 0o7777);
}

pub const cloneLink = shared.cloneLink;

/// How much space there is for this user on the filesystem that fd is on.
pub fn freeSpace(fd: fd_t) ?u64 {
    // struct statfs, which is the same on x86_64 and arm64.
    const Statfs = extern struct {
        type: i64,
        block_size: i64,
        blocks: u64,
        free: u64,
        available: u64,
        others: [10]u64,
    };
    comptime std.debug.assert(@sizeOf(Statfs) == 120);
    var stat: Statfs = undefined;
    const result = linux.syscall2(.fstatfs, @as(u32, @bitCast(fd)), @intFromPtr(&stat));
    if (linux.errno(result) != .SUCCESS) return null;
    return stat.available *| @as(u64, @intCast(stat.block_size));
}

pub const Type = enum { directory, regular, link, other };

/// Does not follow a symlink.
pub fn typeOf(dir: fd_t, path: Path) SystemError!Type {
    var stat: linux.Statx = undefined;
    try check(linux.statx(dir, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &stat));
    return typeFrom(stat.mode);
}

fn typeFrom(mode: u32) Type {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFDIR => .directory,
        linux.S.IFREG => .regular,
        linux.S.IFLNK => .link,
        else => .other,
    };
}

/// Reads an open directory, and closes it at the end.
pub const Entries = struct {
    fd: fd_t,
    start: usize = 0,
    end: usize = 0,
    buf: [16384]u8 align(@alignOf(linux.dirent64)),

    pub const Entry = struct { name: Path, type: Type };

    pub fn init(entries: *Entries, fd: fd_t) SystemError!void {
        entries.fd = fd;
        entries.start = 0;
        entries.end = 0;
    }

    pub fn deinit(entries: *Entries) void {
        close(entries.fd);
    }

    /// Skips "." and "..". The name is valid until the next call.
    pub fn next(entries: *Entries) SystemError!?Entry {
        while (true) {
            if (entries.start == entries.end) {
                const result = linux.getdents64(entries.fd, &entries.buf, entries.buf.len);
                switch (linux.errno(result)) {
                    .SUCCESS => if (result == 0) return null,
                    // The directory was removed, so it has none.
                    .NOENT => return null,
                    else => |e| return systemError(e),
                }
                entries.start = 0;
                entries.end = result;
            }
            const entry: *align(1) linux.dirent64 = @ptrCast(&entries.buf[entries.start]);
            const name_at = entries.start + @offsetOf(linux.dirent64, "name");
            entries.start += entry.reclen;
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entries.buf[name_at])));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (entry.type != linux.DT.UNKNOWN)
                return .{ .name = name, .type = switch (entry.type) {
                    linux.DT.DIR => .directory,
                    linux.DT.REG => .regular,
                    linux.DT.LNK => .link,
                    else => .other,
                } };
            const now_type = typeOf(entries.fd, name) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            return .{ .name = name, .type = now_type };
        }
    }
};

/// Nanoseconds since some point in the past.
pub fn now() u64 {
    var time: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &time);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

/// The space that only this uses: what removing it would free. Null if the
/// filesystem does not say, or the file cannot be opened. Only regular files
/// have any, as others are part of the filesystem's own data.
pub fn privateSize(dir: fd_t, path: Path) ?u64 {
    var stat: linux.Statx = undefined;
    check(linux.statx(dir, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .SIZE = true }, &stat)) catch return null;
    return if (linux.S.ISREG(stat.mode)) unsharedSize(dir, path, stat.size) else 0;
}

/// Adds up the parts of a regular file that it does not share with others.
/// Its block count, as du uses, includes shared ones.
fn unsharedSize(dir: fd_t, name: Path, size: u64) ?u64 {
    const fd = shared.open(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch |err|
        // It may have been removed.
        return if (err == error.FileNotFound) 0 else null;
    defer close(fd);
    var map: ExtentMap = undefined;
    var total: u64 = 0;
    var start: u64 = 0;
    while (true) {
        map.header = .{ .start = start };
        switch (linux.errno(linux.ioctl(fd, ExtentMap.get, @intFromPtr(&map)))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return null,
        }
        const found = map.unshared(size);
        total +|= found.size;
        if (found.done or found.next <= start) return total;
        start = found.next;
    }
}

/// What FIEMAP says about where a file's data is. From linux/fiemap.h.
pub const ExtentMap = extern struct {
    header: Header,
    extents: [64]Extent,

    const get = 0xc020660b; // FS_IOC_FIEMAP

    const Header = extern struct {
        start: u64,
        length: u64 = std.math.maxInt(u64),
        flags: u32 = 0,
        mapped: u32 = 0,
        count: u32 = 64,
        reserved: u32 = 0,
    };

    pub const Extent = extern struct {
        logical: u64,
        physical: u64,
        length: u64,
        reserved64: [2]u64,
        flags: u32,
        reserved: [3]u32,

        pub const last = 0x0001;
        /// With the file's metadata.
        pub const inline_data = 0x0200;
        /// With the ends of other files.
        pub const tail = 0x0400;
        pub const is_shared = 0x2000;
    };

    comptime {
        std.debug.assert(@sizeOf(Header) == 32 and @sizeOf(Extent) == 56);
    }

    pub const Unshared = struct {
        size: u64 = 0,
        /// Where to continue from, unless it is done.
        next: u64 = 0,
        done: bool = true,
    };

    pub fn unshared(map: *const ExtentMap, file_size: u64) Unshared {
        var found: Unshared = .{};
        for (map.extents[0..@min(map.header.mapped, map.extents.len)]) |extent| {
            if (extent.flags & Extent.is_shared == 0) {
                // Btrfs keeps small files inline, and clones copy them. They
                // are reported as whole blocks, so count only their data.
                const partial = extent.flags & (Extent.inline_data | Extent.tail) != 0;
                found.size +|= if (partial) @min(extent.length, file_size -| extent.logical) else extent.length;
            }
            found.next = extent.logical +| extent.length;
            found.done = extent.flags & Extent.last != 0;
        }
        return found;
    }
};

/// Reads an open directory with what is wanted about what is in it, and closes
/// it at the end.
pub const Files = struct {
    entries: Entries,
    want: Want,

    pub const Want = enum { types, sizes, private_sizes };
    pub const File = struct {
        name: Path,
        type: Type,
        size: u64 = 0,
        private: ?u64 = null,
        /// For macOS. See its Attributes.
        ordinary: bool = true,
    };

    pub fn init(files: *Files, fd: fd_t, want: Want) SystemError!void {
        files.want = want;
        try files.entries.init(fd);
    }

    pub fn deinit(files: *Files) void {
        files.entries.deinit();
    }

    /// Skips "." and "..". The name is valid until the next call.
    pub fn next(files: *Files) SystemError!?File {
        while (try files.entries.next()) |entry| {
            // Only regular files have sizes, so only they need this.
            if (files.want == .types or entry.type != .regular)
                return .{ .name = entry.name, .type = entry.type, .private = 0 };
            const fd = files.entries.fd;
            var stat: linux.Statx = undefined;
            check(linux.statx(fd, entry.name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .SIZE = true }, &stat)) catch |err| switch (err) {
                error.FileNotFound => continue, // It was removed.
                else => return err,
            };
            const now_type = typeFrom(stat.mode);
            if (now_type != .regular) return .{ .name = entry.name, .type = now_type, .private = 0 };
            return .{
                .name = entry.name,
                .type = .regular,
                .size = stat.size,
                .private = if (files.want == .private_sizes) unsharedSize(fd, entry.name, stat.size) else null,
            };
        }
        return null;
    }
};

// The rest is for compacting.

/// Opens a file to read, which is not a symlink.
pub fn openFile(dir: fd_t, name: Path) SystemError!fd_t {
    return shared.open(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
}

/// Fills buf from offset, or up to the end of the file.
pub fn readAll(fd: fd_t, buf: []u8, offset: u64) SystemError![]u8 {
    var len: usize = 0;
    while (len < buf.len) {
        const n = linux.pread(fd, buf[len..].ptr, buf.len - len, @intCast(offset + len));
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |e| return clonefile.systemError(e),
        }
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
}

pub const Status = struct {
    device: u64,
    size: u64,
    /// The space that it takes, including what it shares.
    allocated: u64,

    pub fn of(fd: fd_t) SystemError!Status {
        var stat: linux.Statx = undefined;
        try check(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .BLOCKS = true }, &stat));
        return .{
            .device = @as(u64, stat.dev_major) << 32 | stat.dev_minor,
            .size = stat.size,
            .allocated = stat.blocks * 512,
        };
    }
};

/// Where the start of a file's data is on disk. Null if it is not known, or
/// there is none there.
pub fn firstBlock(fd: fd_t) ?u64 {
    var map: ExtentMap = undefined;
    map.header = .{ .start = 0, .length = 1 };
    while (true) switch (linux.errno(linux.ioctl(fd, ExtentMap.get, @intFromPtr(&map)))) {
        .SUCCESS => break,
        .INTR => {},
        else => return null,
    };
    if (map.header.mapped == 0) return null;
    const extent = map.extents[0];
    const unknown = 0x0002 | 0x0004; // Its place is not known, or not chosen yet.
    const elsewhere = ExtentMap.Extent.inline_data | ExtentMap.Extent.tail;
    if (extent.logical != 0 or extent.flags & (unknown | elsewhere) != 0) return null;
    return extent.physical;
}

/// The data of two files can be made shared, without replacing either.
pub const shares_in_place = true;

pub fn isPlain(_: fd_t) bool {
    return true;
}

/// Makes a file share another's data, if both have the same, which Linux checks.
/// Returns whether all of it was the same.
pub fn share(src: fd_t, dst: fd_t, size: u64) bool {
    // struct file_dedupe_range, with one destination.
    const Range = extern struct {
        src_offset: u64,
        src_length: u64,
        dest_count: u16 = 1,
        reserved: [3]u16 = @splat(0),
        dest_fd: i64,
        dest_offset: u64,
        deduped: u64 = 0,
        status: i32 = 0,
        dest_reserved: u32 = 0,
    };
    comptime std.debug.assert(@sizeOf(Range) == 56);
    const dedupe = 0xc0189436; // FIDEDUPERANGE
    const largest = 16 << 20; // That Btrfs does at once.
    var offset: u64 = 0;
    while (offset < size) {
        var range: Range = .{
            .src_offset = offset,
            .src_length = @min(size - offset, largest),
            .dest_fd = dst,
            .dest_offset = offset,
        };
        switch (linux.errno(linux.ioctl(src, dedupe, @intFromPtr(&range)))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return false,
        }
        if (range.status != 0 or range.deduped == 0) return false;
        offset += range.deduped;
    }
    return true;
}
