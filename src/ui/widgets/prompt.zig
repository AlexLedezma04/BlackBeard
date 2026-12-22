//! A dialog that asks for one line of text.
const std = @import("std");
const theme = @import("../theme.zig");
const common = @import("common.zig");
const dialog = @import("dialog.zig");
const label = @import("label.zig");
const text_field = @import("text_field.zig");
const Ui = @import("../context.zig").Ui;
const TextField = text_field.TextField;

const width = 420;

pub const Prompt = struct {
    field: TextField = .{},
    /// False until drawn: the field is emptied and focused on that frame.
    shown: bool = false,

    pub fn deinit(self: *Prompt, gpa: std.mem.Allocator) void {
        self.field.editor.deinit(gpa);
    }
};

/// Valid until the next call.
pub const Result = union(enum) {
    cancel,
    ok: []const u8,
};

/// Null while it is open.
pub fn prompt(ui: *Ui, gpa: std.mem.Allocator, state: *Prompt, title: []const u8, header: []const u8, caption: []const u8) !?Result {
    const c = ui.canvas;
    const field_h = common.controlHeight(c);
    const header_h = label.paragraphHeight(c, header, .body, width - 2 * dialog.pad);
    const content_h = header_h + dialog.gap + dialog.formHeight(c, field_h);
    const f = dialog.begin(ui, Ui.id(state), title, width, content_h);
    defer dialog.end(ui);
    if (!state.shown) {
        try state.field.editor.set(gpa, "");
        ui.takeFocus(Ui.id(&state.field));
        state.shown = true;
    }
    label.paragraph(ui, .{ .x = f.content.x, .y = f.content.y, .w = f.content.w, .h = header_h }, header, .body, theme.text_primary);
    var y = f.content.y + header_h + dialog.gap;
    _ = try text_field.field(ui, gpa, &state.field, dialog.formRow(ui, f.content, &y, caption, field_h));

    const picked = dialog.buttons(ui, f, &.{ .{ .text = "Cancel" }, .{ .text = "OK" } }) orelse return null;
    state.shown = false;
    if (picked == 0) return .cancel;
    return .{ .ok = state.field.editor.text.items };
}
