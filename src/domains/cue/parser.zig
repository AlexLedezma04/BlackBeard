//! The CUE sheet parser. A keyword counts anywhere in a line, ignoring case.
//! Each track ends where the next one starts.
const std = @import("std");
const strings = @import("../../text/strings.zig");

pub const Track = struct {
    number: i32,
    title: []const u8,
    artist: []const u8,
    /// Seconds from the start of the audio file.
    start: f64,
    /// Null for the last track.
    end: ?f64,
};

pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    tracks: []Track,
    warnings: []const []const u8,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }
};

/// What is wrong with the sheet becomes a warning, not an error.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) !Parsed {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var p: Parser = .{ .a = arena.allocator() };
    try p.run(text);
    return .{ .arena = arena, .tracks = p.tracks.items, .warnings = p.warnings.items };
}

const Current = struct {
    /// Null when the number was too big.
    number: ?i32 = null,
    title: ?[]const u8 = null,
    artist: ?[]const u8 = null,
    start: ?f64 = null,
};

const Parser = struct {
    a: std.mem.Allocator,
    tracks: std.ArrayList(Track) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,

    fn warn(p: *Parser, comptime fmt: []const u8, args: anytype) !void {
        try p.warnings.append(p.a, try std.fmt.allocPrint(p.a, fmt, args));
    }

    fn run(p: *Parser, text: []const u8) !void {
        if (text.len == 0) return p.warn("CUE file is empty", .{});

        var album_artist: ?[]const u8 = null;
        var cur: Current = .{};
        var lines: Lines = .{ .text = text };
        var line_no: usize = 0;
        while (lines.next()) |raw| {
            line_no += 1;
            const line = strings.trim(raw);
            if (line.len == 0 or std.mem.startsWith(u8, line, "REM")) continue;

            if (value(line, "PERFORMER")) |v| {
                if (cur.number == null) album_artist = v else cur.artist = v;
            } else if (value(line, "TITLE")) |v| {
                // Before the first TRACK this is the album's title, which is dropped.
                cur.title = v;
            } else if (trackDigits(line)) |digits| {
                try p.flush(cur, album_artist);
                cur = .{ .number = std.fmt.parseInt(i32, digits, 10) catch null };
                if (cur.number == null) try p.warn("Non-numeric track number '{s}' at line {d} — skipped", .{ digits, line_no });
            } else if (indexTime(line)) |t| {
                cur.start = t;
            }
        }
        try p.flush(cur, album_artist);
        if (p.tracks.items.len == 0) try p.warn("No track definitions found — file may be corrupted or not a valid CUE sheet", .{});

        try p.renumber();
        try p.setEnds();
    }

    /// Keeps the track just read, if it has a number and an INDEX 01.
    fn flush(p: *Parser, cur: Current, album_artist: ?[]const u8) !void {
        const number = cur.number orelse return;
        const start = cur.start orelse return p.warn("Track {d} has no INDEX 01 — skipped", .{number});
        if (cur.title == null) try p.warn("Track {d} has no TITLE tag — using 'Unknown'", .{number});
        try p.tracks.append(p.a, .{
            .number = number,
            .title = try p.a.dupe(u8, cur.title orelse "Unknown"),
            .artist = try p.a.dupe(u8, cur.artist orelse album_artist orelse "Unknown"),
            .start = start,
            .end = null,
        });
    }

    /// Numbers every track 1..n when one is 0 or two in a row are the same.
    fn renumber(p: *Parser) !void {
        const tracks = p.tracks.items;
        var invalid = false;
        for (tracks, 1..) |t, pos| {
            if (t.number > 0) continue;
            try p.warn("Track at position {d} has invalid number {d} — corrected to {d}", .{ pos, t.number, pos });
            invalid = true;
        }
        if (!invalid) {
            const repeated = for (tracks[@min(1, tracks.len)..], tracks[0..tracks.len -| 1]) |t, prev| {
                if (t.number == prev.number) break true;
            } else false;
            if (!repeated) return;
            try p.warn("Duplicate track numbers detected — tracks renumbered to 1..{d}", .{tracks.len});
        }
        for (tracks, 1..) |*t, n| t.number = @intCast(n);
    }

    /// A track that starts after its end is dropped.
    fn setEnds(p: *Parser) !void {
        const tracks = p.tracks.items;
        var kept: usize = 0;
        for (tracks, 0..) |t, i| {
            // `kept <= i`, so the next track is still in place.
            const end: ?f64 = if (i + 1 < tracks.len) tracks[i + 1].start else null;
            if (end != null and t.start > end.?) {
                try p.warn("Track {d} has start time after end time — skipped", .{t.number});
                continue;
            }
            tracks[kept] = t;
            tracks[kept].end = end;
            kept += 1;
        }
        p.tracks.shrinkRetainingCapacity(kept);
    }
};

