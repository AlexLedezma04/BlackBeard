//! Our ffprobe on every audio input.
const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const probe = bb.media.probe;
const info_text = bb.media.info_text;
const MediaInfo = probe.MediaInfo;
const Fixture = bb.fs.testing.Fixture;
const inputs = @import("inputs.zig");

const Case = struct {
    name: []const u8,
    /// Downloaded, not generated.
    sample: bool = false,
    want: MediaInfo,
    text: []const u8,
    /// Our AAC encoder rounds in its own way on each kind of CPU.
    bitrate_varies: bool = false,
};

const cases = [_]Case{
    .{ .name = "tone.wav", .want = .{ .codec = "pcm_s16le", .duration_seconds = 2, .bitrate = 1411000, .channels = 2, .sample_rate = 44100, .bit_depth = 16 }, .text = "44kHz 16bit 2ch (PCM_S16LE) ~1411kbps" },
    .{ .name = "hires.wav", .want = .{ .codec = "pcm_s24le", .duration_seconds = 1, .bitrate = 4608000, .channels = 2, .sample_rate = 96000, .bit_depth = 24 }, .text = "96kHz 24bit 2ch (PCM_S24LE) ~4608kbps" },
    .{ .name = "mono.wav", .want = .{ .codec = "pcm_s16le", .duration_seconds = 1, .bitrate = 768000, .channels = 1, .sample_rate = 48000, .bit_depth = 16 }, .text = "48kHz 16bit 1ch (PCM_S16LE) ~768kbps" },
    .{ .name = "surround51.wav", .want = .{ .codec = "pcm_s16le", .duration_seconds = 1, .bitrate = 4608000, .channels = 6, .sample_rate = 48000, .bit_depth = 16 }, .text = "48kHz 16bit 6ch (PCM_S16LE) ~4608kbps" },
    .{ .name = "surround71.wav", .want = .{ .codec = "pcm_s16le", .duration_seconds = 1, .bitrate = 6144000, .channels = 8, .sample_rate = 48000, .bit_depth = 16 }, .text = "48kHz 16bit 8ch (PCM_S16LE) ~6144kbps" },
    .{ .name = "dsd.dsf", .want = .{ .codec = "dsd_lsbf_planar", .duration_seconds = 1, .bitrate = 5645000, .channels = 2, .sample_rate = 352800 }, .text = "352kHz DSD 2ch (DSD) ~5645kbps" },
    .{ .name = "dsd.dff", .want = .{ .codec = "dsd_msbf", .duration_seconds = 1, .bitrate = 5645000, .channels = 2, .sample_rate = 352800 }, .text = "352kHz DSD 2ch (DSD) ~5645kbps" },
    .{ .name = "tone.mp3", .want = .{ .codec = "mp3", .duration_seconds = 2, .bitrate = 107000, .channels = 2, .sample_rate = 44100 }, .text = "44kHz 2ch (MP3) ~107kbps" },
    .{ .name = "tone-aac.m4a", .want = .{ .codec = "aac", .duration_seconds = 2, .bitrate = 223000, .channels = 2, .sample_rate = 44100 }, .text = "44kHz 2ch (AAC) ~223kbps", .bitrate_varies = true },
    .{ .name = "hires-alac.m4a", .want = .{ .codec = "alac", .duration_seconds = 1, .bitrate = 1919000, .channels = 2, .sample_rate = 96000, .bit_depth = 24 }, .text = "96kHz 24bit 2ch (ALAC) ~1919kbps" },
    .{ .name = "hires.flac", .want = .{ .codec = "flac", .duration_seconds = 1, .bitrate = 883000, .channels = 2, .sample_rate = 96000, .bit_depth = 24 }, .text = "96kHz 24bit 2ch (FLAC) ~883kbps" },
    .{ .name = "tone.wv", .want = .{ .codec = "wavpack", .duration_seconds = 2, .bitrate = 362000, .channels = 2, .sample_rate = 44100, .bit_depth = 16 }, .text = "44kHz 16bit 2ch (WAVPACK) ~362kbps" },
    .{ .name = "tone.aiff", .want = .{ .codec = "pcm_s16le", .duration_seconds = 2, .bitrate = 1411000, .channels = 2, .sample_rate = 44100, .bit_depth = 16 }, .text = "44kHz 16bit 2ch (PCM_S16LE) ~1411kbps" },
    .{ .name = "surround51.flac", .want = .{ .codec = "flac", .duration_seconds = 1, .bitrate = 798000, .channels = 6, .sample_rate = 48000, .bit_depth = 16 }, .text = "48kHz 16bit 6ch (FLAC) ~798kbps" },
    .{ .name = "surround71.flac", .want = .{ .codec = "flac", .duration_seconds = 1, .bitrate = 1042000, .channels = 8, .sample_rate = 48000, .bit_depth = 16 }, .text = "48kHz 16bit 8ch (FLAC) ~1042kbps" },
    .{ .name = "cover.flac", .want = .{ .codec = "flac", .duration_seconds = 2, .bitrate = 210000, .channels = 2, .sample_rate = 44100, .bit_depth = 16 }, .text = "44kHz 16bit 2ch (FLAC) ~210kbps" },
    .{ .name = "mp3-cover.mp3", .sample = true, .want = .{ .codec = "mp3", .duration_seconds = 0, .bitrate = 374000, .channels = 2, .sample_rate = 44100 }, .text = "44kHz 2ch (MP3) ~374kbps" },
    .{ .name = "m4a-alac.m4a", .sample = true, .want = .{ .codec = "alac", .duration_seconds = 11, .bitrate = 925000, .channels = 2, .sample_rate = 44100, .bit_depth = 16 }, .text = "44kHz 16bit 2ch (ALAC) ~925kbps" },
    .{ .name = "aob-lpcm.aob", .sample = true, .want = .{ .codec = "pcm_dvd", .duration_seconds = 1, .bitrate = 710000, .channels = 1, .sample_rate = 44100, .bit_depth = 16 }, .text = "44kHz 16bit 1ch (PCM_DVD) ~710kbps" },
    .{ .name = "ape-24bit-stereo.ape", .sample = true, .want = .{ .codec = "ape", .duration_seconds = 0, .bitrate = 939000, .channels = 2, .sample_rate = 44100, .bit_depth = 24 }, .text = "44kHz 24bit 2ch (APE) ~939kbps" },
    .{ .name = "dff-dst.dff", .sample = true, .want = .{ .codec = "dst", .duration_seconds = 0, .bitrate = 2853000, .channels = 2, .sample_rate = 352800 }, .text = "352kHz 2ch (DST) ~2853kbps" },
    .{ .name = "mlp.mlp", .sample = true, .want = .{ .codec = "mlp", .channels = 2, .sample_rate = 44100, .bit_depth = 16 }, .text = "44kHz 16bit 2ch (MLP)" },
    .{ .name = "ogg-opus.ogg", .sample = true, .want = .{ .codec = "opus", .duration_seconds = 0, .bitrate = 101000, .channels = 2, .sample_rate = 48000 }, .text = "48kHz 2ch (OPUS) ~101kbps" },
    .{ .name = "ogg-vorbis.ogg", .sample = true, .want = .{ .codec = "vorbis", .duration_seconds = 5, .bitrate = 136000, .channels = 2, .sample_rate = 44100 }, .text = "44kHz 2ch (VORBIS) ~136kbps" },
};

