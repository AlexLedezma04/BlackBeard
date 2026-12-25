//! What happens to each track of a file.
const std = @import("std");
const Track = @import("../../media/probe.zig").Track;
const Config = @import("config.zig").Config;
const Container = @import("config.zig").Container;

pub const Action = union(enum) {
    copy,
    convert: Encoder,
    leave_out,
};

/// By their ffmpeg names.
pub const Encoder = enum { libsvtav1, mpeg4, aac, flac, libopus, libmp3lame, subrip, mov_text, webvtt };

pub fn action(t: Track, config: Config) Action {
    return switch (t.kind) {
        .video => if (config.keepsVideo() and holdsVideo(config.container, t)) .copy else .{ .convert = if (config.container.holdsAv1()) .libsvtav1 else .mpeg4 },
        .audio => audio(t.codec, config),
        .subtitle => subtitle(t.codec, config.container),
        // FFmpeg would write it to an MKV as a second video.
        .cover => if (config.container == .mp4) .copy else .leave_out,
        .attachment => if (config.container == .mkv) .copy else .leave_out,
        .data => .leave_out,
    };
}

pub fn canCopyVideo(tracks: []const Track, keep: []const bool, config: Config) bool {
    for (tracks, keep) |t, kept| if (kept and t.kind == .video and !holdsVideo(config.container, t)) return false;
    return true;
}

fn holdsVideo(container: Container, t: Track) bool {
    if (t.untimed and container != .avi) return false;
    return switch (container) {
        .mkv => !is(t.codec, &.{"rv30"}),
        .mp4 => is(t.codec, &.{ "h264", "hevc", "av1", "vp9", "mpeg4", "mpeg2video", "mpeg1video", "vc1", "mjpeg" }),
        .webm => is(t.codec, &.{ "av1", "vp9", "vp8" }),
        .mov => is(t.codec, &.{ "h264", "hevc", "mpeg4", "mpeg2video", "mpeg1video", "mjpeg", "prores", "dnxhd" }),
        .avi => is(t.codec, &.{ "mpeg4", "msmpeg4v2", "msmpeg4v3", "mjpeg", "dvvideo" }),
    };
}

fn audio(codec: []const u8, config: Config) Action {
    const pcm = std.mem.startsWith(u8, codec, "pcm_");
    const disc = is(codec, &.{ "pcm_bluray", "pcm_dvd" });
    const large = pcm or is(codec, &.{ "flac", "alac", "truehd", "mlp", "dts", "wavpack" });
    const small: Action = .{ .convert = switch (config.container) {
        .webm => .libopus,
        .avi => .libmp3lame,
        else => .aac,
    } };
    if (config.audio == .compress and large) return small;
    const held = switch (config.container) {
        .mkv => !disc and !is(codec, &.{ "amr_nb", "aac_latm", "cook", "qdm2", "adpcm_ima_qt", "adpcm_swf" }),
        .mp4 => is(codec, &.{ "aac", "ac3", "eac3", "mp3", "mp2", "alac", "opus", "flac", "dts" }),
        .webm => is(codec, &.{ "opus", "vorbis" }),
        .mov => (pcm and !disc) or is(codec, &.{ "aac", "ac3", "eac3", "mp3", "mp2", "alac", "dts" }),
        .avi => is(codec, &.{ "mp3", "mp2", "ac3", "dts", "pcm_s16le", "pcm_s24le", "pcm_u8" }),
    };
    if (held) return .copy;
    return if (config.container == .mkv and large) .{ .convert = .flac } else small;
}