const Lines = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *Lines) ?[]const u8 {
        const t = self.text;
        if (self.pos >= t.len) return null;
        const start = self.pos;
        const end = std.mem.indexOfAnyPos(u8, t, start, "\r\n") orelse t.len;
        self.pos = end + 1;
        if (end + 1 < t.len and t[end] == '\r' and t[end + 1] == '\n') self.pos += 1;
        return t[start..end];
    }
};

/// Gives where the text after each `keyword` and its spaces starts.
const Keyword = struct {
    line: []const u8,
    keyword: []const u8,
    i: usize = 0,

    fn next(self: *Keyword) ?usize {
        const line = self.line;
        while (self.i < line.len) {
            const at = self.i;
            self.i += 1;
            if (!std.ascii.startsWithIgnoreCase(line[at..], self.keyword)) continue;
            var p = at + self.keyword.len;
            if (p >= line.len or !strings.isRegexSpace(line[p])) continue;
            while (p < line.len and strings.isRegexSpace(line[p])) p += 1;
            return p;
        }
        return null;
    }
};

fn value(line: []const u8, keyword: []const u8) ?[]const u8 {
    var places: Keyword = .{ .line = line, .keyword = keyword };
    var r = line[places.next() orelse return null ..];
    if (r.len == 0) return null;
    if (r.len > 1 and r[0] == '"') r = r[1..];
    if (r.len > 1 and r[r.len - 1] == '"') r = r[0 .. r.len - 1];
    return unquote(r);
}

fn unquote(s: []const u8) []const u8 {
    const t = strings.trim(s);
    if (t.len > 1 and t[0] == '"' and t[t.len - 1] == '"') return strings.trim(t[1 .. t.len - 1]);
    return t;
}

fn trackDigits(line: []const u8) ?[]const u8 {
    var places: Keyword = .{ .line = line, .keyword = "TRACK" };
    while (places.next()) |p| {
        const r = line[p..];
        var n: usize = 0;
        while (n < r.len and std.ascii.isDigit(r[n])) n += 1;
        if (n > 0) return r[0..n];
    }
    return null;
}

fn indexTime(line: []const u8) ?f64 {
    var places: Keyword = .{ .line = line, .keyword = "INDEX" };
    while (places.next()) |p| {
        const r = line[p..];
        if (!std.mem.startsWith(u8, r, "01") or r.len < 3 or !strings.isRegexSpace(r[2])) continue;
        var q: usize = 3;
        while (q < r.len and strings.isRegexSpace(r[q])) q += 1;
        if (clock(r[q..])) |t| return t;
    }
    return null;
}

