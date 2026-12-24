//! What happens to each track of a file.
const std = @import("std");
const Track = @import("../../media/probe.zig").Track;
const Config = @import("config.zig").Config;

pub const Action = union(enum) {
    copy,
    /// The ffmpeg encoder.
    convert: []const u8,
    /// The output's file type cannot hold it.
    leave_out,
};

pub fn action(t: Track, config: Config) Action {
    const mkv = config.container == .mkv;
    return switch (t.kind) {
        .video => if (config.quality != .keep) .{ .convert = "libsvtav1" } else if (mkv or is(t.codec, &.{ "h264", "hevc", "av1", "vp9", "mpeg4", "mpeg2video", "mpeg1video", "vc1", "mjpeg" })) .copy else .leave_out,
        .audio => audio(t.codec, config),
        .subtitle => subtitle(t.codec, mkv),
        // FFmpeg would write it to an MKV as a second video.
        .cover => if (mkv) .leave_out else .copy,
        .attachment => if (mkv) .copy else .leave_out,
        .data => .leave_out,
    };
}

fn audio(codec: []const u8, config: Config) Action {
    if (config.audio == .compress and (std.mem.startsWith(u8, codec, "pcm_") or is(codec, &.{ "flac", "alac", "truehd", "mlp", "dts", "wavpack" }))) return .{ .convert = "aac" };
    return switch (config.container) {
        .mkv => if (is(codec, &.{ "pcm_bluray", "pcm_dvd" })) .{ .convert = "flac" } else if (is(codec, &.{ "amr_nb", "aac_latm" })) .{ .convert = "aac" } else .copy,
        .mp4 => if (is(codec, &.{ "aac", "ac3", "eac3", "mp3", "mp2", "alac", "opus", "flac", "dts" })) .copy else .{ .convert = "aac" },
    };
}

fn subtitle(codec: []const u8, mkv: bool) Action {
    if (is(codec, &.{ "mov_text", "text" })) return if (mkv) .{ .convert = "subrip" } else if (codec.len == "text".len) .{ .convert = "mov_text" } else .copy;
    if (is(codec, &.{ "subrip", "ass", "ssa", "webvtt" })) return if (mkv) .copy else .{ .convert = "mov_text" };
    if (is(codec, &.{ "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "hdmv_text_subtitle" })) return if (mkv) .copy else .leave_out;
    return .leave_out;
}

fn is(codec: []const u8, list: []const []const u8) bool {
    for (list) |c| if (std.mem.eql(u8, codec, c)) return true;
    return false;
}

/// Like "Audio, eng, AC3, 5.1: Commentary".
pub fn describe(a: std.mem.Allocator, t: Track) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, switch (t.kind) {
        .video => "Video",
        .cover => "Cover art",
        .audio => "Audio",
        .subtitle => "Subtitles",
        .attachment => "Font or file",
        .data => "Camera data",
    });
    if (t.language.len > 0) try out.print(a, ", {s}", .{t.language});
    if (subtitleName(t.codec)) |name| {
        try out.print(a, ", {s}", .{name});
    } else if (t.codec.len > 0) {
        try out.appendSlice(a, ", ");
        for (t.codec) |c| try out.append(a, std.ascii.toUpper(c));
    }
    if (t.kind == .audio) switch (t.channels) {
        0 => {},
        1 => try out.appendSlice(a, ", mono"),
        2 => try out.appendSlice(a, ", stereo"),
        6 => try out.appendSlice(a, ", 5.1"),
        8 => try out.appendSlice(a, ", 7.1"),
        else => |n| try out.print(a, ", {d} channels", .{n}),
    };
    if (t.forced) try out.appendSlice(a, ", forced");
    if (t.title.len > 0) try out.print(a, ": {s}", .{t.title});
    return out.items;
}

fn subtitleName(codec: []const u8) ?[]const u8 {
    const names = [_][2][]const u8{
        .{ "hdmv_pgs_subtitle", "picture (Blu-ray)" }, .{ "dvd_subtitle", "picture (DVD)" },
        .{ "dvb_subtitle", "picture (TV)" },           .{ "subrip", "text" },
        .{ "mov_text", "text" },                       .{ "webvtt", "text" },
        .{ "ass", "styled text" },                     .{ "ssa", "styled text" },
    };
    for (names) |n| if (std.mem.eql(u8, codec, n[0])) return n[1];
    return null;
}

/// What becomes of a kept track, or "" when it is copied.
pub fn outcome(t: Track, config: Config) []const u8 {
    return switch (action(t, config)) {
        .copy => "",
        .convert => |encoder| if (std.mem.eql(u8, encoder, "libsvtav1")) "to AV1" else if (std.mem.eql(u8, encoder, "aac")) "to AAC" else if (std.mem.eql(u8, encoder, "flac")) "to FLAC" else if (is(t.codec, &.{ "ass", "ssa" })) "to plain text, styling is lost" else "",
        .leave_out => switch (config.container) {
            inline else => |c| "left out: " ++ comptime c.label() ++ " cannot hold it",
        },
    };
}

/// The same choice of tracks makes sense for both files.
pub fn sameLayout(a: []const Track, b: []const Track) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x.kind != y.kind or !std.mem.eql(u8, x.language, y.language)) return false;
    return true;
}

