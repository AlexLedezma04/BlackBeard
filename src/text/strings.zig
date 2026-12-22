//! String and number rules shared by names, patterns and messages.
const std = @import("std");

/// Strips every char <= U+0020 from both ends.
pub fn trim(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end and s[start] <= ' ') start += 1;
    while (end > start and s[end - 1] <= ' ') end -= 1;
    return s[start..end];
}

pub fn isRegexSpace(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\n', 0x0B, 0x0C, '\r' => true,
        else => false,
    };
}

pub fn isWhitespace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x1C...0x20 => true,
        0x1680, 0x2000...0x2006, 0x2008...0x200A, 0x2028, 0x2029, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Strips Unicode whitespace too, but not U+00A0.
pub fn strip(s: []const u8) []const u8 {
    var start: ?usize = null;
    var end: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp = if (i + n <= s.len) std.unicode.utf8Decode(s[i..][0..n]) catch null else null;
        const blank = if (cp) |c| isWhitespace(c) else false;
        const step = if (cp != null) n else 1;
        if (!blank) {
            if (start == null) start = i;
            end = i + step;
        }
        i += step;
    }
    return if (start) |b| s[b..end] else s[0..0];
}

/// Invalid UTF-8 is not blank.
pub fn isBlank(s: []const u8) bool {
    const view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| if (!isWhitespace(cp)) return false;
    return true;
}

/// The shortest decimal that reads back as the same double: "0.0", "1.0E7".
pub fn formatDouble(buffer: *[32]u8, value: f64) []const u8 {
    if (std.math.isNan(value)) return "NaN";
    if (std.math.isInf(value)) return if (value > 0) "Infinity" else "-Infinity";
    if (value == 0) return if (std.math.signbit(value)) "-0.0" else "0.0";

    const mag = @abs(value);
    var tmp: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "{e}", .{mag}) catch unreachable;
    var digits: [32]u8 = undefined;
    var nd: usize = 0;
    const e_pos = std.mem.indexOfScalar(u8, text, 'e').?;
    for (text[0..e_pos]) |c| {
        if (c == '.') continue;
        digits[nd] = c;
        nd += 1;
    }
    const exp = std.fmt.parseInt(i32, text[e_pos + 1 ..], 10) catch unreachable;
    while (nd > 1 and digits[nd - 1] == '0') nd -= 1;

    var n: usize = 0;
    if (value < 0) n = put(buffer, n, "-");
    if (mag >= 1e-3 and mag < 1e7) {
        if (exp >= 0) {
            const int_len: usize = @intCast(exp + 1);
            for (0..int_len) |i| {
                buffer[n] = if (i < nd) digits[i] else '0';
                n += 1;
            }
            n = put(buffer, n, ".");
            n = put(buffer, n, if (nd > int_len) digits[int_len..nd] else "0");
        } else {
            n = put(buffer, n, "0.");
            for (0..@as(usize, @intCast(-exp - 1))) |_| n = put(buffer, n, "0");
            n = put(buffer, n, digits[0..nd]);
        }
    } else {
        n = put(buffer, n, digits[0..1]);
        n = put(buffer, n, ".");
        n = put(buffer, n, if (nd > 1) digits[1..nd] else "0");
        n = put(buffer, n, "E");
        n += (std.fmt.bufPrint(buffer[n..], "{d}", .{exp}) catch unreachable).len;
    }
    return buffer[0..n];
}

fn put(buffer: []u8, n: usize, bytes: []const u8) usize {
    @memcpy(buffer[n..][0..bytes.len], bytes);
    return n + bytes.len;
}