/// `mm:ss[:ff[.cc]]`: hundredths win over frames, and frames over 74 are
/// hundredths.
fn clock(r: []const u8) ?f64 {
    const digits: usize = if (r.len > 1 and std.ascii.isDigit(r[0]) and r[1] == ':')
        1
    else if (r.len > 2 and std.ascii.isDigit(r[0]) and std.ascii.isDigit(r[1]) and r[2] == ':')
        2
    else
        return null;
    const min = std.fmt.parseInt(u8, r[0..digits], 10) catch unreachable;
    const sec = twoDigits(r[digits + 1 ..]) orelse return null;
    const base = @as(f64, @floatFromInt(min)) * 60.0 + @as(f64, @floatFromInt(sec));

    const rest = r[digits + 3 ..];
    if (rest.len < 3 or rest[0] != ':') return base;
    const frames: f64 = @floatFromInt(twoDigits(rest[1..]) orelse return base);
    if (rest.len >= 6 and rest[3] == '.') {
        if (twoDigits(rest[4..])) |cs| return base + @as(f64, @floatFromInt(cs)) / 100.0;
    }
    return base + if (frames > 74) frames / 100.0 else frames / 75.0;
}

fn twoDigits(s: []const u8) ?u8 {
    if (s.len < 2 or !std.ascii.isDigit(s[0]) or !std.ascii.isDigit(s[1])) return null;
    return (s[0] - '0') * 10 + (s[1] - '0');
}

const T = struct { n: i32, title: []const u8, artist: []const u8, start: f64, end: ?f64 };

