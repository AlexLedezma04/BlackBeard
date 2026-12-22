//! A vertical scrollbar. `r` is as high as the view it scrolls.
const theme = @import("../theme.zig");
const Rect = @import("../canvas.zig").Rect;
const context = @import("../context.zig");
const Ui = context.Ui;

pub const width = 10;
const min_thumb = 20;

pub const Scroll = struct {
    offset: f32 = 0,
    grab: f32 = 0,

    pub fn clamp(self: *Scroll, view_h: f32, content_h: f32) void {
        self.offset = @min(@max(self.offset, 0), @max(0, content_h - view_h));
    }
};

/// Drags the thumb and draws the bar.
pub fn scrollbar(ui: *Ui, id: context.Id, r: Rect, state: *Scroll, content_h: f32) void {
    const before = thumbRect(r, state.offset, content_h);
    if (ui.press(id, before, false)) state.grab = ui.input.mouse[1] - before.y;
    const dragging = ui.active == id and ui.input.down;
    const span = r.h - before.h;
    if (dragging and span > 0) {
        state.offset = (ui.input.mouse[1] - state.grab - r.y) / span * (content_h - r.h);
        state.clamp(r.h, content_h);
    }
    const thumb = thumbRect(r, state.offset, content_h);
    ui.canvas.fillRect(r, theme.bg_secondary);
    ui.canvas.fillRect(thumb, if (dragging or ui.hover(thumb)) theme.border else theme.bg_elevated);
}

fn thumbRect(r: Rect, offset: f32, content_h: f32) Rect {
    const h = @min(r.h, @max(min_thumb, r.h * r.h / content_h));
    return .{ .x = r.x, .y = r.y + (r.h - h) * offset / (content_h - r.h), .w = r.w, .h = h };
}
