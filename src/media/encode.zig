//! One item of a batch that ffmpeg writes. Leaves no half-written file.
const std = @import("std");
const proc = @import("../proc/run.zig");
const batch = @import("../jobs/batch.zig");
const fs = @import("../fs/root.zig");
const progress = @import("progress.zig");

pub const Error = error{ OutOfMemory, Canceled };

pub const Encode = struct {
    /// Freed when the item ends.
    a: std.mem.Allocator,
    io: std.Io,
    sink: batch.Sink,
    index: usize,
    target: ?[]const u8 = null,
    progress: progress.Progress = .{},
    percent: u8 = 0,
    errors: std.ArrayList(u8) = .empty,

    /// `work` returns null when it worked, else why not.
    pub fn item(gpa: std.mem.Allocator, io: std.Io, sink: batch.Sink, index: usize, ctx: anytype, comptime work: fn (@TypeOf(ctx), *Encode) Error!?[]const u8) error{Canceled}!void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var e: Encode = .{ .a = arena.allocator(), .io = io, .sink = sink, .index = index };
        const failure = work(ctx, &e) catch |err| switch (err) {
            error.Canceled => {
                e.deleteTarget();
                return error.Canceled;
            },
            error.OutOfMemory => "Out of memory",
        };
        if (failure) |why| {
            e.deleteTarget();
            return sink.status(index, .failed, why);
        }
        sink.send(sink.ctx, .{ .status = .{ .index = index, .status = .completed, .bytes = if (e.target) |path| fs.size(io, path) else 0 } });
    }

    /// Gives `name`, or one like it that is not taken.
    pub fn reserve(e: *Encode, dir: []const u8, name: []const u8) Error![]const u8 {
        const path = try fs.reserve(e.a, e.io, dir, name);
        e.target = path;
        return path;
    }

    /// Null when ffmpeg worked, else why not.
    pub fn run(e: *Encode, argv: []const []const u8) Error!?[]const u8 {
        const term = proc.run(e.a, e.io, .{ .argv = argv }, .{ .ctx = e, .line = line }) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |known| return known,
            else => return try proc.failureMessage(e.a, argv[0], err),
        };
        const code = proc.exitCode(term);
        if (code == 0) return null;
        return try std.fmt.allocPrint(e.a, "FFmpeg conversion failed with exit code: {d}{s}{s}", .{ code, if (e.errors.items.len > 0) "\nErrors:\n" else "", e.errors.items });
    }

    /// A cut-off source gives a short output, and ffmpeg calls that a success.
    pub fn cutShort(e: *const Encode) Error!?[]const u8 {
        if (e.progress.written == 0) return "Nothing could be converted: the file may be damaged";
        return tooShort(e.a, e.progress.written, e.progress.wanted() orelse return null);
    }

    pub fn deleteTarget(e: *const Encode) void {
        if (e.target) |path| fs.discard(e.io, path);
    }

    fn line(ctx: *anyopaque, _: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
        const e: *Encode = @ptrCast(@alignCast(ctx));
        if (e.progress.line(text)) |done| {
            const percent: u8 = @intFromFloat(done * 100);
            if (percent != e.percent) {
                e.percent = percent;
                e.sink.send(e.sink.ctx, .{ .progress = .{ .index = e.index, .percent = percent } });
            }
        }
        if (progress.isErrorLine(text)) {
            try e.errors.appendSlice(e.a, text);
            try e.errors.append(e.a, '\n');
        }
    }
};

pub fn tooShort(a: std.mem.Allocator, got: f64, want: f64) error{OutOfMemory}!?[]const u8 {
    if (got + 1 + want / 100 >= want) return null;
    return try std.fmt.allocPrint(a, "Only {d:.0} of {d:.0} seconds could be converted: the file may be damaged", .{ got, want });
}
