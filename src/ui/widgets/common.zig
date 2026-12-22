const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

pub fn textY(canvas: Canvas, r: Rect, size: theme.Size) f32 {
    return r.y + (r.h - canvas.lineHeight(size)) / 2;
}

pub fn controlHeight(canvas: Canvas) f32 {
    return @max(theme.metrics.field_min_h, canvas.lineHeight(.body) + 2 * theme.metrics.button_pad_y);
}
