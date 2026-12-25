//! Split Album.

pub const check = @import("check.zig");
pub const parser = @import("parser.zig");
pub const patterns = @import("patterns.zig");
pub const read = @import("read.zig");
pub const resolver = @import("resolver.zig");
pub const session = @import("session.zig");
pub const split = @import("split.zig");
pub const split_args = @import("split_args.zig");
pub const user_patterns = @import("user_patterns.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
