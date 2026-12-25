const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const Ui = @import("../context.zig").Ui;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

pub fn label(ui: *Ui, r: Rect, s: []const u8, size: theme.Size, color: theme.Color) void {
    const c = ui.canvas;
    c.clip(r);
    if (fitted(c, r, s, size, color) and ui.hover(r)) ui.tip = s;
    c.clip(null);
}

const ellipsis = "\u{2026}";

/// Cuts `s` with "\u{2026}" when it is wider than `r`. True when it did.
pub fn fitted(c: Canvas, r: Rect, s: []const u8, size: theme.Size, color: theme.Color) bool {
    const y = common.textY(c, r, size);
    if (c.measure(s, size) <= r.w) {
        c.text(r.x, y, s, size, color);
        return false;
    }
    const room = r.w - c.measure(ellipsis, size);
    var end: usize = 0;
    while (end < s.len) {
        const next = @min(s.len, end + (std.unicode.utf8ByteSequenceLength(s[end]) catch 1));
        if (c.measure(s[0..next], size) > room) break;
        end = next;
    }
    c.text(r.x, y, s[0..end], size, color);
    c.text(r.x + c.measure(s[0..end], size), y, ellipsis, size, color);
    return true;
}

/// Breaks at spaces and '\n'; a word wider than `width` gets its own line.
pub const Lines = struct {
    canvas: Canvas,
    text: []const u8,
    size: theme.Size,
    width: f32,
    pos: usize = 0,

    pub fn next(self: *Lines) ?[]const u8 {
        const t = self.text;
        if (self.pos >= t.len) return null;
        const start = self.pos;
        if (t[start] == '\n') {
            self.pos += 1;
            return t[start..start];
        }
        const para_end = std.mem.indexOfScalarPos(u8, t, start, '\n') orelse t.len;
        var end = start;
        var taken = false;
        var stop = std.mem.indexOfScalarPos(u8, t[0..para_end], start, ' ') orelse para_end;
        while (true) {
            if (taken and self.canvas.measure(t[start..stop], self.size) > self.width) break;
            end = stop;
            taken = true;
            if (stop >= para_end) break;
            stop = std.mem.indexOfScalarPos(u8, t[0..para_end], stop + 1, ' ') orelse para_end;
        }
        self.pos = if (end >= para_end) para_end + 1 else end + 1;
        return t[start..end];
    }
};

pub fn paragraph(ui: *Ui, r: Rect, s: []const u8, size: theme.Size, color: theme.Color) void {
    const c = ui.canvas;
    const line_h = c.lineHeight(size);
    var lines: Lines = .{ .canvas = c, .text = s, .size = size, .width = r.w };
    var y = r.y;
    c.clip(r);
    while (lines.next()) |line| {
        c.text(r.x, y, line, size, color);
        y += line_h;
    }
    c.clip(null);
}

pub fn paragraphHeight(canvas: Canvas, s: []const u8, size: theme.Size, width: f32) f32 {
    var lines: Lines = .{ .canvas = canvas, .text = s, .size = size, .width = width };
    var n: usize = 0;
    while (lines.next() != null) n += 1;
    return @as(f32, @floatFromInt(n)) * canvas.lineHeight(size);
}
