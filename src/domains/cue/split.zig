//! Cuts every track into its own file, a few at a time. After the first failure
//! no further track starts. Runs on a worker thread.
const std = @import("std");
const builtin = @import("builtin");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");
const proc = @import("../../proc/run.zig");
const parallel = @import("../../jobs/parallel.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const Track = @import("parser.zig").Track;
const patterns = @import("patterns.zig");
const split_args = @import("split_args.zig");

pub const Item = struct {
    track: Track,
    output_name: []const u8,
    source: []const u8,
};

pub const Status = enum {
    pending,
    processing,
    done,
    failed,

    pub fn text(self: Status) []const u8 {
        return switch (self) {
            .pending => "Pending",
            .processing => "Processing",
            .done => "Done",
            .failed => "Failed",
        };
    }
};

/// Called from several threads at once.
pub const Sink = struct {
    ctx: *anyopaque,
    status: *const fn (ctx: *anyopaque, index: usize, status: Status) void,
};

/// Free with `deinit`.
pub const Outcome = union(enum) {
    done,
    failed: []u8,

    pub fn deinit(self: Outcome, gpa: std.mem.Allocator) void {
        if (self == .failed) gpa.free(self.failed);
    }
};

pub const Tools = @import("../../tools/locate.zig").Ffmpeg;

/// What goes wrong with the files is the `failed` outcome, not an error.
pub fn split(gpa: std.mem.Allocator, io: std.Io, tools: Tools, out_dir: []const u8, items: []const Item, sink: Sink) !Outcome {
    if (items.len == 0) return failed(gpa, "No tracks to split", .{});
    if (try checkOutputDir(gpa, io, out_dir)) |why| return .{ .failed = why };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const jobs = try a.alloc(Job, items.len);
    for (items, jobs, 0..) |item, *job, i| {
        const codec = for (items[0..i], jobs[0..i]) |other, done| {
            if (std.mem.eql(u8, other.source, item.source)) break done.codec;
        } else blk: {
            if (try checkAudio(gpa, io, item.source)) |why| return .{ .failed = why };
            var codec: []const u8 = "";
            if (try readCodec(gpa, a, io, tools.ffprobe, item.source, &codec)) |why| return .{ .failed = why };
            break :blk codec;
        };
        const fields: patterns.Fields = .{ .number = item.track.number, .title = item.track.title, .artist = item.track.artist };
        const src_ext = try split_args.sourceExtension(a, item.source);
        job.* = .{ .codec = codec, .name = try split_args.outputFileName(a, fields, item.output_name, split_args.outputExtensionFor(src_ext)) };
        for (jobs[0..i]) |other| if (std.ascii.eqlIgnoreCase(other.name, job.name))
            return failed(gpa, "Two tracks have the same output name: {s}", .{job.name});
    }

    var s: Splitter = .{ .gpa = gpa, .io = io, .sink = sink, .ffmpeg = tools.ffmpeg, .out_dir = out_dir, .items = items, .jobs = jobs };
    errdefer if (s.failure) |why| gpa.free(why);
    try parallel.forEach(io, items.len, &s, Splitter.one);
    return if (s.failure) |why| .{ .failed = why } else .done;
}

const Job = struct {
    /// Empty when it does not matter.
    codec: []const u8,
    name: []const u8,
};

const Splitter = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    sink: Sink,
    ffmpeg: []const u8,
    out_dir: []const u8,
    items: []const Item,
    jobs: []const Job,
    stop: std.atomic.Value(bool) = .init(false),
    /// Written only by the one that set `stop`.
    failure: ?[]u8 = null,

    fn one(s: *Splitter, index: usize) error{Canceled}!void {
        if (s.stop.load(.monotonic)) return;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const item = s.items[index];
        s.sink.status(s.sink.ctx, index, .processing);
        const failure = runTrack(arena.allocator(), s.io, s.ffmpeg, s.out_dir, item, s.jobs[index]) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => @errorName(err),
        };
        s.sink.status(s.sink.ctx, index, if (failure == null) .done else .failed);
        const why = failure orelse return;
        if (s.stop.swap(true, .monotonic)) return;
        s.failure = std.fmt.allocPrint(s.gpa, "Failed to split track {d} from {s}: {s}", .{ item.track.number, names.fileName(item.source), why }) catch &[_]u8{};
    }
};

/// Null when all went well, else the failure.
fn runTrack(a: std.mem.Allocator, io: std.Io, ffmpeg: []const u8, out_dir: []const u8, item: Item, job: Job) !?[]const u8 {
    const out = try std.fs.path.join(a, &.{ out_dir, job.name });
    const argv = try std.mem.concat(a, []const u8, &.{ &.{ffmpeg}, try split_args.args(a, item.track, item.source, out, job.codec) });

    var output: Collected = .{ .a = a };
    const code = switch (try runHelper(a, io, argv, &output)) {
        .cannot_run => |why| return why,
        .exit => |code| code,
    };
    if (code == 0) return null;
    const text = strings.trim(output.text.items);
    return try std.fmt.allocPrint(a, "FFmpeg failed with exit code {d}{s}{s}", .{ code, if (text.len > 0) ": " else "", text });
}

