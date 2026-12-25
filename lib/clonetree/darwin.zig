//! What libclonetree needs from macOS, through libSystem.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const clonefile = @import("clonefile");
const shared = clonefile.platform;
const systemError = clonefile.systemError;
const Path = clonefile.Path;

pub const SystemError = clonefile.SystemError;

pub const fd_t = c.fd_t;
const E = c.E;
pub const cwd: fd_t = c.AT.FDCWD;
/// The longest path a system call takes, including its zero.
pub const max_path = c.PATH_MAX;

/// O_NOFOLLOW_ANY, which std.c does not have.
const nofollow_any = 0x20000000;
/// AT_SYMLINK_NOFOLLOW_ANY, which it does not have either.
const symlink_nofollow_any = 0x0800;

fn open(parent: fd_t, path: Path, flags: c.O) SystemError!fd_t {
    while (true) {
        const fd = c.openat(parent, path, flags);
        if (fd >= 0) return fd;
        const e = errno();
        if (e != .INTR) return systemError(e);
    }
}

/// Opens a directory, following symlinks.
pub fn openDir(parent: fd_t, path: Path) SystemError!fd_t {
    return open(parent, path, .{ .DIRECTORY = true, .CLOEXEC = true });
}

/// Opens a directory below parent, following none.
pub fn openBeneath(parent: fd_t, path: Path) SystemError!fd_t {
    const flags: u32 = @bitCast(c.O{ .DIRECTORY = true, .CLOEXEC = true });
    return open(parent, path, @bitCast(flags | nofollow_any));
}

pub fn close(fd: fd_t) void {
    _ = c.close(fd);
}

pub fn unlink(dir: fd_t, name: Path) SystemError!void {
    return check(c.unlinkat(dir, name, 0));
}

pub fn rmdir(dir: fd_t, name: Path) SystemError!void {
    return check(c.unlinkat(dir, name, c.AT.REMOVEDIR));
}

/// Removes a directory below parent, following no symlinks. This is faster than
/// opening the one that it is in.
pub fn rmdirBeneath(parent: fd_t, path: Path) SystemError!void {
    return check(c.unlinkat(parent, path, c.AT.REMOVEDIR | symlink_nofollow_any));
}

pub fn rename(from: fd_t, name: Path, to: fd_t, new_name: Path) SystemError!void {
    return check(c.renameat(from, name, to, new_name));
}

/// Gives the owner every permission for an open directory, and keeps others'.
pub fn makeWritable(dir: fd_t) SystemError!void {
    var stat: c.Stat = undefined;
    try check(c.fstat(dir, &stat));
    return check(c.fchmod(dir, stat.mode & 0o7777 | 0o700));
}

/// The same for one that may not allow opening it. A symlink is an error.
pub fn makeWritableAt(parent: fd_t, name: Path) SystemError!void {
    var stat: c.Stat = undefined;
    try check(c.fstatat(parent, name, &stat, c.AT.SYMLINK_NOFOLLOW));
    if (!c.S.ISDIR(stat.mode)) return error.NotDir;
    return check(c.fchmodat(parent, name, stat.mode & 0o7777 | 0o700, c.AT.SYMLINK_NOFOLLOW));
}

pub fn mkdir(dir: fd_t, path: Path, mode: c.mode_t) SystemError!void {
    return check(c.mkdirat(dir, path, mode));
}

