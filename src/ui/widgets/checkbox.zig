const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const context = @import("../context.zig");
const Ui = context.Ui;
const Id = context.Id;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

const mark = "\u{2713}";

/// True when the value changed.
pub fn checkbox(ui: *Ui, id: Id, r: Rect, value: *bool, text: []const u8) bool {
    const toggled = ui.activate(id, r);
    if (toggled) value.* = !value.*;

    const c = ui.canvas;
    const box_size = theme.metrics.check_box;
    const box: Rect = .{ .x = r.x, .y = r.y + (r.h - box_size) / 2, .w = box_size, .h = box_size };
    if (value.*) {
        c.fillRect(box, theme.action);
        c.text(box.x + (box.w - c.measure(mark, .label)) / 2, common.textY(c, box, .label), mark, .label, theme.white);
    } else {
        c.box(box, theme.bg_secondary, if (ui.hover(r)) theme.text_secondary else theme.accent_primary, theme.metrics.border);
    }
    ui.focusRing(id, box);
    const x = r.x + box_size + theme.metrics.check_gap;
    c.text(x, common.textY(c, r, .body), text, .body, theme.text_primary);
    return toggled;
}

pub fn size(canvas: Canvas, text: []const u8) [2]f32 {
    const w = theme.metrics.check_box + theme.metrics.check_gap + canvas.measure(text, .body);
    return .{ w, @max(theme.metrics.check_box, canvas.lineHeight(.body)) };
}
