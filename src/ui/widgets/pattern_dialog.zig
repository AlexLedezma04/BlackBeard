//! The "File names" dialog.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const button = @import("button.zig");
const combo = @import("combo.zig");
const dialog = @import("dialog.zig");
const label = @import("label.zig");
const text_field = @import("text_field.zig");
const Ui = @import("../context.zig").Ui;
const Pattern = @import("../../domains/cue/patterns.zig").Pattern;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

const width = 560;
const group_gap = dialog.gap;
const button_gap = 8;
const list_h = 160;
const row_pad = 4;
const save_text = "Save as preset\u{2026}";
const delete_text = "Delete preset";

/// `preset_changed` is the only one that does not close the dialog.
pub const Action = enum { cancel, apply, save, delete, preset_changed };

pub const PatternDialog = struct {
    preset: combo.Combo = .{},
    pattern: text_field.TextField = .{ .placeholder = "{track:02d} - {title}" },

    pub fn deinit(self: *PatternDialog, gpa: std.mem.Allocator) void {
        self.pattern.editor.deinit(gpa);
    }
};

/// Null when nothing was asked for this frame.
pub fn patternDialog(
    ui: *Ui,
    gpa: std.mem.Allocator,
    state: *PatternDialog,
    presets: []const []const u8,
    tokens: []const Pattern,
    preview: []const []const u8,
    can_delete: bool,
) !?Action {
    const c = ui.canvas;
    const f = dialog.begin(ui, Ui.id(state), "File names", width, contentHeight(c));
    defer dialog.end(ui);

    const ctrl = common.controlHeight(c);
    var y = f.content.y;
    var action: ?Action = null;

    const preset_r = dialog.formRow(ui, f.content, &y, "Preset", ctrl);
    if (combo.combo(ui, &state.preset, preset_r, presets)) action = .preset_changed;

    const pattern_r = dialog.formRow(ui, f.content, &y, "Pattern", ctrl);
    _ = try text_field.field(ui, gpa, &state.pattern, pattern_r);
    var x = f.content.x;
    for (tokens, 0..) |t, i| {
        const w = button.size(c, t.name)[0];
        if (button.button(ui, Ui.child(Ui.child(f.id, 3), i), .{ .x = x, .y = y, .w = w, .h = ctrl }, t.name, .secondary, true)) {
            try state.pattern.editor.insert(gpa, t.pattern);
            ui.takeFocus(Ui.id(&state.pattern));
        }
        x += w + button_gap;
    }
    y += ctrl + group_gap;

    const save_w = button.size(c, save_text)[0];
    const save_r: Rect = .{ .x = f.content.x, .y = y, .w = save_w, .h = ctrl };
    const delete_r: Rect = .{ .x = save_r.x + save_r.w + button_gap, .y = y, .w = button.size(c, delete_text)[0], .h = ctrl };
    if (button.button(ui, Ui.child(f.id, 1), save_r, save_text, .secondary, true)) action = .save;
    if (button.button(ui, Ui.child(f.id, 2), delete_r, delete_text, .secondary, can_delete)) action = .delete;
    y += ctrl + group_gap;

    const list_r = dialog.formRow(ui, f.content, &y, "Preview (first 5 tracks)", list_h);
    previewList(ui, list_r, preview);

    if (dialog.buttons(ui, f, &.{ .{ .text = "Cancel" }, .{ .text = "Apply" } })) |i| {
        action = if (i == 0) .cancel else .apply;
    }
    return action;
}

fn contentHeight(c: Canvas) f32 {
    const ctrl = common.controlHeight(c);
    return dialog.formHeight(c, ctrl) + group_gap + // preset
        dialog.formHeight(c, ctrl) + group_gap + // pattern
        2 * (ctrl + group_gap) + // tokens, preset buttons
        dialog.formHeight(c, list_h);
}

fn previewList(ui: *Ui, r: Rect, rows: []const []const u8) void {
    const c = ui.canvas;
    c.box(r, theme.bg_secondary, theme.border, theme.metrics.border);
    const inner = r.inset(theme.metrics.border);
    const row_h = c.lineHeight(.body) + 2 * row_pad;
    for (rows, 0..) |s, i| {
        const y = inner.y + @as(f32, @floatFromInt(i)) * row_h;
        if (y + row_h > inner.y + inner.h) break;
        const row: Rect = .{ .x = inner.x + theme.metrics.field_pad_x, .y = y, .w = inner.w - 2 * theme.metrics.field_pad_x, .h = row_h };
        label.label(ui, row, s, .body, theme.text_primary);
    }
}
