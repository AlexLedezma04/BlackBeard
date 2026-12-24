pub const decode = @import("decode.zig");
pub const strings = @import("strings.zig");
pub const naming = @import("naming.zig");
pub const human = @import("human.zig");
pub const names = @import("names.zig");
pub const rename = @import("rename.zig");
pub const sanitize = @import("sanitize.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
