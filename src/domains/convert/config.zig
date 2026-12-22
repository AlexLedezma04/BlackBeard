//! The Audio Formatter's settings.
const std = @import("std");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;

/// `format` may be one the settings do not offer, when synced from a queue.
pub const Config = struct {
    format: AudioFormat,
    sample_rate: ?u32 = null,
    bit_depth: ?u32 = null,
    channels: ?u32 = null,
    bitrate: ?u32 = null,
};

/// The first is the default.
pub const output_formats = [_]AudioFormat{ .mp3, .wav, .wv, .flac, .aac, .alac };
pub const sample_rates = [_]u32{ 44100, 48000, 88200, 96000, 176400, 192000, 352800 };
pub const bit_depths = [_]u32{ 16, 24, 32 };
pub const channel_counts = [_]u32{ 1, 2, 4, 6, 9 };

pub const default_sample_rate: u32 = 44100;
pub const default_bit_depth: u32 = 16;
pub const default_channels: u32 = 2;
pub const lossy_sample_rate: u32 = 44100;

/// The formats that force 44100 Hz and no bit depth.
pub fn isLossySetting(f: AudioFormat) bool {
    return f == .mp3 or f == .aac;
}

/// The formats whose bit depth the queue ignores.
pub fn isLossyQueued(f: AudioFormat) bool {
    return f == .mp3 or f == .aac or f == .ogg;
}

/// The formats that may not become lossless.
pub fn isLossySource(f: AudioFormat) bool {
    return isLossyQueued(f);
}

pub fn fromSettings(format: AudioFormat, sample_rate: u32, bit_depth: u32, channels: u32) Config {
    const lossy = isLossySetting(format);
    return .{
        .format = format,
        .sample_rate = if (lossy) lossy_sample_rate else sample_rate,
        .bit_depth = if (lossy) null else bit_depth,
        .channels = channels,
    };
}

/// "Mono", "Stereo", "Quad", "5.1", "7.2", else "Nch". Print with `{f}`.
pub fn channelsLabel(channels: ?u32) ChannelsLabel {
    return .{ .channels = channels };
}

pub const ChannelsLabel = struct {
    channels: ?u32,

    pub fn format(self: ChannelsLabel, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const n = self.channels orelse return w.writeAll("Unknown");
        try switch (n) {
            1 => w.writeAll("Mono"),
            2 => w.writeAll("Stereo"),
            4 => w.writeAll("Quad"),
            6 => w.writeAll("5.1"),
            9 => w.writeAll("7.2"),
            else => w.print("{d}ch", .{n}),
        };
    }
};
