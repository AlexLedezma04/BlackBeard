//! One panel per tool. All have `frame`, `receive`, `deinit` and `request`;
//! those with jobs have `poll`.

pub const convert = @import("convert.zig");
pub const cue = @import("cue.zig");
pub const env = @import("env.zig");
pub const format_settings = @import("format_settings.zig");
pub const rename = @import("rename.zig");
pub const sacd = @import("sacd.zig");
pub const shared = @import("shared.zig");
pub const testing = @import("testing.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
