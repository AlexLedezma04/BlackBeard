//! Widgets are functions called once per frame, drawn in the `Rect` they are given.

pub const common = @import("common.zig");
pub const label = @import("label.zig");
pub const sidebar = @import("sidebar.zig");
pub const button = @import("button.zig");
pub const check_list = @import("check_list.zig");
pub const checkbox = @import("checkbox.zig");
pub const text_field = @import("text_field.zig");
pub const combo = @import("combo.zig");
pub const dialog = @import("dialog.zig");
pub const message = @import("message.zig");
pub const find_replace = @import("find_replace.zig");
pub const progress = @import("progress.zig");
pub const pattern_dialog = @import("pattern_dialog.zig");
pub const prompt = @import("prompt.zig");
pub const scrollbar = @import("scrollbar.zig");
pub const table = @import("table.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
