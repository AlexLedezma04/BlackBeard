//! What a media file holds, from ffprobe's JSON.
const std = @import("std");
const proc = @import("../proc/run.zig");
const fs = @import("../fs/root.zig");

pub const MediaInfo = struct {
    /// The video codec when there is a video stream.
    codec: ?[]const u8 = null,
    duration_seconds: ?u64 = null,
    /// Bits per second, in whole kb/s.
    bitrate: ?u32 = null,
    channels: ?u32 = null,
    sample_rate: ?u32 = null,
    /// None for DSD.
    bit_depth: ?u32 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    frame_rate: ?f64 = null,
    /// Set only when there is a video stream.
    audio_codec: ?[]const u8 = null,
};

pub fn argv(ffprobe: []const u8, path: []const u8) [8][]const u8 {
    return .{ ffprobe, "-v", "error", "-print_format", "json", "-show_streams", "-show_format", path };
}

const Json = struct {
    streams: []const Stream = &.{},
    format: Format = .{},

    const Stream = struct {
        codec_type: []const u8 = "",
        codec_name: ?[]const u8 = null,
        sample_rate: ?[]const u8 = null,
        channels: u32 = 0,
        sample_fmt: []const u8 = "",
        bits_per_raw_sample: ?[]const u8 = null,
        width: u32 = 0,
        height: u32 = 0,
        avg_frame_rate: []const u8 = "0/0",
        disposition: struct { attached_pic: u8 = 0 } = .{},
    };

    const Format = struct {
        duration: ?[]const u8 = null,
        bit_rate: ?[]const u8 = null,
    };
};

