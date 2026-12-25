//! Real video conversions, checked with ffprobe and compared with the source.
const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const video = bb.domains.video;
const service = video.service;
const probe = bb.media.probe;
const proc = bb.proc.run;
const batch = bb.jobs.batch;
const Fixture = bb.fs.testing.Fixture;
const options = @import("test_options");
const inputs = @import("inputs.zig");
const tools = @import("tools.zig");

const Ended = struct {
    state: batch.State = .{},
    started: std.Io.Event = .unset,

    fn sink(self: *Ended) batch.Sink {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, event: batch.Event) void {
        const self: *Ended = @ptrCast(@alignCast(ctx));
        switch (event) {
            .progress => self.started.set(testing.io),
            .status => |s| {
                testing.allocator.free(self.state.message);
                self.state = .{ .status = s.status, .bytes = s.bytes, .message = testing.allocator.dupe(u8, s.message) catch @panic("OOM") };
            },
        }
    }

    fn deinit(self: *Ended) void {
        testing.allocator.free(self.state.message);
    }
};

const Bench = struct {
    f: Fixture,
    helpers: inputs.Helpers,
    ended: Ended = .{},

    /// Skips the test when ffmpeg or the samples are missing.
    fn init() !Bench {
        var f: Fixture = try .init(&.{});
        errdefer f.deinit();
        try f.tmp.dir.createDirPath(testing.io, "out");
        if (!bb.fs.isFile(testing.io, try inputs.samplePath(f.arena.allocator(), "video-interlaced.mp4"))) return error.SkipZigTest;
        const helpers: inputs.Helpers = try .find(&f);
        return .{ .f = f, .helpers = helpers };
    }

    fn deinit(b: *Bench) void {
        b.ended.deinit();
        b.helpers.deinit();
        b.f.deinit();
    }

    fn sample(b: *Bench, name: []const u8) ![]const u8 {
        return inputs.samplePath(b.f.arena.allocator(), name);
    }

    fn info(b: *Bench, path: []const u8) !probe.MediaInfo {
        return (try probe.analyze(b.f.arena.allocator(), testing.io, b.helpers.ffprobe, path)).info;
    }

    fn item(b: *Bench, path: []const u8) !service.Item {
        const i = try b.info(path);
        const keep = try b.f.arena.allocator().alloc(bool, i.tracks.len);
        @memset(keep, true);
        return .{ .source = path, .info = i, .keep = keep };
    }

    fn convert(b: *Bench, one: service.Item, config: video.config.Config) !batch.State {
        const t: service.Tools = .{ .ffmpeg = b.helpers.ffmpeg, .ffprobe = b.helpers.ffprobe };
        try testing.expectEqual(null, try service.convert(testing.allocator, testing.io, t, b.f.path("out"), config, &.{one}, b.ended.sink()));
        return b.ended.state;
    }

    fn expectDone(b: *Bench, one: service.Item, config: video.config.Config) !void {
        const state = try b.convert(one, config);
        if (state.status != .completed) std.debug.print("{s}\n", .{state.message});
        try testing.expectEqual(batch.Status.completed, state.status);
        try testing.expect(state.bytes > 0);
    }

    fn output(b: *Bench, argv: []const []const u8) ![]const u8 {
        const Text = struct {
            a: std.mem.Allocator,
            text: std.ArrayList(u8) = .empty,
            fn line(ctx: *anyopaque, _: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                try self.text.appendSlice(self.a, text);
                try self.text.append(self.a, '\n');
            }
        };
        var text: Text = .{ .a = b.f.arena.allocator() };
        _ = try proc.run(testing.allocator, testing.io, .{ .argv = argv }, .{ .ctx = &text, .line = Text.line });
        return text.text.items;
    }

    /// 1 is the same picture. `filter` is what the conversion did to the source.
    fn similarity(b: *Bench, a: []const u8, source: []const u8, filter: []const u8) !f64 {
        const graph = try std.fmt.allocPrint(b.f.arena.allocator(), "[1:v]{s}[s];[0:v][s]ssim", .{filter});
        const text = try b.output(&.{ b.helpers.ffmpeg, "-hide_banner", "-i", a, "-i", source, "-lavfi", graph, "-f", "null", "-" });
        const at = (std.mem.indexOf(u8, text, "All:") orelse return error.NoSimilarity) + "All:".len;
        return std.fmt.parseFloat(f64, std.mem.sliceTo(text[at..], ' '));
    }

    /// An interlaced film: FLAC sound by default, AAC sound, subtitles and a font.
    fn film(b: *Bench) ![]const u8 {
        const f = &b.f;
        if (!tools.exitsOk(&.{ "python3", options.make_inputs, f.root })) return error.SkipZigTest;
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "font.ttf", .data = "not really a font" });
        try tools.runOk(&.{
            b.helpers.ffmpeg,   "-v",                                   "error",            "-y",
            "-i",               try b.sample("video-interlaced.mp4"),   "-i",               f.path("surround51.wav"),
            "-i",               f.path("tone.wav"),                     "-i",               try b.sample("video-text.mp4"),
            "-map",             "0:v",                                  "-map",             "1:a",
            "-map",             "2:a",                                  "-map",             "3:s",
            "-t",               "5",                                    "-c:v",             "copy",
            "-c:a:0",           "flac",                                 "-c:a:1",           "aac",
            "-c:s",             "subrip",                               "-attach",          f.path("font.ttf"),
            "-metadata:s:t",    "mimetype=application/x-truetype-font", "-metadata:s:a:0",  "language=eng",
            "-metadata:s:a:1",  "language=fra",                         "-metadata:s:s:0",  "language=spa",
            "-disposition:a:0", "default",                              "-disposition:s:0", "0",
            f.path("film.mkv"),
        });
        return f.path("film.mkv");
    }
};