/// Rounds the shortest decimal half up, so 0.35 gives "0.4" (`{d:.1}` gives "0.3").
pub fn formatFixed(buffer: []u8, value: f64, decimals: usize) []const u8 {
    std.debug.assert(value >= 0 and std.math.isFinite(value));
    var tmp: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "{e}", .{value}) catch unreachable;
    const e_pos = std.mem.indexOfScalar(u8, text, 'e').?;
    const exp = std.fmt.parseInt(i32, text[e_pos + 1 ..], 10) catch unreachable;

    // fixed[0] takes a carry.
    const int_len: usize = @intCast(@max(exp + 1, 1));
    const total = int_len + decimals;
    var fixed: [400]u8 = undefined;
    @memset(fixed[0 .. total + 1], '0');
    var round_up = false;
    var place: i32 = exp;
    for (text[0..e_pos]) |c| {
        if (c == '.') continue;
        const index = @as(i32, @intCast(int_len)) - place;
        place -= 1;
        if (index <= total) {
            fixed[@intCast(index)] = c;
        } else {
            if (index == total + 1) round_up = c >= '5';
            break;
        }
    }
    if (round_up) {
        var k = total;
        while (fixed[k] == '9') : (k -= 1) fixed[k] = '0';
        fixed[k] += 1;
    }
    const start: usize = if (fixed[0] == '0') 1 else 0;
    var n: usize = 0;
    n = put(buffer, n, fixed[start .. int_len + 1]);
    if (decimals > 0) {
        n = put(buffer, n, ".");
        n = put(buffer, n, fixed[int_len + 1 .. total + 1]);
    }
    return buffer[0..n];
}

test formatDouble {
    const cases = [_]struct { v: f64, want: []const u8 }{
        .{ .v = 0.0, .want = "0.0" },
        .{ .v = -0.0, .want = "-0.0" },
        .{ .v = 1.0, .want = "1.0" },
        .{ .v = -1.0, .want = "-1.0" },
        .{ .v = 0.1, .want = "0.1" },
        .{ .v = 0.001, .want = "0.001" },
        .{ .v = 0.0009999999999999998, .want = "9.999999999999998E-4" },
        .{ .v = 0.00099999, .want = "9.9999E-4" },
        .{ .v = 9999999.0, .want = "9999999.0" },
        .{ .v = 9999999.999999998, .want = "9999999.999999998" },
        .{ .v = 1e7, .want = "1.0E7" },
        .{ .v = 1e-7, .want = "1.0E-7" },
        .{ .v = 123456789.0, .want = "1.23456789E8" },
        .{ .v = 245.33333333333334, .want = "245.33333333333334" },
        .{ .v = 1.7976931348623157e308, .want = "1.7976931348623157E308" },
        .{ .v = 2.2250738585072014e-308, .want = "2.2250738585072014E-308" },
        .{ .v = 9223372036854775808.0, .want = "9.223372036854776E18" },
        .{ .v = 1e21, .want = "1.0E21" },
        .{ .v = 1e23, .want = "1.0E23" },
        .{ .v = 0.3, .want = "0.3" },
        .{ .v = 2.0 / 3.0, .want = "0.6666666666666666" },
        .{ .v = 100.0, .want = "100.0" },
        .{ .v = 1234567.0, .want = "1234567.0" },
        .{ .v = std.math.inf(f64), .want = "Infinity" },
        .{ .v = -std.math.inf(f64), .want = "-Infinity" },
        .{ .v = std.math.nan(f64), .want = "NaN" },
        .{ .v = 3.0 * 60.0 + 12.0 + 5.0 / 75.0, .want = "192.06666666666666" },
        .{ .v = 1.0 * 60.0 + 0.0 + 74.0 / 75.0, .want = "60.986666666666665" },
        .{ .v = 120.0 * 60.0 + 59.0 + 74.0 / 75.0, .want = "7259.986666666667" },
        .{ .v = (10.0 * 60.0 + 0.0 + 0.0) - (9.0 * 60.0 + 59.0 + 74.0 / 75.0), .want = "0.013333333333333334" },
        .{ .v = (4.0 * 60.0 + 30.0 + 37.0 / 75.0) - (3.0 * 60.0 + 12.0 + 5.0 / 75.0), .want = "78.42666666666666" },
        .{ .v = 12.0 * 60.0 + 3.0 + 90.0 / 100.0, .want = "723.9" },
    };
    var buf: [32]u8 = undefined;
    for (cases) |c| try std.testing.expectEqualStrings(c.want, formatDouble(&buf, c.v));
}
