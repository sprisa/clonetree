//! macOS clones whole directories in one call. clonefile(2) is atomic: it
//! creates everything or nothing, so there is never anything to clean up.

const std = @import("std");
const c = std.c;
const clonefile = @import("clonefile.zig");
const Path = clonefile.Path;

/// This takes directories too, though its man page only mentions files.
pub extern "c" fn fclonefileat(src: c_int, dst_dir: c_int, dst: [*:0]const u8, flags: u32) c_int;

/// Without this, a dst that is a symlink to nothing is followed, and the clone
/// is created wherever it points. The man page only mentions src.
pub const clone_nofollow = 1;

/// C's EOPNOTSUPP, open's answer for a socket. Zig's name OPNOTSUPP is
/// ENOTSUP, 45, clonefile's answer for filesystems that cannot clone.
pub const eopnotsupp: c.E = @fromBackingInt(102);

pub fn clone(src: Path, dst: Path) clonefile.Error!void {
    // Cloning what is open means that what was checked is what is cloned.
    // NONBLOCK keeps a FIFO from blocking until it has a writer.
    const flags: c.O = .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    const fd = while (true) {
        const fd = c.open(src, flags);
        if (fd >= 0) break fd;
        switch (errno()) {
            .INTR => {},
            // A symlink, with NOFOLLOW, and special files.
            .LOOP, .NXIO, eopnotsupp => return error.UnsupportedFileType,
            else => |e| return clonefile.systemError(e),
        }
    };
    defer _ = c.close(fd);
    var stat: c.Stat = undefined;
    if (c.fstat(fd, &stat) != 0) return clonefile.systemError(errno());
    const is_dir = c.S.ISDIR(stat.mode);
    if (!is_dir and !c.S.ISREG(stat.mode)) return error.UnsupportedFileType;
    if (fclonefileat(fd, c.AT.FDCWD, dst, clone_nofollow) == 0) return;
    const e = errno();
    // The flags are valid, which leaves one meaning for EINVAL.
    return if (is_dir and e == .INVAL) error.DestinationInsideSource else clonefile.systemError(e);
}

fn errno() c.E {
    return @fromBackingInt(@intCast(c._errno().*));
}
