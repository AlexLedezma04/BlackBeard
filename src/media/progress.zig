//! Reads ffmpeg's progress from its output lines.
const std = @import("std");

pub const Progress = struct {
    total_us: u64 = 0,

    /// The fraction done, or null when the line does not tell.
    pub fn line(self: *Progress, text: []const u8) ?f64 {
        const trimmed = std.mem.trimStart(u8, text, " \t");
        if (std.mem.startsWith(u8, trimmed, "Duration: ")) {
            if (parseTime(trimmed["Duration: ".len..])) |us| self.total_us = us;
            return null;
        }
        if (self.total_us == 0) return null;
        const us = position(text) orelse return null;
        const done = @as(f64, @floatFromInt(us)) / @as(f64, @floatFromInt(self.total_us));
        return @min(done, 1.0);
    }
};

fn position(text: []const u8) ?u64 {
    if (std.mem.indexOf(u8, text, "out_time=")) |i| return parseTime(text[i + "out_time=".len ..]);
    if (std.mem.indexOf(u8, text, "time=")) |i| return parseTime(text[i + "time=".len ..]);
    return null;
}

/// "H…H:MM:SS[.fraction]" → microseconds. Null for "N/A" and negative times.
fn parseTime(text: []const u8) ?u64 {
    if (text.len == 0 or !std.ascii.isDigit(text[0])) return null;
    var it = std.mem.splitScalar(u8, text, ':');
    const hours = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const minutes = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    const rest = it.next() orelse return null;
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) end += 1;
    const seconds = rest[0..end];
    const dot = std.mem.indexOfScalar(u8, seconds, '.') orelse seconds.len;
    const whole = std.fmt.parseInt(u64, seconds[0..dot], 10) catch return null;
    var micros: u64 = 0;
    const frac = if (dot < seconds.len) seconds[dot + 1 ..] else "";
    for (0..6) |i| {
        const c = if (i < frac.len) frac[i] else '0';
        if (!std.ascii.isDigit(c)) return null;
        micros = micros * 10 + (c - '0');
    }
    return ((hours * 60 + minutes) * 60 + whole) * 1_000_000 + micros;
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

test "the length, then positions from out_time= or time=" {
    var p: Progress = .{};
    try testing.expectEqual(null, p.line("out_time=00:00:01.000000"));
    try testing.expectEqual(null, p.line("  Duration: 00:00:10.00, start: 0.000000, bitrate: 1411 kb/s"));
    try testing.expectEqual(@as(u64, 10_000_000), p.total_us);
    try testing.expectEqual(@as(?f64, 0.25), p.line("out_time=00:00:02.500000"));
    try testing.expectEqual(@as(?f64, 0.5), p.line("size=     512kB time=00:00:05.00 bitrate=1411.2kbits/s speed=50x"));
    try testing.expectEqual(@as(?f64, 1.0), p.line("out_time=00:00:12.000000"));
    try testing.expectEqual(null, p.line("out_time=N/A"));
    try testing.expectEqual(null, p.line("out_time=-00:00:00.023220"));
    try testing.expectEqual(null, p.line("progress=continue"));
}
