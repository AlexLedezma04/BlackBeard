//! Reads ffmpeg's progress from its output lines.
const std = @import("std");

pub const Progress = struct {
    /// The part of the source to read, in seconds. Without an end, all of it.
    start: f64 = 0,
    end: ?f64 = null,
    /// Seconds written.
    written: f64 = 0,
    /// The source does not tell its length, so `end` can be far off.
    guessed: bool = false,

    /// The fraction done, or null when the line does not tell.
    pub fn line(self: *Progress, text: []const u8) ?f64 {
        const trimmed = std.mem.trimStart(u8, text, " \t");
        if (std.mem.startsWith(u8, trimmed, "Duration: ")) {
            if (self.end == null) self.end = parseTime(trimmed["Duration: ".len..]);
            return null;
        }
        if (isGuess(text)) self.guessed = self.end == null;
        self.written = position(text) orelse return null;
        return @min(self.written / (self.length() orelse return null), 1.0);
    }

    /// Seconds to write, or null when not known.
    pub fn wanted(self: Progress) ?f64 {
        return if (self.guessed) null else self.length();
    }

    fn length(self: Progress) ?f64 {
        const seconds = (self.end orelse return null) - self.start;
        return if (seconds > 0) seconds else null;
    }
};

/// ffmpeg's guess at a length can be ten times too long.
pub fn isGuess(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "Estimating duration from bitrate") != null;
}

fn position(text: []const u8) ?f64 {
    if (std.mem.indexOf(u8, text, "out_time=")) |i| return parseTime(text[i + "out_time=".len ..]);
    if (std.mem.indexOf(u8, text, "time=")) |i| return parseTime(text[i + "time=".len ..]);
    return null;
}

/// "H…H:MM:SS[.fraction]" → seconds. Null for "N/A" and negative times.
fn parseTime(text: []const u8) ?f64 {
    if (text.len == 0 or !std.ascii.isDigit(text[0])) return null;
    var it = std.mem.splitScalar(u8, text, ':');
    const hours = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const minutes = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const rest = it.next() orelse return null;
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) end += 1;
    const seconds = std.fmt.parseFloat(f64, rest[0..end]) catch return null;
    return @as(f64, @floatFromInt((hours * 60 + minutes) * 60)) + seconds;
}

pub fn isErrorLine(text: []const u8) bool {
    const has = struct {
        fn f(t: []const u8, word: []const u8) bool {
            return std.ascii.findIgnoreCase(t, word) != null;
        }
    }.f;
    return has(text, "error") or has(text, "invalid") or has(text, "failed") or
        (has(text, "cannot") and !has(text, "cannot be"));
}

const testing = std.testing;

test "how much is done, and how much there is to do" {
    var p: Progress = .{};
    try testing.expectEqual(null, p.line("out_time=00:00:01.000000"));
    try testing.expectEqual(null, p.line("  Duration: 00:00:10.00, start: 0.000000, bitrate: 1411 kb/s"));
    try testing.expectEqual(10, p.wanted());
    try testing.expectEqual(0.25, p.line("out_time=00:00:02.500000"));
    try testing.expectEqual(0.5, p.line("size=     512kB time=00:00:05.00 bitrate=1411.2kbits/s speed=50x"));
    try testing.expectEqual(null, p.line("out_time=N/A"));
    try testing.expectEqual(5, p.written);

    var part: Progress = .{ .start = 60, .end = 100 };
    try testing.expectEqual(null, part.line("  Duration: 00:10:00.00, start: 0.000000"));
    try testing.expectEqual(0.5, part.line("out_time=00:00:20.000000"));

    var guess: Progress = .{};
    try testing.expectEqual(null, guess.line("[aac @ 0x1] Estimating duration from bitrate, this may be inaccurate"));
    try testing.expectEqual(null, guess.line("  Duration: 00:04:21.77, bitrate: 6 kb/s"));
    try testing.expectEqual(null, guess.wanted());
    try testing.expect(guess.line("out_time=00:00:20.000000") != null);
}
