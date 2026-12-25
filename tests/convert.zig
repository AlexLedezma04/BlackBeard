//! Real conversions of every input to every output format, checked with ffprobe.
const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const convert = bb.domains.convert;
const service = convert.service;
const probe = bb.media.probe;
const AudioFormat = bb.media.formats.AudioFormat;
const Fixture = bb.fs.testing.Fixture;
const options = @import("test_options");
const inputs = @import("inputs.zig");
const wav = @import("wav.zig");

const Recorder = struct {
    mutex: std.Io.Mutex = .init,
    statuses: [8]service.Status = @splat(.pending),
    messages: [8][]u8 = @splat(&.{}),
    percent: [8]u8 = @splat(0),
    /// Set when items[0] reports progress.
    started: std.Io.Event = .unset,

    fn sink(self: *Recorder) service.Sink {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, event: service.Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        switch (event) {
            .progress => |p| {
                self.percent[p.index] = p.percent;
                if (p.index == 0) self.started.set(testing.io);
            },
            .status => |s| {
                self.statuses[s.index] = s.status;
                testing.allocator.free(self.messages[s.index]);
                self.messages[s.index] = testing.allocator.dupe(u8, s.message) catch @panic("OOM");
            },
        }
    }

    fn deinit(self: *Recorder) void {
        for (self.messages) |m| testing.allocator.free(m);
    }
};

/// What `info` has, where the settings offer it.
fn settingsFor(target: AudioFormat, info: probe.MediaInfo) convert.config.Config {
    const c = convert.config;
    const offered = struct {
        fn f(list: []const ?u32, v: ?u32, default: u32) u32 {
            return if (v != null and std.mem.indexOfScalar(?u32, list, v) != null) v.? else default;
        }
    }.f;
    return c.fromSettings(
        target,
        offered(&c.sample_rates, info.sample_rate, 44100),
        offered(&c.bit_depths, info.bit_depth, 16),
        offered(&c.channel_counts, info.channels, 2),
    );
}

fn expectedCodec(a: std.mem.Allocator, config: convert.config.Config) ![]const u8 {
    return switch (config.format) {
        .mp3 => "mp3",
        .aac => "aac",
        .alac => "alac",
        .flac => "flac",
        .wv => "wavpack",
        .wav => try std.fmt.allocPrint(a, "pcm_s{d}le", .{config.bit_depth.?}),
        else => unreachable,
    };
}

test "every input converts to every output format validation allows" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var helpers: inputs.Helpers = try .find(&f);
    defer helpers.deinit();
    try inputs.make(&f, helpers.ffmpeg);
    const tools: service.Tools = .{ .ffmpeg = helpers.ffmpeg, .ffprobe = helpers.ffprobe };
    const paths = try inputs.all(&f);

    // In parallel: WavPack at its highest compression is slow.
    var next: std.atomic.Value(usize) = .init(0);
    var workers: [8]std.Io.Future(anyerror!void) = undefined;
    var started: usize = 0;
    defer for (workers[0..started]) |*worker| worker.cancel(testing.io) catch {};
    for (&workers) |*worker| {
        worker.* = try testing.io.concurrent(convertInputs, .{ f.root, tools, paths, &next });
        started += 1;
    }
    for (&workers) |*worker| try worker.await(testing.io);
}

