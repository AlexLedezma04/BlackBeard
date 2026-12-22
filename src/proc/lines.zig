//! Splits output into lines ended by "\n", "\r" or "\r\n", without copying.
const std = @import("std");

/// Longer lines are cut here, so one endless line cannot fill memory.
pub const max_line = 64 * 1024;

pub const Lines = struct {
    /// The last line ended in '\r': a '\n' that comes next belongs to it.
    after_cr: bool = false,

    pub const Step = struct {
        line: ?[]const u8,
        /// Bytes of `data` used up; the caller drops them.
        used: usize,
    };

    /// Call again with `data[used..]` until `line` is null.
    pub fn next(self: *Lines, data: []const u8) Step {
        var skip: usize = 0;
        if (self.after_cr) {
            if (data.len == 0) return .{ .line = null, .used = 0 };
            self.after_cr = false;
            if (data[0] == '\n') skip = 1;
        }
        const body = data[skip..];
        if (std.mem.indexOfAny(u8, body, "\r\n")) |i| {
            if (body[i] == '\r') self.after_cr = true;
            return .{ .line = body[0..i], .used = skip + i + 1 };
        }
        if (body.len >= max_line) {
            return .{ .line = body[0..max_line], .used = skip + max_line };
        }
        return .{ .line = null, .used = skip };
    }

    /// The last line at the end of the output, if it has no line end.
    pub fn rest(self: *Lines, data: []const u8) ?[]const u8 {
        var body = data;
        if (self.after_cr) {
            self.after_cr = false;
            if (body.len > 0 and body[0] == '\n') body = body[1..];
        }
        return if (body.len == 0) null else body;
    }
};

fn expectLines(chunks: []const []const u8, want: []const []const u8, want_rest: ?[]const u8) !void {
    var lines: Lines = .{};
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    var got: usize = 0;
    for (chunks) |chunk| {
        @memcpy(buf[len..][0..chunk.len], chunk);
        len += chunk.len;
        var used: usize = 0;
        while (true) {
            const step = lines.next(buf[used..len]);
            used += step.used;
            const line = step.line orelse break;
            try std.testing.expect(got < want.len);
            try std.testing.expectEqualStrings(want[got], line);
            got += 1;
        }
        std.mem.copyForwards(u8, buf[0..], buf[used..len]);
        len -= used;
    }
    try std.testing.expectEqual(want.len, got);
    try std.testing.expectEqualDeep(want_rest, lines.rest(buf[0..len]));
}

test "each of \\n, \\r and \\r\\n ends one line" {
    try expectLines(&.{"a\nb\rc\r\nd"}, &.{ "a", "b", "c" }, "d");
}

test "\\r\\n split across chunks counts once" {
    try expectLines(&.{ "x\r", "\ny\n" }, &.{ "x", "y" }, null);
}

test "a line longer than max_line is cut, the rest comes from rest" {
    var lines: Lines = .{};
    var long: [max_line + 10]u8 = undefined;
    @memset(&long, 'x');
    const first = lines.next(&long);
    try std.testing.expectEqual(@as(usize, max_line), first.line.?.len);
    try std.testing.expectEqual(@as(usize, max_line), first.used);
    try std.testing.expect(lines.next(long[first.used..]).line == null);
    try std.testing.expectEqualStrings(long[max_line..], lines.rest(long[max_line..]).?);
}
