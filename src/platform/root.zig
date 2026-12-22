//! Only the SDL-free files, so the tests can import them.

pub const event = @import("event.zig");
pub const mailbox = @import("mailbox.zig");
pub const png = @import("png.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