/// Anything but ffprobe's JSON gives an empty MediaInfo. Strings are in `arena`.
pub fn parse(arena: std.mem.Allocator, json: []const u8) error{OutOfMemory}!MediaInfo {
    const doc = std.json.parseFromSliceLeaky(Json, arena, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    var info: MediaInfo = .{
        .duration_seconds = if (doc.format.duration) |d| durationSeconds(d) else null,
        .bitrate = if (doc.format.bit_rate) |b| bitrate(b) else null,
    };
    for (doc.streams) |s| if (std.mem.eql(u8, s.codec_type, "video") and s.disposition.attached_pic == 0) {
        info.codec = s.codec_name;
        info.width = positive(s.width);
        info.height = positive(s.height);
        info.frame_rate = frameRate(s.avg_frame_rate);
        break;
    };
    for (doc.streams) |s| if (std.mem.eql(u8, s.codec_type, "audio")) {
        if (info.codec == null) info.codec = s.codec_name else info.audio_codec = s.codec_name;
        info.sample_rate = positive(if (s.sample_rate) |r| std.fmt.parseInt(u32, r, 10) catch 0 else 0);
        info.channels = positive(s.channels);
        if (!std.mem.startsWith(u8, info.codec orelse "", "dsd_")) info.bit_depth = bitDepth(s);
        break;
    };
    return info;
}

pub const Result = union(enum) { info: MediaInfo, failed: []const u8 };

pub fn analyze(arena: std.mem.Allocator, io: std.Io, ffprobe: []const u8, path: []const u8) error{ OutOfMemory, Canceled }!Result {
    if (fs.stat(io, path) == null) return .{ .failed = try std.fmt.allocPrint(arena, "File does not exist: {s}", .{path}) };
    const args = argv(ffprobe, path);
    var out: Stdout = .{ .arena = arena };
    // A file ffprobe cannot read gives no JSON, so the exit code does not matter.
    _ = proc.run(arena, io, .{ .argv = &args }, .{ .ctx = &out, .line = Stdout.line }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => return .{ .failed = try proc.failureMessage(arena, ffprobe, err) },
    };
    return .{ .info = try parse(arena, out.text.items) };
}

const Stdout = struct {
    arena: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,

    fn line(ctx: *anyopaque, stream: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
        const self: *Stdout = @ptrCast(@alignCast(ctx));
        if (stream != .stdout) return;
        try self.text.appendSlice(self.arena, text);
        try self.text.append(self.arena, '\n');
    }
};

fn positive(n: u32) ?u32 {
    return if (n > 0) n else null;
}

/// Rounded to 1/100 s first, so 3.995 s is 4.
fn durationSeconds(text: []const u8) ?u64 {
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse text.len;
    const whole = std.fmt.parseInt(u64, text[0..dot], 10) catch return null;
    var micros: u64 = 0;
    const frac = if (dot < text.len) text[dot + 1 ..] else "";
    for (0..6) |i| {
        const c = if (i < frac.len) frac[i] else '0';
        if (!std.ascii.isDigit(c)) return null;
        micros = micros * 10 + (c - '0');
    }
    return whole + (micros + 5_000) / 1_000_000;
}

fn bitrate(text: []const u8) ?u32 {
    const bps = std.fmt.parseInt(u64, text, 10) catch return null;
    return std.math.cast(u32, bps / 1000 * 1000);
}

fn frameRate(text: []const u8) ?f64 {
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return null;
    const num = std.fmt.parseInt(u32, text[0..slash], 10) catch return null;
    const den = std.fmt.parseInt(u32, text[slash + 1 ..], 10) catch return null;
    if (num == 0 or den == 0) return null;
    return @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
}

/// The decoder's bit count when it differs from the sample format's, else the
/// format's own. None for "u8", "flt" and the like.
fn bitDepth(s: Json.Stream) ?u32 {
    const raw = if (s.bits_per_raw_sample) |r| std.fmt.parseInt(u32, r, 10) catch 0 else 0;
    if (raw > 0 and raw != formatBits(s.sample_fmt)) return raw;
    return sDigits(s.codec_name orelse "") orelse sDigits(s.sample_fmt);
}

fn formatBits(fmt: []const u8) u32 {
    const names = [_]struct { []const u8, u32 }{ .{ "u8", 8 }, .{ "s16", 16 }, .{ "s32", 32 }, .{ "flt", 32 }, .{ "dbl", 64 }, .{ "s64", 64 } };
    const base = std.mem.trimEnd(u8, fmt, "p");
    for (names) |n| if (std.mem.eql(u8, base, n[0])) return n[1];
    return 0;
}

fn sDigits(text: []const u8) ?u32 {
    for (text, 0..) |c, i| {
        if (c != 's' or i + 1 >= text.len or !std.ascii.isDigit(text[i + 1])) continue;
        var end = i + 1;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        return std.fmt.parseInt(u32, text[i + 1 .. end], 10) catch null;
    }
    return null;
}

const testing = std.testing;

fn parseTest(json: []const u8) !MediaInfo {
    const S = struct {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    };
    return parse(S.arena.allocator(), json);
}

test "a FLAC with cover art: the picture is not the video stream" {
    const info = try parseTest(
        \\{"streams":[
        \\ {"index":0,"codec_name":"flac","codec_type":"audio","sample_fmt":"s32","sample_rate":"96000","channels":2,
        \\  "bits_per_raw_sample":"24","disposition":{"attached_pic":0}},
        \\ {"index":1,"codec_name":"mjpeg","codec_type":"video","width":263,"height":263,"avg_frame_rate":"0/0",
        \\  "bits_per_raw_sample":"8","disposition":{"attached_pic":1}}],
        \\ "format":{"duration":"1.000000","bit_rate":"883320"}}
    );
    try testing.expectEqualStrings("flac", info.codec.?);
    try testing.expectEqual(null, info.audio_codec);
    try testing.expectEqual(null, info.width);
    try testing.expectEqual(@as(?u32, 96000), info.sample_rate);
    try testing.expectEqual(@as(?u32, 24), info.bit_depth);
    try testing.expectEqual(@as(?u32, 2), info.channels);
    try testing.expectEqual(@as(?u64, 1), info.duration_seconds);
    try testing.expectEqual(@as(?u32, 883000), info.bitrate);
}

test "no JSON, or no streams, is an empty MediaInfo" {
    try testing.expectEqual(MediaInfo{}, try parseTest(""));
    try testing.expectEqual(MediaInfo{}, try parseTest("Invalid data found when processing input"));
    try testing.expectEqual(MediaInfo{}, try parseTest("{\n\n}"));
}
