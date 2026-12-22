//! The ffmpeg arguments that cut one track, and the name of its file.
const std = @import("std");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");
const sanitize = @import("../../text/sanitize.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const patterns = @import("patterns.zig");
const Track = @import("parser.zig").Track;

pub fn outputExtensionFor(src_ext: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(src_ext, "ape")) return "flac";
    if (std.ascii.eqlIgnoreCase(src_ext, "ogg")) return "mp3";
    return src_ext;
}

/// Lowercase. The caller frees it.
pub fn sourceExtension(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.ascii.allocLowerString(gpa, names.extensionNoDot(names.fileName(path)));
}

/// With its dot, ".flac" when there is none. Here a leading dot counts.
/// The caller frees it.
pub fn currentExtension(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const name = names.fileName(path);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return gpa.dupe(u8, ".flac");
    if (dot == name.len - 1) return gpa.dupe(u8, ".flac");
    const ext = try std.ascii.allocLowerString(gpa, name[dot + 1 ..]);
    defer gpa.free(ext);
    return std.mem.concat(gpa, u8, &.{ ".", outputExtensionFor(ext) });
}

/// The caller frees it.
pub fn outputFileName(gpa: std.mem.Allocator, f: patterns.Fields, output_name: []const u8, out_ext: []const u8) ![]u8 {
    const ext = try dotted(gpa, out_ext);
    defer gpa.free(ext);

    const name = blk: {
        const sanitized = try sanitize.sanitizeTrimmed(gpa, output_name);
        if (!strings.isBlank(sanitized)) break :blk sanitized;
        gpa.free(sanitized);
        const default = try patterns.defaultName(gpa, f);
        defer gpa.free(default);
        const with_ext = try std.mem.concat(gpa, u8, &.{ default, ext });
        defer gpa.free(with_ext);
        break :blk try sanitize.sanitizeTrimmed(gpa, with_ext);
    };
    defer gpa.free(name);

    if (std.ascii.eqlIgnoreCase(names.extension(name), ext)) return gpa.dupe(u8, name);
    return std.mem.concat(gpa, u8, &.{ names.baseName(name), ext });
}

/// `codec`: what an .m4a or .wav source holds; other sources do not need it.
pub fn args(arena: std.mem.Allocator, t: Track, src: []const u8, out: []const u8, codec: []const u8) ![]const []const u8 {
    const src_ext = try sourceExtension(arena, src);
    const out_ext = outputExtensionFor(src_ext);

    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, &.{ "-ss", try double(arena, t.start), "-i", src });
    if (t.end) |end| try list.appendSlice(arena, &.{ "-t", try double(arena, end - t.start) });

    if (std.ascii.eqlIgnoreCase(src_ext, "ape")) {
        try list.appendSlice(arena, &.{ "-c:a", "flac", "-compression_level", "0" });
    } else {
        const same = std.ascii.eqlIgnoreCase(out_ext, src_ext);
        try list.appendSlice(arena, if (same) sameFormatArgs(.fromExtension(src_ext), codec) else &.{ "-c:a", "libmp3lame", "-b:a", "320k" });
        // Copying up to the source's end, ffmpeg writes a header that makes players
        // skip the first 93 ms.
        if (same and t.end == null and std.mem.eql(u8, src_ext, "mp3")) try list.appendSlice(arena, &.{ "-write_xing", "0" });
    }

    try list.appendSlice(arena, &.{
        "-metadata", try std.mem.concat(arena, u8, &.{ "title=", t.title }),
        "-metadata", try std.mem.concat(arena, u8, &.{ "artist=", t.artist }),
        "-metadata", try std.fmt.allocPrint(arena, "track={d}", .{t.number}),
        "-y",        out,
    });
    return list.items;
}

