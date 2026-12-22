//! One TrueType font through stb_truetype.
const c = @import("stb");

pub const Face = struct {
    info: c.stbtt_fontinfo,

    /// `bytes` must outlive the face.
    pub fn init(bytes: []const u8) Face {
        var info: c.stbtt_fontinfo = undefined;
        if (c.stbtt_InitFont(&info, bytes.ptr, 0) == 0) @panic("bad built-in font");
        return .{ .info = info };
    }

    pub fn load(bytes: []const u8, index: c_int) ?Face {
        const offset = c.stbtt_GetFontOffsetForIndex(bytes.ptr, index);
        var info: c.stbtt_fontinfo = undefined;
        if (offset < 0 or c.stbtt_InitFont(&info, bytes.ptr, offset) == 0) return null;
        return .{ .info = info };
    }

    pub fn scaleForEm(self: *const Face, px: f32) f32 {
        return c.stbtt_ScaleForMappingEmToPixels(&self.info, px);
    }

    pub fn glyphOf(self: *const Face, cp: u21) u32 {
        return @intCast(c.stbtt_FindGlyphIndex(&self.info, cp));
    }

    pub fn advance(self: *const Face, glyph: u32) f32 {
        var width: c_int = 0;
        var bearing: c_int = 0;
        c.stbtt_GetGlyphHMetrics(&self.info, @intCast(glyph), &width, &bearing);
        return @floatFromInt(width);
    }

    pub fn vertical(self: *const Face) [2]f32 {
        var ascent: c_int = 0;
        var descent: c_int = 0;
        var gap: c_int = 0;
        c.stbtt_GetFontVMetrics(&self.info, &ascent, &descent, &gap);
        return .{ @floatFromInt(ascent), @floatFromInt(descent) };
    }

    pub const Box = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

    /// Relative to the pen on the baseline.
    pub fn box(self: *const Face, glyph: u32, scale: f32) Box {
        var b: [4]c_int = undefined;
        c.stbtt_GetGlyphBitmapBox(&self.info, @intCast(glyph), scale, scale, &b[0], &b[1], &b[2], &b[3]);
        return .{ .x0 = b[0], .y0 = b[1], .x1 = b[2], .y1 = b[3] };
    }

    pub fn render(self: *const Face, glyph: u32, scale: f32, out: []u8, w: usize, h: usize, stride: usize) void {
        c.stbtt_MakeGlyphBitmap(&self.info, out.ptr, @intCast(w), @intCast(h), @intCast(stride), scale, scale, @intCast(glyph));
    }
};
