//! Converts extracted files next to where they are, with the Audio Formatter's
//! service. The extracted files stay.
const std = @import("std");
const names = @import("../../text/names.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const Config = @import("../convert/config.zig").Config;
const service = @import("../convert/service.zig");
const parallel = @import("../../jobs/parallel.zig");
const Sink = @import("extract.zig").Sink;

/// Free with `deinit`.
pub const Outcome = struct {
    done: usize = 0,
    /// The first failure, if any.
    failure: ?[]u8 = null,

    pub fn deinit(self: Outcome, gpa: std.mem.Allocator) void {
        if (self.failure) |f| gpa.free(f);
    }
};

/// A failure does not stop the rest. `sink` is called from several threads at once.
pub fn convert(gpa: std.mem.Allocator, io: std.Io, tools: service.Tools, config: Config, files: []const []const u8, sink: Sink) error{Canceled}!Outcome {
    var batch: Batch = .{ .gpa = gpa, .io = io, .tools = tools, .config = config, .files = files, .sink = sink };
    errdefer if (batch.failure) |f| gpa.free(f);
    batch.report();
    try parallel.forEach(io, files.len, &batch, Batch.one);
    return .{ .done = batch.done.load(.monotonic), .failure = batch.failure };
}

const Batch = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    tools: service.Tools,
    config: Config,
    files: []const []const u8,
    sink: Sink,
    done: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    /// Written only by the one that set `failed`.
    failure: ?[]u8 = null,

    fn one(b: *Batch, index: usize) error{Canceled}!void {
        const path = b.files[index];
        var file: File = .{ .batch = b, .name = names.fileName(path) };
        // Not analyzed here: the service does it for an item without info.
        const item: service.Item = .{ .source = path, .format = AudioFormat.fromExtension(names.extensionNoDot(file.name)).?, .info = null, .output_name = "" };
        const why = service.convert(b.gpa, b.io, b.tools, std.fs.path.dirname(path).?, b.config, &.{item}, .{ .ctx = &file, .send = File.send }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return file.fail(@errorName(err)),
        } orelse return;
        defer b.gpa.free(why);
        file.fail(why);
    }

    fn report(b: *Batch) void {
        var buf: [64]u8 = undefined;
        b.sink.status(b.sink.ctx, std.fmt.bufPrint(&buf, "Converting: {d} of {d} done", .{ b.done.load(.monotonic), b.files.len }) catch return);
    }
};

const File = struct {
    batch: *Batch,
    name: []const u8,

    fn send(ctx: *anyopaque, event: service.Event) void {
        const self: *File = @ptrCast(@alignCast(ctx));
        if (event != .status) return;
        switch (event.status.status) {
            .completed => {
                _ = self.batch.done.fetchAdd(1, .monotonic);
                self.batch.report();
            },
            .failed => self.fail(event.status.message),
            else => {},
        }
    }

    fn fail(self: *File, why: []const u8) void {
        const b = self.batch;
        if (!b.failed.swap(true, .monotonic)) b.failure = std.fmt.allocPrint(b.gpa, "{s}: {s}", .{ self.name, why }) catch &[_]u8{};
    }
};