test "the fields and text of every input" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var helpers: inputs.Helpers = try .find(&f);
    defer helpers.deinit();
    try inputs.make(&f, helpers.ffmpeg);
    const ffprobe = helpers.ffprobe;
    const a = f.arena.allocator();
    const has_cover = bb.fs.isFile(testing.io, f.path("cover.flac"));

    for (cases) |c| {
        const path = if (c.sample) try inputs.samplePath(a, c.name) else f.path(c.name);
        if (!bb.fs.isFile(testing.io, path)) {
            // Only a sample not downloaded is skipped; cover.flac needs one.
            try testing.expect(c.sample or !has_cover);
            continue;
        }
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var info = switch (try probe.analyze(arena.allocator(), testing.io, ffprobe, path)) {
            .info => |i| i,
            .failed => |why| {
                std.debug.print("{s}: {s}\n", .{ c.name, why });
                return error.TestUnexpectedResult;
            },
        };
        if (c.bitrate_varies) {
            try testing.expectApproxEqRel(@as(f64, @floatFromInt(c.want.bitrate.?)), @as(f64, @floatFromInt(info.bitrate.?)), 0.02);
            info.bitrate = c.want.bitrate;
        }
        expectInfo(c.want, info) catch |err| {
            std.debug.print("{s}: want {any}\n got {any}\n", .{ c.name, c.want, info });
            return err;
        };
        const text = try info_text.alloc(arena.allocator(), info);
        try testing.expectEqualStrings(c.text, text);
    }
}

fn expectInfo(want: MediaInfo, got: MediaInfo) !void {
    inline for (@typeInfo(MediaInfo).@"struct".field_names) |name| {
        // Its own tests are in src/media/probe.zig.
        if (comptime std.mem.eql(u8, name, "tracks")) continue;
        const w = @field(want, name);
        const g = @field(got, name);
        if (@TypeOf(w) == ?[]const u8) {
            try testing.expectEqual(w == null, g == null);
            if (w) |s| try testing.expectEqualStrings(s, g.?);
        } else try testing.expectEqual(w, g);
    }
}
