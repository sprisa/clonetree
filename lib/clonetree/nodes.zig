//! Directories that workers have to read, or have read, in a tree.

const std = @import("std");
const clonefile = @import("clonefile");
const sys = @import("sys.zig");
const Path = clonefile.Path;

pub const Node = struct {
    /// The directory that it is in, or null for the root.
    parent: ?*Node,
    /// What it is waiting for before it is finished with: its own reading,
    /// and each subdirectory that remains.
    pending: std.atomic.Value(u32) = .init(1),
    /// For whoever uses the nodes.
    data: u32 = 0,
    name_len: usize,

    /// The name follows the node in memory.
    fn sizeFor(name_len: usize) usize {
        return @sizeOf(Node) + name_len + 1;
    }

    pub fn create(pool: *sys.Pool, parent: ?*Node, bytes: []const u8) error{OutOfMemory}!*Node {
        const size = sizeFor(bytes.len);
        if (size > sys.Pool.largest) return error.OutOfMemory;
        const memory = try pool.alloc(size);
        const node: *Node = @ptrCast(memory);
        node.* = .{ .parent = parent, .name_len = bytes.len };
        @memcpy(memory[@sizeOf(Node)..][0..bytes.len], bytes);
        memory[@sizeOf(Node) + bytes.len] = 0;
        return node;
    }

    pub fn destroy(node: *Node, pool: *sys.Pool) void {
        pool.free(@ptrCast(@alignCast(node)), sizeFor(node.name_len));
    }

    pub fn name(node: *const Node) Path {
        const bytes: [*]const u8 = @ptrCast(node);
        return bytes[@sizeOf(Node)..][0..node.name_len :0];
    }

    /// The length of its path, which starts with the root's name.
    pub fn pathLen(node: *const Node) usize {
        var len = node.name_len;
        var next = node.parent;
        while (next) |n| : (next = n.parent) len += n.name_len + 1;
        return len;
    }

    /// Writes its path to the end of buf, which must have space for it and a
    /// zero.
    pub fn writePath(node: *const Node, buf: []u8) [:0]u8 {
        var start = buf.len - 1;
        buf[start] = 0;
        var next: ?*const Node = node;
        while (next) |n| : (next = n.parent) {
            if (n != node) {
                start -= 1;
                buf[start] = '/';
            }
            start -= n.name_len;
            @memcpy(buf[start..][0..n.name_len], n.name());
        }
        return buf[start .. buf.len - 1 :0];
    }
};
