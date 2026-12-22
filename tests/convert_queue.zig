//! The Audio Formatter from adding files to deleting originals, first without the
//! UI, then through the panel.
const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const convert = bb.domains.convert;
const service = convert.service;
const probe = bb.media.probe;
const Fixture = bb.fs.testing.Fixture;
const inputs = @import("inputs.zig");
const options = @import("test_options");
const wav = @import("wav.zig");

const Analyzed = struct {
    mutex: std.Io.Mutex = .init,
    infos: [2]probe.MediaInfo = .{ .{}, .{} },
    codecs: [2]?[]u8 = @splat(null),
    failed: bool = false,

    fn deinit(self: *Analyzed) void {
        for (self.codecs) |c| if (c) |s| testing.allocator.free(s);
    }

    fn send(ctx: *anyopaque, index: usize, result: probe.Result) void {
        const self: *Analyzed = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        switch (result) {
            .info => |info| {
                const codec = testing.allocator.dupe(u8, info.codec orelse "") catch @panic("OOM");
                self.codecs[index] = codec;
                var copy = info;
                copy.codec = codec;
                self.infos[index] = copy;
            },
            .failed => self.failed = true,
        }
    }
};

const Recorder = struct {
    statuses: [2]service.Status = @splat(.pending),

    fn sink(self: *Recorder) service.Sink {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, event: service.Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        switch (event) {
            .status => |s| self.statuses[s.index] = s.status,
            .progress => {},
        }
    }
};

fn expectFlac(ffprobe: []const u8, path: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const info = switch (try probe.analyze(arena.allocator(), testing.io, ffprobe, path)) {
        .info => |i| i,
        .failed => |why| {
            std.debug.print("{s}: {s}\n", .{ path, why });
            return error.ProbeFailed;
        },
    };
    try testing.expectEqualStrings("flac", info.codec.?);
    try testing.expectEqual(@as(?u32, 44100), info.sample_rate);
    try testing.expectEqual(@as(?u32, 16), info.bit_depth);
    try testing.expectEqual(@as(?u32, 2), info.channels);
}

test "a queue converts to the settings' format and deletes its sources" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var helpers: inputs.Helpers = try .find(&f);
    defer helpers.deinit();
    const bytes = try wav.silence(testing.allocator, 44100);
    defer testing.allocator.free(bytes);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "One.wav", .data = bytes });
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "Two.wav", .data = bytes });
    try f.tmp.dir.createDirPath(testing.io, "out");

    const paths = [_][]const u8{ f.path("One.wav"), f.path("Two.wav") };
    var analyzed: Analyzed = .{};
    defer analyzed.deinit();
    try service.analyzeAll(testing.allocator, testing.io, helpers.ffprobe, &paths, .{ .ctx = &analyzed, .send = Analyzed.send });
    try testing.expect(!analyzed.failed);

    var session: convert.session.Session = .init(testing.allocator, f.root);
    defer session.deinit();
    for (paths, analyzed.infos) |path, info| try testing.expectEqual(null, try session.add(path, info));
    try testing.expectEqual(convert.config.Config{ .format = .wav, .sample_rate = 44100, .bit_depth = 16, .channels = 2 }, session.config);

    const out = f.path("out");
    try session.setOutputDir(out);
    const refused = (try session.prepare(testing.io)).?;
    try testing.expectEqualStrings(convert.queue.no_op_title, refused.title);

    session.config = convert.config.fromSettings(.flac, 44100, 16, 2);
    try session.setOutputName(0, "Renamed");
    try testing.expectEqual(null, try session.prepare(testing.io));

    const items = try session.items(testing.allocator);
    defer testing.allocator.free(items);
    var rec: Recorder = .{};
    try testing.expectEqual(null, try service.convert(testing.allocator, testing.io, .{ .ffmpeg = helpers.ffmpeg, .ffprobe = helpers.ffprobe }, out, session.config, items, rec.sink()));
    for (session.rows.items, rec.statuses) |*row, status| row.status = status;
    try testing.expectEqualSlices(service.Status, &.{ .completed, .completed }, &rec.statuses);
    try f.expectNamesIn("out", &.{ "Renamed.flac", "Two.flac" });
    try expectFlac(helpers.ffprobe, f.path("out/Renamed.flac"));
    try expectFlac(helpers.ffprobe, f.path("out/Two.flac"));

    const statuses = try session.statuses(testing.allocator);
    defer testing.allocator.free(statuses);
    const sum = try service.summary(testing.allocator, statuses, out);
    defer testing.allocator.free(sum.text);
    try testing.expectEqualStrings("Conversion complete", sum.header);

    try testing.expectEqual(null, try service.deleteOriginals(testing.allocator, testing.io, items, statuses));
    try f.expectNames(&.{"out"});
    try f.expectNamesIn("out", &.{ "Renamed.flac", "Two.flac" });
}

const Panel = bb.ui.panels.testing.Harness(bb.ui.panels.convert.Convert);

/// Drops One.wav on the panel and picks FLAC. `hang`: an ffmpeg that never ends.
fn open(h: *Panel, hang: bool) !inputs.Helpers {
    var f: Fixture = try .init(&.{});
    errdefer f.deinit();
    var helpers: inputs.Helpers = try .find(&f);
    errdefer helpers.deinit();
    const stuck = f.path("hang_ffmpeg");
    if (hang) try std.Io.Dir.copyFile(std.Io.Dir.cwd(), options.child, std.Io.Dir.cwd(), stuck, testing.io, .{});

    h.init(f, .init(testing.allocator, .{
        .io = testing.io,
        .home_dir = f.root,
        .ffmpeg = .{ .ffmpeg = if (hang) stuck else helpers.ffmpeg, .ffprobe = helpers.ffprobe },
    }));
    const bytes = try wav.silence(testing.allocator, 44100);
    defer testing.allocator.free(bytes);
    try h.write("One.wav", bytes);
    try h.give(bb.app.request.dropped, &.{"One.wav"});
    try waitFor(h, "Pending");
    h.p.settings.format.selected = 3;
    h.p.settings.format.changed = true;
    try h.run();
    return helpers;
}

/// At most 10 s.
fn waitFor(h: *Panel, text: []const u8) !void {
    for (0..1000) |_| {
        try h.p.poll(testing.allocator);
        try h.run();
        if (h.drawn(text)) return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestTimedOut;
}

test "the panel: Cancel stops ffmpeg and keeps the source" {
    var h: Panel = undefined;
    var helpers = try open(&h, true);
    defer helpers.deinit();
    defer h.deinit();
    try h.click("Start Batch Conversion");
    try waitFor(&h, "10%");
    try h.click("Cancel");
    try testing.expect(!h.p.converting);
    try testing.expectEqual(service.Status.cancelled, h.p.session.rows.items[0].status);
    try testing.expect(!h.p.alerts.open());
    try h.f.expectNames(&.{ "One.wav", "hang_ffmpeg" });
}
