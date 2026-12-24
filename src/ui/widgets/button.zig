const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const context = @import("../context.zig");
const Ui = context.Ui;
const Id = context.Id;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

/// A page has one primary button: what it is for.
pub const Kind = enum { primary, secondary };

const Look = struct {
    fill: theme.Color,
    border: theme.Color,
    text: theme.Color,
};

fn look(kind: Kind, enabled: bool, hovered: bool, held: bool) Look {
    if (!enabled) return .{ .fill = theme.bg_tertiary, .border = theme.border_subtle, .text = theme.text_disabled };
    switch (kind) {
        .primary => {
            const fill = if (held) theme.action_pressed else if (hovered) theme.action_hover else theme.action;
            return .{ .fill = fill, .border = fill, .text = theme.white };
        },
        .secondary => {
            if (hovered) return .{ .fill = theme.bg_elevated, .border = theme.accent_primary, .text = theme.text_primary };
            return .{ .fill = theme.bg_tertiary, .border = theme.border, .text = theme.text_primary };
        },
    }
}

pub fn button(ui: *Ui, id: Id, r: Rect, text: []const u8, kind: Kind, enabled: bool) bool {
    const clicked = enabled and ui.activate(id, r);
    const hovered = enabled and ui.hover(r);
    const held = hovered and ui.active == id;
    const l = look(kind, enabled, hovered, held);

    const c = ui.canvas;
    c.box(r, l.fill, l.border, theme.metrics.border);
    const x = r.x + (r.w - c.measure(text, .body)) / 2;
    c.text(x, common.textY(c, r, .body), text, .body, l.text);
    if (enabled) ui.focusRing(id, r);
    return clicked;
}

pub fn size(canvas: Canvas, text: []const u8) [2]f32 {
    return .{ canvas.measure(text, .body) + 2 * theme.metrics.button_pad_x, common.controlHeight(canvas) };
}