fn expectTracks(got: probe.MediaInfo, want: []const [3][]const u8) !void {
    var n: usize = 0;
    for (got.tracks) |t| {
        if (t.kind == .data) continue;
        try testing.expect(n < want.len);
        try testing.expectEqualStrings(want[n][0], @tagName(t.kind));
        try testing.expectEqualStrings(want[n][1], t.codec);
        try testing.expectEqualStrings(want[n][2], t.language);
        n += 1;
    }
    try testing.expectEqual(want.len, n);
}

test "a film with many tracks, to MKV" {
    var b: Bench = try .init();
    defer b.deinit();
    const film = try b.film();
    const item = try b.item(film);
    try testing.expect(item.info.video().?.interlaced);
    try b.expectDone(item, .{ .quality = .small });
    const out = b.f.path("out/film.mkv");
    const got = try b.info(out);
    try expectTracks(got, &.{ .{ "video", "av1", "" }, .{ "audio", "flac", "eng" }, .{ "audio", "aac", "fra" }, .{ "subtitle", "subrip", "spa" }, .{ "attachment", "ttf", "" } });
    try testing.expect(got.tracks[1].default and !got.tracks[2].default and !got.tracks[3].default);
    try testing.expect(!got.video().?.interlaced);
    try testing.expectEqual(item.info.duration_seconds, got.duration_seconds);
    try testing.expect(try b.similarity(out, film, "bwdif=send_frame") > 0.9);
}

test "MKV to MP4 and to WebM: subtitles become their own kind, the font goes, and the next audio plays by default" {
    var b: Bench = try .init();
    defer b.deinit();
    const film = try b.item(try b.film());
    const item: service.Item = .{ .source = film.source, .info = film.info, .keep = &.{ true, false, true, true, true } };
    try b.expectDone(item, .{ .container = .mp4, .quality = .keep });
    const mp4 = try b.info(b.f.path("out/film.mp4"));
    try expectTracks(mp4, &.{ .{ "video", "h264", "" }, .{ "audio", "aac", "fra" }, .{ "subtitle", "mov_text", "spa" } });
    try testing.expect(mp4.tracks[1].default);
    try b.expectDone(film, .{ .container = .webm, .quality = .keep });
    try expectTracks(try b.info(b.f.path("out/film.webm")), &.{ .{ "video", "av1", "" }, .{ "audio", "opus", "eng" }, .{ "audio", "opus", "fra" }, .{ "subtitle", "webvtt", "spa" } });
    try testing.expect(try b.similarity(b.f.path("out/film.webm"), film.source, "bwdif=send_frame") > 0.97);
}

test "MKV to MOV and to AVI" {
    var b: Bench = try .init();
    defer b.deinit();
    const film = try b.item(try b.film());
    try b.expectDone(film, .{ .container = .mov });
    try expectTracks(try b.info(b.f.path("out/film.mov")), &.{ .{ "video", "h264", "" }, .{ "audio", "aac", "eng" }, .{ "audio", "aac", "fra" }, .{ "subtitle", "mov_text", "spa" } });
    try b.expectDone(film, .{ .container = .avi });
    try expectTracks(try b.info(b.f.path("out/film.avi")), &.{ .{ "video", "mpeg4", "" }, .{ "audio", "mp3", "" }, .{ "audio", "mp3", "" } });
    const silent = try b.item(try b.sample("video-interlaced.mp4"));
    try b.expectDone(silent, .{ .container = .avi });
    try testing.expect(try b.similarity(b.f.path("out/video-interlaced.avi"), silent.source, "bwdif=send_frame") > 0.97);
}

test "a DivX file to MP4 has its pictures in order" {
    var b: Bench = try .init();
    defer b.deinit();
    const divx = try b.item(try b.sample("video-divx.avi"));
    try b.expectDone(divx, .{ .container = .mp4, .quality = .keep });
    const mp4 = b.f.path("out/video-divx.mp4");
    try expectTracks(try b.info(mp4), &.{.{ "video", "av1", "" }});
    try testing.expect(try b.similarity(mp4, divx.source, "null") > 0.95);
}

