//! The ffmpeg arguments of one conversion.
const std = @import("std");
const Config = @import("config.zig").Config;
const MediaInfo = @import("../../media/probe.zig").MediaInfo;

pub const Result = union(enum) {
    argv: []const []const u8,
    /// Why the config cannot be used.
    invalid: []const u8,
};

pub fn build(arena: std.mem.Allocator, ffmpeg: []const u8, source: []const u8, target: []const u8, config: Config, info: ?MediaInfo) error{OutOfMemory}!Result {
    if (try check(arena, config, info)) |why| return .{ .invalid = why };
    var b: Builder = .{ .arena = arena };
    try b.add(&.{ ffmpeg, "-y", "-i", source, "-vn", "-sn", "-map", "0:a" });
    if (canCopy(config, info)) try b.add(&.{ "-c:a", "copy" }) else switch (try b.encode(config, info)) {
        .ok => {},
        .upmix => |n| return .{ .invalid = try std.fmt.allocPrint(arena, "Cannot upmix channels from {d} to {d}", .{ n, config.channels.? }) },
    }
    try b.add(&.{ "-progress", "pipe:1", "-loglevel", "info", "-stats", target });
    return .{ .argv = b.list.items };
}

fn check(arena: std.mem.Allocator, config: Config, info: ?MediaInfo) !?[]const u8 {
    if (config.sample_rate) |sr| if (sr == 0 or sr > 384000)
        return try std.fmt.allocPrint(arena, "Invalid sample rate: {d}. Must be between 1-384000 Hz", .{sr});
    if (config.bitrate) |br| if (br < 8 or br > 512)
        return try std.fmt.allocPrint(arena, "Invalid audio bitrate: {d}k. Must be between 8-512k", .{br});
    if (config.bit_depth) |bd| {
        if (bd != 16 and bd != 24 and bd != 32)
            return try std.fmt.allocPrint(arena, "Invalid bit depth: {d}. Supported: 16, 24, 32", .{bd});
        if (!isLossless(config))
            return try std.fmt.allocPrint(arena, "Bit depth is only supported for lossless formats (WAV, FLAC, ALAC, WavPack). Format '{s}' is lossy.", .{config.format.extension()});
    }
    if (config.channels) |ch| {
        if (ch != 1 and ch != 2 and ch != 4 and ch != 6 and ch != 9)
            return try std.fmt.allocPrint(arena, "Invalid channels: {d}. Supported: Mono(1), Stereo(2), Quad(4), 5.1(6), 7.2(9)", .{ch});
        if (info) |i| if (i.channels) |src| if (ch > src)
            return try std.fmt.allocPrint(arena, "Cannot upmix channels from {d} to {d}", .{ src, ch });
    }
    return null;
}

fn isLossless(config: Config) bool {
    return switch (config.format) {
        .wav, .flac, .alac, .wv => true,
        else => false,
    };
}

/// Nothing asks for a change and the codec is already the target's.
pub fn canCopy(config: Config, info: ?MediaInfo) bool {
    const i = info orelse return false;
    const codec = i.codec orelse return false;
    if (needsReencode(config, i)) return false;
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.ascii.eqlIgnoreCase(a, b);
        }
    }.f;
    return switch (config.format) {
        .mp3 => is(codec, "mp3") or is(codec, "mp3float"),
        .aac => is(codec, "aac"),
        .alac => is(codec, "alac"),
        .flac => is(codec, "flac"),
        // A WAV holds only little-endian signed PCM.
        .wav => is(codec, "pcm_s16le") or is(codec, "pcm_s24le") or is(codec, "pcm_s32le"),
        .wv => is(codec, "wavpack"),
        else => false,
    };
}

/// Also true when a source value is not known.
fn needsReencode(config: Config, info: MediaInfo) bool {
    if (config.bitrate != null) return true;
    return differs(config.sample_rate, info.sample_rate) or differs(config.bit_depth, info.bit_depth) or differs(config.channels, info.channels);
}

fn differs(want: ?u32, have: ?u32) bool {
    const w = want orelse return false;
    return have == null or have.? != w;
}

