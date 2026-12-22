//! The frame every modal dialog shares. Draw widgets in `Frame.content` between
//! `begin` and `end`.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const button_zig = @import("button.zig");
const label_zig = @import("label.zig");
const context = @import("../context.zig");
const Ui = context.Ui;
const Rect = canvas_zig.Rect;

pub const pad = 16;
pub const gap = 14;
const backdrop: theme.Color = .{ .r = 0, .g = 0, .b = 0, .a = 140 };

pub const Frame = struct {
    panel: Rect,
    content: Rect,
    /// Name the dialog's own parts `Ui.child(id, n)` with n >= 1.
    id: context.Id,
};

pub const Button = struct {
    text: []const u8,
    enabled: bool = true,
};

pub fn begin(ui: *Ui, id: context.Id, title: []const u8, width: f32, content_h: f32) Frame {
    ui.beginLayer();
    const c = ui.canvas;
    const cw, const ch = c.size();
    c.fillRect(.{ .x = 0, .y = 0, .w = cw, .h = ch }, backdrop);

    const title_h = c.lineHeight(.h2);
    const buttons_h = common.controlHeight(c);
    const w = @min(width, cw - 2 * pad);
    const h = @min(pad + title_h + gap + content_h + gap + buttons_h + pad, ch - 2 * pad);
    const panel: Rect = .{ .x = @round((cw - w) / 2), .y = @round((ch - h) / 2), .w = w, .h = h };
    c.box(panel, theme.bg_primary, theme.border, theme.metrics.border);
    c.text(panel.x + pad, panel.y + pad, title, .h2, theme.text_primary);

    const top = panel.y + pad + title_h + gap;
    const content: Rect = .{
        .x = panel.x + pad,
        .y = top,
        .w = w - 2 * pad,
        .h = @max(0, panel.y + h - pad - buttons_h - gap - top),
    };
    return .{ .panel = panel, .content = content, .id = id };
}

/// Returns the button clicked; the last is the primary. Enter clicks the last
/// and Escape the first, unless a list is open.
pub fn buttons(ui: *Ui, f: Frame, items: []const Button) ?usize {
    const c = ui.canvas;
    const ids = Ui.child(f.id, 0);
    const h = common.controlHeight(c);
    const y = f.panel.y + f.panel.h - pad - h;
    var x = f.panel.x + f.panel.w - pad;
    var picked: ?usize = null;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        const b = items[i];
        const w = button_zig.size(c, b.text)[0];
        x -= w;
        const kind: button_zig.Kind = if (i == items.len - 1) .primary else .secondary;
        if (button_zig.button(ui, Ui.child(ids, i), .{ .x = x, .y = y, .w = w, .h = h }, b.text, kind, b.enabled)) picked = i;
        x -= 8;
    }
    if (items.len == 0 or ui.blocked != null) return picked;
    for (ui.keys()) |k| switch (k.key) {
        .enter => if (items[items.len - 1].enabled) {
            picked = items.len - 1;
        },
        .escape => if (items[0].enabled) {
            picked = 0;
        },
        else => {},
    };
    return picked;
}

pub const label_gap = 6;

pub fn formHeight(canvas: canvas_zig.Canvas, h: f32) f32 {
    return canvas.lineHeight(.label) + label_gap + h;
}

/// Returns the place for a control under the label and moves `y` past it.
pub fn formRow(ui: *Ui, content: Rect, y: *f32, caption: []const u8, h: f32) Rect {
    const lh = ui.canvas.lineHeight(.label);
    label_zig.label(ui, .{ .x = content.x, .y = y.*, .w = content.w, .h = lh }, caption, .label, theme.text_primary);
    const r: Rect = .{ .x = content.x, .y = y.* + lh + label_gap, .w = content.w, .h = h };
    y.* += formHeight(ui.canvas, h) + gap;
    return r;
}

pub fn end(ui: *Ui) void {
    ui.endLayer();
}

const testing = std.testing;

test "the page below a dialog gets no pointer; buttons click; Enter and Escape pick" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    const items = [_]Button{ .{ .text = "No" }, .{ .text = "Yes" } };
    const page: Rect = .{ .x = 0, .y = 0, .w = 900, .h = 850 };

    var picked: ?usize = null;
    for (0..2) |_| {
        ui.begin(rec.canvas());
        const f = begin(&ui, 1, "Clear all?", 400, 40);
        picked = buttons(&ui, f, &items);
        end(&ui);
        ui.end();
    }
    try testing.expectEqual(@as(?usize, null), picked);
    ui.input.mouse = .{ 1, 1 };
    ui.begin(rec.canvas());
    try testing.expect(!ui.hover(page));
    const f = begin(&ui, 1, "Clear all?", 400, 40);
    try testing.expectEqual(@as(f32, 400 - 2 * pad), f.content.w);
    try testing.expectEqual(@as(f32, 40), f.content.h);
    _ = buttons(&ui, f, &items);
    end(&ui);
    ui.end();

    const yes = rec.find("Yes").?;
    ui.input.mouse = .{ yes.x + 1, yes.y + 1 };
    ui.input.pressed = true;
    ui.input.released = true;
    ui.begin(rec.canvas());
    picked = buttons(&ui, begin(&ui, 1, "Clear all?", 400, 40), &items);
    end(&ui);
    ui.end();
    try testing.expectEqual(@as(?usize, 1), picked);

    for ([_]@import("../input.zig").Key{ .enter, .escape }, [_]usize{ 1, 0 }) |key, want| {
        ui.input.addKey(.{ .key = key });
        ui.begin(rec.canvas());
        picked = buttons(&ui, begin(&ui, 1, "Clear all?", 400, 40), &items);
        end(&ui);
        ui.end();
        try testing.expectEqual(@as(?usize, want), picked);
    }
}
