//! Cuts every track into its own file, a few at a time. After the first failure
//! no further track starts. Runs on a worker thread.
const std = @import("std");
const batch = @import("../../jobs/batch.zig");
const fs = @import("../../fs/root.zig");
const parallel = @import("../../jobs/parallel.zig");
const probe = @import("../../media/probe.zig");
const encode = @import("../../media/encode.zig");
const Encode = encode.Encode;
const Track = @import("parser.zig").Track;
const patterns = @import("patterns.zig");
const split_args = @import("split_args.zig");
const check = @import("check.zig");

pub const Error = encode.Error;
pub const Tools = @import("../../tools/locate.zig").Ffmpeg;
/// The CUE file says it all.
pub const Config = void;

pub const Item = struct {
    track: Track,
    output_name: []const u8,
    source: []const u8,
    /// Its file is already there, or it cannot be cut.
    done: bool = false,
};

/// Returns why the batch could not start, in `gpa`.
pub fn convert(gpa: std.mem.Allocator, io: std.Io, tools: Tools, out_dir: []const u8, _: Config, items: []const Item, sink: batch.Sink) Error!?[]u8 {
    std.Io.Dir.cwd().createDirPath(io, out_dir) catch {};
    if (try fs.check.outputDirectory(gpa, io, out_dir)) |why| return why;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const jobs = try a.alloc(Job, items.len);
    for (items, jobs, 0..) |item, *job, i| {
        const fields: patterns.Fields = .{ .number = item.track.number, .title = item.track.title, .artist = item.track.artist };
        const src_ext = try split_args.sourceExtension(a, item.source);
        job.name = try split_args.outputFileName(a, fields, item.output_name, split_args.outputExtensionFor(src_ext));
        for (jobs[0..i]) |other| if (std.ascii.eqlIgnoreCase(other.name, job.name))
            return try std.fmt.allocPrint(gpa, "Two tracks have the same output name: {s}", .{job.name});
        if (item.done) continue;
        job.source = for (items[0..i], jobs[0..i]) |other, before| {
            if (!other.done and std.mem.eql(u8, other.source, item.source)) break before.source;
        } else try probe.analyze(a, io, tools.ffprobe, item.source);
    }

    var s: Splitter = .{ .gpa = gpa, .io = io, .sink = sink, .ffmpeg = tools.ffmpeg, .out_dir = out_dir, .items = items, .jobs = jobs };
    try parallel.forEach(io, items.len, &s, Splitter.one);
    return null;
}

const Job = struct {
    name: []const u8,
    /// Not set when the item is done.
    source: probe.Result,
};

const Splitter = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    sink: batch.Sink,
    ffmpeg: []const u8,
    out_dir: []const u8,
    items: []const Item,
    jobs: []const Job,
    stop: std.atomic.Value(bool) = .init(false),

    fn one(s: *Splitter, index: usize) error{Canceled}!void {
        if (s.items[index].done or s.stop.load(.monotonic)) return;
        try Encode.item(s.gpa, s.io, s.sink, index, s, run);
    }

    fn run(s: *Splitter, e: *Encode) Error!?[]const u8 {
        const failure = try s.cut(e);
        if (failure != null) s.stop.store(true, .monotonic);
        return failure;
    }

    fn cut(s: *Splitter, e: *Encode) Error!?[]const u8 {
        const item = s.items[e.index];
        const job = s.jobs[e.index];
        const info = switch (job.source) {
            .info => |info| info,
            .failed => |why| return why,
        };
        if (try check.track(e.a, item.source, info, item.track)) |why| return why;
        e.sink.status(e.index, .processing, "");
        e.progress = .{ .start = item.track.start, .end = item.track.end };
        const target = try e.reserve(s.out_dir, job.name);
        const args = try split_args.args(e.a, item.track, item.source, target, info.audio_codec orelse info.codec orelse "");
        return try e.run(try std.mem.concat(e.a, []const u8, &.{ &.{s.ffmpeg}, args })) orelse e.cutShort();
    }
};
