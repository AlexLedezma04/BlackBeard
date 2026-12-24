//! The ffmpeg arguments of one video.
const std = @import("std");
const Track = @import("../../media/probe.zig").Track;
const config_zig = @import("config.zig");
const Config = config_zig.Config;
const tracks = @import("tracks.zig");

pub const Job = struct {
    source: []const u8,
    target: []const u8,
    config: Config,
    tracks: []const Track,
    /// One for each track.
    keep: []const bool,
    /// Stop when the output gets this big.
    max_bytes: ?u64 = null,
    /// Only a short piece, to see how small the whole will be.
    sample: ?struct { start: u64, seconds: u64 } = null,

    /// The track is in the output.
    pub fn has(job: Job, i: usize) bool {
        const t = job.tracks[i];
        // In a sample their size would count many times.
        if (job.sample != null and (t.kind == .attachment or t.kind == .cover)) return false;
        return job.keep[i] and tracks.action(t, job.config) != .leave_out;
    }
};

pub fn build(arena: std.mem.Allocator, ffmpeg: []const u8, job: Job) error{OutOfMemory}![]const []const u8 {
    var b: Builder = .{ .arena = arena };
    try b.add(&.{ ffmpeg, "-y" });
    if (job.sample) |s| try b.print("-ss {d} -t {d}", .{ s.start, s.seconds });
    // Old AVI files do not say when each picture is shown.
    try b.add(&.{ "-fflags", "+genpts", "-i", job.source });
    var n: usize = 0;
    for (job.tracks, 0..) |t, i| {
        if (!job.has(i)) continue;
        try b.print("-map 0:{d}", .{t.index});
        switch (tracks.action(t, job.config)) {
            .copy => {
                try b.print("-c:{d} copy", .{n});
                // Apple's players need this name for it.
                if (job.config.container == .mp4 and std.mem.eql(u8, t.codec, "hevc")) try b.print("-tag:{d} hvc1", .{n});
            },
            .convert => |encoder| {
                try b.print("-c:{d} {s}", .{ n, encoder });
                if (t.kind == .video) try b.video(n, t, job.config.quality);
                if (std.mem.eql(u8, encoder, "aac")) try b.print("-b:{d} {d}k", .{ n, 80 * @max(t.channels, 1) });
            },
            .leave_out => unreachable,
        }
        n += 1;
    }
    // Without a setting of ours, ffmpeg turns subtitles on by itself.
    try b.add(&.{ "-disposition:v:0", "default" });
    if (defaultLost(job)) try b.add(&.{ "-disposition:a:0", "+default" });
    if (job.max_bytes) |bytes| try b.print("-fs {d}", .{bytes});
    try b.add(&.{ "-progress", "pipe:1", "-loglevel", "info", "-nostats", job.target });
    return b.list.items;
}

/// The audio track that plays by default is not in the output.
fn defaultLost(job: Job) bool {
    var lost = false;
    var any = false;
    for (job.tracks, 0..) |t, i| {
        if (t.kind != .audio) continue;
        any = any or job.has(i);
        if (!t.default) continue;
        if (job.has(i)) return false;
        lost = true;
    }
    return lost and any;
}

/// The fastest that the encoder does not warn may show artifacts: 3 times as
/// fast as preset 5, for files a fifth bigger.
const preset = 9;

const Builder = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList([]const u8) = .empty,

    fn add(b: *Builder, args: []const []const u8) !void {
        try b.list.appendSlice(b.arena, args);
    }

    /// Split at the spaces, so not for paths.
    fn print(b: *Builder, comptime fmt: []const u8, args: anytype) !void {
        var words = std.mem.tokenizeScalar(u8, try std.fmt.allocPrint(b.arena, fmt, args), ' ');
        while (words.next()) |word| try b.list.append(b.arena, word);
    }

    fn video(b: *Builder, n: usize, t: Track, quality: config_zig.Quality) !void {
        // Lower is better and bigger.
        const crf: u8 = switch (quality) {
            .high => 26,
            .balanced => 32,
            .small => 38,
            .keep => unreachable,
        };
        // Dolby Vision's extra data is left out: what stays plays as HDR10.
        try b.print("-preset:{d} {d} -crf:{d} {d} -dolbyvision:{d} 0", .{ n, preset, n, crf, n });
        if (t.interlaced) try b.print("-filter:{d} bwdif=send_frame", .{n});
    }
};

const testing = std.testing;

const film = [_]Track{
    .{ .index = 0, .kind = .video, .codec = "h264" },
    .{ .index = 1, .kind = .audio, .codec = "truehd", .channels = 8, .default = true },
    .{ .index = 2, .kind = .audio, .codec = "ac3", .channels = 6 },
    .{ .index = 3, .kind = .subtitle, .codec = "hdmv_pgs_subtitle" },
    .{ .index = 4, .kind = .subtitle, .codec = "subrip" },
    .{ .index = 5, .kind = .attachment, .codec = "ttf" },
    .{ .index = 6, .kind = .data },
};

fn expectArgs(want: []const u8, job: Job) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        try std.mem.concat(a, u8, &.{ "ffmpeg -y ", want, " -progress pipe:1 -loglevel info -nostats out" }),
        try std.mem.join(a, " ", try build(a, "ffmpeg", job)),
    );
}

test "a film: all tracks to MKV, to MP4, and some of them" {
    const all: [film.len]bool = @splat(true);
    const av1 = "-c:0 libsvtav1 -preset:0 9 -crf:0 32 -dolbyvision:0 0 ";
    try expectArgs("-fflags +genpts -i a b.mkv -map 0:0 " ++ av1 ++ "-map 0:1 -c:1 copy -map 0:2 -c:2 copy -map 0:3 -c:3 copy -map 0:4 -c:4 copy -map 0:5 -c:5 copy -disposition:v:0 default -fs 1000", .{ .source = "a b.mkv", .target = "out", .config = .{}, .tracks = &film, .keep = &all, .max_bytes = 1000 });
    try expectArgs("-fflags +genpts -i in -map 0:0 " ++ av1 ++ "-map 0:1 -c:1 aac -b:1 640k -map 0:2 -c:2 copy -map 0:4 -c:3 mov_text -disposition:v:0 default", .{ .source = "in", .target = "out", .config = .{ .container = .mp4 }, .tracks = &film, .keep = &all });
    // The audio that played by default is gone, so the next one does.
    try expectArgs("-fflags +genpts -i in -map 0:0 -c:0 copy -map 0:2 -c:1 copy -disposition:v:0 default -disposition:a:0 +default", .{ .source = "in", .target = "out", .config = .{ .quality = .keep }, .tracks = &film, .keep = &.{ true, false, true, false, false, false, false } });
}

test "a sample leaves out what is not part of the time; interlaced video; HEVC in MP4" {
    try expectArgs("-ss 60 -t 5 -fflags +genpts -i in -map 0:0 -c:0 libsvtav1 -preset:0 9 -crf:0 32 -dolbyvision:0 0 -filter:0 bwdif=send_frame -disposition:v:0 default", .{ .source = "in", .target = "out", .config = .{}, .tracks = &.{ .{ .kind = .video, .interlaced = true }, film[5] }, .keep = &.{ true, true }, .sample = .{ .start = 60, .seconds = 5 } });
    try expectArgs("-fflags +genpts -i in -map 0:0 -c:0 copy -tag:0 hvc1 -disposition:v:0 default", .{ .source = "in", .target = "out", .config = .{ .container = .mp4, .quality = .keep }, .tracks = &.{.{ .kind = .video, .codec = "hevc" }}, .keep = &.{true} });
}
