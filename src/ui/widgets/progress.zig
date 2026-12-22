const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const Ui = @import("../context.zig").Ui;
const Rect = canvas_zig.Rect;

/// `fraction` is clamped to 0..1, NaN included.
pub fn bar(ui: *Ui, r: Rect, fraction: f32) void {
    const c = ui.canvas;
    c.box(r, theme.bg_tertiary, theme.border, theme.metrics.border);
    const inner = r.inset(theme.metrics.border);
    const f = if (std.math.isNan(fraction)) 0 else std.math.clamp(fraction, 0, 1);
    c.fillRect(.{ .x = inner.x, .y = inner.y, .w = inner.w * f, .h = inner.h }, theme.accent_primary);
}