const Builder = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList([]const u8) = .empty,

    fn add(b: *Builder, args: []const []const u8) !void {
        try b.list.appendSlice(b.arena, args);
    }

    fn print(b: *Builder, comptime fmt: []const u8, args: anytype) !void {
        try b.list.append(b.arena, try std.fmt.allocPrint(b.arena, fmt, args));
    }

    fn encode(b: *Builder, config: Config, info: ?MediaInfo) !union(enum) { ok, upmix: u32 } {
        const source_bits = if (info) |i| i.bit_depth else null;
        try b.add(&.{"-c:a"});
        switch (config.format) {
            .mp3 => {
                try b.add(&.{"libmp3lame"});
                if (config.bitrate) |br| {
                    try b.add(&.{"-b:a"});
                    try b.print("{d}k", .{br});
                } else try b.add(&.{ "-q:a", "0" });
            },
            .aac => try b.aac(config),
            .alac => if (config.bitrate == null) {
                try b.add(&.{"alac"});
                if (config.bit_depth) |bd| try b.add(&.{ "-sample_fmt", if (bd >= 24) "s32p" else "s16p" });
            } else try b.aac(config),
            .flac => {
                try b.add(&.{ "flac", "-compression_level", "5" });
                if (config.bit_depth orelse source_bits) |bd| try b.add(&.{ "-sample_fmt", if (bd == 24 or bd == 32) "s32" else "s16" });
            },
            .wav => try b.add(&.{switch (config.bit_depth orelse source_bits orelse 16) {
                24 => "pcm_s24le",
                32 => "pcm_s32le",
                else => "pcm_s16le",
            }}),
            .wv => {
                try b.add(&.{"wavpack"});
                if (config.bit_depth orelse source_bits) |bd| {
                    try b.add(&.{ "-sample_fmt", if (bd == 24 or bd == 32) "s32p" else "s16p" });
                    // Else WavPack writes 24 bits as 32.
                    if (bd == 24) try b.add(&.{ "-bits_per_raw_sample", "24" });
                }
                try b.add(&.{ "-compression_level", "8" });
            },
            else => try b.add(&.{ "aac", "-b:a", "256k" }),
        }
        // Only to lower the rate, or when the source's is not known.
        if (config.sample_rate) |sr| {
            const source_rate = if (info) |i| i.sample_rate else null;
            if (if (source_rate) |src| sr < src else isStandardRate(sr)) {
                try b.add(&.{"-ar"});
                try b.print("{d}", .{sr});
            }
        }
        if (config.channels) |ch| {
            const source_channels = if (info) |i| i.channels else null;
            if (source_channels) |src| {
                if (ch > src) return .{ .upmix = src };
                if (ch == src) return .ok;
            }
            try b.add(&.{"-ac"});
            try b.print("{d}", .{ch});
        }
        return .ok;
    }

    fn aac(b: *Builder, config: Config) !void {
        try b.add(&.{ "aac", "-b:a" });
        try b.print("{d}k", .{config.bitrate orelse 256});
    }
};

fn isStandardRate(sr: u32) bool {
    return std.mem.indexOfScalar(u32, &.{ 8000, 11025, 16000, 22050, 32000, 44100, 48000, 88200, 96000, 176400, 192000, 352800 }, sr) != null;
}

const testing = std.testing;

