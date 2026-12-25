//! Checks around a conversion: each gives a message, or null when it passes.
const std = @import("std");
const fs = @import("../../fs/root.zig");
const human = @import("../../text/human.zig");
const names = @import("../../text/names.zig");
const encode = @import("../../media/encode.zig");
const probe = @import("../../media/probe.zig");
const MediaInfo = probe.MediaInfo;
const Config = @import("config.zig").Config;
const tracks = @import("tracks.zig");
const args = @import("args.zig");

pub fn source(path: []const u8, info: MediaInfo, keep: []const bool, config: Config) ?[]const u8 {
    if (info.tracks.len == 0) return "This is not a video, or it is damaged";
    if (info.video() == null) return "There is no video in this file";
    var has_video = false;
    for (info.tracks, keep) |t, kept| {
        if (t.kind != .video or !kept) continue;
        has_video = true;
        if (tracks.action(t, config) == .copy) continue;
        if (t.alpha) return "See-through video would lose its transparency";
        if (t.dolby_only) return "This kind of Dolby Vision would get wrong colors";
        if (t.hdr and !config.container.holdsAv1()) return "HDR video would get wrong colors: choose MKV, MP4 or WebM";
    }
    if (!has_video) return "Keep at least one video track";
    return if (nothingToDo(path, keep, config)) "Nothing to change: choose another file type or other tracks" else null;
}

pub fn nothingToDo(path: []const u8, keep: []const bool, config: Config) bool {
    return config.keepsVideo() and config.audio == .copy and std.mem.allEqual(bool, keep, true) and
        std.ascii.eqlIgnoreCase(names.extensionNoDot(names.fileName(path)), @tagName(config.container));
}

pub fn space(a: std.mem.Allocator, dir: []const u8, bytes: u64) error{OutOfMemory}!?[]const u8 {
    const free = fs.disk.usableSpace(dir) catch return null;
    if (free >= bytes) return null;
    return try std.fmt.allocPrint(a, "Not enough free disk space: {f} needed, {f} free", .{ human.Bytes{ .n = bytes }, human.Bytes{ .n = free } });
}

/// ffmpeg calls a short output, or one without a track, a success.
pub fn output(a: std.mem.Allocator, job: args.Job, source_seconds: ?u64, out: MediaInfo) error{OutOfMemory}!?[]const u8 {
    // Browser recordings do not tell.
    if (source_seconds) |want| if (try encode.tooShort(a, @floatFromInt(out.duration_seconds orelse 0), @floatFromInt(want))) |why| return why;
    var written: usize = 0;
    for (job.tracks, 0..) |t, i| {
        if (!job.has(i)) continue;
        // MP4 adds data tracks, like chapters.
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
    const remux: Config = .{ .quality = .keep, .container = .mp4 };
    const Case = struct { Track, bool, Config, bool };
    const cases = [_]Case{
        .{ video, true, .{}, true },
        .{ video, false, .{}, false },
        .{ .{ .kind = .video, .codec = "wmv2" }, true, remux, true },
        .{ .{ .kind = .cover }, true, .{}, false },
        .{ .{ .kind = .video, .alpha = true }, true, .{}, false },
        .{ .{ .kind = .video, .codec = "hevc", .dolby_only = true }, true, .{}, false },
        .{ .{ .kind = .video, .codec = "hevc", .dolby_only = true }, true, remux, true },
        .{ .{ .kind = .video, .codec = "av1", .hdr = true }, true, .{}, true },
        .{ .{ .kind = .video, .codec = "av1", .hdr = true }, true, .{ .container = .mov }, false },
        .{ .{ .kind = .video, .codec = "hevc", .hdr = true }, true, .{ .container = .mov }, true },
        .{ video, true, .{ .quality = .keep }, false },
        .{ video, true, .{ .quality = .keep, .audio = .compress }, true },
    };
    for (cases) |c| try testing.expectEqual(c[3], source("a.MKV", .{ .tracks = &.{c[0]} }, &.{c[1]}, c[2]) == null);
    try testing.expectEqualStrings("This is not a video, or it is damaged", source("a.mkv", .{}, &.{}, .{}).?);
}

test "a short output or a lost track is found" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const video: Track = .{ .kind = .video };
    const audio: Track = .{ .kind = .audio, .codec = "aac" };
    const job: args.Job = .{ .source = "", .target = "", .config = .{ .container = .mp4 }, .tracks = &.{ video, audio, .{ .kind = .data } }, .keep = &.{ true, true, true } };
    try testing.expectEqual(null, try output(a, job, 5, .{ .duration_seconds = 5, .tracks = &.{ video, .{ .kind = .data }, audio } }));
    try testing.expectEqual(null, try output(a, job, null, .{ .duration_seconds = 7, .tracks = &.{ video, audio } }));
    try testing.expectEqual(null, try output(a, job, 7200, .{ .duration_seconds = 7190, .tracks = &.{ video, audio } }));
    try testing.expectEqualStrings("Only 2 of 5 seconds could be converted: the file may be damaged", (try output(a, job, 5, .{ .duration_seconds = 2, .tracks = &.{ video, audio } })).?);
    try testing.expectEqualStrings("A track is missing in the result: Audio, AAC", (try output(a, job, 5, .{ .duration_seconds = 5, .tracks = &.{video} })).?);
}
