//! Implements the UI's `Canvas` on SDL_Renderer. Draws in output pixels.
const std = @import("std");
const c = @import("sdl.zig").c;
const Window = @import("window.zig").Window;
const theme = @import("../ui/theme.zig");
const Color = theme.Color;
const canvas_zig = @import("../ui/canvas.zig");
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;
const Image = canvas_zig.Image;
const atlas_zig = @import("../font/atlas.zig");
const Atlas = atlas_zig.Atlas;
const layout = @import("../font/text.zig");
const png = @import("png.zig");

pub const Renderer = struct {
    handle: *c.SDL_Renderer,
    atlas: Atlas,
    glyphs: *c.SDL_Texture,
    images: std.EnumArray(Image, ?*c.SDL_Texture) = .initFill(null),
    /// Output pixels per UI unit.
    scale: f32 = 1,

    const allocator = std.heap.c_allocator;

    pub fn init(window: *const Window) !Renderer {
        const handle = c.SDL_CreateRenderer(window.handle, null) orelse return sdlError("SDL_CreateRenderer");
        errdefer c.SDL_DestroyRenderer(handle);
        _ = c.SDL_SetRenderVSync(handle, 1);
        var atlas: Atlas = try .init(allocator);
        errdefer atlas.deinit();
        const glyphs = c.SDL_CreateTexture(handle, c.SDL_PIXELFORMAT_RGBA32, c.SDL_TEXTUREACCESS_STATIC, atlas_zig.size, atlas_zig.size) orelse return sdlError("SDL_CreateTexture");
        _ = c.SDL_SetTextureBlendMode(glyphs, c.SDL_BLENDMODE_BLEND);
        _ = c.SDL_SetTextureScaleMode(glyphs, c.SDL_SCALEMODE_NEAREST);
        return .{ .handle = handle, .atlas = atlas, .glyphs = glyphs };
    }

    pub fn setImage(self: *Renderer, which: Image, img: png.Image) void {
        if (self.images.get(which)) |old| c.SDL_DestroyTexture(old);
        self.images.set(which, null);
        const tex = c.SDL_CreateTexture(self.handle, c.SDL_PIXELFORMAT_RGBA32, c.SDL_TEXTUREACCESS_STATIC, @intCast(img.width), @intCast(img.height)) orelse return;
        _ = c.SDL_SetTextureBlendMode(tex, c.SDL_BLENDMODE_BLEND);
        _ = c.SDL_SetTextureScaleMode(tex, c.SDL_SCALEMODE_LINEAR);
        if (!c.SDL_UpdateTexture(tex, null, img.pixels.ptr, @intCast(img.width * 4))) {
            c.SDL_DestroyTexture(tex);
            return;
        }
        self.images.set(which, tex);
    }

    pub fn deinit(self: *Renderer) void {
        for (self.images.values) |tex| if (tex) |t| c.SDL_DestroyTexture(t);
        c.SDL_DestroyTexture(self.glyphs);
        self.atlas.deinit();
        c.SDL_DestroyRenderer(self.handle);
    }

    pub fn canvas(self: *Renderer) Canvas {
        return .of(Renderer, self);
    }

    pub fn present(self: *Renderer) void {
        _ = c.SDL_RenderPresent(self.handle);
    }

    fn outputSize(self: *Renderer) [2]f32 {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetCurrentRenderOutputSize(self.handle, &w, &h);
        return .{ @floatFromInt(w), @floatFromInt(h) };
    }

    pub fn size(self: *Renderer) [2]f32 {
        const w, const h = self.outputSize();
        return .{ w / self.scale, h / self.scale };
    }

    pub fn fillRect(self: *Renderer, r: Rect, color: Color) void {
        _ = c.SDL_SetRenderDrawColor(self.handle, color.r, color.g, color.b, color.a);
        _ = c.SDL_SetRenderDrawBlendMode(self.handle, if (color.a == 255) c.SDL_BLENDMODE_NONE else c.SDL_BLENDMODE_BLEND);
        const rect = self.pixelRect(r);
        _ = c.SDL_RenderFillRect(self.handle, &rect);
    }

    pub fn image(self: *Renderer, which: Image, r: Rect) void {
        const tex = self.images.get(which) orelse return;
        const dst = self.pixelRect(r);
        _ = c.SDL_RenderTexture(self.handle, tex, null, &dst);
    }

    pub fn text(self: *Renderer, x: f32, y: f32, s: []const u8, z: theme.Size, color: Color) void {
        const px = textPixels(self, z);
        const baseline = @round(y * self.scale) + layout.metrics(px).ascent;
        var pen = @round(x * self.scale);
        _ = c.SDL_SetTextureColorMod(self.glyphs, color.r, color.g, color.b);
        _ = c.SDL_SetTextureAlphaMod(self.glyphs, color.a);
        var it: layout.Codepoints = .{ .bytes = s };
        while (it.next()) |cp| {
            if (self.atlas.get(cp, px)) |glyph| if (glyph.w > 0) {
                self.upload();
                const src: c.SDL_FRect = .{ .x = @floatFromInt(glyph.x), .y = @floatFromInt(glyph.y), .w = @floatFromInt(glyph.w), .h = @floatFromInt(glyph.h) };
                const dst: c.SDL_FRect = .{ .x = @round(pen) + @as(f32, @floatFromInt(glyph.left)), .y = baseline + @as(f32, @floatFromInt(glyph.top)), .w = src.w, .h = src.h };
                _ = c.SDL_RenderTexture(self.handle, self.glyphs, &src, &dst);
            };
            pen += layout.advance(cp, px);
        }
    }

    pub fn measure(self: *Renderer, s: []const u8, z: theme.Size) f32 {
        return layout.width(s, textPixels(self, z)) / self.scale;
    }

    pub fn lineHeight(self: *Renderer, z: theme.Size) f32 {
        return layout.metrics(textPixels(self, z)).height / self.scale;
    }

    pub fn clip(self: *Renderer, r: ?Rect) void {
        const rect = r orelse {
            _ = c.SDL_SetRenderClipRect(self.handle, null);
            return;
        };
        const x0 = @round(rect.x * self.scale);
        const y0 = @round(rect.y * self.scale);
        const px: c.SDL_Rect = .{
            .x = @intFromFloat(x0),
            .y = @intFromFloat(y0),
            .w = @intFromFloat(@max(0, @round((rect.x + rect.w) * self.scale) - x0)),
            .h = @intFromFloat(@max(0, @round((rect.y + rect.h) * self.scale) - y0)),
        };
        _ = c.SDL_SetRenderClipRect(self.handle, &px);
    }

    /// Edges on whole pixels, so neighbouring rects meet without seams.
    fn pixelRect(self: *const Renderer, r: Rect) c.SDL_FRect {
        const x0 = @round(r.x * self.scale);
        const y0 = @round(r.y * self.scale);
        return .{ .x = x0, .y = y0, .w = @round((r.x + r.w) * self.scale) - x0, .h = @round((r.y + r.h) * self.scale) - y0 };
    }

    fn textPixels(self: *const Renderer, z: theme.Size) u16 {
        return layout.pixels(z.units(), self.scale);
    }

    fn upload(self: *Renderer) void {
        const d = self.atlas.dirty orelse return;
        const rect: c.SDL_Rect = .{ .x = @intCast(d.x), .y = @intCast(d.y), .w = @intCast(d.w), .h = @intCast(d.h) };
        const at = (d.y * atlas_zig.size + d.x) * 4;
        _ = c.SDL_UpdateTexture(self.glyphs, &rect, self.atlas.pixels[at..].ptr, atlas_zig.size * 4);
        self.atlas.clean();
    }

    /// Call before `present`.
    pub fn saveFrame(self: *Renderer, path: [:0]const u8) !void {
        const surface = c.SDL_RenderReadPixels(self.handle, null) orelse return sdlError("SDL_RenderReadPixels");
        defer c.SDL_DestroySurface(surface);
        if (!c.SDL_SaveBMP(surface, path)) return sdlError("SDL_SaveBMP");
    }
};

fn sdlError(what: []const u8) error{Sdl} {
    std.debug.print("{s} failed: {s}\n", .{ what, c.SDL_GetError() });
    return error.Sdl;
}
