//! The audio panels with the real ffmpeg, from a drop to the originals in the trash.
const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const panels = bb.ui.panels;
const Fixture = bb.fs.testing.Fixture;
const inputs = @import("inputs.zig");
const wav = @import("wav.zig");

/// Drops the files on the panel, and waits until they are read.
fn open(h: anytype, comptime Panel: type, files: []const [2][]const u8, drop: []const []const u8) !inputs.Helpers {
    var f: Fixture = try .init(&.{});
    errdefer f.deinit();
    var helpers: inputs.Helpers = try .find(&f);
    errdefer helpers.deinit();
    h.init(f, Panel.init(testing.allocator, .{
        .io = testing.io,
        .trash = panels.testing.trash,
        .ffmpeg = .{ .ffmpeg = helpers.ffmpeg, .ffprobe = helpers.ffprobe },
    }));
    for (files) |file| try h.write(file[0], file[1]);
    h.p.trash_originals = true;
    try h.give(bb.app.request.dropped, drop);
    try h.p.analysis.group.await(testing.io);
    try h.p.poll(testing.allocator);
    try h.run();
    return helpers;
}

/// At most 10 s.
fn waitFor(h: anytype, text: []const u8) !void {
    for (0..1000) |_| {
        try h.p.poll(testing.allocator);
        try h.run();
        if (h.drawn(text)) return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestTimedOut;
}

test "Convert Audio: a bad file is skipped, and only the converted one goes to the trash" {
    const tone = try wav.silence(testing.allocator, 44100);
    defer testing.allocator.free(tone);
    var h: panels.testing.Harness(panels.convert.Convert) = undefined;
    var helpers = try open(&h, panels.convert.Convert, &.{ .{ "One.wav", tone }, .{ "fake.flac", "not audio" } }, &.{ "One.wav", "fake.flac" });
    defer helpers.deinit();
    defer h.deinit();
    try testing.expect(h.drawn("Skipped"));
    try h.p.session.setOutputName(0, "Renamed");
    try h.run();
    try h.click("Convert 1 file, trash originals");
    try waitFor(&h, "Converted 1 file.");
    try h.f.expectNames(&.{ "Renamed.mp3", "fake.flac" });
}

test "Split Album: bad CUE files are skipped, and only the split album goes to the trash" {
    const tone = try wav.silence(testing.allocator, 6 * 44100);
    defer testing.allocator.free(tone);
    const tracks = "TRACK 01 AUDIO\nTITLE \"One\"\nINDEX 01 00:00:00\nTRACK 02 AUDIO\nTITLE \"Two\"\nINDEX 01 00:03:00\n";
    var h: panels.testing.Harness(panels.cue.Cue) = undefined;
    var helpers = try open(&h, panels.cue.Cue, &.{
        .{ "album.wav", tone },
        .{ "album.cue", "FILE \"album.wav\" WAVE\n" ++ tracks },
        .{ "fake.flac", "not audio" },
        .{ "fake.cue", "FILE \"fake.flac\" WAVE\n" ++ tracks },
        .{ "short.wav", tone[0 .. 44 + 44100 * 4] },
        .{ "short.cue", "FILE \"short.wav\" WAVE\n" ++ tracks },
        .{ "text.cue", "hello" },
        .{ "parts.cue", "FILE \"album.wav\" WAVE\nFILE \"short.wav\" WAVE\n" ++ tracks },
    }, &.{ "album.cue", "fake.cue", "short.cue", "text.cue", "parts.cue" });
    defer helpers.deinit();
    defer h.deinit();
    const said = h.p.notice.shown().text;
    for ([_][]const u8{ "Skipped text.cue: ", "Skipped parts.cue: " }) |s| try testing.expect(std.mem.indexOf(u8, said, s) != null);
    const want = [_]bb.jobs.batch.Status{ .pending, .pending, .skipped, .skipped, .skipped, .skipped };
    for (want, h.p.session.rows.items) |status, row| try testing.expectEqual(status, row.state.status);

    try h.click("Split 2 tracks, trash originals");
    try waitFor(&h, "Split 2 tracks.");
    try h.f.expectNames(&.{ "album 01 - One.wav", "album 02 - Two.wav", "fake.cue", "fake.flac", "parts.cue", "short.cue", "short.wav", "text.cue" });
}
