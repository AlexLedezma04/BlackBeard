//! Convert Audio through its panel, with the real ffmpeg.
const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const Status = bb.jobs.batch.Status;
const Fixture = bb.fs.testing.Fixture;
const inputs = @import("inputs.zig");
const options = @import("test_options");
const wav = @import("wav.zig");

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
        .trash = bb.ui.panels.testing.trash,
        .ffmpeg = .{ .ffmpeg = if (hang) stuck else helpers.ffmpeg, .ffprobe = helpers.ffprobe },
    }));
    const bytes = try wav.silence(testing.allocator, 44100);
    defer testing.allocator.free(bytes);
    try h.write("One.wav", bytes);
    try h.give(bb.app.request.dropped, &.{"One.wav"});
    try h.p.analysis.group.await(testing.io);
    try h.p.poll(testing.allocator);
    try h.run();
    try testing.expect(h.p.session.rows.items[0].info != null);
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

test "Convert, then trash the original when asked" {
    var h: Panel = undefined;
    var helpers = try open(&h, false);
    defer helpers.deinit();
    defer h.deinit();
    try h.p.output.pick(testing.allocator, h.f.root);
    h.p.trash_originals = true;
    try h.p.session.setOutputName(0, "Renamed");
    try h.run();
    try h.click("Convert 1 file, trash originals");
    try waitFor(&h, "Converted 1 file.");
    try testing.expect(h.drawn("Done"));
    try h.f.expectNames(&.{"Renamed.flac"});
}

test "a file that already is what is asked for is not converted" {
    var h: Panel = undefined;
    var helpers = try open(&h, false);
    defer helpers.deinit();
    defer h.deinit();
    try h.p.session.setConfig(bb.domains.convert.config.fromSettings(.wav, null, null, null));
    h.p.trash_originals = true;
    try h.run();
    try h.click("Convert 1 file, trash originals");
    try waitFor(&h, "Failed");
    try testing.expectEqualStrings("One.wav: Already WAV with these settings, so there is nothing to convert", h.p.session.rows.items[0].state.message);
    try h.f.expectNames(&.{"One.wav"});
}

test "Cancel stops ffmpeg and keeps the source" {
    var h: Panel = undefined;
    var helpers = try open(&h, true);
    defer helpers.deinit();
    defer h.deinit();
    try h.click("Convert 1 file");
    try waitFor(&h, "10%");
    try h.click("Cancel");
    try testing.expect(!h.p.converting);
    try testing.expectEqual(Status.cancelled, h.p.session.rows.items[0].state.status);
    try testing.expect(h.drawn("Retry 1 file"));
    try h.f.expectNames(&.{ "One.wav", "hang_ffmpeg" });
}