/// What a clone of a directory has to be given, as cloning one does not always
/// do so.
pub const Attributes = struct {
    mode: c.mode_t,
    modified: c.timespec,
    /// Whether it can be cloned as part of a directory. Doing so would lose
    /// set-user-ID and set-group-ID. Flags can stop a clone from being changed
    /// or deleted, for example.
    ordinary: bool,

    pub fn of(fd: fd_t) SystemError!Attributes {
        var stat: c.Stat = undefined;
        try check(c.fstat(fd, &stat));
        return .from(stat);
    }

    /// The same for a directory below parent, following no symlinks. This is
    /// faster than opening it.
    pub fn ofBeneath(parent: fd_t, path: Path) SystemError!Attributes {
        var stat: c.Stat = undefined;
        try check(c.fstatat(parent, path, &stat, symlink_nofollow_any));
        return if (c.S.ISDIR(stat.mode)) .from(stat) else error.NotDir;
    }

    fn from(stat: c.Stat) Attributes {
        return .{
            .mode = stat.mode & 0o7777,
            .modified = stat.mtimespec,
            .ordinary = isOrdinary(stat.flags, stat.mode),
        };
    }

    pub fn sameTime(a: Attributes, b: Attributes) bool {
        return a.modified.sec == b.modified.sec and a.modified.nsec == b.modified.nsec;
    }

    /// Like set, but leaves the mode alone, which takes about as long.
    pub fn setTime(attributes: Attributes, fd: fd_t) SystemError!void {
        const times = [2]c.timespec{ c.UTIME.OMIT, attributes.modified };
        return check(c.futimens(fd, &times));
    }

    pub fn set(attributes: Attributes, fd: fd_t) SystemError!void {
        try attributes.setTime(fd);
        try check(c.fchmod(fd, attributes.mode));
    }
};

fn isOrdinary(flags: u32, mode: u32) bool {
    return flags == 0 and mode & set_id == 0;
}

const set_id = c.S.ISUID | c.S.ISGID;

pub const clones_directories = true;

/// Whether directories can be cloned in one call on fd's filesystem.
pub fn clonesDirectories(fd: fd_t) bool {
    var stat: Statfs = undefined;
    return fstatfs(fd, &stat) == 0 and std.mem.eql(u8, std.mem.sliceTo(&stat.type_name, 0), "apfs");
}

/// Clones an open directory and everything in it. Returns false if that is
/// not supported, and nothing was created.
pub fn cloneDirectory(src: fd_t, dst_dir: fd_t, name: Path) SystemError!bool {
    if (shared.fclonefileat(src, dst_dir, name, shared.clone_nofollow) == 0) return true;
    const e = errno();
    switch (e) {
        .OPNOTSUPP, shared.eopnotsupp, .NOSYS, .INVAL, .ISDIR => {
            if (typeOf(dst_dir, name)) |_| {} else |err| if (err == error.FileNotFound) return false;
        },
        else => {},
    }
    return systemError(e);
}

/// Clones a regular file, with all of its mode. Returns its size.
pub fn cloneFile(src_dir: fd_t, dst_dir: fd_t, file: Files.File) clonefile.FileError!u64 {
    // Opening it first, to check its type, takes 10% longer or more. If it
    // has been replaced by a link, this does not follow it.
    try check(clonefileat(src_dir, file.name, dst_dir, file.name, shared.clone_nofollow));
    if (file.mode & set_id != 0)
        try check(c.fchmodat(dst_dir, file.name, file.mode, c.AT.SYMLINK_NOFOLLOW));
    return file.size;
}

pub fn cloneLink(src_dir: fd_t, dst_dir: fd_t, name: Path) SystemError!void {
    // macOS limits a link's target to one byte less than this.
    var buf: [max_path]u8 = undefined;
    const result = c.readlinkat(src_dir, name, &buf, buf.len - 1);
    if (result < 0) return systemError(errno());
    const len: usize = @intCast(result);
    buf[len] = 0;
    try check(c.symlinkat(buf[0..len :0], dst_dir, name));
}

/// How much space there is for this user on the filesystem that fd is on.
pub fn freeSpace(fd: fd_t) ?u64 {
    var stat: Statfs = undefined;
    return if (fstatfs(fd, &stat) == 0) stat.available *| stat.block_size else null;
}

/// struct statfs, from sys/mount.h.
const Statfs = extern struct {
    block_size: u32,
    io_size: i32,
    blocks: u64,
    free: u64,
    available: u64,
    others: [5]u64,
    type_name: [16]u8,
    names: [2][1024]u8,
    reserved: [8]u32,

    comptime {
        std.debug.assert(@offsetOf(Statfs, "type_name") == 72 and @sizeOf(Statfs) == 2168);
    }
};

