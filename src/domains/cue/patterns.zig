//! Output file names from filename patterns. Tokens are replaced one after
//! another, so a title holding `{artist}` gets the artist too.
const std = @import("std");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");
const sanitize = @import("../../text/sanitize.zig");

pub const Pattern = struct {
    name: []const u8,
    pattern: []const u8,
};

pub const builtin = [_]Pattern{
    .{ .name = "01 - Title", .pattern = "{track:02d} - {title}" },
    .{ .name = "01. Title", .pattern = "{track:02d}. {title}" },
    .{ .name = "01 - Artist - Title", .pattern = "{track:02d} - {artist} - {title}" },
};

/// What the pattern dialog offers to insert.
pub const tokens = [_]Pattern{
    .{ .name = "Track", .pattern = "{track:02d}" },
    .{ .name = "Title", .pattern = "{title}" },
    .{ .name = "Artist", .pattern = "{artist}" },
    .{ .name = "CUE name", .pattern = "{source}" },
};

pub const default = builtin[0];

/// Blank values render as "Unknown".
pub const Fields = struct {
    number: i32,
    title: []const u8,
    artist: []const u8,
    album: []const u8 = "",
    source: []const u8 = "",
};

/// A blank pattern is the default one. The caller frees it.
pub fn render(gpa: std.mem.Allocator, f: Fields, pattern: []const u8, extension: []const u8) ![]u8 {
    var pad: [16]u8 = undefined;
    var plain: [16]u8 = undefined;
    const values = [_][2][]const u8{
        .{ "{track:02d}", padNumber(&pad, f.number) },
        .{ "{track}", std.fmt.bufPrint(&plain, "{d}", .{f.number}) catch unreachable },
        .{ "{title}", safe(f.title) },
        .{ "{artist}", safe(f.artist) },
        .{ "{album}", safe(f.album) },
        .{ "{source}", safe(f.source) },
    };

    var value = try gpa.dupe(u8, if (strings.isBlank(pattern)) default.pattern else pattern);
    defer gpa.free(value);
    for (values) |v| {
        const next = try std.mem.replaceOwned(u8, gpa, value, v[0], v[1]);
        gpa.free(value);
        value = next;
    }
    const name = try outputName(gpa, f, value);
    defer gpa.free(name);

    const ext = try normalizeExtension(gpa, extension);
    defer gpa.free(ext);
    const missing = ext.len > 0 and !std.ascii.endsWithIgnoreCase(name, ext);
    const full = try std.mem.concat(gpa, u8, &.{ name, if (missing) ext else "" });
    defer gpa.free(full);
    return outputName(gpa, f, full);
}

/// The caller frees it.
pub fn defaultName(gpa: std.mem.Allocator, f: Fields) ![]u8 {
    var pad: [16]u8 = undefined;
    const out = try std.mem.concat(gpa, u8, &.{ padNumber(&pad, f.number), " - ", f.artist, " - ", f.title });
    sanitize.sanitizeInPlace(out);
    return out;
}

/// `defaultName` when `value` is blank. The caller frees it.
pub fn outputName(gpa: std.mem.Allocator, f: Fields, value: []const u8) ![]u8 {
    const out = try sanitize.sanitizeTrimmed(gpa, value);
    if (!strings.isBlank(out)) return out;
    gpa.free(out);
    return defaultName(gpa, f);
}

/// Puts `"<label> "` in front, unless it is there already (then null).
pub fn withLabel(gpa: std.mem.Allocator, f: Fields, current: []const u8) !?[]u8 {
    const label = f.source;
    if (label.len == 0) return null;
    if (std.mem.startsWith(u8, current, label) and
        std.mem.startsWith(u8, current[label.len..], " ")) return null;
    const joined = try std.mem.concat(gpa, u8, &.{ label, " ", current });
    defer gpa.free(joined);
    return try outputName(gpa, f, joined);
}

/// The base name with `_` as a space. The caller frees it.
pub fn sourceLabel(gpa: std.mem.Allocator, cue_path: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, names.baseName(names.fileName(cue_path)));
    std.mem.replaceScalar(u8, out, '_', ' ');
    return out;
}

fn padNumber(buffer: *[16]u8, n: i32) []const u8 {
    if (n < 0) return std.fmt.bufPrint(buffer, "{d}", .{n}) catch unreachable;
    return std.fmt.bufPrint(buffer, "{d:0>2}", .{@as(u32, @intCast(n))}) catch unreachable;
}

