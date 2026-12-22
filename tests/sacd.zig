//! The SACD probe and extraction with our sacd_extract on generated images.
const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const sacd = bb.domains.sacd;
const options = @import("test_options");
const Fixture = bb.fs.testing.Fixture;
const tools = @import("tools.zig");
const inputs = @import("inputs.zig");

/// dsd.iso and dst.iso, and a raw 2064-byte-sector copy of each.
fn makeImages(f: *Fixture) !void {
    const argv = [_][]const u8{ "python3", options.make_test_iso, f.root };
    if (!tools.exitsOk(&argv)) return error.SkipZigTest;
    for ([_][]const u8{ "dsd", "dst" }) |name| {
        const a = f.arena.allocator();
        const data = try f.read(try std.fmt.allocPrint(a, "{s}.iso", .{name}));
        var raw: std.ArrayList(u8) = .empty;
        for (0..data.len / 2048) |s| {
            for (0..12) |i| try raw.append(a, @truncate(0xA0 + ((s + i) & 15)));
            try raw.appendSlice(a, data[s * 2048 ..][0..2048]);
            try raw.appendNTimes(a, 0xEE, 4);
        }
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}_raw.iso", .{name}), .data = raw.items });
    }
}

const dsd_files = [_][2][]const u8{
    .{ "Café Disc/6ch/01 - Track 1 - Façade.dsf", "97ae80e4db49433b1c1538c5130f60edc2c1acd077c543791d3acb3c156bb796" },
    .{ "Café Disc/6ch/02 - Track 2 - Façade.dsf", "21c6c98707dcb4a412a7f4e62580e921876de4beb3f4082b358b5947295dcf49" },
    .{ "Café Disc/Stereo/01 - Track 1 - Façade.dsf", "8c7c7ed081f3e7aaebd03490a7291c1f1b9a5f5048b316cde0d08f5c06345540" },
    .{ "Café Disc/Stereo/02 - Track 2 - Façade.dsf", "230482d37f79399c7836884907c02ab5c9b66bb06ed943cd974a81823e787bd0" },
};
const dst_files = [_][2][]const u8{
    .{ "DST Test/01 - 日本語テスト1.dsf", "8581a603b2b9609796b2c40812e2e7f0e9a4b305342fbdfe8a72181b3ca6de85" },
    .{ "DST Test/02 - 日本語テスト2.dsf", "386b67b0c8eceaef0dcfcb79f6e8a065cd04456f4ead678c431c31b6b8937290" },
};

const Status = struct {
    lines: std.ArrayList([]u8) = .empty,
    a: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,

    fn sink(self: *Status) sacd.extract.Sink {
        return .{ .ctx = self, .status = add };
    }

    fn add(ctx: *anyopaque, text: []const u8) void {
        const self: *Status = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.lines.append(self.a, self.a.dupe(u8, text) catch return) catch {};
    }
};

fn expectTree(f: *Fixture, out: []const u8, base: []const u8, files: []const [2][]const u8) !void {
    const a = f.arena.allocator();
    for (files) |file| {
        const data = try f.read(try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ out, base, file[0] }));
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &hash, .{});
        try testing.expectEqualStrings(file[1], &std.fmt.bytesToHex(hash, .lower));
    }
    var dir = try f.tmp.dir.openDir(testing.io, out, .{ .iterate = true });
    defer dir.close(testing.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(testing.io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.basename, sacd.extract.temp_prefix));
        if (entry.kind == .file) count += 1;
    }
    try testing.expectEqual(files.len, count);
}

test "extraction gives the same files from standard and raw images" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    try makeImages(&f);
    const a = f.arena.allocator();
    const cases = [_]struct { iso: []const u8, mode: sacd.extract.ChannelMode, files: []const [2][]const u8 }{
        .{ .iso = "dsd", .mode = .both, .files = &dsd_files },
        .{ .iso = "dsd_raw", .mode = .both, .files = &dsd_files },
        .{ .iso = "dsd", .mode = .stereo, .files = dsd_files[2..] },
        .{ .iso = "dsd", .mode = .multichannel, .files = dsd_files[0..2] },
        .{ .iso = "dst", .mode = .both, .files = &dst_files },
        .{ .iso = "dst_raw", .mode = .stereo, .files = &dst_files },
    };
    for (cases, 0..) |c, k| {
        const out = try std.fmt.allocPrint(a, "out{d}", .{k});
        try f.tmp.dir.createDirPath(testing.io, out);
        var status: Status = .{ .a = a };
        const iso = f.path(try std.fmt.allocPrint(a, "{s}.iso", .{c.iso}));
        const outcome = try sacd.extract.extract(testing.allocator, testing.io, options.sacd_extract, iso, f.path(out), c.mode, status.sink());
        defer outcome.deinit(testing.allocator);
        try testing.expectEqual(c.files.len, outcome.done.len);
        try expectTree(&f, out, c.iso, c.files);
        if (std.mem.endsWith(u8, c.iso, "_raw")) {
            try testing.expectEqualStrings("Converting raw 2064-byte-sector image to a standard ISO...", status.lines.items[0]);
        }
    }
}