test "HDR10 stays, also under Dolby Vision, and a rotated picture stands upright" {
    var b: Bench = try .init();
    defer b.deinit();
    for ([_][]const u8{ "video-hdr10.mkv", "video-dolby.mp4" }, [_][2]u32{ .{ 320, 560 }, .{ 1920, 1080 } }) |name, size| {
        try b.expectDone(try b.item(try b.sample(name)), .{ .quality = .small });
        const out = b.f.path(try std.fmt.allocPrint(b.f.arena.allocator(), "out/{s}.mkv", .{bb.text.names.baseName(name)}));
        const got = try b.info(out);
        try testing.expectEqual(size, .{ got.width.?, got.height.? });
        const text = try b.output(&.{ b.helpers.ffprobe, "-v", "error", "-select_streams", "v", "-show_streams", out });
        for ([_][]const u8{ "pix_fmt=yuv420p10le", "color_transfer=smpte2084", "Mastering display metadata", "Content light level metadata" }) |want| {
            try testing.expect(std.mem.indexOf(u8, text, want) != null);
        }
    }
}

test "a cut-off source fails and leaves nothing behind" {
    var b: Bench = try .init();
    defer b.deinit();
    const state = try b.convert(try b.item(try b.sample("video-cut.mkv")), .{ .quality = .small });
    try testing.expectEqualStrings("Only 4 of 37 seconds could be converted: the file may be damaged", state.message);
    try b.f.expectNamesIn("out", &.{});
}

test "a video that would not get smaller is copied to the other file type, or left alone" {
    var b: Bench = try .init();
    defer b.deinit();
    try b.expectDone(try b.item(try b.sample("video-interlaced.mp4")), .{ .quality = .small });
    const small = try b.item(b.f.path("out/video-interlaced.mkv"));
    try b.expectDone(small, .{ .container = .mp4 });
    try testing.expect(b.ended.state.bytes < bb.fs.size(testing.io, small.source) * 11 / 10);
    const state = try b.convert(small, .{});
    try testing.expectEqualStrings("Not smaller, original kept", state.message);
    try b.f.expectNamesIn("out", &.{ "video-interlaced.mkv", "video-interlaced.mp4" });
}

test "cancelling deletes the half-written output" {
    var b: Bench = try .init();
    defer b.deinit();
    const hang = b.f.path("hang_ffmpeg");
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), options.child, std.Io.Dir.cwd(), hang, testing.io, .{});
    const items = [_]service.Item{try b.item(try b.sample("video-interlaced.mp4"))};
    const t: service.Tools = .{ .ffmpeg = hang, .ffprobe = b.helpers.ffprobe };
    const config: video.config.Config = .{};
    var future = try testing.io.concurrent(service.convert, .{ testing.allocator, testing.io, t, b.f.path("out"), config, &items, b.ended.sink() });
    try b.ended.started.wait(testing.io);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    try b.f.expectNamesIn("out", &.{});
}

const Panel = bb.ui.panels.testing.Harness(bb.ui.panels.video.Video);

fn waitFor(h: *Panel, text: []const u8) !void {
    for (0..6000) |_| {
        try h.p.poll(testing.allocator);
        try h.run();
        if (h.drawn(text)) return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestTimedOut;
}

test "through the panel: estimate, convert, and the original goes to the trash" {
    var f: Fixture = try .init(&.{});
    const sample = try inputs.samplePath(f.arena.allocator(), "video-interlaced.mp4");
    if (!bb.fs.isFile(testing.io, sample)) {
        f.deinit();
        return error.SkipZigTest;
    }
    var helpers: inputs.Helpers = inputs.Helpers.find(&f) catch |err| {
        f.deinit();
        return err;
    };
    defer helpers.deinit();
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), sample, std.Io.Dir.cwd(), f.path("clip.mp4"), testing.io, .{});
    var h: Panel = undefined;
    h.init(f, .init(testing.allocator, .{
        .io = testing.io,
        .trash = bb.ui.panels.testing.trash,
        .temp_dir = f.root,
        .ffmpeg = .{ .ffmpeg = helpers.ffmpeg, .ffprobe = helpers.ffprobe },
    }));
    defer h.deinit();
    h.p.trash_originals = true;
    try h.give(bb.app.request.dropped, &.{"clip.mp4"});
    try waitFor(&h, "640x360 @25fps (H264)");

    try h.click("Estimate size");
    try testing.expect(h.drawn("Converting short samples\u{2026}"));
    while (h.p.work == .estimating) {
        try h.p.poll(testing.allocator);
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(h.p.session.rows.items[0].estimate != null);
    try h.f.expectNames(&.{"clip.mp4"});

    try h.run();
    try h.click("Convert 1 video, trash originals");
    try testing.expect(h.p.busy());
    try waitFor(&h, "Done");
    try testing.expect(!h.p.busy());
    try h.f.expectNames(&.{"clip.mkv"});
}
