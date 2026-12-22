//! What the UI draws on. Units are pixels at 100% scale.
const std = @import("std");
const theme = @import("theme.zig");
const Color = theme.Color;

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(r: Rect, p: [2]f32) bool {
        return p[0] >= r.x and p[0] < r.x + r.w and p[1] >= r.y and p[1] < r.y + r.h;
    }

    /// Empty when they do not meet.
    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        return .{ .x = x0, .y = y0, .w = @max(0, @min(a.x + a.w, b.x + b.w) - x0), .h = @max(0, @min(a.y + a.h, b.y + b.h) - y0) };
    }

    pub fn inset(r: Rect, d: f32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
    }
};

pub const Image = enum {
    mark,
};

pub const Canvas = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        size: *const fn (*anyopaque) [2]f32,
        fillRect: *const fn (*anyopaque, Rect, Color) void,
        /// `x`, `y` is the top left of the line.
        text: *const fn (*anyopaque, f32, f32, []const u8, theme.Size, Color) void,
        measure: *const fn (*anyopaque, []const u8, theme.Size) f32,
        lineHeight: *const fn (*anyopaque, theme.Size) f32,
        /// Limits drawing until the next call; null draws everywhere.
        clip: *const fn (*anyopaque, ?Rect) void,
        image: *const fn (*anyopaque, Image, Rect) void,
    };

    /// `T` has the methods of `VTable`.
    pub fn of(comptime T: type, impl: *T) Canvas {
        const gen = struct {
            fn cast(p: *anyopaque) *T {
                return @ptrCast(@alignCast(p));
            }
            const vtable: VTable = .{
                .size = struct {
                    fn f(p: *anyopaque) [2]f32 {
                        return cast(p).size();
                    }
                }.f,
                .fillRect = struct {
                    fn f(p: *anyopaque, r: Rect, c: Color) void {
                        cast(p).fillRect(r, c);
                    }
                }.f,
                .text = struct {
                    fn f(p: *anyopaque, x: f32, y: f32, s: []const u8, z: theme.Size, c: Color) void {
                        cast(p).text(x, y, s, z, c);
                    }
                }.f,
                .measure = struct {
                    fn f(p: *anyopaque, s: []const u8, z: theme.Size) f32 {
                        return cast(p).measure(s, z);
                    }
                }.f,
                .lineHeight = struct {
                    fn f(p: *anyopaque, z: theme.Size) f32 {
                        return cast(p).lineHeight(z);
                    }
                }.f,
                .clip = struct {
                    fn f(p: *anyopaque, r: ?Rect) void {
                        cast(p).clip(r);
                    }
                }.f,
                .image = struct {
                    fn f(p: *anyopaque, i: Image, r: Rect) void {
                        cast(p).image(i, r);
                    }
                }.f,
            };
        };
        return .{ .ptr = impl, .vtable = &gen.vtable };
    }

    pub fn size(self: Canvas) [2]f32 {
        return self.vtable.size(self.ptr);
    }
    pub fn fillRect(self: Canvas, r: Rect, c: Color) void {
        self.vtable.fillRect(self.ptr, r, c);
    }
    pub fn text(self: Canvas, x: f32, y: f32, s: []const u8, z: theme.Size, c: Color) void {
        self.vtable.text(self.ptr, x, y, s, z, c);
    }
    pub fn measure(self: Canvas, s: []const u8, z: theme.Size) f32 {
        return self.vtable.measure(self.ptr, s, z);
    }
    pub fn lineHeight(self: Canvas, z: theme.Size) f32 {
        return self.vtable.lineHeight(self.ptr, z);
    }
    pub fn clip(self: Canvas, r: ?Rect) void {
        self.vtable.clip(self.ptr, r);
    }
    pub fn image(self: Canvas, i: Image, r: Rect) void {
        self.vtable.image(self.ptr, i, r);
    }

    /// Drawn inside `r`.
    pub fn outline(self: Canvas, r: Rect, w: f32, c: Color) void {
        self.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = w }, c);
        self.fillRect(.{ .x = r.x, .y = r.y + r.h - w, .w = r.w, .h = w }, c);
        self.fillRect(.{ .x = r.x, .y = r.y + w, .w = w, .h = r.h - 2 * w }, c);
        self.fillRect(.{ .x = r.x + r.w - w, .y = r.y + w, .w = w, .h = r.h - 2 * w }, c);
    }

    pub fn box(self: Canvas, r: Rect, fill: Color, border: Color, w: f32) void {
        self.fillRect(r, fill);
        self.outline(r, w, border);
    }
};

/// For tests: keeps what was drawn. Text is 1 unit wide per byte, and a line is
/// `size` units high.
pub const Recorder = struct {
    width: f32 = 900,
    height: f32 = 850,
    rects: std.ArrayList(struct { rect: Rect, color: Color, clip: ?Rect }) = .empty,
    texts: std.ArrayList(struct { x: f32, y: f32, text: []const u8, size: theme.Size, color: Color, clip: ?Rect }) = .empty,
    images: std.ArrayList(struct { image: Image, rect: Rect }) = .empty,
    clipped: ?Rect = null,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Recorder) void {
        self.rects.deinit(self.allocator);
        self.texts.deinit(self.allocator);
        self.images.deinit(self.allocator);
    }

    pub fn clear(self: *Recorder) void {
        self.rects.clearRetainingCapacity();
        self.texts.clearRetainingCapacity();
        self.images.clearRetainingCapacity();
    }
    pub fn canvas(self: *Recorder) Canvas {
        return .of(Recorder, self);
    }
    pub fn size(self: *Recorder) [2]f32 {
        return .{ self.width, self.height };
    }
    pub fn fillRect(self: *Recorder, r: Rect, c: Color) void {
        self.rects.append(self.allocator, .{ .rect = r, .color = c, .clip = self.clipped }) catch {};
    }
    pub fn text(self: *Recorder, x: f32, y: f32, s: []const u8, z: theme.Size, c: Color) void {
        self.texts.append(self.allocator, .{ .x = x, .y = y, .text = s, .size = z, .color = c, .clip = self.clipped }) catch {};
    }
    pub fn measure(_: *Recorder, s: []const u8, _: theme.Size) f32 {
        return @floatFromInt(s.len);
    }
    pub fn lineHeight(_: *Recorder, z: theme.Size) f32 {
        return z.units();
    }
    pub fn clip(self: *Recorder, r: ?Rect) void {
        self.clipped = r;
    }
    pub fn image(self: *Recorder, i: Image, r: Rect) void {
        self.images.append(self.allocator, .{ .image = i, .rect = r }) catch {};
    }

    pub fn find(self: *const Recorder, s: []const u8) ?@TypeOf(self.texts.items[0]) {
        for (self.texts.items) |t| if (std.mem.eql(u8, t.text, s)) return t;
        return null;
    }
};
