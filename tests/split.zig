//! The split service, first with tests/child.zig as ffmpeg, then with our ffmpeg.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const bb = @import("blackbeard");
const split = bb.domains.cue.split;
const patterns = bb.domains.cue.patterns;
const proc = bb.proc.run;
const Fixture = bb.fs.testing.Fixture;
const Track = bb.domains.cue.parser.Track;
const options = @import("test_options");
const wav = @import("wav.zig");

const Recorder = struct {
    statuses: [8]split.Status = @splat(.pending),

    fn sink(self: *Recorder) split.Sink {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, event: split.Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (event == .status) self.statuses[event.status.index] = event.status.status;
    }

    fn expect(self: *const Recorder, statuses: []const split.Status) !void {
        try testing.expectEqualSlices(split.Status, statuses, self.statuses[0..statuses.len]);
    }
};

const fake: split.Tools = .{ .ffmpeg = options.child, .ffprobe = options.child };

fn track(number: i32, title: []const u8, artist: []const u8, start: f64, end: ?f64) Track {
    return .{ .number = number, .title = title, .artist = artist, .start = start, .end = end };
}

fn items(f: *Fixture, third_name: []const u8, second_source: []const u8) [3]split.Item {
    return .{
        .{ .track = track(1, "A1", "X", 0.0, 10.0), .output_name = "01 a1.flac", .source = f.path("a.flac") },
        .{ .track = track(1, "B1", "Y", 0.0, null), .output_name = "01 b1.wav", .source = f.path(second_source) },
        .{ .track = track(2, "A2", "X", 10.0, null), .output_name = third_name, .source = f.path("a.flac") },
    };
}

test "a failure is reported; tracks started before it still end" {
    var f: Fixture = try .init(&.{ "a.flac", "b.wav" });
    defer f.deinit();
    var rec: Recorder = .{};
    const list = items(&f, "02 FAILME.flac", "b.wav");
    const outcome = try split.split(testing.allocator, testing.io, fake, f.path("out"), &list, rec.sink());
    defer outcome.deinit(testing.allocator);
    const nl = if (builtin.os.tag == .windows) "\r\n" else "\n";
    try testing.expectEqualStrings("Failed to split track 2 from a.flac: FFmpeg failed with exit code 3: first stdout line" ++ nl ++ "second stdout line" ++ nl ++ "an stderr line", outcome.failed);
    try rec.expect(&.{ .completed, .completed, .failed });
}

test "a retry cuts only what is not done, and leaves no half-written file" {
    var f: Fixture = try .init(&.{ "a.flac", "b.wav" });
    defer f.deinit();
    var rec: Recorder = .{};
    var list = items(&f, "02 FAILME.flac", "gone.wav");
    list[0].done = true;
    // Its source may be in the trash already.
    list[1].done = true;
    const outcome = try split.split(testing.allocator, testing.io, fake, f.path("out"), &list, rec.sink());
    defer outcome.deinit(testing.allocator);
    try testing.expect(outcome == .failed);
    try rec.expect(&.{ .pending, .pending, .failed });
    try f.expectNamesIn("out", &.{});
}

test "two tracks with one output name are refused before any is cut" {
    var f: Fixture = try .init(&.{ "a.flac", "b.wav" });
    defer f.deinit();
    var rec: Recorder = .{};
    const list = items(&f, "01 A1.flac", "b.wav");
    const outcome = try split.split(testing.allocator, testing.io, fake, f.path("out"), &list, rec.sink());
    defer outcome.deinit(testing.allocator);
    try testing.expectEqualStrings("Two tracks have the same output name: 01 A1.flac", outcome.failed);
    try rec.expect(&.{ .pending, .pending, .pending });
}

const tools = @import("tools.zig");
const Helpers = tools.Helpers;
const runOk = tools.runOk;