fn subtitle(codec: []const u8, container: Container) Action {
    if (container == .mkv and is(codec, &.{ "ass", "ssa", "webvtt", "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "hdmv_text_subtitle" })) return .copy;
    if (!is(codec, &.{ "subrip", "ass", "ssa", "webvtt", "mov_text", "text" })) return .leave_out;
    const text: Encoder = switch (container) {
        .mkv => .subrip,
        .mp4, .mov => .mov_text,
        .webm => .webvtt,
        .avi => return .leave_out,
    };
    return if (std.mem.eql(u8, codec, @tagName(text))) .copy else .{ .convert = text };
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

/// "" when it stays the same.
pub fn outcome(t: Track, config: Config) []const u8 {
    return switch (action(t, config)) {
        .copy => "",
        .convert => |encoder| switch (encoder) {
            .libsvtav1 => "to AV1",
            .mpeg4 => "to MPEG-4",
            .aac => "to AAC",
            .flac => "to FLAC",
            .libopus => "to Opus",
            .libmp3lame => "to MP3, stereo at most",
            .subrip, .mov_text, .webvtt => if (is(t.codec, &.{ "ass", "ssa" })) "to plain text, styling is lost" else "",
        },
        .leave_out => switch (config.container) {
            inline else => |c| "left out: " ++ comptime c.label() ++ " cannot hold it",
        },
    };
}

pub fn sameLayout(a: []const Track, b: []const Track) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x.kind != y.kind or !std.mem.eql(u8, x.language, y.language)) return false;
    return true;
}

const testing = std.testing;

test "each kind of track in each file type" {
    // In the order of `Container`.
    const Case = struct { Track, [5][]const u8 };
    const cases = [_]Case{
        .{ .{ .kind = .video, .codec = "h264" }, .{ "copy", "copy", "libsvtav1", "copy", "mpeg4" } },
        .{ .{ .kind = .video, .codec = "vp9" }, .{ "copy", "copy", "copy", "mpeg4", "mpeg4" } },
        .{ .{ .kind = .video, .codec = "wmv2" }, .{ "copy", "libsvtav1", "libsvtav1", "mpeg4", "mpeg4" } },
        .{ .{ .kind = .video, .codec = "msmpeg4v3" }, .{ "copy", "libsvtav1", "libsvtav1", "mpeg4", "copy" } },
        .{ .{ .kind = .video, .codec = "rv30" }, .{ "libsvtav1", "libsvtav1", "libsvtav1", "mpeg4", "mpeg4" } },
        .{ .{ .kind = .video, .codec = "dvvideo" }, .{ "copy", "libsvtav1", "libsvtav1", "mpeg4", "copy" } },
        .{ .{ .kind = .video, .codec = "mpeg4", .untimed = true }, .{ "libsvtav1", "libsvtav1", "libsvtav1", "mpeg4", "copy" } },
        .{ .{ .kind = .cover, .codec = "png" }, .{ "-", "copy", "-", "-", "-" } },
        .{ .{ .kind = .attachment, .codec = "ttf" }, .{ "copy", "-", "-", "-", "-" } },
        .{ .{ .kind = .data }, .{ "-", "-", "-", "-", "-" } },
        .{ .{ .kind = .audio, .codec = "ac3" }, .{ "copy", "copy", "libopus", "copy", "copy" } },
        .{ .{ .kind = .audio, .codec = "opus" }, .{ "copy", "copy", "copy", "aac", "libmp3lame" } },
        .{ .{ .kind = .audio, .codec = "truehd" }, .{ "copy", "aac", "libopus", "aac", "libmp3lame" } },
        .{ .{ .kind = .audio, .codec = "pcm_s16le" }, .{ "copy", "aac", "libopus", "copy", "copy" } },
        .{ .{ .kind = .audio, .codec = "pcm_bluray" }, .{ "flac", "aac", "libopus", "aac", "libmp3lame" } },
        .{ .{ .kind = .audio, .codec = "amr_nb" }, .{ "aac", "aac", "libopus", "aac", "libmp3lame" } },
        .{ .{ .kind = .audio, .codec = "cook" }, .{ "aac", "aac", "libopus", "aac", "libmp3lame" } },
        .{ .{ .kind = .subtitle, .codec = "subrip" }, .{ "copy", "mov_text", "webvtt", "mov_text", "-" } },
        .{ .{ .kind = .subtitle, .codec = "ass" }, .{ "copy", "mov_text", "webvtt", "mov_text", "-" } },
        .{ .{ .kind = .subtitle, .codec = "webvtt" }, .{ "copy", "mov_text", "copy", "mov_text", "-" } },
        .{ .{ .kind = .subtitle, .codec = "mov_text" }, .{ "subrip", "copy", "webvtt", "copy", "-" } },
        .{ .{ .kind = .subtitle, .codec = "hdmv_pgs_subtitle" }, .{ "copy", "-", "-", "-", "-" } },
        .{ .{ .kind = .subtitle, .codec = "dvb_teletext" }, .{ "-", "-", "-", "-", "-" } },
    };
    for (cases) |c| for (std.enums.values(Container), c[1]) |container, want|
        try testing.expectEqualStrings(want, shown(action(c[0], .{ .quality = .keep, .container = container })));
    try testing.expectEqualStrings("copy", shown(action(cases[0][0], .{ .container = .mov })));
    try testing.expectEqualStrings("libsvtav1", shown(action(cases[0][0], .{})));
    const compress: Config = .{ .audio = .compress };
    try testing.expectEqualStrings("aac", shown(action(.{ .kind = .audio, .codec = "truehd" }, compress)));
    try testing.expectEqualStrings("copy", shown(action(.{ .kind = .audio, .codec = "ac3" }, compress)));
}

fn shown(a: Action) []const u8 {
    return switch (a) {
        .copy => "copy",
        .convert => |encoder| @tagName(encoder),
        .leave_out => "-",
    };
}