fn safe(value: []const u8) []const u8 {
    return if (strings.isBlank(value)) "Unknown" else value;
}

fn normalizeExtension(gpa: std.mem.Allocator, extension: []const u8) ![]u8 {
    if (strings.isBlank(extension)) return gpa.dupe(u8, "");
    const dot = if (extension[0] == '.') "" else ".";
    return std.mem.concat(gpa, u8, &.{ dot, extension });
}

const testing = std.testing;

fn fields(number: i32, title: []const u8, artist: []const u8, source: []const u8) Fields {
    return .{ .number = number, .title = title, .artist = artist, .source = source };
}

test render {
    const cases = [_]struct { f: Fields, pattern: []const u8, ext: []const u8, want: []const u8 }{
        .{ .f = fields(1, "Song", "Band", ""), .pattern = "{track} - {title}", .ext = ".flac", .want = "1 - Song.flac" },
        .{ .f = fields(3, "Song", "Band", ""), .pattern = "{track:02d} - {artist} - {title}", .ext = "flac", .want = "03 - Band - Song.flac" },
        .{ .f = fields(12, "AC/DC: Live?", "A<B>", ""), .pattern = "{track}. {title}", .ext = ".mp3", .want = "12. AC_DC_ Live_.mp3" },
        .{ .f = fields(1, "Song", "Band", "My Album"), .pattern = "{source} - {title}", .ext = ".flac", .want = "My Album - Song.flac" },
        .{ .f = fields(1, "Song", "Band", ""), .pattern = "{source} {album}", .ext = ".flac", .want = "Unknown Unknown.flac" },
        .{ .f = fields(1, "Song", "Band", "x:y"), .pattern = "{source}", .ext = ".flac", .want = "x_y.flac" },
        .{ .f = fields(1, "Song", "Band", "x"), .pattern = "", .ext = ".flac", .want = "01 - Song.flac" },
        .{ .f = fields(1, "Song", "Band", "x"), .pattern = "   ", .ext = ".wav", .want = "01 - Song.wav" },
        .{ .f = fields(5, "Song", "Ba:nd", "x"), .pattern = "", .ext = ".flac", .want = "05 - Song.flac" },
        .{ .f = fields(1, "Song", "Band", "x"), .pattern = "  {title}  ", .ext = ".flac", .want = "Song.flac" },
        .{ .f = fields(1, "Song.FLAC", "Band", "x"), .pattern = "{title}", .ext = ".flac", .want = "Song.FLAC" },
        .{ .f = fields(1, "myflac", "Band", "x"), .pattern = "{title}", .ext = "flac", .want = "myflac.flac" },
        .{ .f = fields(1, "Sóng é", "Bänd", ""), .pattern = "{track:02d} {artist}", .ext = ".FLAC", .want = "01 Bänd.FLAC" },
        .{ .f = fields(1, "Song", "Band", "x"), .pattern = "{track}", .ext = "", .want = "1" },
        .{ .f = fields(1, "Song", "Band", "x"), .pattern = "{track}", .ext = "   ", .want = "1" },
        .{ .f = fields(1, "{artist}", "Band", "x"), .pattern = "{title}", .ext = ".flac", .want = "Band.flac" },
        .{ .f = fields(7, "  ", "Band", "x"), .pattern = "{title}", .ext = ".flac", .want = "Unknown.flac" },
        .{ .f = fields(4, "Unknown", "Unknown", "x"), .pattern = "{artist} {title}", .ext = ".flac", .want = "Unknown Unknown.flac" },
        .{ .f = fields(100, "Song", "Band", "x"), .pattern = "{track:02d}", .ext = ".flac", .want = "100.flac" },
        .{ .f = fields(2, "Song", "Band", "x"), .pattern = "{TITLE} {Track}", .ext = ".flac", .want = "{TITLE} {Track}.flac" },
        .{ .f = fields(9, "Song", "Band", "x"), .pattern = "\t{title}\u{a0}", .ext = ".flac", .want = "Song\u{a0}.flac" },
    };
    for (cases) |c| {
        const got = try render(testing.allocator, c.f, c.pattern, c.ext);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
}

test outputName {
    const f = fields(6, "Song", "Band", "");
    const cases = [_][2][]const u8{
        .{ "  My: Name.flac ", "My_ Name.flac" },
        .{ "   ", "06 - Band - Song" },
        .{ "\u{2003}", "06 - Band - Song" },
    };
    for (cases) |c| {
        const got = try outputName(testing.allocator, f, c[0]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
}