const Probe = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *Probe) void {
        self.parsed.deinit();
    }

    fn stream(self: *const Probe) std.json.ObjectMap {
        return self.parsed.value.object.get("streams").?.array.items[0].object;
    }

    fn duration(self: *const Probe) !f64 {
        return std.fmt.parseFloat(f64, self.parsed.value.object.get("format").?.object.get("duration").?.string);
    }

    /// Ogg-style formats keep tags in the stream.
    fn tag(self: *const Probe, key: []const u8) ?[]const u8 {
        const holders = [_]?std.json.Value{ self.parsed.value.object.get("format").?.object.get("tags"), self.stream().get("tags") };
        for (holders) |holder| {
            const tags = (holder orelse continue).object;
            var it = tags.iterator();
            while (it.next()) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) return entry.value_ptr.*.string;
            }
        }
        return null;
    }
};

fn probe(ffprobe: []const u8, path: []const u8) !Probe {
    const Out = struct {
        text: std.ArrayList(u8) = .empty,
        fn line(ctx: *anyopaque, stream: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (stream == .stdout) try self.text.appendSlice(testing.allocator, text);
        }
    };
    var out: Out = .{};
    defer out.text.deinit(testing.allocator);
    const argv = [_][]const u8{ ffprobe, "-v", "error", "-print_format", "json", "-show_streams", "-show_format", path };
    _ = try proc.run(testing.allocator, testing.io, .{ .argv = &argv }, .{ .ctx = &out, .line = Out.line });
    return .{ .parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.text.items, .{}) };
}

const Case = struct {
    source: []const u8,
    starts: []const f64,
    codec: []const u8,
    ext: []const u8,
    /// In seconds.
    tolerance: f64,
};

fn splitAndCheck(f: *Fixture, helpers: *const Helpers, c: Case) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const titles = [_][]const u8{ "Uno", "Dos", "Tres" };
    const out_dir = try std.fs.path.join(a, &.{ f.root, try std.fmt.allocPrint(a, "out-{s}", .{std.fs.path.basename(c.source)}) });

    var list: std.ArrayList(split.Item) = .empty;
    for (c.starts, 0..) |start, i| {
        const t = track(@intCast(i + 1), titles[i], "Banda é", start, if (i + 1 < c.starts.len) c.starts[i + 1] else null);
        const fields: patterns.Fields = .{ .number = t.number, .title = t.title, .artist = t.artist };
        const name = try patterns.render(a, fields, patterns.default.pattern, c.ext);
        try list.append(a, .{ .track = t, .output_name = name, .source = c.source });
    }
    // An encoder may pad its end.
    var source = try probe(helpers.path(.ffprobe).?, c.source);
    const length = try source.duration();
    source.deinit();

    var rec: Recorder = .{};
    const outcome = try split.split(testing.allocator, testing.io, .{ .ffmpeg = helpers.path(.ffmpeg).?, .ffprobe = helpers.path(.ffprobe).? }, out_dir, list.items, rec.sink());
    defer outcome.deinit(testing.allocator);
    if (outcome == .failed) {
        std.debug.print("{s}: {s}\n", .{ c.source, outcome.failed });
        return error.SplitFailed;
    }

    for (list.items, 0..) |item, i| {
        const path = try std.fs.path.join(a, &.{ out_dir, item.output_name });
        var p = try probe(helpers.path(.ffprobe).?, path);
        defer p.deinit();
        const end = item.track.end orelse length;
        const want = end - item.track.start;
        const got = try p.duration();
        if (@abs(got - want) > c.tolerance) {
            std.debug.print("{s}: duration {d}, want {d} ± {d}\n", .{ path, got, want, c.tolerance });
            return error.WrongDuration;
        }
        try testing.expectEqualStrings(c.codec, p.stream().get("codec_name").?.string);
        try testing.expectEqualStrings(item.track.title, p.tag("title") orelse return error.NoTitle);
        try testing.expectEqualStrings("Banda é", p.tag("artist") orelse return error.NoArtist);
        const number = p.tag("track") orelse return error.NoTrack;
        try testing.expectEqual(item.track.number, try std.fmt.parseInt(i32, number[0 .. std.mem.indexOfScalar(u8, number, '/') orelse number.len], 10));
        try testing.expectEqual(.completed, rec.statuses[i]);
    }
}