/// Lossless audio is encoded again, as only that cuts at the exact sample. The rest
/// is copied, which loses nothing and cuts at the nearest packet, some ms away.
fn sameFormatArgs(format: ?AudioFormat, codec: []const u8) []const []const u8 {
    const copy = &.{ "-c:a", "copy" };
    return switch (format orelse return copy) {
        .flac => &.{ "-c:a", "flac", "-compression_level", "0" },
        .wv => &.{ "-c:a", "wavpack", "-compression_level", "0" },
        .alac => if (std.mem.eql(u8, codec, "alac")) &.{ "-c:a", "alac" } else copy,
        .wav => inline for (.{ "pcm_s16le", "pcm_s24le", "pcm_s32le" }) |pcm| {
            if (std.mem.eql(u8, codec, pcm)) break &.{ "-c:a", pcm };
        } else copy,
        else => copy,
    };
}

fn double(arena: std.mem.Allocator, value: f64) ![]const u8 {
    var buffer: [32]u8 = undefined;
    return arena.dupe(u8, strings.formatDouble(&buffer, value));
}

/// Lowercase with a leading dot. The caller frees it.
fn dotted(gpa: std.mem.Allocator, ext: []const u8) ![]u8 {
    const out = try std.mem.concat(gpa, u8, &.{ if (std.mem.startsWith(u8, ext, ".")) "" else ".", ext });
    _ = std.ascii.lowerString(out, out);
    return out;
}

const testing = std.testing;

fn track(number: i32, title: []const u8, artist: []const u8, start: f64, end: ?f64) Track {
    return .{ .number = number, .title = title, .artist = artist, .start = start, .end = end };
}

