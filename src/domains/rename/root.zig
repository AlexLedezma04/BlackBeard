//! Batch Rename.

pub const execute = @import("execute.zig");
pub const plan = @import("plan.zig");
pub const queue = @import("queue.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
