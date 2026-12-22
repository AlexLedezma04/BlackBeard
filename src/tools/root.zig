pub const locate = @import("locate.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
