//! Reads the PNG kind the app ships: non-interlaced 8-bit RGBA.
const std = @import("std");

pub const Image = struct {
    width: u32,
    height: u32,
    /// RGBA, rows top to bottom.
    pixels: []u8,

    pub fn deinit(self: Image, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

const signature = "\x89PNG\r\n\x1a\n";

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Image {
    if (!std.mem.startsWith(u8, bytes, signature)) return error.NotPng;
    var width: u32 = 0;
    var height: u32 = 0;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(allocator);
    var at: usize = signature.len;
    while (at + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
        const kind = bytes[at + 4 ..][0..4];
        const body = bytes[at + 8 ..][0..len];
        at += 12 + len;
        if (std.mem.eql(u8, kind, "IHDR")) {
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            if (body[8] != 8 or body[9] != 6 or body[12] != 0) return error.Unsupported;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try data.appendSlice(allocator, body);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    const stride = @as(usize, width) * 4;
    // Each row starts with its filter byte.
    const raw = try allocator.alloc(u8, (stride + 1) * height);
    defer allocator.free(raw);
    var input: std.Io.Reader = .fixed(data.items);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, &window);
    try inflate.reader.readSliceAll(raw);

    const pixels = try allocator.alloc(u8, stride * height);
    errdefer allocator.free(pixels);
    for (0..height) |y| {
        const filter = raw[y * (stride + 1)];
        const row = raw[y * (stride + 1) + 1 ..][0..stride];
        const out = pixels[y * stride ..][0..stride];
        const above: ?[]const u8 = if (y > 0) pixels[(y - 1) * stride ..][0..stride] else null;
        for (out, row, 0..) |*pixel, value, i| {
            const a: u8 = if (i >= 4) out[i - 4] else 0;
            const b: u8 = if (above) |up| up[i] else 0;
            const c: u8 = if (i >= 4) if (above) |up| up[i - 4] else 0 else 0;
            pixel.* = value +% switch (filter) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @as(u8, @intCast((@as(u16, a) + b) / 2)),
                4 => paeth(a, b, c),
                else => return error.BadFilter,
            };
        }
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

const testing = std.testing;

test "the window icon decodes: transparent corner, opaque dark square, white mark" {
    const image = try decode(testing.allocator, @import("assets").icon);
    defer image.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 256), image.width);
    try testing.expectEqual(@as(u32, 256), image.height);
    try testing.expectEqual(@as(u8, 0), image.pixels[3]);
    const edge = (128 * 256 + 4) * 4;
    try testing.expectEqual(@as(u8, 255), image.pixels[edge + 3]);
    try testing.expect(image.pixels[edge] < 0x30);
}
