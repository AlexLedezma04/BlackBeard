//! Analysis of added files and the conversion batch. Both run on worker threads;
//! cancelling kills the running helper.
const std = @import("std");
const names = @import("../../text/names.zig");
const proc = @import("../../proc/run.zig");
const batch = @import("../../jobs/batch.zig");
const parallel = @import("../../jobs/parallel.zig");
const fs = @import("../../fs/root.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const probe = @import("../../media/probe.zig");
const MediaInfo = probe.MediaInfo;
const Progress = @import("../../media/progress.zig").Progress;
const isErrorLine = @import("../../media/progress.zig").isErrorLine;
const Config = @import("config.zig").Config;
const validate = @import("validate.zig");
const args_zig = @import("args.zig");
const naming = @import("naming.zig");

pub const Error = error{ OutOfMemory, Canceled };

/// Called from several threads at once. `result` is valid only during the call.
pub const AnalysisSink = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, index: usize, result: probe.Result) void,
};

/// Results come in the order they finish.
pub fn analyzeAll(gpa: std.mem.Allocator, io: std.Io, ffprobe: []const u8, paths: []const []const u8, sink: AnalysisSink) error{Canceled}!void {
    const analysis: Analysis = .{ .gpa = gpa, .io = io, .ffprobe = ffprobe, .paths = paths, .sink = sink };
    try parallel.forEach(io, paths.len, &analysis, Analysis.one);
}

const Analysis = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ffprobe: []const u8,
    paths: []const []const u8,
    sink: AnalysisSink,

    fn one(s: *const Analysis, i: usize) error{Canceled}!void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const result = probe.analyze(arena.allocator(), s.io, s.ffprobe, s.paths[i]) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => probe.Result{ .failed = "Out of memory" },
        };
        s.sink.send(s.sink.ctx, i, result);
    }
};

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
        if (try validate.outputDirectory(arena.allocator(), io, out_dir)) |why| return try gpa.dupe(u8, why);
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
        if (b.items[i].done) return;
        var arena: std.heap.ArenaAllocator = .init(b.gpa);
        defer arena.deinit();
        var c: Converter = .{ .a = arena.allocator(), .io = b.io, .sink = b.sink, .index = i };
        const failure = c.one(b.tools, b.out_dir, b.config, b.items[i]) catch |err| switch (err) {
            error.Canceled => {
                c.deleteTarget();
                return error.Canceled;
            },
            error.OutOfMemory => "Out of memory",
        };
        if (failure) |why| {
            c.deleteTarget();
            b.sink.status(i, .failed, why);
        } else {
            b.sink.status(i, .completed, "");
        }
    }
};

const Converter = struct {
    a: std.mem.Allocator,
    io: std.Io,
    sink: Sink,
    index: usize,
    target: ?[]const u8 = null,
    progress: Progress = .{},
    percent: u8 = 0,
    errors: std.ArrayList(u8) = .empty,

    /// Null when it worked, else why not.
    fn one(c: *Converter, tools: Tools, out_dir: []const u8, config: Config, item: Item) Error!?[]const u8 {
        const renamed = item.output_name.len > 0 and !std.mem.eql(u8, names.baseName(item.output_name), names.baseName(names.fileName(item.source)));
        var task: validate.Task = .{ .path = item.source, .format = item.format, .info = item.info, .config = config, .renamed = renamed };
        if (try validate.task(c.a, c.io, task)) |why| return why;
        c.sink.status(c.index, .processing, "");
        const info = item.info orelse switch (try probe.analyze(c.a, c.io, tools.ffprobe, item.source)) {
            // Again, now that the codec is known.
            .info => |i| blk: {
                task.info = i;
                if (try validate.task(c.a, c.io, task)) |why| return why;
                break :blk i;
            },
            .failed => |why| return why,
        };
        const name = try naming.outputFileName(c.a, item.output_name, names.fileName(item.source), config.format);
        const target = try fs.reserve(c.a, c.io, out_dir, name);
        c.target = target;
        const argv = switch (try args_zig.build(c.a, tools.ffmpeg, item.source, target, config, info)) {
            .argv => |argv| argv,
            .invalid => |why| return why,
        };
        const term = proc.run(c.a, c.io, .{ .argv = argv }, .{ .ctx = c, .line = line }) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return try proc.failureMessage(c.a, tools.ffmpeg, err),
        };
        const code = proc.exitCode(term);
        if (code == 0) return null;
        return try std.fmt.allocPrint(c.a, "FFmpeg conversion failed with exit code: {d}{s}{s}", .{ code, if (c.errors.items.len > 0) "\nErrors:\n" else "", c.errors.items });
    }

    fn deleteTarget(c: *const Converter) void {
        if (c.target) |path| fs.discard(c.io, path);
    }

    fn line(ctx: *anyopaque, _: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
        const c: *Converter = @ptrCast(@alignCast(ctx));
        if (c.progress.line(text)) |done| {
            const percent: u8 = @intFromFloat(done * 100);
            if (percent != c.percent) {
                c.percent = percent;
                c.sink.send(c.sink.ctx, .{ .progress = .{ .index = c.index, .percent = percent } });
            }
        }
        if (isErrorLine(text)) {
            try c.errors.appendSlice(c.a, text);
            try c.errors.append(c.a, '\n');
        }
    }
};