fn expectParse(text: []const u8, want: []const T, want_warnings: []const []const u8) !void {
    var r = try parse(std.testing.allocator, text);
    defer r.deinit();
    try std.testing.expectEqual(want.len, r.tracks.len);
    for (want, r.tracks) |w, got| {
        try std.testing.expectEqual(w.n, got.number);
        try std.testing.expectEqualStrings(w.title, got.title);
        try std.testing.expectEqualStrings(w.artist, got.artist);
        try std.testing.expectEqual(w.start, got.start);
        try std.testing.expectEqual(w.end, got.end);
    }
    try std.testing.expectEqual(want_warnings.len, r.warnings.len);
    for (want_warnings, r.warnings) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "a normal sheet: album PERFORMER and TITLE, ends are the next starts" {
    try expectParse(
        \\PERFORMER "Album Artist"
        \\TITLE "Album"
        \\FILE "x.wav" WAVE
        \\  TRACK 01 AUDIO
        \\    TITLE "One"
        \\    INDEX 01 00:00:00
        \\  TRACK 02 AUDIO
        \\    TITLE "Two"
        \\    PERFORMER "B"
        \\    INDEX 01 03:20:37
        \\  TRACK 03 AUDIO
        \\    TITLE "Three"
        \\    INDEX 01 10:00:00
        \\
    , &.{
        .{ .n = 1, .title = "One", .artist = "Album Artist", .start = 0.0, .end = 200.0 + 37.0 / 75.0 },
        .{ .n = 2, .title = "Two", .artist = "B", .start = 200.0 + 37.0 / 75.0, .end = 600.0 },
        .{ .n = 3, .title = "Three", .artist = "Album Artist", .start = 600.0, .end = null },
    }, &.{});
}

test "INDEX 01 times" {
    const cases = [_]struct { text: []const u8, start: f64 }{
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 01 03:20:37\n", .start = 200.0 + 37.0 / 75.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 01 1:05\n", .start = 65.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 01 00:10:80\n", .start = 10.0 + 80.0 / 100.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 01 00:10:74\n", .start = 10.0 + 74.0 / 75.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 01 00:10:75\n", .start = 10.0 + 75.0 / 100.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 01 00:10:20.50\n", .start = 10.0 + 50.0 / 100.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 01 00:10:20.5\n", .start = 10.0 + 20.0 / 75.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 01 00:00:5\n", .start = 0.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nindex 01 00:01:00\n", .start = 1.0 },
        .{ .text = "TRACK 01 AUDIO\nTITLE \"T\"\nINDEX 00 00:00:00\nINDEX 01 00:02:00\n", .start = 2.0 },
    };
    for (cases) |c| try expectParse(c.text, &.{.{ .n = 1, .title = "T", .artist = "Unknown", .start = c.start, .end = null }}, &.{});
}

test "TITLE values: quotes, plain text, empty quotes and tabs" {
    const cases = [_]struct { line: []const u8, title: []const u8 }{
        .{ .line = "TITLE \"A \\\"quoted\\\" word\"", .title = "A \\\"quoted\\\" word" },
        .{ .line = "TITLE \"A \"quoted\" word\"", .title = "A \"quoted\" word" },
        .{ .line = "TITLE Plain Title", .title = "Plain Title" },
        .{ .line = "TITLE \"\"", .title = "\"" },
        .{ .line = "TITLE\t\"A\tB\"\t", .title = "A\tB" },
    };
    for (cases) |c| {
        const text = try std.fmt.allocPrint(std.testing.allocator, "TRACK 01 AUDIO\n{s}\nINDEX 01 00:00:00\n", .{c.line});
        defer std.testing.allocator.free(text);
        try expectParse(text, &.{.{ .n = 1, .title = c.title, .artist = "Unknown", .start = 0.0, .end = null }}, &.{});
    }
}

test "TRACK 00 is corrected and every track is renumbered" {
    try expectParse("TRACK 00 AUDIO\nTITLE \"a\"\nINDEX 01 00:00:00\nTRACK 05 AUDIO\nTITLE \"b\"\nINDEX 01 01:00:00\n", &.{
        .{ .n = 1, .title = "a", .artist = "Unknown", .start = 0.0, .end = 60.0 },
        .{ .n = 2, .title = "b", .artist = "Unknown", .start = 60.0, .end = null },
    }, &.{"Track at position 1 has invalid number 0 — corrected to 1"});
}

test "a track starting before the one before it is skipped; equal starts are kept" {
    try expectParse("TRACK 01 AUDIO\nTITLE \"a\"\nINDEX 01 05:00:00\nTRACK 02 AUDIO\nTITLE \"b\"\nINDEX 01 01:00:00\nTRACK 03 AUDIO\nTITLE \"c\"\nINDEX 01 09:00:00\n", &.{
        .{ .n = 2, .title = "b", .artist = "Unknown", .start = 60.0, .end = 540.0 },
        .{ .n = 3, .title = "c", .artist = "Unknown", .start = 540.0, .end = null },
    }, &.{"Track 1 has start time after end time — skipped"});
    try expectParse("TRACK 01 AUDIO\nTITLE \"a\"\nINDEX 01 01:00:00\nTRACK 02 AUDIO\nTITLE \"b\"\nINDEX 01 01:00:00\n", &.{
        .{ .n = 1, .title = "a", .artist = "Unknown", .start = 60.0, .end = 60.0 },
        .{ .n = 2, .title = "b", .artist = "Unknown", .start = 60.0, .end = null },
    }, &.{});
}

test "CRLF, lone CR and no final newline give the same tracks" {
    const lf = "PERFORMER \"A\"\nTRACK 01 AUDIO\nTITLE \"a\"\nINDEX 01 00:00:00\nTRACK 02 AUDIO\nTITLE \"b\"\nINDEX 01 01:00:00";
    const want = [_]T{
        .{ .n = 1, .title = "a", .artist = "A", .start = 0.0, .end = 60.0 },
        .{ .n = 2, .title = "b", .artist = "A", .start = 60.0, .end = null },
    };
    try expectParse(lf, &want, &.{});
    try expectParse("PERFORMER \"A\"\r\nTRACK 01 AUDIO\r\nTITLE \"a\"\r\nINDEX 01 00:00:00\r\nTRACK 02 AUDIO\r\nTITLE \"b\"\r\nINDEX 01 01:00:00\r\n", &want, &.{});
    try expectParse("PERFORMER \"A\"\rTRACK 01 AUDIO\rTITLE \"a\"\rINDEX 01 00:00:00\rTRACK 02 AUDIO\rTITLE \"b\"\rINDEX 01 01:00:00\r", &want, &.{});
}
