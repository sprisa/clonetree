//! Tests of libclonetree. They work in .zig-cache/tmp in the current
//! directory, like libclonefile's.

test {
    _ = @import("test/compact.zig");
    _ = @import("test/delete.zig");
    _ = @import("test/info.zig");
    _ = @import("test/new.zig");
    _ = @import("test/usage.zig");
}
