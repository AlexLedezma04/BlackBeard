//! The Batch Rename dialog.
const std = @import("std");
const common = @import("common.zig");
const dialog = @import("dialog.zig");
const text_field = @import("text_field.zig");
const Ui = @import("../context.zig").Ui;
const TextField = text_field.TextField;

const width = 480;

pub const FindReplace = struct {
    find: TextField = .{ .placeholder = "Text to find (e.g. 5.1)" },
    replace: TextField = .{ .placeholder = "Leave empty to remove" },
    /// False until drawn: the field takes focus on that frame.
    shown: bool = false,

    pub fn deinit(self: *FindReplace, gpa: std.mem.Allocator) void {
        self.find.editor.deinit(gpa);
        self.replace.editor.deinit(gpa);
    }
};

/// Valid until the next call.
pub const Result = union(enum) {
    cancel,
    apply: struct { find: []const u8, replace: []const u8 },
};

/// Null while it is open.
pub fn findReplace(ui: *Ui, gpa: std.mem.Allocator, state: *FindReplace) !?Result {
    const c = ui.canvas;
    const field_h = common.controlHeight(c);
    const f = dialog.begin(ui, Ui.id(state), "Batch Rename", width, 2 * dialog.formHeight(c, field_h) + dialog.gap);
    defer dialog.end(ui);
    if (!state.shown) {
        ui.takeFocus(Ui.id(&state.find));
        state.shown = true;
    }
    var y = f.content.y;
    _ = try text_field.field(ui, gpa, &state.find, dialog.formRow(ui, f.content, &y, "Find", field_h));
    _ = try text_field.field(ui, gpa, &state.replace, dialog.formRow(ui, f.content, &y, "Replace With", field_h));

    const picked = dialog.buttons(ui, f, &.{ .{ .text = "Cancel" }, .{ .text = "Apply" } }) orelse return null;
    state.shown = false;
    if (picked == 0) return .cancel;
    return .{ .apply = .{ .find = state.find.editor.text.items, .replace = state.replace.editor.text.items } };
}
