//! What must hold before and after a conversion. Each check gives a message, or
//! null when it passes.
const std = @import("std");
const fs = @import("../../fs/root.zig");
const human = @import("../../text/human.zig");
const probe = @import("../../media/probe.zig");
const MediaInfo = probe.MediaInfo;
const Config = @import("config.zig").Config;
const tracks = @import("tracks.zig");
const args = @import("args.zig");

/// Why this file cannot be converted.
pub fn source(info: MediaInfo, keep: []const bool, config: Config) ?[]const u8 {
    if (info.video() == null) return "There is no video in this file";
    if (info.duration_seconds == null) return "This file does not say how long it is, so the result could not be checked";
    var has_video = false;
    for (info.tracks, keep) |t, kept| {
        if (t.kind != .video or !kept) continue;
        has_video = true;
        if (tracks.action(t, config) == .leave_out) return "MP4 cannot hold this video as it is: choose MKV, or another quality";
        if (config.quality == .keep) continue;
        if (t.alpha) return "See-through video would lose its transparency";
        if (t.dolby_only) return "This kind of Dolby Vision would get wrong colors";
    }
    return if (has_video) null else "Keep at least one video track";
}

/// The output is never bigger than the source, so that much is enough.
pub fn space(a: std.mem.Allocator, dir: []const u8, bytes: u64) error{OutOfMemory}!?[]const u8 {
    const free = fs.disk.usableSpace(dir) catch return null;
    if (free >= bytes) return null;
    return try std.fmt.allocPrint(a, "Not enough free disk space: {f} needed, {f} free", .{ human.Bytes{ .n = bytes }, human.Bytes{ .n = free } });
}

/// Why `output` is not all that `job` asked for. A cut-off source gives a short
/// output, and ffmpeg calls that a success.
pub fn output(a: std.mem.Allocator, job: args.Job, source_seconds: u64, out: MediaInfo) error{OutOfMemory}!?[]const u8 {
    const seconds = out.duration_seconds orelse 0;
    if (seconds + 1 + source_seconds / 100 < source_seconds)
        return try std.fmt.allocPrint(a, "Only {d} of {d} seconds could be converted: the file may be damaged", .{ seconds, source_seconds });
    var written: usize = 0;
    for (job.tracks, 0..) |t, i| {
        if (!job.has(i)) continue;
        // MP4 has data tracks of its own, like chapters.
        while (written < out.tracks.len and out.tracks[written].kind == .data) written += 1;
        if (written == out.tracks.len or out.tracks[written].kind != t.kind)
            return try std.fmt.allocPrint(a, "A track is missing in the result: {s}", .{try tracks.describe(a, t)});
        written += 1;
    }
    return null;
}

const testing = std.testing;
const Track = probe.Track;

test "files that cannot be converted" {
    const video: Track = .{ .kind = .video };
    const Case = struct { Track, bool, Config, ?u64, bool };
    const cases = [_]Case{
        .{ video, true, .{}, 10, true },
        .{ video, false, .{}, 10, false },
        .{ video, true, .{}, null, false },
        .{ .{ .kind = .video, .codec = "wmv2" }, true, .{ .quality = .keep, .container = .mp4 }, 10, false },
        .{ .{ .kind = .cover }, true, .{}, 10, false },
        .{ .{ .kind = .video, .alpha = true }, true, .{}, 10, false },
        .{ .{ .kind = .video, .dolby_only = true }, true, .{}, 10, false },
        .{ .{ .kind = .video, .dolby_only = true }, true, .{ .quality = .keep }, 10, true },
    };
    for (cases) |c| try testing.expectEqual(c[4], source(.{ .duration_seconds = c[3], .tracks = &.{c[0]} }, &.{c[1]}, c[2]) == null);
}

test "a short output or a lost track is found" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const video: Track = .{ .kind = .video };
    const audio: Track = .{ .kind = .audio, .codec = "aac" };
    const job: args.Job = .{ .source = "", .target = "", .config = .{ .container = .mp4 }, .tracks = &.{ video, audio, .{ .kind = .data } }, .keep = &.{ true, true, true } };
    try testing.expectEqual(null, try output(a, job, 5, .{ .duration_seconds = 5, .tracks = &.{ video, .{ .kind = .data }, audio } }));
    try testing.expectEqual(null, try output(a, job, 7200, .{ .duration_seconds = 7190, .tracks = &.{ video, audio } }));
    try testing.expectEqualStrings("Only 2 of 5 seconds could be converted: the file may be damaged", (try output(a, job, 5, .{ .duration_seconds = 2, .tracks = &.{ video, audio } })).?);
    try testing.expectEqualStrings("A track is missing in the result: Audio, AAC", (try output(a, job, 5, .{ .duration_seconds = 5, .tracks = &.{video} })).?);
}
