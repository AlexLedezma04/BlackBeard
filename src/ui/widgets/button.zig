const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const context = @import("../context.zig");
const Ui = context.Ui;
const Id = context.Id;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

pub const Kind = enum { primary, secondary };

const accent_pressed: theme.Color = .hex(0x565656);

const Look = struct {
    fill: theme.Color,
    border: theme.Color,
    text: theme.Color,
};

fn look(kind: Kind, enabled: bool, hovered: bool, held: bool) Look {
    switch (kind) {
        .primary => {
            const fill = if (!enabled)
                theme.bg_tertiary
            else if (held)
                accent_pressed
            else if (hovered)
                theme.accent_hover
            else
                theme.accent_primary;
            return .{ .fill = fill, .border = fill, .text = if (enabled) theme.white else theme.text_muted };
        },
        .secondary => {
            if (!enabled) return .{ .fill = theme.bg_tertiary, .border = theme.border, .text = theme.text_muted };
            if (hovered) return .{ .fill = theme.bg_elevated, .border = theme.accent_primary, .text = theme.text_primary };
            return .{ .fill = theme.bg_tertiary, .border = theme.border, .text = theme.text_primary };
        },
    }
}

pub fn button(ui: *Ui, id: Id, r: Rect, text: []const u8, kind: Kind, enabled: bool) bool {
    const clicked = enabled and ui.click(id, r);
    const hovered = enabled and ui.hover(r);
    const held = hovered and ui.active == id;
    const l = look(kind, enabled, hovered, held);

    const c = ui.canvas;
    c.box(r, l.fill, l.border, theme.metrics.border);
    const x = r.x + (r.w - c.measure(text, .body)) / 2;
    c.text(x, common.textY(c, r, .body), text, .body, l.text);
    return clicked;
}

pub fn size(canvas: Canvas, text: []const u8) [2]f32 {
    return .{ canvas.measure(text, .body) + 2 * theme.metrics.button_pad_x, common.controlHeight(canvas) };
}