/// Like the functions for directories, below, this has two versions on x86_64.
const fstatfs = @extern(*const fn (fd: c_int, stat: *Statfs) callconv(.c) c_int, .{
    .name = if (builtin.cpu.arch == .x86_64) "fstatfs$INODE64" else "fstatfs",
});

extern "c" fn clonefileat(src_dir: c_int, src: [*:0]const u8, dst_dir: c_int, dst: [*:0]const u8, flags: u32) c_int;

pub const Type = enum { directory, regular, link, other };

/// Does not follow a symlink.
pub fn typeOf(dir: fd_t, path: Path) SystemError!Type {
    var stat: c.Stat = undefined;
    try check(c.fstatat(dir, path, &stat, c.AT.SYMLINK_NOFOLLOW));
    return typeFrom(stat.mode);
}

fn typeFrom(mode: c.mode_t) Type {
    return switch (mode & c.S.IFMT) {
        c.S.IFDIR => .directory,
        c.S.IFREG => .regular,
        c.S.IFLNK => .link,
        else => .other,
    };
}

/// On x86_64, functions for directories have two versions, for old and new
/// entries. They cannot be mixed, and c.readdir is the new one, unlike
/// c.fdopendir. On arm64 there is only one.
const fdopendir = @extern(*const fn (fd: c_int) callconv(.c) ?*c.DIR, .{
    .name = if (builtin.cpu.arch == .x86_64) "fdopendir$INODE64" else "fdopendir",
});

