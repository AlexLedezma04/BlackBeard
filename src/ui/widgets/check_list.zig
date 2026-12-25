//! A list of things to tick. Scrolls by whole rows.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const checkbox = @import("checkbox.zig");
const label = @import("label.zig");
const scrollbar = @import("scrollbar.zig");
const context = @import("../context.zig");
const Ui = context.Ui;
const Rect = canvas_zig.Rect;

pub const Item = struct {
    text: []const u8,
    note: []const u8 = "",
    /// Null when it cannot be ticked.
    value: ?*bool,
};

const row_pad = 5;
const pad = 10;

fn rowHeight(c: canvas_zig.Canvas) f32 {
    return checkbox.size(c, "")[1] + 2 * row_pad;
}

pub fn height(c: canvas_zig.Canvas, rows: usize) f32 {
    return @as(f32, @floatFromInt(rows)) * rowHeight(c) + 2 * theme.metrics.border;
}

pub fn checkList(ui: *Ui, id: context.Id, r: Rect, scroll: *scrollbar.Scroll, items: []const Item) void {
    const c = ui.canvas;
    const row_h = rowHeight(c);
    c.box(r, theme.bg_secondary, theme.border, theme.metrics.border);
    var body = r.inset(theme.metrics.border);
    const content_h = @as(f32, @floatFromInt(items.len)) * row_h;
    if (content_h > body.h + 1) {
        body.w -= scrollbar.width;
        if (ui.hover(r)) scroll.offset -= ui.input.wheel * 3 * row_h;
        scroll.clamp(body.h, content_h);
        scrollbar.scrollbar(ui, id, .{ .x = body.x + body.w, .y = body.y, .w = scrollbar.width, .h = body.h }, scroll, content_h);
    } else scroll.offset = 0;

    const first: usize = @intFromFloat(@ceil(scroll.offset / row_h));
    const fits: usize = @intFromFloat(@max(0, @floor((body.h + 1) / row_h)));
    const start = @min(first, items.len -| fits);
    for (items[start..@min(items.len, start + fits)], start..) |item, i| {
        const y = body.y + @as(f32, @floatFromInt(i - start)) * row_h;
        const row: Rect = .{ .x = body.x + pad, .y = y, .w = @max(0, body.w - 2 * pad), .h = row_h };
        const note_w = @min(row.w / 2, c.measure(item.note, .label));
        const text_w = @max(0, row.w - note_w - pad);
        label.label(ui, .{ .x = row.x + row.w - note_w, .y = y, .w = note_w, .h = row_h }, item.note, .label, theme.text_secondary);
        const indent = theme.metrics.check_box + theme.metrics.check_gap;
        const text_r: Rect = .{ .x = row.x + indent, .y = y, .w = @max(0, text_w - indent), .h = row_h };
        if (item.value) |value| _ = checkbox.checkbox(ui, Ui.child(id, i), .{ .x = row.x, .y = y, .w = text_w, .h = row_h }, value, "");
        label.label(ui, text_r, item.text, .body, if (item.value == null) theme.text_muted else theme.text_primary);
    }
}
