//! Analysis of added files and the conversion batch. Both run on worker threads;
//! cancelling kills the running helper.
const std = @import("std");
const names = @import("../../text/names.zig");
const proc = @import("../../proc/run.zig");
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

pub fn analyzeErrorMessage(a: std.mem.Allocator, path: []const u8, why: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "Could not analyze file: {s}\n{s}", .{ names.fileName(path), why });
}

pub const analyze_error_title = "Analyze Error";

pub const Status = enum {
    pending,
    processing,
    completed,
    failed,
    cancelled,

    pub fn text(self: Status) []const u8 {
        return switch (self) {
            .pending => "Pending",
            .processing => "Processing",
            .completed => "Completed",
            .failed => "Failed",
            .cancelled => "Cancelled",
        };
    }
};

pub const Item = struct {
    source: []const u8,
    format: AudioFormat,
    /// Null when it was not analyzed yet.
    info: ?MediaInfo,
    output_name: []const u8,
};

pub const Event = union(enum) {
    progress: struct { index: usize, percent: u8 },
    /// `message` says why it failed; valid only during the call.
    status: struct { index: usize, status: Status, message: []const u8 = "" },
};

/// Called from several threads at once.
pub const Sink = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, event: Event) void,
};

pub const Tools = @import("../../tools/locate.zig").Ffmpeg;

pub const conversion_error_title = "Conversion Error";

/// A few files at a time; a failure does not stop the rest. Returns why the batch
/// could not start, in `gpa`. Failing or cancelling deletes the half-written output.
pub fn convert(gpa: std.mem.Allocator, io: std.Io, tools: Tools, out_dir: []const u8, config: Config, items: []const Item, sink: Sink) Error!?[]u8 {
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        if (try validate.outputDirectory(arena.allocator(), io, out_dir)) |why| return try gpa.dupe(u8, why);
    }
    const ended = try gpa.alloc(bool, items.len);
    defer gpa.free(ended);
    @memset(ended, false);
    const batch: Batch = .{ .gpa = gpa, .io = io, .tools = tools, .out_dir = out_dir, .config = config, .items = items, .sink = sink, .ended = ended };
    parallel.forEach(io, items.len, &batch, Batch.one) catch |err| {
        for (ended, 0..) |e, i| if (!e) sink.send(sink.ctx, .{ .status = .{ .index = i, .status = .cancelled } });
        return err;
    };
    return null;
}

const Batch = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    tools: Tools,
    out_dir: []const u8,
    config: Config,
    items: []const Item,
    sink: Sink,
    ended: []bool,

    fn one(b: *const Batch, i: usize) error{Canceled}!void {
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
        b.ended[i] = true;
        if (failure) |why| {
            c.deleteTarget();
            b.sink.send(b.sink.ctx, .{ .status = .{ .index = i, .status = .failed, .message = why } });
        } else {
            if (c.percent != 100) b.sink.send(b.sink.ctx, .{ .progress = .{ .index = i, .percent = 100 } });
            b.sink.send(b.sink.ctx, .{ .status = .{ .index = i, .status = .completed } });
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
        if (try validate.task(c.a, c.io, .{ .path = item.source, .format = item.format, .info = item.info, .config = config })) |why| return why;
        c.sink.send(c.sink.ctx, .{ .status = .{ .index = c.index, .status = .processing } });
        const info = item.info orelse switch (try probe.analyze(c.a, c.io, tools.ffprobe, item.source)) {
            // Again, now that the codec is known.
            .info => |i| if (try validate.task(c.a, c.io, .{ .path = item.source, .format = item.format, .info = i, .config = config })) |why| return why else i,
            .failed => |why| return why,
        };
        const name = try naming.outputFileName(c.a, item.output_name, names.fileName(item.source), config.format);
        const target = try naming.reservePath(c.a, c.io, out_dir, name, config.format);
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

    /// Works even while the task is being cancelled.
    fn deleteTarget(c: *const Converter) void {
        const path = c.target orelse return;
        const was = c.io.swapCancelProtection(.blocked);
        defer _ = c.io.swapCancelProtection(was);
        std.Io.Dir.cwd().deleteFile(c.io, path) catch {};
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

pub const Summary = struct {
    header: []const u8,
    text: []u8,
};

pub fn summary(gpa: std.mem.Allocator, statuses: []const Status, out_dir: []const u8) error{OutOfMemory}!Summary {
    var n: std.EnumArray(Status, usize) = .initFill(0);
    for (statuses) |s| n.getPtr(s).* += 1;
    if (n.get(.failed) == 0 and n.get(.cancelled) == 0) return .{
        .header = "Conversion complete",
        .text = try std.fmt.allocPrint(gpa, "Successfully converted {d}/{d} files.\n\nOutput: {s}", .{ n.get(.completed), statuses.len, out_dir }),
    };
    return .{
        .header = "Conversion finished",
        .text = try std.fmt.allocPrint(gpa, "Completed: {d}\nFailed: {d}\nCancelled: {d}\nTotal: {d}\n\nOutput: {s}", .{ n.get(.completed), n.get(.failed), n.get(.cancelled), statuses.len, out_dir }),
    };
}

/// Deletes the source of every Completed item. Returns a message listing the
/// ones that could not be deleted.
pub fn deleteOriginals(gpa: std.mem.Allocator, io: std.Io, items: []const Item, statuses: []const Status) error{OutOfMemory}!?[]u8 {
    var failed: std.ArrayList(u8) = .empty;
    defer failed.deinit(gpa);
    for (items, statuses) |item, status| {
        if (status != .completed) continue;
        std.Io.Dir.cwd().deleteFile(io, item.source) catch |err| {
            if (err == error.FileNotFound) continue;
            try failed.appendSlice(gpa, if (failed.items.len == 0) "Could not delete some files:\n" else "\n");
            try failed.appendSlice(gpa, names.fileName(item.source));
        };
    }
    if (failed.items.len == 0) return null;
    return try failed.toOwnedSlice(gpa);
}

const testing = std.testing;

test "only completed sources are deleted" {
    var f: fs.testing.Fixture = try .init(&.{ "a.flac", "b.flac" });
    defer f.deinit();
    const items = [_]Item{
        .{ .source = f.path("a.flac"), .format = .flac, .info = null, .output_name = "a.wav" },
        .{ .source = f.path("b.flac"), .format = .flac, .info = null, .output_name = "b.wav" },
        .{ .source = f.path("gone.flac"), .format = .flac, .info = null, .output_name = "gone.wav" },
    };
    try testing.expectEqual(null, try deleteOriginals(testing.allocator, testing.io, &items, &.{ .completed, .failed, .completed }));
    try f.expectNames(&.{"b.flac"});
}
