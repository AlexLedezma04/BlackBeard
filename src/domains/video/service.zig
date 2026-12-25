//! Converts videos one at a time, as the encoder uses all cores, and estimates
//! sizes from short samples. Runs on a worker thread.
const std = @import("std");
const batch = @import("../../jobs/batch.zig");
const fs = @import("../../fs/root.zig");
const names = @import("../../text/names.zig");
const naming = @import("../../text/naming.zig");
const probe = @import("../../media/probe.zig");
const encode = @import("../../media/encode.zig");
const Encode = encode.Encode;
pub const Config = @import("config.zig").Config;
const args = @import("args.zig");
const check = @import("check.zig");
const tracks = @import("tracks.zig");

pub const Error = encode.Error;
pub const Tools = @import("../../tools/locate.zig").Ffmpeg;

pub const Item = struct {
    source: []const u8,
    info: probe.MediaInfo,
    keep: []const bool,
    done: bool = false,
};

/// Returns why the batch could not start, in `gpa`.
pub fn convert(gpa: std.mem.Allocator, io: std.Io, tools: Tools, out_dir: []const u8, config: Config, items: []const Item, sink: batch.Sink) Error!?[]u8 {
    if (try fs.check.outputDirectory(gpa, io, out_dir)) |why| return why;
    const conversion: Conversion = .{ .tools = tools, .out_dir = out_dir, .config = config, .items = items };
    for (items, 0..) |item, i| if (!item.done) try Encode.item(gpa, io, sink, i, &conversion, Conversion.run);
    return null;
}

const Conversion = struct {
    tools: Tools,
    out_dir: []const u8,
    config: Config,
    items: []const Item,

    fn run(c: *const Conversion, e: *Encode) Error!?[]const u8 {
        const item = c.items[e.index];
        if (try fs.check.sourceFile(e.a, e.io, item.source)) |why| return why;
        if (check.source(item.source, item.info, item.keep, c.config)) |why| return why;
        const bytes = fs.size(e.io, item.source);
        if (try check.space(e.a, c.out_dir, bytes)) |why| return why;
        e.sink.status(e.index, .processing, "");

        var job: args.Job = .{
            .source = item.source,
            .target = try e.reserve(c.out_dir, try naming.outputFileName(e.a, "", names.fileName(item.source), @tagName(c.config.container))),
            .config = c.config,
            .tracks = item.info.tracks,
            .keep = item.keep,
            .max_bytes = if (!c.config.keepsVideo() and tracks.canCopyVideo(item.info.tracks, item.keep, c.config)) bytes else null,
        };
        if (try e.run(try args.build(e.a, c.tools.ffmpeg, job))) |why| return why;
        if (job.max_bytes != null and fs.size(e.io, job.target) >= bytes) {
            job.config.quality = .keep;
            job.max_bytes = null;
            if (check.nothingToDo(item.source, item.keep, job.config)) return "Not smaller, original kept";
            if (try e.run(try args.build(e.a, c.tools.ffmpeg, job))) |why| return why;
        }
        return switch (try probe.analyze(e.a, e.io, c.tools.ffprobe, job.target)) {
            .info => |out| check.output(e.a, job, item.info.duration_seconds, out),
            .failed => |why| why,
        };
    }
};

const sample_count = 3;
const sample_seconds = 5;

/// In bytes, or null when it cannot be told.
pub fn estimate(gpa: std.mem.Allocator, io: std.Io, ffmpeg: []const u8, temp_dir: []const u8, config: Config, item: Item) Error!?u64 {
    if (check.source(item.source, item.info, item.keep, config) != null) return null;
    const length = item.info.duration_seconds orelse return null;
    if (length == 0) return null;
    const whole = length <= sample_count * sample_seconds;
    const count: u64 = if (whole) 1 else sample_count;
    const seconds = if (whole) length else sample_seconds;
    var bytes: u64 = 0;
    for (0..count) |i| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var e: Encode = .{ .a = arena.allocator(), .io = io, .sink = .ignore, .index = 0 };
        defer e.deleteTarget();
        const job: args.Job = .{
            .source = item.source,
            .target = try e.reserve(temp_dir, try std.fmt.allocPrint(e.a, "blackbeard-sample.{t}", .{config.container})),
            .config = config,
            .tracks = item.info.tracks,
            .keep = item.keep,
            // In the middle of each part.
            .sample = .{ .start = (length - seconds) * (2 * i + 1) / (2 * count), .seconds = seconds },
        };
        if (try e.run(try args.build(e.a, ffmpeg, job)) != null) return null;
        bytes += fs.size(io, job.target);
    }
    const size = bytes * length / (count * seconds);
    // A bigger one would be copied instead.
    return if (tracks.canCopyVideo(item.info.tracks, item.keep, config)) @min(size, fs.size(io, item.source)) else size;
}