test args {
    const cases = [_]struct { t: Track, src: []const u8, codec: []const u8 = "", want: []const u8 }{
        .{ .t = track(1, "Intro", "Band", 0.0, 245.33333333333334), .src = "/music/Album.flac", .want = "-ss | 0.0 | -i | /music/Album.flac | -t | 245.33333333333334 | -c:a | flac | -compression_level | 0 | -metadata | title=Intro | -metadata | artist=Band | -metadata | track=1 | -y | /out/o.flac" },
        .{ .t = track(2, "Two", "Band", 245.33333333333334, null), .src = "/music/Album.FLAC", .want = "-ss | 245.33333333333334 | -i | /music/Album.FLAC | -c:a | flac | -compression_level | 0 | -metadata | title=Two | -metadata | artist=Band | -metadata | track=2 | -y | /out/o.flac" },
        .{ .t = track(3, "T", "A", 61.4, 122.8), .src = "/music/a.ape", .want = "-ss | 61.4 | -i | /music/a.ape | -t | 61.4 | -c:a | flac | -compression_level | 0 | -metadata | title=T | -metadata | artist=A | -metadata | track=3 | -y | /out/o.flac" },
        .{ .t = track(4, "T", "A", 0.0, 10.0), .src = "/music/a.ogg", .want = "-ss | 0.0 | -i | /music/a.ogg | -t | 10.0 | -c:a | libmp3lame | -b:a | 320k | -metadata | title=T | -metadata | artist=A | -metadata | track=4 | -y | /out/o.mp3" },
        .{ .t = track(5, "T", "A", 0.0, 10.0), .src = "/music/a.wav", .codec = "pcm_s24le", .want = "-ss | 0.0 | -i | /music/a.wav | -t | 10.0 | -c:a | pcm_s24le | -metadata | title=T | -metadata | artist=A | -metadata | track=5 | -y | /out/o.wav" },
        .{ .t = track(6, "T", "A", 0.0, 10.0), .src = "/music/a.m4a", .codec = "alac", .want = "-ss | 0.0 | -i | /music/a.m4a | -t | 10.0 | -c:a | alac | -metadata | title=T | -metadata | artist=A | -metadata | track=6 | -y | /out/o.m4a" },
        .{ .t = track(7, "T", "A", 0.0, 10.0), .src = "/music/a.wv", .want = "-ss | 0.0 | -i | /music/a.wv | -t | 10.0 | -c:a | wavpack | -compression_level | 0 | -metadata | title=T | -metadata | artist=A | -metadata | track=7 | -y | /out/o.wv" },
        .{ .t = track(8, "T", "A", 0.0, 10.0), .src = "/music/a.mp3", .want = "-ss | 0.0 | -i | /music/a.mp3 | -t | 10.0 | -c:a | copy | -metadata | title=T | -metadata | artist=A | -metadata | track=8 | -y | /out/o.mp3" },
        .{ .t = track(8, "T", "A", 5.0, null), .src = "/music/a.mp3", .want = "-ss | 5.0 | -i | /music/a.mp3 | -c:a | copy | -write_xing | 0 | -metadata | title=T | -metadata | artist=A | -metadata | track=8 | -y | /out/o.mp3" },
        .{ .t = track(9, "T", "A", 0.0, 10.0), .src = "/music/a.aac", .want = "-ss | 0.0 | -i | /music/a.aac | -t | 10.0 | -c:a | copy | -metadata | title=T | -metadata | artist=A | -metadata | track=9 | -y | /out/o.aac" },
        .{ .t = track(10, "T", "A", 0.0, 10.0), .src = "/music/a.aiff", .want = "-ss | 0.0 | -i | /music/a.aiff | -t | 10.0 | -c:a | copy | -metadata | title=T | -metadata | artist=A | -metadata | track=10 | -y | /out/o.aiff" },
        .{ .t = track(11, "T", "A", 0.0, 10.0), .src = "/music/a.dsf", .want = "-ss | 0.0 | -i | /music/a.dsf | -t | 10.0 | -c:a | copy | -metadata | title=T | -metadata | artist=A | -metadata | track=11 | -y | /out/o.dsf" },
        .{ .t = track(12, "a=b \"q\"", "Ünïcode", 1.5, 3.25), .src = "/music/my song.flac", .want = "-ss | 1.5 | -i | /music/my song.flac | -t | 1.75 | -c:a | flac | -compression_level | 0 | -metadata | title=a=b \"q\" | -metadata | artist=Ünïcode | -metadata | track=12 | -y | /out/o.flac" },
        .{ .t = track(13, "T", "A", 0.013333333333333334, 10000000.5), .src = "/music/a.flac", .want = "-ss | 0.013333333333333334 | -i | /music/a.flac | -t | 1.0000000486666666E7 | -c:a | flac | -compression_level | 0 | -metadata | title=T | -metadata | artist=A | -metadata | track=13 | -y | /out/o.flac" },
        .{ .t = track(14, "T", "A", 0.0, 10.0), .src = "/music/a.APE", .want = "-ss | 0.0 | -i | /music/a.APE | -t | 10.0 | -c:a | flac | -compression_level | 0 | -metadata | title=T | -metadata | artist=A | -metadata | track=14 | -y | /out/o.flac" },
        .{ .t = track(15, "T", "A", 0.0, 10.0), .src = "/music/a.Ogg", .want = "-ss | 0.0 | -i | /music/a.Ogg | -t | 10.0 | -c:a | libmp3lame | -b:a | 320k | -metadata | title=T | -metadata | artist=A | -metadata | track=15 | -y | /out/o.mp3" },
    };
    for (cases) |c| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const src_ext = try sourceExtension(a, c.src);
        const out = try std.mem.concat(a, u8, &.{ "/out/o.", outputExtensionFor(src_ext) });
        const got = try std.mem.join(a, " | ", try args(a, c.t, c.src, out, c.codec));
        try testing.expectEqualStrings(c.want, got);
    }
}

test "an .m4a that is not ALAC and an unusual .wav are copied" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = track(6, "T", "A", 0.0, 10.0);
    for ([_][2][]const u8{ .{ "/music/a.m4a", "aac" }, .{ "/music/a.wav", "pcm_f32le" } }) |c| {
        const got = try std.mem.join(a, " | ", try args(a, t, c[0], "/out/o", c[1]));
        try testing.expect(std.mem.indexOf(u8, got, "| -c:a | copy |") != null);
    }
}
