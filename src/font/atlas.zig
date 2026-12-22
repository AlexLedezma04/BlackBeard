//! One square RGBA picture holding every glyph drawn so far, rendered on demand.
//! When it is full it starts again and `generation` changes.
const std = @import("std");
const Face = @import("truetype.zig").Face;
const inter = @import("inter.zig");
const fallback = @import("fallback.zig");

pub const size = 1024;
/// Empty pixels around each glyph, so neighbours never bleed in.
const pad = 1;

/// Position in the atlas, and offset from the pen on the baseline, in pixels.
pub const Glyph = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    left: i16,
    top: i16,
};

pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

const Key = struct { cp: u21, px: u16 };

pub const Atlas = struct {
    allocator: std.mem.Allocator,
    /// White, with the glyph coverage as alpha.
    pixels: []u8,
    glyphs: std.AutoHashMapUnmanaged(Key, Glyph) = .empty,
    shelf_y: u32 = pad,
    shelf_h: u32 = 0,
    shelf_x: u32 = pad,
    /// The part changed since the last `clean`.
    dirty: ?Rect = null,
    generation: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) !Atlas {
        const pixels = try allocator.alloc(u8, size * size * 4);
        clearPixels(pixels);
        return .{ .allocator = allocator, .pixels = pixels };
    }

    pub fn deinit(self: *Atlas) void {
        self.glyphs.deinit(self.allocator);
        self.allocator.free(self.pixels);
    }

    fn clearPixels(pixels: []u8) void {
        var i: usize = 0;
        while (i < pixels.len) : (i += 4) pixels[i..][0..4].* = .{ 0xFF, 0xFF, 0xFF, 0 };
    }

    pub fn reset(self: *Atlas) void {
        self.glyphs.clearRetainingCapacity();
        clearPixels(self.pixels);
        self.shelf_y = pad;
        self.shelf_h = 0;
        self.shelf_x = pad;
        self.dirty = .{ .x = 0, .y = 0, .w = size, .h = size };
        self.generation +%= 1;
    }

    pub fn clean(self: *Atlas) void {
        self.dirty = null;
    }

    /// Null only when out of memory.
    pub fn get(self: *Atlas, cp: u21, px: u16) ?Glyph {
        const key: Key = .{ .cp = cp, .px = px };
        if (self.glyphs.get(key)) |glyph| return glyph;
        const face = faceFor(cp);
        const scale = face.scaleForEm(@floatFromInt(px));
        const index = face.glyphOf(cp);
        const box = face.box(index, scale);
        const w: u32 = @intCast(@max(box.x1 - box.x0, 0));
        const h: u32 = @intCast(@max(box.y1 - box.y0, 0));
        if (w + 2 * pad > size or h + 2 * pad > size) return null;

        if (self.shelf_x + w + pad > size) {
            self.shelf_y += self.shelf_h + pad;
            self.shelf_x = pad;
            self.shelf_h = 0;
        }
        if (self.shelf_y + h + pad > size) {
            self.reset();
            return self.get(cp, px);
        }
        const glyph: Glyph = .{
            .x = @intCast(self.shelf_x),
            .y = @intCast(self.shelf_y),
            .w = @intCast(w),
            .h = @intCast(h),
            .left = @intCast(box.x0),
            .top = @intCast(box.y0),
        };
        self.glyphs.put(self.allocator, key, glyph) catch return null;
        self.shelf_x += w + pad;
        self.shelf_h = @max(self.shelf_h, h);
        if (w > 0 and h > 0) self.render(face, index, scale, glyph);
        return glyph;
    }

    fn render(self: *Atlas, face: *const Face, index: u32, scale: f32, glyph: Glyph) void {
        const w: usize = glyph.w;
        const h: usize = glyph.h;
        const coverage = self.allocator.alloc(u8, w * h) catch return;
        defer self.allocator.free(coverage);
        @memset(coverage, 0);
        face.render(index, scale, coverage, w, h, w);
        for (0..h) |row| {
            for (0..w) |col| {
                const at = ((glyph.y + row) * size + glyph.x + col) * 4;
                self.pixels[at + 3] = coverage[row * w + col];
            }
        }
        self.markDirty(.{ .x = glyph.x, .y = glyph.y, .w = glyph.w, .h = glyph.h });
    }

    fn markDirty(self: *Atlas, r: Rect) void {
        const old = self.dirty orelse {
            self.dirty = r;
            return;
        };
        const x0 = @min(old.x, r.x);
        const y0 = @min(old.y, r.y);
        const x1 = @max(old.x + old.w, r.x + r.w);
        const y1 = @max(old.y + old.h, r.y + r.h);
        self.dirty = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }
};

/// Inter, unless it lacks `cp` and a system font has it.
pub fn faceFor(cp: u21) *const Face {
    const face = inter.face();
    if (face.glyphOf(cp) != 0) return face;
    return fallback.find(cp) orelse face;
}

const testing = std.testing;

test "a glyph is rendered once, has ink, and marks its part dirty" {
    var atlas: Atlas = try .init(testing.allocator);
    defer atlas.deinit();
    const a = atlas.get('A', 14).?;
    try testing.expect(a.w > 0 and a.h > 0);
    try testing.expect(a.top < 0);
    var ink: usize = 0;
    for (0..a.h) |row| for (0..a.w) |col| {
        ink += atlas.pixels[((a.y + row) * size + a.x + col) * 4 + 3];
    };
    try testing.expect(ink > 0);
    try testing.expect(atlas.dirty != null);
    atlas.clean();
    try testing.expectEqual(a, atlas.get('A', 14).?);
    try testing.expect(atlas.dirty == null);
}
