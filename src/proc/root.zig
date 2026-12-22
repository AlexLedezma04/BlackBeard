pub const lines = @import("lines.zig");
pub const run = @import("run.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