test "argument lists and messages" {
    const Case = struct { config: Config, info: ?MediaInfo, want: []const u8 };
    const pre = "ffmpeg -y -i /in/a b.flac -vn -sn -map 0:a ";
    const post = " -progress pipe:1 -loglevel info -stats /out/x.out";
    const cases = [_]Case{
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "-c:a copy" },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "-c:a flac -compression_level 5 -sample_fmt s32" },
        .{ .config = .{ .format = .flac, .sample_rate = 48000, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 96000, .bit_depth = 24, .channels = 2 }, .want = "-c:a flac -compression_level 5 -sample_fmt s16 -ar 48000" },
        .{ .config = .{ .format = .flac }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "-c:a copy" },
        .{ .config = .{ .format = .flac }, .info = .{ .codec = "pcm_s24le", .sample_rate = 96000, .bit_depth = 24, .channels = 2 }, .want = "-c:a flac -compression_level 5 -sample_fmt s32" },
        .{ .config = .{ .format = .wav }, .info = .{ .codec = "pcm_s16le", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "-c:a copy" },
        .{ .config = .{ .format = .wav, .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .want = "-c:a pcm_s24le" },
        .{ .config = .{ .format = .wav, .sample_rate = 44100, .bit_depth = 32, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .want = "-c:a pcm_s32le" },
        .{ .config = .{ .format = .wav, .sample_rate = 44100, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .channels = 2 }, .want = "-c:a pcm_s16le" },
        .{ .config = .{ .format = .wav, .sample_rate = 44100, .bit_depth = 16, .channels = 1 }, .info = .{ .codec = "pcm_s16le", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "-c:a pcm_s16le -ac 1" },
        .{ .config = .{ .format = .wv, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .want = "-c:a wavpack -sample_fmt s16p -compression_level 8" },
        .{ .config = .{ .format = .wv }, .info = .{ .codec = "flac", .sample_rate = 44100, .channels = 2 }, .want = "-c:a wavpack -compression_level 8" },
        .{ .config = .{ .format = .alac, .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 24, .channels = 6 }, .want = "-c:a alac -sample_fmt s32p -ac 2" },
        .{ .config = .{ .format = .alac, .sample_rate = 44100, .channels = 2 }, .info = .{ .codec = "alac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "-c:a copy" },
        .{ .config = .{ .format = .alac, .bit_depth = 16 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .want = "-c:a alac -sample_fmt s16p" },
        .{ .config = .{ .format = .mp3, .sample_rate = 44100, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 96000, .bit_depth = 24, .channels = 2 }, .want = "-c:a libmp3lame -q:a 0 -ar 44100" },
        .{ .config = .{ .format = .mp3, .sample_rate = 44100, .channels = 2 }, .info = .{ .codec = "mp3", .sample_rate = 44100, .channels = 2 }, .want = "-c:a copy" },
        .{ .config = .{ .format = .mp3, .sample_rate = 44100, .channels = 2 }, .info = .{ .codec = "mp3float", .sample_rate = 44100, .channels = 2 }, .want = "-c:a copy" },
        .{ .config = .{ .format = .aac, .sample_rate = 44100, .channels = 2 }, .info = .{ .codec = "aac", .sample_rate = 44100, .channels = 2 }, .want = "-c:a copy" },
        .{ .config = .{ .format = .aac, .sample_rate = 44100, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 48000, .bit_depth = 16, .channels = 6 }, .want = "-c:a aac -b:a 256k -ar 44100 -ac 2" },
        .{ .config = .{ .format = .mp3, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "mp3", .sample_rate = 44100, .channels = 2 }, .want = "!Bit depth is only supported for lossless formats (WAV, FLAC, ALAC, WavPack). Format 'mp3' is lossy." },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 1, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "!Invalid bit depth: 1. Supported: 16, 24, 32" },
        .{ .config = .{ .format = .flac, .sample_rate = 0, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "!Invalid sample rate: 0. Must be between 1-384000 Hz" },
        .{ .config = .{ .format = .flac, .sample_rate = 400000, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "!Invalid sample rate: 400000. Must be between 1-384000 Hz" },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 16, .channels = 3 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "!Invalid channels: 3. Supported: Mono(1), Stereo(2), Quad(4), 5.1(6), 7.2(9)" },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 16, .channels = 6 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "!Cannot upmix channels from 2 to 6" },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .info = null, .want = "-c:a flac -compression_level 5 -sample_fmt s16 -ar 44100 -ac 2" },
        .{ .config = .{ .format = .flac, .sample_rate = 12345, .bit_depth = 16, .channels = 2 }, .info = null, .want = "-c:a flac -compression_level 5 -sample_fmt s16 -ac 2" },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .info = .{}, .want = "-c:a flac -compression_level 5 -sample_fmt s16 -ar 44100 -ac 2" },
        .{ .config = .{ .format = .ape, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "!Bit depth is only supported for lossless formats (WAV, FLAC, ALAC, WavPack). Format 'ape' is lossy." },
        .{ .config = .{ .format = .aiff }, .info = .{ .codec = "pcm_s16le", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "-c:a aac -b:a 256k" },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 16, .channels = 9 }, .info = .{ .codec = "flac", .sample_rate = 44100, .bit_depth = 16 }, .want = "-c:a flac -compression_level 5 -sample_fmt s16 -ac 9" },
        .{ .config = .{ .format = .wav, .sample_rate = 96000, .bit_depth = 24, .channels = 2 }, .info = .{ .codec = "pcm_s24le", .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .want = "-c:a pcm_s24le" },
        .{ .config = .{ .format = .flac, .channels = 2 }, .info = .{ .codec = "dsd_lsbf_planar", .sample_rate = 352800, .channels = 2 }, .want = "-c:a flac -compression_level 5" },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 24, .channels = 2 }, .info = .{ .codec = "dsd_lsbf_planar", .sample_rate = 352800, .channels = 2 }, .want = "-c:a flac -compression_level 5 -sample_fmt s32 -ar 44100" },
        .{ .config = .{ .format = .alac, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "aac", .sample_rate = 44100, .channels = 2 }, .want = "-c:a alac -sample_fmt s16p" },
        .{ .config = .{ .format = .wav, .sample_rate = 352800, .bit_depth = 24, .channels = 2 }, .info = .{ .codec = "pcm_s24le", .sample_rate = 352800, .bit_depth = 24, .channels = 2 }, .want = "-c:a copy" },
        .{ .config = .{ .format = .wv, .sample_rate = 48000, .bit_depth = 24, .channels = 6 }, .info = .{ .codec = "wavpack", .sample_rate = 96000, .bit_depth = 24, .channels = 6 }, .want = "-c:a wavpack -sample_fmt s32p -bits_per_raw_sample 24 -compression_level 8 -ar 48000" },
        .{ .config = .{ .format = .flac, .sample_rate = 22050, .bit_depth = 16, .channels = 2 }, .info = .{}, .want = "-c:a flac -compression_level 5 -sample_fmt s16 -ar 22050 -ac 2" },
        .{ .config = .{ .format = .wav, .channels = 2 }, .info = .{ .codec = "pcm_s16le", .sample_rate = 44100, .bit_depth = 16 }, .want = "-c:a pcm_s16le -ac 2" },
        .{ .config = .{ .format = .flac, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .info = .{ .codec = "FLAC", .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, .want = "-c:a copy" },
    };
    for (cases, 1..) |c, n| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const got = switch (try build(a, "ffmpeg", "/in/a b.flac", "/out/x.out", c.config, c.info)) {
            .argv => |argv| try std.mem.join(a, " ", argv),
            .invalid => |why| try std.mem.concat(a, u8, &.{ "!", why }),
        };
        const want = if (c.want[0] == '!') c.want else try std.mem.concat(a, u8, &.{ pre, c.want, post });
        testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("case {d}\n", .{n});
            return err;
        };
    }
}
