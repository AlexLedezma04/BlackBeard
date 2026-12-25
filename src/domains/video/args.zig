//! The ffmpeg arguments of one video.
const std = @import("std");
const Track = @import("../../media/probe.zig").Track;
const Config = @import("config.zig").Config;
const tracks = @import("tracks.zig");

pub const Job = struct {
    source: []const u8,
    target: []const u8,
    config: Config,
    tracks: []const Track,
    /// One for each track.
    keep: []const bool,
    max_bytes: ?u64 = null,
    /// Only a short piece, for the estimate.
    sample: ?struct { start: u64, seconds: u64 } = null,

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
    // Raw streams do not say when each picture is shown. In an AVI the guess is wrong.
    const untimed = for (job.tracks) |t| {
        if (t.untimed) break true;
    } else false;
    if (!untimed) try b.add(&.{ "-fflags", "+genpts" });
    try b.add(&.{ "-i", job.source });
    var n: usize = 0;
    for (job.tracks, 0..) |t, i| {
        if (!job.has(i)) continue;
        try b.print("-map 0:{d}", .{t.index});
        switch (tracks.action(t, job.config)) {
            .copy => {
                try b.print("-c:{d} copy", .{n});
                // Apple's players need this name.
                if (job.config.container != .mkv and std.mem.eql(u8, t.codec, "hevc")) try b.print("-tag:{d} hvc1", .{n});
            },
            .convert => |encoder| try b.encode(n, t, encoder, job.config),
            .leave_out => unreachable,
        }
        n += 1;
    }
    // Else ffmpeg turns subtitles on by itself.
    try b.add(&.{ "-disposition:v:0", "default" });
    if (defaultLost(job)) try b.add(&.{ "-disposition:a:0", "+default" });
    if (job.max_bytes) |bytes| try b.print("-fs {d}", .{bytes});
    try b.add(&.{ "-progress", "pipe:1", "-loglevel", "info", "-nostats", job.target });
    return b.list.items;
}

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

/// Faster ones need half as much space again for the same picture.
const preset = 6;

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

    fn encode(b: *Builder, n: usize, t: Track, encoder: tracks.Encoder, config: Config) !void {
        try b.print("-c:{d} {t}", .{ n, encoder });
        if (t.interlaced) try b.print("-filter:{d} bwdif=send_frame", .{n});
        const small = config.quality == .small;
        switch (encoder) {
            .libsvtav1 => {
                // 10 bits avoid banding, and variance boost keeps detail in dark places.
                // Dolby Vision becomes HDR10.
                try b.print("-preset:{0d} {1d} -crf:{0d} {2d} -pix_fmt:{0d} yuv420p10le -svtav1-params:{0d} tune=0:ac-bias=1:enable-variance-boost=1 -dolbyvision:{0d} 0", .{ n, preset, @as(u8, if (small) 42 else 30) });
                // Not always, as it repeats frames when their times are uneven.
                if (t.over_240_fps) try b.print("-fpsmax:{d} 240", .{n});
            },
            .mpeg4 => {
                try b.print("-q:{0d} {1d} -pix_fmt:{0d} yuv420p", .{ n, @as(u8, if (small) 5 else 3) });
                // Old players need this name.
                if (config.container == .avi) try b.print("-tag:{d} XVID", .{n});
            },
            .aac => try b.print("-b:{d} {d}k", .{ n, 96 * @max(t.channels, 1) }),
            .libmp3lame => try b.print("-b:{d} 192k", .{n}),
            // Opus refuses the 5.1 of DVDs and Blu-rays.
            .libopus => try b.print("-b:{0d} {1d}k -filter:{0d} aformat=channel_layouts=7.1|5.1|stereo|mono", .{ n, 64 * @max(t.channels, 1) }),
            .flac, .subrip, .mov_text, .webvtt => {},
        }
    }
};
