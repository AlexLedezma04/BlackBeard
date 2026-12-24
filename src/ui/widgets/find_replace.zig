//! The "Find and replace" dialog.
const std = @import("std");
const common = @import("common.zig");
const checkbox = @import("checkbox.zig");
const dialog = @import("dialog.zig");
const text_field = @import("text_field.zig");
const Ui = @import("../context.zig").Ui;
const Edit = @import("../../text/rename.zig").Edit;
const TextField = text_field.TextField;

const width = 480;
const ignore_text = "Ignore case";

pub const FindReplace = struct {
    find: TextField = .{ .placeholder = "Text to find" },
    replace: TextField = .{ .placeholder = "Leave empty to remove" },
    ignore_case: bool = false,
    /// False until drawn: the field takes focus on that frame.
    shown: bool = false,

    pub fn deinit(self: *FindReplace, gpa: std.mem.Allocator) void {
        self.find.editor.deinit(gpa);
        self.replace.editor.deinit(gpa);
    }

    pub fn reset(self: *FindReplace, gpa: std.mem.Allocator) void {
        self.deinit(gpa);
        self.* = .{};
    }
};

/// Null while it is open; the edit is null when cancelled, and valid until the next
/// call.
pub fn findReplace(ui: *Ui, gpa: std.mem.Allocator, state: *FindReplace) !??Edit {
    const c = ui.canvas;
    const field_h = common.controlHeight(c);
    const cs = checkbox.size(c, ignore_text);
    const f = dialog.begin(ui, Ui.id(state), "Find and replace in new names", width, 2 * (dialog.formHeight(c, field_h) + dialog.gap) + cs[1]);
    defer dialog.end(ui);
    if (!state.shown) {
        ui.takeFocus(Ui.id(&state.find));
        state.shown = true;
    }
    var y = f.content.y;
    _ = try text_field.field(ui, gpa, &state.find, dialog.formRow(ui, f.content, &y, "Find", field_h));
    _ = try text_field.field(ui, gpa, &state.replace, dialog.formRow(ui, f.content, &y, "Replace with", field_h));
    _ = checkbox.checkbox(ui, Ui.id(&state.ignore_case), .{ .x = f.content.x, .y = y, .w = cs[0], .h = cs[1] }, &state.ignore_case, ignore_text);

    const can_apply = state.find.editor.text.items.len > 0;
    const picked = dialog.buttons(ui, f, &.{ .{ .text = "Cancel" }, .{ .text = "Replace", .enabled = can_apply } }) orelse return null;
    if (picked == 0) return @as(?Edit, null);
    return .{ .find = state.find.editor.text.items, .replace = state.replace.editor.text.items, .ignore_case = state.ignore_case };
}
