const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const label = @import("label.zig");
const context = @import("../context.zig");
const Ui = context.Ui;
const Id = context.Id;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

const m = theme.metrics;

pub fn entryHeight(canvas: Canvas) f32 {
    return canvas.lineHeight(.nav) + 2 * m.nav_pad_y;
}

/// Returns the entry clicked.
pub fn sidebar(ui: *Ui, id: Id, r: Rect, labels: []const []const u8, active: usize) ?usize {
    const c = ui.canvas;
    c.fillRect(r, theme.bg_secondary);
    c.fillRect(.{ .x = r.x + r.w - m.border, .y = r.y, .w = m.border, .h = r.h }, theme.border_subtle);
    c.image(.mark, .{ .x = r.x + (r.w - m.sidebar_logo) / 2, .y = r.y + m.sidebar_logo_pad, .w = m.sidebar_logo, .h = m.sidebar_logo });

    const h = entryHeight(c);
    var y = r.y + m.sidebar_logo_pad + m.sidebar_logo + m.sidebar_logo_pad;
    var clicked: ?usize = null;
    for (labels, 0..) |text, i| {
        const entry: Rect = .{ .x = r.x, .y = y, .w = r.w - m.border, .h = h };
        y += h;
        if (ui.activate(Ui.child(id, i), entry)) clicked = i;
        const hovered = ui.hover(entry);
        if (i == active) {
            c.fillRect(entry, theme.bg_tertiary);
            c.fillRect(.{ .x = entry.x, .y = entry.y, .w = m.nav_marker, .h = entry.h }, theme.accent_primary);
        } else if (hovered) {
            c.fillRect(entry, theme.bg_tertiary);
        }
        const color = if (i == active) theme.text_primary else if (hovered) theme.text_secondary else theme.text_muted;
        label.label(ui, .{ .x = entry.x + m.nav_pad_x, .y = entry.y, .w = entry.w - m.nav_pad_x, .h = entry.h }, text, .nav, color);
        ui.focusRing(Ui.child(id, i), entry);
    }
    return clicked;
}
