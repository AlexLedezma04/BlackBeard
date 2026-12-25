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