fn convertInputs(root: []const u8, tools: service.Tools, paths: []const []const u8, next: *std.atomic.Value(usize)) anyerror!void {
    var problems: usize = 0;
    while (true) {
        const n = next.fetchAdd(1, .monotonic);
        if (n >= paths.len) break;
        const path = paths[n];
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const name = bb.text.names.fileName(path);
        const format = AudioFormat.fromExtension(bb.text.names.extensionNoDot(name)).?;
        const info = (try probe.analyze(a, testing.io, tools.ffprobe, path)).info;
        for (convert.config.output_formats) |target| {
            const config = settingsFor(target, info);
            // Under its own name a file may be converted to what it already is.
            const output_name = try std.mem.concat(a, u8, &.{ "new ", try bb.text.naming.defaultName(a, name, target.extension()) });
            const item: service.Item = .{ .source = path, .format = format, .info = info, .output_name = output_name };
            if (try convert.validate.task(a, testing.io, .{ .path = path, .format = format, .info = info, .config = config, .renamed = true })) |_| continue;
            const out = try std.fmt.allocPrint(a, "{s}/out{d}{s}", .{ root, n, @tagName(target) });
            try std.Io.Dir.cwd().createDirPath(testing.io, out);
            var rec: Recorder = .{};
            defer rec.deinit();
            try testing.expectEqual(null, try service.convert(testing.allocator, testing.io, tools, out, config, &.{item}, rec.sink()));
            if (rec.statuses[0] != .completed) {
                std.debug.print("{s} → {s}: {s} {s}\n", .{ name, target.extension(), rec.statuses[0].text(), rec.messages[0] });
                problems += 1;
                continue;
            }
            const written = try std.fs.path.join(a, &.{ out, try bb.text.naming.outputFileName(a, item.output_name, name, target.extension()) });
            const got = (try probe.analyze(a, testing.io, tools.ffprobe, written)).info;
            const want_codec = try expectedCodec(a, config);
            const want_bits = if (convert.config.isLossySetting(target)) null else config.bit_depth;
            // MP3 holds at most 2 channels.
            const want_channels = if (target == .mp3) @min(config.channels.?, 2) else config.channels.?;
            const ok = std.mem.eql(u8, got.codec orelse "", want_codec) and got.sample_rate == config.sample_rate and
                got.channels == want_channels and got.bit_depth == want_bits;
            if (!ok) {
                std.debug.print("{s} → {s}: got {s} {?d} Hz {?d} ch {?d} bit; want {s} {?d} Hz {d} ch {?d} bit\n", .{ name, target.extension(), got.codec orelse "?", got.sample_rate, got.channels, got.bit_depth, want_codec, config.sample_rate, want_channels, want_bits });
                problems += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), problems);
}

test "bad files say why, leave nothing behind, and do not stop the batch" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var helpers: inputs.Helpers = try .find(&f);
    defer helpers.deinit();
    const tone = try wav.silence(testing.allocator, 10 * 44100);
    defer testing.allocator.free(tone);
    for ([_][2][]const u8{ .{ "tone.wav", tone }, .{ "empty.wav", "" }, .{ "fake.flac", "not audio" } }) |file|
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    try @import("tools.zig").runOk(&.{ helpers.ffmpeg, "-v", "error", "-i", f.path("tone.wav"), f.path("whole.mp3") });
    const mp3 = try f.read("whole.mp3");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "cut.mp3", .data = mp3[0 .. mp3.len / 2] });
    try f.tmp.dir.createDirPath(testing.io, "out");
    const items = [_]service.Item{
        .{ .source = f.path("empty.wav"), .format = .wav, .info = null, .output_name = "" },
        .{ .source = f.path("fake.flac"), .format = .flac, .info = null, .output_name = "" },
        .{ .source = f.path("cut.mp3"), .format = .mp3, .info = null, .output_name = "" },
        .{ .source = f.path("tone.wav"), .format = .wav, .info = null, .output_name = "" },
    };
    var rec: Recorder = .{};
    defer rec.deinit();
    const config: convert.config.Config = .{ .format = .aac, .bitrate = 128 };
    try testing.expectEqual(null, try service.convert(testing.allocator, testing.io, .{ .ffmpeg = helpers.ffmpeg, .ffprobe = helpers.ffprobe }, f.path("out"), config, &items, rec.sink()));
    try testing.expectEqualSlices(service.Status, &.{ .failed, .failed, .failed, .completed }, rec.statuses[0..4]);
    for ([_][]const u8{ "Source file is empty: ", "There is no audio in this file", "Only 5 of 10 seconds" }, rec.messages[0..3]) |want, got|
        try testing.expectStringStartsWith(got, want);
    try f.expectNamesIn("out", &.{"tone.aac"});
}

test "cancelling kills ffmpeg, deletes its half-written output and starts no more" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.wav", .data = "0123456789" });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "b.wav", .data = "0123456789" });
    try f.tmp.dir.createDirPath(testing.io, "out");
    const hang = f.path("hang_ffmpeg");
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), options.child, std.Io.Dir.cwd(), hang, testing.io, .{});

    const info: bb.media.probe.MediaInfo = .{ .codec = "pcm_s16le", .sample_rate = 44100, .bit_depth = 16, .channels = 2 };
    const items = [_]service.Item{
        .{ .source = f.path("a.wav"), .format = .wav, .info = info, .output_name = "a.flac" },
        .{ .source = f.path("b.wav"), .format = .wav, .info = info, .output_name = "b.flac" },
    };
    var rec: Recorder = .{};
    defer rec.deinit();
    const Job = struct {
        fn run(io: std.Io, tools: service.Tools, out: []const u8, list: []const service.Item, sink: service.Sink) service.Error!?[]u8 {
            return service.convert(testing.allocator, io, tools, out, .{ .format = .flac }, list, sink);
        }
    };
    var future = try testing.io.concurrent(Job.run, .{ testing.io, service.Tools{ .ffmpeg = hang, .ffprobe = hang }, f.path("out"), &items, rec.sink() });
    try rec.started.wait(testing.io);
    const ended = future.cancel(testing.io);
    try testing.expectEqual(@as(u8, 10), rec.percent[0]);
    try testing.expectError(error.Canceled, ended);
    for (rec.statuses[0..2]) |status| try testing.expect(status == .processing or status == .pending);
    try f.expectNamesIn("out", &.{});
}

test "lossless files hold exactly the samples they came from" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var helpers: inputs.Helpers = try .find(&f);
    defer helpers.deinit();
    try inputs.make(&f, helpers.ffmpeg);
    for ([_][3][]const u8{
        .{ "hires.wav", "hires.flac", "pcm_s24le" },
        .{ "hires.wav", "hires-alac.m4a", "pcm_s24le" },
        .{ "tone.wav", "tone.wv", "pcm_s16le" },
        .{ "surround71.wav", "surround71.flac", "pcm_s16le" },
    }) |c| {
        var wavs: [2][]const u8 = undefined;
        for (c[0..2], &wavs, [_][]const u8{ "want.wav", "got.wav" }) |from, *bytes, to| {
            try @import("tools.zig").runOk(&.{ helpers.ffmpeg, "-v", "error", "-y", "-i", f.path(from), "-c:a", c[2], "-bitexact", f.path(to) });
            bytes.* = try std.Io.Dir.cwd().readFileAlloc(testing.io, f.path(to), f.arena.allocator(), .unlimited);
        }
        try testing.expect(wavs[0].len > 100_000);
        try testing.expect(std.mem.eql(u8, wavs[0], wavs[1]));
    }
}
