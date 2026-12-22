//! What every queued file shares, and the rules that follow from it.
const std = @import("std");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const MediaInfo = @import("../../media/probe.zig").MediaInfo;
const config_zig = @import("config.zig");
const Config = config_zig.Config;

pub const Profile = struct {
    format: AudioFormat,
    sample_rate: ?u32,
    bit_depth: ?u32,
    channels: ?u32,

    pub fn of(format: AudioFormat, info: MediaInfo) Profile {
        return .{ .format = format, .sample_rate = info.sample_rate, .bit_depth = info.bit_depth, .channels = info.channels };
    }

    fn eql(a: Profile, b: Profile) bool {
        return a.format == b.format and a.sample_rate == b.sample_rate and a.bit_depth == b.bit_depth and a.channels == b.channels;
    }
};

pub const mismatch_title = "Mismatched File Profile";

/// Why a file does not fit the queue, naming the first field that differs.
pub fn mismatch(a: std.mem.Allocator, queue: ?Profile, file: Profile) error{OutOfMemory}!?[]const u8 {
    const q = queue orelse return null;
    if (q.format != file.format)
        return try std.fmt.allocPrint(a, "File format mismatch. Queue: {s}, New file: {s}", .{ q.format.extension(), file.format.extension() });
    if (q.sample_rate != file.sample_rate)
        return try std.fmt.allocPrint(a, "Sample rate mismatch. Queue: {f} Hz, New file: {f} Hz", .{ known(q.sample_rate), known(file.sample_rate) });
    if (q.bit_depth != file.bit_depth)
        return try std.fmt.allocPrint(a, "Bit depth mismatch. Queue: {f}-bit, New file: {f}-bit", .{ known(q.bit_depth), known(file.bit_depth) });
    if (q.channels != file.channels)
        return try std.fmt.allocPrint(a, "Channels mismatch. Queue: {f}, New file: {f}", .{ config_zig.channelsLabel(q.channels), config_zig.channelsLabel(file.channels) });
    return null;
}

fn known(n: ?u32) Known {
    return .{ .n = n };
}

const Known = struct {
    n: ?u32,
    pub fn format(self: Known, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.n) |n| try w.print("{d}", .{n}) else try w.writeAll("Unknown");
    }
};

/// The settings that match the queue.
pub fn synced(p: Profile) Config {
    const format: AudioFormat = if (p.format == .ogg) .mp3 else p.format;
    const lossy = config_zig.isLossyQueued(format);
    return .{
        .format = format,
        .sample_rate = if (lossy) config_zig.lossy_sample_rate else p.sample_rate,
        .bit_depth = if (lossy) null else p.bit_depth,
        .channels = p.channels,
    };
}

pub const no_op_title = "No changes detected";
pub const no_op_message = "You didn't change any conversion parameter. Converting a file to itself is not allowed.";

/// Converting would give the files back unchanged.
pub fn isNoOp(config: Config, queue: ?Profile, renamed: bool) bool {
    const q = queue orelse return false;
    if (renamed or config.format != q.format) return false;
    if (config.sample_rate != q.sample_rate or config.channels != q.channels) return false;
    return config_zig.isLossyQueued(config.format) or config.bit_depth == q.bit_depth;
}