test "sacd_extract runs in a folder with accents" {
    var f: Fixture = try .init(&.{"Música 日本/x"});
    defer f.deinit();
    try makeImages(&f);
    const Lines = struct {
        fn ignore(_: *anyopaque, _: bb.proc.run.Stream, _: []const u8) std.mem.Allocator.Error!void {}
    };
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, options.sacd_extract, f.arena.allocator());
    const argv = [_][]const u8{ exe, "-P", "-i", f.path("dsd.iso") };
    const term = try bb.proc.run.run(testing.allocator, testing.io, .{ .argv = &argv, .cwd = f.path("Música 日本") }, .{ .ctx = undefined, .line = Lines.ignore });
    try testing.expectEqualDeep(bb.proc.run.Term{ .exited = 0 }, term);
}

test "a failing sacd_extract fails with its last lines; the temp folder goes" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    try makeImages(&f);
    try f.tmp.dir.createDirPath(testing.io, "out");
    var status: Status = .{ .a = f.arena.allocator() };
    // The stand-in does not know the command "-2", so it exits with 2.
    const outcome = try sacd.extract.extract(testing.allocator, testing.io, options.child, f.path("dsd.iso"), f.path("out"), .stereo, status.sink());
    defer outcome.deinit(testing.allocator);
    try testing.expectEqualStrings("IOException: sacd_extract failed with exit code 2: unknown command", outcome.failed);
    try f.expectNamesIn("out", &.{});
}

test "cancelling kills sacd_extract and deletes the temp folder" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    try makeImages(&f);
    try f.tmp.dir.createDirPath(testing.io, "out");
    const sleeper = f.path("sleep_sacd_extract");
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), options.child, std.Io.Dir.cwd(), sleeper, testing.io, .{});

    const Ready = struct {
        event: std.Io.Event = .unset,
        fn status(ctx: *anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, text, "ready")) self.event.set(testing.io);
        }
    };
    var ready: Ready = .{};
    const Job = struct {
        fn run(io: std.Io, exe: []const u8, iso: []const u8, out: []const u8, sink: sacd.extract.Sink) !sacd.extract.Outcome {
            return sacd.extract.extract(testing.allocator, io, exe, iso, out, .stereo, sink);
        }
    };
    var future = try testing.io.concurrent(Job.run, .{ testing.io, sleeper, f.path("dsd.iso"), f.path("out"), sacd.extract.Sink{ .ctx = &ready, .status = Ready.status } });
    try ready.event.wait(testing.io);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    try f.expectNamesIn("out", &.{});
}

test "extracted files are converted next to where they are, and stay" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var helpers: inputs.Helpers = try .find(&f);
    defer helpers.deinit();
    try makeImages(&f);
    try f.tmp.dir.createDirPath(testing.io, "out");
    var status: Status = .{ .a = f.arena.allocator() };
    const outcome = try sacd.extract.extract(testing.allocator, testing.io, options.sacd_extract, f.path("dsd.iso"), f.path("out"), .both, status.sink());
    defer outcome.deinit(testing.allocator);

    const ffmpeg: bb.domains.convert.service.Tools = .{ .ffmpeg = helpers.ffmpeg, .ffprobe = helpers.ffprobe };
    const converted = try sacd.convert.convert(testing.allocator, testing.io, ffmpeg, .{ .format = .flac, .sample_rate = 88200, .bit_depth = 24 }, outcome.done, status.sink());
    defer converted.deinit(testing.allocator);
    try testing.expectEqual(null, converted.failure);
    try testing.expectEqual(dsd_files.len, converted.done);
    for (outcome.done) |dsf| {
        try testing.expect(bb.fs.isFile(testing.io, dsf));
        const flac = try std.mem.concat(f.arena.allocator(), u8, &.{ dsf[0 .. dsf.len - 3], "flac" });
        const info = (try bb.media.probe.analyze(f.arena.allocator(), testing.io, helpers.ffprobe, flac)).info;
        try testing.expectEqual(@as(?u32, 88200), info.sample_rate);
        try testing.expectEqual(@as(?u32, 24), info.bit_depth);
        try testing.expectEqual(@as(?u32, if (std.mem.indexOf(u8, dsf, "6ch") != null) 6 else 2), info.channels);
    }

    // The source is DSD64, so a higher rate is refused, and the first reason kept.
    const refused = try sacd.convert.convert(testing.allocator, testing.io, ffmpeg, .{ .format = .flac, .sample_rate = 384000 }, outcome.done, status.sink());
    defer refused.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), refused.done);
    try testing.expect(std.mem.indexOf(u8, refused.failure.?, "Cannot upgrade sample rate") != null);
}
