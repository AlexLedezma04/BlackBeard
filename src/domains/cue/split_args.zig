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
