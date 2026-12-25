//! One panel per tool. All have `init`, `deinit`, `receive`, `poll`, `busy` and
//! `request`, and draw with `body`, `footer` and `dialogs` on `shared.page`.

pub const analysis = @import("analysis.zig");
pub const conversion = @import("conversion.zig");
pub const convert = @import("convert.zig");
pub const cue = @import("cue.zig");
pub const env = @import("env.zig");
pub const format_settings = @import("format_settings.zig");
pub const rename = @import("rename.zig");
pub const sacd = @import("sacd.zig");
pub const shared = @import("shared.zig");
pub const video = @import("video.zig");
pub const testing = @import("testing.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
