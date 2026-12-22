//! One-line text layout. Pen positions are rounded, so glyphs stay sharp.
const std = @import("std");
const atlas = @import("atlas.zig");
const inter = @import("inter.zig");

pub fn pixels(size: f32, scale: f32) u16 {
    return @intFromFloat(@max(1, @round(size * scale)));
}

pub const Metrics = struct {
    ascent: f32,
    height: f32,
};

pub fn metrics(px: u16) Metrics {
    const f = inter.face();
    const ascent, const descent = f.vertical();
    const scale = f.scaleForEm(@floatFromInt(px));
    return .{ .ascent = @round(ascent * scale), .height = @round((ascent - descent) * scale) };
}

pub fn advance(cp: u21, px: u16) f32 {
    const f = atlas.faceFor(cp);
    return f.advance(f.glyphOf(cp)) * f.scaleForEm(@floatFromInt(px));
}

pub fn width(text: []const u8, px: u16) f32 {
    var w: f32 = 0;
    var it: Codepoints = .{ .bytes = text };
    while (it.next()) |cp| w += advance(cp, px);
    return w;
}

/// Invalid bytes come out as U+FFFD, so any file name can be drawn.
pub const Codepoints = struct {
    bytes: []const u8,
    i: usize = 0,

    pub fn next(self: *Codepoints) ?u21 {
        if (self.i >= self.bytes.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(self.bytes[self.i]) catch {
            self.i += 1;
            return 0xFFFD;
        };
        if (self.i + len > self.bytes.len) {
            self.i += 1;
            return 0xFFFD;
        }
        const cp = std.unicode.utf8Decode(self.bytes[self.i..][0..len]) catch {
            self.i += 1;
            return 0xFFFD;
        };
        self.i += len;
        return cp;
    }
};