/// Only ffprobe can tell ALAC from AAC, and the bits of a WAV. `codec` is in `a`,
/// and stays as it is for other files. Returns why it could not, in `gpa`.
fn readCodec(gpa: std.mem.Allocator, a: std.mem.Allocator, io: std.Io, ffprobe: []const u8, source: []const u8, codec: *[]const u8) !?[]u8 {
    const format = AudioFormat.fromExtension(try split_args.sourceExtension(a, source));
    if (format != .alac and format != .wav) return null;

    const argv = [_][]const u8{ ffprobe, "-v", "error", "-select_streams", "a:0", "-show_entries", "stream=codec_name", "-of", "default=noprint_wrappers=1:nokey=1", source };
    var output: Collected = .{ .a = a };
    const name = names.fileName(source);
    switch (try runHelper(gpa, io, &argv, &output)) {
        .cannot_run => |why| {
            defer gpa.free(why);
            return try std.fmt.allocPrint(gpa, "Could not read the audio format of {s}: {s}", .{ name, why });
        },
        .exit => |code| if (code != 0) {
            const text = strings.trim(output.text.items);
            return try std.fmt.allocPrint(gpa, "Could not read the audio format of {s}: FFprobe failed with exit code {d}{s}{s}", .{ name, code, if (text.len > 0) ": " else "", text });
        },
    }
    codec.* = strings.trim(output.text.items[0 .. std.mem.indexOfAny(u8, output.text.items, "\r\n") orelse output.text.items.len]);
    return null;
}

/// The caller frees `cannot_run`.
const Ran = union(enum) { exit: u32, cannot_run: []u8 };

fn runHelper(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, output: *Collected) !Ran {
    const term = proc.run(gpa, io, .{ .argv = argv }, output.sink()) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return .{ .cannot_run = try std.fmt.allocPrint(gpa, "Cannot run program \"{s}\": {s}", .{ argv[0], proc.cannotRun(err) }) },
    };
    return .{ .exit = proc.exitCode(term) };
}

const Collected = struct {
    a: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,

    fn sink(self: *Collected) proc.Output {
        return .{ .ctx = self, .line = line };
    }

    fn line(ctx: *anyopaque, _: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
        const self: *Collected = @ptrCast(@alignCast(ctx));
        try self.text.appendSlice(self.a, text);
        try self.text.appendSlice(self.a, if (builtin.os.tag == .windows) "\r\n" else "\n");
    }
};

fn checkAudio(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch
        return try std.fmt.allocPrint(gpa, "Audio file does not exist: {s}", .{path});
    if (stat.kind != .file) return try std.fmt.allocPrint(gpa, "Audio path is not a file: {s}", .{path});
    const ext = try split_args.sourceExtension(gpa, path);
    defer gpa.free(ext);
    if (AudioFormat.fromExtension(ext) != null) return null;
    return try std.fmt.allocPrint(gpa, "Unsupported audio format '{s}' for file: {s}. Supported: wav, flac, ape, mp3, ogg, m4a", .{ ext, names.fileName(path) });
}

fn checkOutputDir(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(io, path, .{})) |stat| {
        if (stat.kind == .directory) return null;
        return try std.fmt.allocPrint(gpa, "Output path exists but is not a directory: {s}", .{path});
    } else |_| {}
    cwd.createDirPath(io, path) catch return try std.fmt.allocPrint(gpa, "Could not create output directory: {s}", .{path});
    return null;
}

fn failed(gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !Outcome {
    return .{ .failed = try std.fmt.allocPrint(gpa, fmt, args) };
}

pub const Source = struct { cue: []const u8, audio: []const u8 };

/// Returns the names that could not be deleted; the caller frees the list.
pub fn deleteOriginals(gpa: std.mem.Allocator, io: std.Io, sources: []const Source) ![]const []const u8 {
    var failures: std.ArrayList([]const u8) = .empty;
    errdefer failures.deinit(gpa);
    for (sources) |source| {
        for ([_][]const u8{ source.cue, source.audio }) |path| {
            std.Io.Dir.cwd().deleteFile(io, path) catch try failures.append(gpa, names.fileName(path));
        }
    }
    return failures.toOwnedSlice(gpa);
}

const testing = std.testing;
const Fixture = @import("../../fs/root.zig").testing.Fixture;

test deleteOriginals {
    var f: Fixture = try .init(&.{ "a.cue", "a.flac", "b.cue" });
    defer f.deinit();
    const sources = [_]Source{ .{ .cue = f.path("a.cue"), .audio = f.path("a.flac") }, .{ .cue = f.path("b.cue"), .audio = f.path("b.wav") } };
    const failures = try deleteOriginals(testing.allocator, testing.io, &sources);
    defer testing.allocator.free(failures);
    try testing.expectEqual(1, failures.len);
    try testing.expectEqualStrings("b.wav", failures[0]);
    try f.expectNames(&.{});
}