/// A CUE frame.
const frame = 1.0 / 75.0;

test "real splits of FLAC, WAV, WV, ALAC and AAC M4A keep their format, tags and lengths" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var helpers = try tools.findHelpers(f.root);
    defer helpers.deinit(testing.allocator);
    const ffmpeg = helpers.path(.ffmpeg) orelse return error.SkipZigTest;
    if (helpers.path(.ffprobe) == null) return error.SkipZigTest;

    const bytes = try wav.silence(testing.allocator, 6 * 44100);
    defer testing.allocator.free(bytes);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "tone é.wav", .data = bytes });
    const wav_path = f.path("tone é.wav");
    const encodes = [_][2][]const u8{ .{ "tone é.flac", "flac" }, .{ "tone é.wv", "wavpack" }, .{ "tone é.m4a", "alac" }, .{ "aac é.m4a", "aac" }, .{ "24 é.wav", "pcm_s24le" }, .{ "mp3 é.mp3", "libmp3lame" } };
    for (encodes) |e| try runOk(&.{ ffmpeg, "-v", "error", "-i", wav_path, "-c:a", e[1], f.path(e[0]) });

    const starts = [_]f64{ 0.0, 2.0, 4.0 };
    const cases = [_]Case{
        .{ .source = wav_path, .starts = &starts, .codec = "pcm_s16le", .ext = ".wav", .tolerance = frame },
        .{ .source = f.path("tone é.flac"), .starts = &starts, .codec = "flac", .ext = ".flac", .tolerance = frame },
        .{ .source = f.path("tone é.wv"), .starts = &starts, .codec = "wavpack", .ext = ".wv", .tolerance = frame },
        .{ .source = f.path("tone é.m4a"), .starts = &starts, .codec = "alac", .ext = ".m4a", .tolerance = frame },
        .{ .source = f.path("24 é.wav"), .starts = &starts, .codec = "pcm_s24le", .ext = ".wav", .tolerance = frame },
        // MP3 is copied in whole frames of 1152 samples, one may be added at each end.
        .{ .source = f.path("mp3 é.mp3"), .starts = &starts, .codec = "mp3", .ext = ".mp3", .tolerance = 2 * 1152.0 / 44100.0 },
        // AAC is written in whole frames of 1024 samples.
        .{ .source = f.path("aac é.m4a"), .starts = &starts, .codec = "aac", .ext = ".m4a", .tolerance = 1024.0 / 44100.0 },
    };
    for (cases) |c| try splitAndCheck(&f, &helpers, c);
}

test "real splits of APE to FLAC and OGG to MP3" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var helpers = try tools.findHelpers(f.root);
    defer helpers.deinit(testing.allocator);
    if (helpers.path(.ffmpeg) == null or helpers.path(.ffprobe) == null) return error.SkipZigTest;

    const ape = try std.fs.path.join(testing.allocator, &.{ options.fixtures_dir, "ape-24bit-stereo.ape" });
    defer testing.allocator.free(ape);
    const ogg = try std.fs.path.join(testing.allocator, &.{ options.fixtures_dir, "ogg-vorbis.ogg" });
    defer testing.allocator.free(ogg);
    if (!bb.fs.isFile(testing.io, ape) or !bb.fs.isFile(testing.io, ogg)) return error.SkipZigTest;

    try splitAndCheck(&f, &helpers, .{ .source = ape, .starts = &.{ 0.0, 0.026 }, .codec = "flac", .ext = ".flac", .tolerance = frame });
    try splitAndCheck(&f, &helpers, .{ .source = ogg, .starts = &.{ 0.0, 2.0, 4.0 }, .codec = "mp3", .ext = ".mp3", .tolerance = frame });
}
