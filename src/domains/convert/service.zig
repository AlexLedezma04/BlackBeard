//! The conversion batch. Runs on worker threads; cancelling kills the running
//! ffmpeg.
const std = @import("std");
const names = @import("../../text/names.zig");
const fs = @import("../../fs/root.zig");
const batch = @import("../../jobs/batch.zig");
const parallel = @import("../../jobs/parallel.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const probe = @import("../../media/probe.zig");
const MediaInfo = probe.MediaInfo;
const encode = @import("../../media/encode.zig");
const Encode = encode.Encode;
const Config = @import("config.zig").Config;
const validate = @import("validate.zig");
const args_zig = @import("args.zig");
const naming = @import("../../text/naming.zig");

pub const Error = encode.Error;

pub const Status = batch.Status;
pub const Event = batch.Event;
pub const Sink = batch.Sink;

pub const Item = struct {
    source: []const u8,
    format: AudioFormat,
    /// Null when it was not analyzed yet.
    info: ?MediaInfo,
    output_name: []const u8,
    /// Its output is already there, so it is left alone.
    done: bool = false,
};

pub const Tools = @import("../../tools/locate.zig").Ffmpeg;

/// A few files at a time; a failure does not stop the rest. Returns why the batch
/// could not start, in `gpa`. Failing or cancelling deletes the half-written output.
pub fn convert(gpa: std.mem.Allocator, io: std.Io, tools: Tools, out_dir: []const u8, config: Config, items: []const Item, sink: Sink) Error!?[]u8 {
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (try fs.check.outputDirectory(arena.allocator(), io, out_dir)) |why| return try gpa.dupe(u8, why);
    }
    const converter: Conversion = .{ .gpa = gpa, .io = io, .tools = tools, .out_dir = out_dir, .config = config, .items = items, .sink = sink };
    try parallel.forEach(io, items.len, &converter, Conversion.one);
    return null;
}

const Conversion = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    tools: Tools,
    out_dir: []const u8,
    config: Config,
    items: []const Item,
    sink: Sink,

    fn one(b: *const Conversion, i: usize) error{Canceled}!void {
        if (!b.items[i].done) try Encode.item(b.gpa, b.io, b.sink, i, b, run);
    }

    fn run(b: *const Conversion, e: *Encode) Error!?[]const u8 {
        const item = b.items[e.index];
        const renamed = item.output_name.len > 0 and !std.mem.eql(u8, names.baseName(item.output_name), names.baseName(names.fileName(item.source)));
        var task: validate.Task = .{ .path = item.source, .format = item.format, .info = item.info, .config = b.config, .renamed = renamed };
        if (try validate.task(e.a, e.io, task)) |why| return why;
        e.sink.status(e.index, .processing, "");
        const info = item.info orelse switch (try probe.analyze(e.a, e.io, b.tools.ffprobe, item.source)) {
            // Again, now that the codec is known.
            .info => |i| blk: {
                task.info = i;
                if (try validate.task(e.a, e.io, task)) |why| return why;
                break :blk i;
            },
            .failed => |why| return why,
        };
        const target = try e.reserve(b.out_dir, try naming.outputFileName(e.a, item.output_name, names.fileName(item.source), b.config.format.extension()));
        return switch (try args_zig.build(e.a, b.tools.ffmpeg, item.source, target, b.config, info)) {
            .argv => |argv| e.run(argv),
            .invalid => |why| why,
        };
    }
};
