const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const context = @import("../context.zig");
const Ui = context.Ui;
const Id = context.Id;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

/// True when the value changed.
pub fn checkbox(ui: *Ui, id: Id, r: Rect, value: *bool, text: []const u8) bool {
    _ = ui.press(id, r, true);
    const toggled = ui.click(id, r) or (ui.focused(id) and spacePressed(ui));
    if (toggled) value.* = !value.*;

    const c = ui.canvas;
    const hovered = ui.hover(r);
    const box_size = theme.metrics.check_box;
    const box: Rect = .{ .x = r.x, .y = r.y + (r.h - box_size) / 2, .w = box_size, .h = box_size };
    if (value.*) {
        c.fillRect(box, theme.accent_primary);
        c.fillRect(box.inset(4), theme.white);
    } else {
        const edge = if (hovered) theme.accent_primary else theme.border;
        c.box(box, theme.bg_secondary, edge, theme.metrics.border);
    }
    const x = r.x + box_size + theme.metrics.check_gap;
    c.text(x, common.textY(c, r, .body), text, .body, theme.text_primary);
    return toggled;
}

pub fn size(canvas: Canvas, text: []const u8) [2]f32 {
    const w = theme.metrics.check_box + theme.metrics.check_gap + canvas.measure(text, .body);
    return .{ w, @max(theme.metrics.check_box, canvas.lineHeight(.body)) };
}

fn spacePressed(ui: *const Ui) bool {
    for (ui.keys()) |k| if (k.key == .space) return true;
    return false;
}
