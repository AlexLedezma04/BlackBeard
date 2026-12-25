//! Checks before a split: each gives a message, or null when it passes.
const std = @import("std");
const names = @import("../../text/names.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const MediaInfo = @import("../../media/probe.zig").MediaInfo;
const Track = @import("parser.zig").Track;
const resolver = @import("resolver.zig");

pub fn sheet(gpa: std.mem.Allocator, text: []const u8, tracks: []const Track) error{OutOfMemory}!?[]const u8 {
    if (tracks.len == 0) return "it has no tracks, so it is damaged or not a CUE file";
    const files = try resolver.declaredFiles(gpa, text);
    defer gpa.free(files);
    for (files) |file| if (!std.ascii.eqlIgnoreCase(file, files[0])) return "its tracks are in more than one audio file";
    return null;
}

pub fn track(a: std.mem.Allocator, source: []const u8, info: MediaInfo, t: Track) error{OutOfMemory}!?[]const u8 {
    if (info.noAudio()) |why| return why;
    const ext = names.extensionNoDot(names.fileName(source));
    if (AudioFormat.fromExtension(ext) == null) return try std.fmt.allocPrint(a, "Cannot split .{s} files", .{ext});
    if (t.end) |end| if (end <= t.start) return "It has no length in the CUE file";
    const length: f64 = @floatFromInt(info.duration_seconds orelse return null);
    // The length is in whole seconds.
    if (@max(t.start, t.end orelse 0) <= length + 1) return null;
    return "The audio ends before this track does: it is cut off, or the CUE file is for another one";
}

const testing = std.testing;

test "sheets and tracks that cannot be cut" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first: Track = .{ .number = 1, .title = "", .artist = "", .start = 0, .end = 60 };
    var last = first;
    last.start = 60;
    last.end = null;

    try testing.expectEqual(null, try sheet(a, "FILE \"a.wav\" WAVE\nFILE \"A.wav\" WAVE", &.{first}));
    try testing.expect(try sheet(a, "FILE \"a.wav\" WAVE\nFILE \"b.wav\" WAVE", &.{first}) != null);
    try testing.expect(try sheet(a, "hello", &.{}) != null);

    var info: MediaInfo = .{ .sample_rate = 44100, .channels = 2, .duration_seconds = 90 };
    for ([_]Track{ first, last }) |t| {
        try testing.expectEqual(null, try track(a, "a.flac", info, t));
        try testing.expect(try track(a, "a.flac", .{}, t) != null);
        try testing.expect(try track(a, "a.txt", info, t) != null);
    }
    info.duration_seconds = 30;
    for ([_]Track{ first, last }) |t| try testing.expect(try track(a, "a.flac", info, t) != null);
    info.duration_seconds = null;
    try testing.expectEqual(null, try track(a, "a.mp3", info, last));
    last.end = 60;
    try testing.expect(try track(a, "a.mp3", info, last) != null);
}
