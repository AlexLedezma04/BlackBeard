//! Text file bytes → UTF-8: a BOM, then UTF-8, then ISO-8859-1.
const std = @import("std");

pub const Encoding = enum { utf8, utf8_bom, utf16le, utf16be, latin1 };

pub const Decoded = struct {
    text: []u8,
    encoding: Encoding,
};

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Decoded {
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) {
        const rest = bytes[3..];
        if (std.unicode.utf8ValidateSlice(rest)) return .{ .text = try allocator.dupe(u8, rest), .encoding = .utf8_bom };
        return .{ .text = try latin1ToUtf8(allocator, rest), .encoding = .latin1 };
    }
    if (std.mem.startsWith(u8, bytes, "\xFF\xFE")) {
        if (utf16ToUtf8(allocator, bytes[2..], .little)) |text| return .{ .text = text, .encoding = .utf16le } else |err| if (err == error.OutOfMemory) return err;
    }
    if (std.mem.startsWith(u8, bytes, "\xFE\xFF")) {
        if (utf16ToUtf8(allocator, bytes[2..], .big)) |text| return .{ .text = text, .encoding = .utf16be } else |err| if (err == error.OutOfMemory) return err;
    }
    if (std.unicode.utf8ValidateSlice(bytes)) return .{ .text = try allocator.dupe(u8, bytes), .encoding = .utf8 };
    return .{ .text = try latin1ToUtf8(allocator, bytes), .encoding = .latin1 };
}

pub fn latin1ToUtf8(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var len: usize = 0;
    for (bytes) |byte| len += if (byte < 0x80) 1 else 2;
    const out = try allocator.alloc(u8, len);
    var i: usize = 0;
    for (bytes) |byte| {
        if (byte < 0x80) {
            out[i] = byte;
            i += 1;
        } else {
            out[i] = 0xC0 | (byte >> 6);
            out[i + 1] = 0x80 | (byte & 0x3F);
            i += 2;
        }
    }
    return out;
}

fn utf16ToUtf8(allocator: std.mem.Allocator, bytes: []const u8, endian: std.builtin.Endian) ![]u8 {
    if (bytes.len % 2 != 0) return error.InvalidUtf16;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, bytes.len);
    var i: usize = 0;
    while (i < bytes.len) : (i += 2) {
        const unit = std.mem.readInt(u16, bytes[i..][0..2], endian);
        var cp: u21 = unit;
        if (unit >= 0xD800 and unit <= 0xDBFF) {
            if (i + 4 > bytes.len) return error.InvalidUtf16;
            const low = std.mem.readInt(u16, bytes[i + 2 ..][0..2], endian);
            if (low < 0xDC00 or low > 0xDFFF) return error.InvalidUtf16;
            cp = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (low - 0xDC00);
            i += 2;
        } else if (unit >= 0xDC00 and unit <= 0xDFFF) return error.InvalidUtf16;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidUtf16;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

const testing = std.testing;

fn expectDecoded(bytes: []const u8, text: []const u8, encoding: Encoding) !void {
    const got = try decode(testing.allocator, bytes);
    defer testing.allocator.free(got.text);
    try testing.expectEqualStrings(text, got.text);
    try testing.expectEqual(encoding, got.encoding);
}

test decode {
    try expectDecoded("TITLE \"Café\"", "TITLE \"Café\"", .utf8);
    try expectDecoded("\xEF\xBB\xBFTITLE \"Café\"", "TITLE \"Café\"", .utf8_bom);
    try expectDecoded("TITLE \"Caf\xE9\"", "TITLE \"Café\"", .latin1);
    try expectDecoded("\xFF\xFEA\x00\xE9\x00=\xD8\x00\xDE", "Aé😀", .utf16le);
    try expectDecoded("\xFE\xFF\x00A\x00\xE9", "Aé", .utf16be);
    try expectDecoded("", "", .utf8);
}