/// Reads an open directory, and closes it at the end.
pub const Entries = struct {
    fd: fd_t,
    dir: *c.DIR,

    pub const Entry = struct { name: Path, type: Type };

    /// Closes fd if it fails.
    pub fn init(entries: *Entries, fd: fd_t) SystemError!void {
        errdefer close(fd);
        entries.fd = fd;
        entries.dir = fdopendir(fd) orelse return systemError(errno());
    }

    pub fn deinit(entries: *Entries) void {
        _ = c.closedir(entries.dir);
    }

    /// Skips "." and "..". The name is valid until the next call.
    pub fn next(entries: *Entries) SystemError!?Entry {
        while (true) {
            // The end is also null, but leaves errno alone.
            c._errno().* = 0;
            const entry = c.readdir(entries.dir) orelse {
                const e = errno();
                return if (e == .SUCCESS) null else systemError(e);
            };
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (entry.type != c.DT.UNKNOWN)
                return .{ .name = name, .type = switch (entry.type) {
                    c.DT.DIR => .directory,
                    c.DT.REG => .regular,
                    c.DT.LNK => .link,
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

fn check(result: c_int) SystemError!void {
    if (result < 0) return systemError(errno());
}

fn errno() E {
    return @fromBackingInt(@intCast(c._errno().*));
}

/// Nanoseconds since some point in the past.
pub fn now() u64 {
    const uptime_raw = 8; // CLOCK_UPTIME_RAW
    return clock_gettime_nsec_np(uptime_raw);
}

extern "c" fn clock_gettime_nsec_np(clock: c_uint) u64;
extern "c" fn getattrlistbulk(dir: c_int, list: *const AttributeList, buf: [*]u8, size: usize, options: u64) c_int;
extern "c" fn getattrlistat(dir: c_int, path: [*:0]const u8, list: *const AttributeList, buf: [*]u8, size: usize, options: c_ulong) c_int;

/// struct attrlist, from sys/attr.h, and what goes in it.
const AttributeList = extern struct {
    count: u16 = 5,
    reserved: u16 = 0,
    common: u32 = 0,
    volume: u32 = 0,
    directory: u32 = 0,
    file: u32 = 0,
    extended: u32 = 0,

    const name = 0x00000001;
    const object_type = 0x00000008;
    const access = 0x00020000;
    const flags = 0x00040000;
    const err = 0x20000000;
    const returned = 0x80000000;
    const mount_status = 0x00000004;
    const data_length = 0x00000200;
    const private_size = 0x00000008;

    const no_follow = 0x01;
    /// Keeps the places of attributes that a file does not have.
    const pack_invalid = 0x08;
    const use_extended = 0x20;
};

/// The space that only this uses: what removing it would free. Null if the
/// filesystem does not say.
pub fn privateSize(dir: fd_t, path: Path) ?u64 {
    const list: AttributeList = .{
        .common = AttributeList.returned,
        .extended = AttributeList.private_size,
    };
    // The length, which attributes were returned, and the size.
    var buf: [32]u8 = undefined;
    if (getattrlistat(dir, path, &list, &buf, buf.len, AttributeList.no_follow | AttributeList.use_extended) != 0)
        return null;
    // An unsupported size must not be mistaken for zero.
    if (read32(&buf, 0) < buf.len or read32(&buf, 20) & AttributeList.private_size == 0) return null;
    return read64(&buf, 24);
}

fn read32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn read64(bytes: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, bytes[at..][0..8], .little);
}

/// Reads an open directory with what is wanted about what is in it, and closes
/// it at the end. Gets many files' with each call, for which types and sizes
/// take as long.
pub const Files = struct {
    fd: fd_t,
    want: Want,
    buf: [64 << 10]u8 align(8),
    /// Where the next record is, and how many there are.
    at: usize,
    remaining: usize,
    /// Whether any file has been returned, after which it is too late to
    /// start again another way.
    started: bool,
    /// For filesystems that do not support reading many at once.
    slow: ?Entries,

    pub const Want = enum { types, sizes, private_sizes };
    pub const File = struct {
        name: Path,
        type: Type,
        size: u64 = 0,
        private: ?u64 = null,
        /// Permissions, set-user-ID and so on.
        mode: c.mode_t = 0,
        /// See Attributes.
        ordinary: bool = false,
    };

    pub fn init(files: *Files, fd: fd_t, want: Want) SystemError!void {
        files.fd = fd;
        files.want = want;
        files.at = 0;
        files.remaining = 0;
        files.started = false;
        files.slow = null;
    }

    pub fn deinit(files: *Files) void {
        if (files.slow) |*entries| entries.deinit();
        close(files.fd);
    }

    /// Skips "." and "..". The name is valid until the next call.
    pub fn next(files: *Files) SystemError!?File {
        while (true) {
            if (files.slow != null) return files.nextSlow();
            if (files.remaining == 0) {
                switch (files.fill()) {
                    .SUCCESS => if (files.remaining == 0) return null,
                    .OPNOTSUPP, .NOSYS, .INVAL => |e| if (!files.startSlow()) return systemError(e),
                    .INTR => {},
                    // The directory was removed.
                    .NOENT => return null,
                    else => |e| return systemError(e),
                }
                continue;
            }
            const rest = files.buf[files.at..];
            const len = if (rest.len >= 4) read32(rest, 0) else 0;
            if (len < min_record or len % 8 != 0 or len > rest.len) return error.InputOutput;
            files.at += len;
            files.remaining -= 1;
            const decoded = decode(rest[0..len], files.want == .private_sizes) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const file = switch (decoded) {
                .file => |file| file,
                .look_up => |name| try files.lookUp(name) orelse continue,
                .unsupported => if (files.startSlow()) continue else return error.InputOutput,
            };
            files.started = true;
            return file;
        }
    }

    /// A length, the attributes returned, an error, and where the name is.
    const min_record = 36;

    fn fill(files: *Files) E {
        const list: AttributeList = .{
            .common = AttributeList.returned | AttributeList.err | AttributeList.name |
                AttributeList.object_type | AttributeList.access | AttributeList.flags,
            .directory = AttributeList.mount_status,
            .file = AttributeList.data_length,
            .extended = if (files.want == .private_sizes) AttributeList.private_size else 0,
        };
        const options: u64 = AttributeList.pack_invalid |
            @as(u64, if (files.want == .private_sizes) AttributeList.use_extended else 0);
        const count = getattrlistbulk(files.fd, &list, &files.buf, files.buf.len, options);
        if (count < 0) return errno();
        files.at = 0;
        files.remaining = @intCast(count);
        return .SUCCESS;
    }

    /// One directory cannot be read both ways, so this opens it again.
    pub fn startSlow(files: *Files) bool {
        if (files.started) return false;
        const fd = openDir(files.fd, ".") catch return false;
        var entries: Entries = undefined;
        entries.init(fd) catch return false;
        files.slow = entries;
        return true;
    }

    fn nextSlow(files: *Files) SystemError!?File {
        while (try files.slow.?.next()) |entry| {
            if (try files.lookUp(entry.name)) |file| return file;
        }
        return null;
    }

    /// Returns null if it no longer exists.
    fn lookUp(files: *Files, name: Path) SystemError!?File {
        var stat: c.Stat = undefined;
        check(c.fstatat(files.fd, name, &stat, c.AT.SYMLINK_NOFOLLOW)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return .{
            .name = name,
            .type = typeFrom(stat.mode),
            .size = if (c.S.ISREG(stat.mode)) @intCast(stat.size) else 0,
            .private = if (files.want == .private_sizes) privateSize(files.fd, name) else null,
            .mode = stat.mode & 0o7777,
            .ordinary = isOrdinary(stat.flags, stat.mode),
        };
    }

    pub const Decoded = union(enum) {
        file: File,
        /// What the record says about this file may not be right.
        look_up: Path,
        /// The filesystem does not return what this needs.
        unsupported,
    };

    /// Attributes are in this order, each at a multiple of 4 bytes: the
    /// record's length, those returned, an error, the name, the type, the
    /// mode and the flags. Then a directory's mount status or a file's
    /// length, and then the private size.
    pub fn decode(record: []const u8, want_private: bool) SystemError!Decoded {
        if (record.len < min_record) return error.InputOutput;
        const common = read32(record, 4);
        if (common & AttributeList.err != 0) {
            const code = read32(record, 24);
            if (code != 0) return if (code < 256) systemError(@fromBackingInt(@intCast(code))) else error.InputOutput;
        }
        if (common & AttributeList.name == 0) return .unsupported;
        // The name is at an offset from here, and its length includes a zero.
        const name_at = 28 + @as(i64, @as(i32, @bitCast(read32(record, 28))));
        const name_len = read32(record, 32);
        if (name_at < 36 or name_at > record.len or name_len < 2 or name_len > record.len - @as(usize, @intCast(name_at)))
            return error.InputOutput;
        const bytes = record[@intCast(name_at)..][0..name_len];
        // It ends with its only zero, and is one name.
        if (bytes[bytes.len - 1] != 0 or std.mem.indexOfAny(u8, bytes[0 .. bytes.len - 1], "/\x00") != null)
            return error.InputOutput;
        const name = bytes[0 .. bytes.len - 1 :0];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InputOutput;
        const required = AttributeList.object_type | AttributeList.access;
        if (common & required != required) return .{ .look_up = name };
        if (name_at < 48) return error.InputOutput;

        const regular = 1; // VREG
        const directory = 2; // VDIR
        const link = 5; // VLNK
        const mode = read32(record, 40);
        const flags = read32(record, 44);
        var file: File = .{
            .name = name,
            .type = switch (read32(record, 36)) {
                regular => .regular,
                directory => .directory,
                link => .link,
                else => .other,
            },
            .mode = @intCast(mode & 0o7777),
            .ordinary = common & AttributeList.flags != 0 and isOrdinary(flags, mode),
        };
        const private_at: usize = if (file.type == .directory) 52 else 56;
        const end = private_at + @as(usize, if (want_private) 8 else 0);
        if (name_at < end) return error.InputOutput;
        switch (file.type) {
            .directory => {
                // For a mount point or firmlink, these are the attributes of
                // the directory under it.
                const firmlink = 0x00800000; // SF_FIRMLINK
                const mount_point = 0x1; // DIR_MNTSTATUS_MNTPOINT
                if (common & AttributeList.flags == 0 or flags & firmlink != 0 or
                    read32(record, 12) & AttributeList.mount_status == 0 or read32(record, 48) & mount_point != 0)
                    return .{ .look_up = name };
            },
            .regular => {
                if (read32(record, 16) & AttributeList.data_length == 0) return .{ .look_up = name };
                file.size = read64(record, 48);
            },
            .link, .other => {},
        }
        if (want_private and read32(record, 20) & AttributeList.private_size != 0)
            file.private = read64(record, private_at);
        return .{ .file = file };
    }
};

// The rest is for compacting.

/// Opens a file to read, which is not a symlink.
pub fn openFile(dir: fd_t, name: Path) SystemError!fd_t {
    return open(dir, name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true });
}

/// Fills buf from offset, or up to the end of the file.
pub fn readAll(fd: fd_t, buf: []u8, offset: u64) SystemError![]u8 {
    var len: usize = 0;
    while (len < buf.len) {
        const n = c.pread(fd, buf[len..].ptr, buf.len - len, @intCast(offset + len));
        if (n == 0) break;
        if (n < 0) if (errno() == .INTR) continue else return systemError(errno());
        len += @intCast(n);
    }
    return buf[0..len];
}

/// Which file it is, and what changes when it does.
pub const Status = struct {
    device: c.dev_t,
    inode: c.ino_t,
    owner: c.uid_t,
    group: c.gid_t,
    size: u64,
    /// The space that it takes, including what it shares.
    allocated: u64,
    modified: c.timespec,
    changed: c.timespec,

    pub fn of(fd: fd_t) SystemError!Status {
        var stat: c.Stat = undefined;
        try check(c.fstat(fd, &stat));
        return .from(stat);
    }

    pub fn ofBeneath(dir: fd_t, name: Path) SystemError!Status {
        var stat: c.Stat = undefined;
        try check(c.fstatat(dir, name, &stat, c.AT.SYMLINK_NOFOLLOW));
        return .from(stat);
    }

    fn from(stat: c.Stat) Status {
        return .{
            .device = stat.dev,
            .inode = stat.ino,
            .owner = stat.uid,
            .group = stat.gid,
            .size = @intCast(stat.size),
            .allocated = @as(u64, @intCast(stat.blocks)) * 512,
            .modified = stat.mtimespec,
            .changed = stat.ctimespec,
        };
    }

    pub fn eql(a: Status, b: Status) bool {
        return std.meta.eql(a, b);
    }
};

/// Where the start of a file's data is on disk. Null if it is not known, or
/// there is none there.
pub fn firstBlock(fd: fd_t) ?u64 {
    // struct log2phys, which is packed.
    var buf: [20]u8 = @splat(0);
    std.mem.writeInt(i64, buf[4..12], 1, .little); // How much to look up,
    std.mem.writeInt(i64, buf[12..20], 0, .little); // from here.
    if (c.fcntl(fd, c.F.LOG2PHYS_EXT, &buf) != 0) return null;
    const at = std.mem.readInt(i64, buf[12..20], .little);
    return if (at > 0) @intCast(at) else null;
}

/// Files that share data have to be clones, which replace what is there.
pub const shares_in_place = false;

extern "c" fn flistxattr(fd: fd_t, names: ?[*]u8, size: usize, options: c_int) isize;
extern "c" fn acl_get_fd(fd: fd_t) ?*anyopaque;
extern "c" fn acl_free(acl: *anyopaque) c_int;

/// Whether a file has nothing that replacing it could lose, except its mode and
/// times: other links, flags, an access control list or extended attributes.
pub fn isPlain(fd: fd_t) bool {
    var stat: c.Stat = undefined;
    if (c.fstat(fd, &stat) != 0 or stat.nlink != 1 or !isOrdinary(stat.flags, stat.mode)) return false;
    if (acl_get_fd(fd)) |acl| {
        _ = acl_free(acl);
        return false;
    }
    // macOS gives files this one, and it cannot be changed.
    const provenance = "com.apple.provenance\x00";
    var names: [provenance.len]u8 = undefined;
    const len = flistxattr(fd, &names, names.len, 0);
    return len == 0 or len == provenance.len and std.mem.eql(u8, &names, provenance);
}

/// Clones a regular file to a new name.
pub fn cloneAs(src_dir: fd_t, name: Path, dst_dir: fd_t, new_name: Path) SystemError!void {
    return check(clonefileat(src_dir, name, dst_dir, new_name, shared.clone_nofollow));
}

pub fn getpid() u32 {
    return @intCast(c.getpid());
}
