//! The current platform, and what is the same on all of them.

const std = @import("std");
const builtin = @import("builtin");
const clonefile = @import("clonefile");

pub const os = switch (builtin.os.tag) {
    .linux => @import("linux.zig"),
    .macos => @import("darwin.zig"),
    else => @compileError("libclonetree supports macOS and Linux"),
};

pub const Error = clonefile.FileError || error{
    Canceled,
    OutOfMemory,
    /// An ID must start with an ASCII letter or digit, and can only have
    /// those, hyphens and underscores, up to 245 of them.
    InvalidId,
};

/// Like openBeneath, but for a path of any length. It changes path, then
/// changes it back.
pub fn openBeneath(base: os.fd_t, path: [:0]u8) os.SystemError!os.fd_t {
    var parent = base;
    var rest = path;
    while (rest.len >= os.max_path) {
        // Every name is shorter than this, so there is one.
        const slash = std.mem.lastIndexOfScalar(u8, rest[0 .. os.max_path - 1], '/').?;
        rest[slash] = 0;
        const opened = os.openBeneath(parent, rest[0..slash :0]);
        rest[slash] = '/';
        if (parent != base) os.close(parent);
        parent = try opened;
        rest = rest[slash + 1 ..];
    }
    defer if (parent != base) os.close(parent);
    return os.openBeneath(parent, rest);
}

/// Memory for many small values, all freed at the end. An arena would not
/// reuse any until then. std.heap.smp_allocator has thread-local variables, for
/// which zigo blocks signals during calls on Linux amd64, which can be long. It
/// is not safe to use from several threads at once.
pub const Pool = struct {
    chunks: ?*Chunk = null,
    used: usize = chunk_size,
    /// Freed blocks, by size: 64 bytes, 128, and so on.
    free_blocks: [class_count]?*Block = @splat(null),

    const alignment = 16;
    const chunk_size = 64 << 10;
    const smallest: usize = 64;
    const class_count = 6;
    pub const largest = smallest << (class_count - 1);

    const Chunk = struct { next: ?*Chunk };
    const Block = struct { next: ?*Block };

    fn classOf(size: usize) usize {
        std.debug.assert(size <= largest);
        var class: usize = 0;
        while (smallest << @intCast(class) < size) class += 1;
        return class;
    }

    pub fn alloc(p: *Pool, size: usize) error{OutOfMemory}![*]align(alignment) u8 {
        const class = classOf(size);
        if (p.free_blocks[class]) |block| {
            p.free_blocks[class] = block.next;
            return @ptrCast(@alignCast(block));
        }
        const rounded = smallest << @intCast(class);
        if (p.used + rounded > chunk_size) {
            const memory = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(alignment), chunk_size);
            const chunk: *Chunk = @ptrCast(memory.ptr);
            chunk.next = p.chunks;
            p.chunks = chunk;
            p.used = smallest; // For the chunk's own fields.
        }
        const start: [*]u8 = @ptrCast(p.chunks.?);
        defer p.used += rounded;
        return @alignCast(start + p.used);
    }

    pub fn free(p: *Pool, memory: [*]align(alignment) u8, size: usize) void {
        const class = classOf(size);
        const block: *Block = @ptrCast(memory);
        block.next = p.free_blocks[class];
        p.free_blocks[class] = block;
    }

    pub fn deinit(p: *Pool) void {
        while (p.chunks) |chunk| {
            p.chunks = chunk.next;
            const memory: [*]align(alignment) u8 = @ptrCast(@alignCast(chunk));
            std.heap.page_allocator.free(memory[0..chunk_size]);
        }
        p.* = undefined;
    }
};