const testing = std.testing;

test "each kind of track in both file types" {
    const Case = struct { Track, []const u8, []const u8 };
    const cases = [_]Case{
        .{ .{ .kind = .video, .codec = "h264" }, "libsvtav1", "libsvtav1" },
        .{ .{ .kind = .cover, .codec = "png" }, "-", "copy" },
        .{ .{ .kind = .attachment, .codec = "ttf" }, "copy", "-" },
        .{ .{ .kind = .data }, "-", "-" },
        .{ .{ .kind = .audio, .codec = "ac3" }, "copy", "copy" },
        .{ .{ .kind = .audio, .codec = "dts" }, "copy", "copy" },
        .{ .{ .kind = .audio, .codec = "truehd" }, "copy", "aac" },
        .{ .{ .kind = .audio, .codec = "pcm_bluray" }, "flac", "aac" },
        .{ .{ .kind = .audio, .codec = "amr_nb" }, "aac", "aac" },
        .{ .{ .kind = .audio, .codec = "aac_latm" }, "aac", "aac" },
        .{ .{ .kind = .subtitle, .codec = "subrip" }, "copy", "mov_text" },
        .{ .{ .kind = .subtitle, .codec = "ass" }, "copy", "mov_text" },
        .{ .{ .kind = .subtitle, .codec = "mov_text" }, "subrip", "copy" },
        .{ .{ .kind = .subtitle, .codec = "text" }, "subrip", "mov_text" },
        .{ .{ .kind = .subtitle, .codec = "hdmv_pgs_subtitle" }, "copy", "-" },
        .{ .{ .kind = .subtitle, .codec = "dvb_teletext" }, "-", "-" },
    };
    for (cases) |c| {
        try testing.expectEqualStrings(c[1], shown(action(c[0], .{ .container = .mkv })));
        try testing.expectEqualStrings(c[2], shown(action(c[0], .{ .container = .mp4 })));
    }
    try testing.expectEqualStrings("copy", shown(action(cases[0][0], .{ .quality = .keep })));
    try testing.expectEqualStrings("copy", shown(action(cases[0][0], .{ .quality = .keep, .container = .mp4 })));
    try testing.expectEqualStrings("-", shown(action(.{ .kind = .video, .codec = "prores" }, .{ .quality = .keep, .container = .mp4 })));
    const compress: Config = .{ .audio = .compress };
    try testing.expectEqualStrings("aac", shown(action(.{ .kind = .audio, .codec = "truehd" }, compress)));
    try testing.expectEqualStrings("copy", shown(action(.{ .kind = .audio, .codec = "ac3" }, compress)));
}

fn shown(a: Action) []const u8 {
    return switch (a) {
        .copy => "copy",
        .convert => |encoder| encoder,
        .leave_out => "-",
    };
}

test "a track in words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("Audio, eng, AC3, 5.1: Commentary", try describe(arena.allocator(), .{ .kind = .audio, .codec = "ac3", .language = "eng", .channels = 6, .title = "Commentary" }));
    try testing.expectEqualStrings("Subtitles, fra, picture (Blu-ray), forced", try describe(arena.allocator(), .{ .kind = .subtitle, .codec = "hdmv_pgs_subtitle", .language = "fra", .forced = true }));
}
