//! Extracts an SACD's areas to DSF files through a temp folder, which is always
//! deleted. Runs on a worker thread; cancelling kills sacd_extract.
const std = @import("std");
const helper = @import("helper.zig");
const image_zig = @import("image.zig");
const probe = @import("probe.zig");
const names = @import("../../text/names.zig");
const fs = @import("../../fs/root.zig");

pub const ChannelMode = enum {
    stereo,
    multichannel,
    both,

    fn includes(self: ChannelMode, area: Area) bool {
        return switch (self) {
            .both => true,
            .stereo => area == .stereo,
            .multichannel => area == .multichannel,
        };
    }
};

const Area = enum {
    stereo,
    multichannel,

    fn flag(self: Area) []const u8 {
        return switch (self) {
            .stereo => "-2",
            .multichannel => "-m",
        };
    }
};

const format_flag = "-s";
pub const temp_prefix = ".sacd-extract-";
const normalized_name = "normalized.iso";

/// Called on the extracting thread; `text` is valid only during the call.
pub const Sink = struct {
    ctx: *anyopaque,
    status: *const fn (ctx: *anyopaque, text: []const u8) void,
};

/// Free with `deinit`.
pub const Outcome = union(enum) {
    /// The paths of the files.
    done: []const []const u8,
    failed: []u8,

    pub fn deinit(self: Outcome, gpa: std.mem.Allocator) void {
        switch (self) {
            .done => |files| {
                for (files) |f| gpa.free(f);
                gpa.free(files);
            },
            .failed => |why| gpa.free(why),
        }
    }
};

pub fn args(exe: []const u8, area: Area, iso: []const u8, out: []const u8) [8][]const u8 {
    return .{ exe, area.flag(), format_flag, "-c", "-i", iso, "-y", out };
}

/// Writes into `<out_dir>/<iso base name>/`; `out_dir` must exist.
pub fn extract(gpa: std.mem.Allocator, io: std.Io, exe: []const u8, iso: []const u8, out_dir: []const u8, mode: ChannelMode, sink: Sink) error{ OutOfMemory, Canceled }!Outcome {
    return run(gpa, io, exe, iso, out_dir, mode, sink) catch |err| .{ .failed = try helper.failure(gpa, err) };
}

fn run(gpa: std.mem.Allocator, io: std.Io, exe: []const u8, iso: []const u8, out_dir: []const u8, mode: ChannelMode, sink: Sink) !Outcome {
    const temp = try helper.makeTempDir(gpa, io, out_dir, temp_prefix);
    defer gpa.free(temp);
    defer helper.deleteTree(io, temp);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    if (!fs.isFile(io, iso)) return failed(gpa, "IllegalArgumentException: SACD ISO file does not exist: {s}", .{iso});
    var image = (image_zig.Image.open(io, iso) catch |err| return .{ .failed = try probe.openFailed(gpa, iso, err) }) orelse
        return failed(gpa, "IOException: {s}", .{image_zig.not_sacd_message});
    defer image.close(io);

    // sacd_extract reads only 2048-byte sectors.
    var source = iso;
    const normalized = image.layout != .standard;
    if (normalized) {
        if (try image_zig.checkSpace(gpa, &image, temp)) |why| {
            defer gpa.free(why);
            return failed(gpa, "IOException: {s}", .{why});
        }
        const converting = try std.fmt.allocPrint(a, "Converting {s} image to a standard ISO...", .{image.layout.description()});
        sink.status(sink.ctx, converting);
        source = try std.fs.path.join(a, &.{ temp, normalized_name });
        image.writeStandardCopy(gpa, io, source) catch |err| return .{ .failed = try probe.copyFailed(gpa, &image, err) };
    }

    for (std.enums.values(Area)) |area| {
        if (!mode.includes(area)) continue;
        const out = try std.fs.path.join(a, &.{ temp, @tagName(area) });
        try std.Io.Dir.cwd().createDirPath(io, out);
        if (try runArea(gpa, io, &args(exe, area, source, out), sink)) |why| return .{ .failed = why };
    }
    if (normalized) std.Io.Dir.cwd().deleteFile(io, source) catch {};

    const found = try collect(a, io, temp);
    if (found.len == 0) return failed(gpa, "IOException: sacd_extract finished but produced no audio files (looked for .dsf, .dff)", .{});

    const target = try std.fs.path.join(a, &.{ out_dir, names.baseName(std.fs.path.basename(iso)) });
    var files: std.ArrayList([]const u8) = try .initCapacity(gpa, found.len);
    errdefer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }
    for (found) |rel| files.appendAssumeCapacity(try gpa.dupe(u8, try moveOut(a, io, temp, rel, target)));
    return .{ .done = try files.toOwnedSlice(gpa) };
}

fn runArea(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, sink: Sink) !?[]u8 {
    var last: helper.LastLines = .{ .gpa = gpa };
    defer last.deinit();
    const on_line: helper.OnLine = .{ .ctx = @constCast(&sink), .line = struct {
        fn line(ctx: *anyopaque, text: []const u8) std.mem.Allocator.Error!void {
            const s: *const Sink = @ptrCast(@alignCast(ctx));
            s.status(s.ctx, text);
        }
    }.line };
    // No time limit: decoding DST can take long.
    const ran = helper.run(gpa, io, argv, .none, on_line, &last) catch |err| switch (err) {
        error.Timeout => unreachable,
        else => return err,
    };
    switch (ran) {
        .failed => |why| return why,
        .exit => |code| {
            if (code == 0) return null;
            const lines = try last.join(gpa);
            defer gpa.free(lines);
            return try std.fmt.allocPrint(gpa, "IOException: sacd_extract failed with exit code {d}: {s}", .{ code, lines });
        },
    }
}

/// Paths relative to `temp`.
fn collect(a: std.mem.Allocator, io: std.Io, temp: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, temp, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var found: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.basename, ".dsf") and !std.ascii.endsWithIgnoreCase(entry.basename, ".dff")) continue;
        try found.append(a, try a.dupe(u8, entry.path));
    }
    return found.items;
}

/// Drops the area's folder from `rel` and replaces a file already there.
/// Returns the new path.
fn moveOut(a: std.mem.Allocator, io: std.Io, temp: []const u8, rel: []const u8, target: []const u8) ![]const u8 {
    const sub = if (std.mem.indexOfScalar(u8, rel, std.fs.path.sep)) |i| rel[i + 1 ..] else rel;
    const from = try std.fs.path.join(a, &.{ temp, rel });
    const to = try std.fs.path.join(a, &.{ target, sub });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, std.fs.path.dirname(to).?);
    try cwd.rename(from, cwd, to, io);
    return to;
}

fn failed(gpa: std.mem.Allocator, comptime fmt: []const u8, args_: anytype) !Outcome {
    return .{ .failed = try std.fmt.allocPrint(gpa, fmt, args_) };
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;

test "files move out of the area folder into the ISO's base name" {
    var f: Fixture = try .init(&.{ "t/stereo/Album/Stereo/01.dsf", "t/multichannel/Album/6ch/01.DSF", "t/stereo/note.txt", "t/top.dff" });
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try collect(a, testing.io, f.path("t"));
    try testing.expectEqual(@as(usize, 3), found.len);
    for (found) |rel| _ = try moveOut(a, testing.io, f.path("t"), rel, f.path("out/Disc"));
    try testing.expect(fs.isFile(testing.io, f.path("out/Disc/Album/Stereo/01.dsf")));
    try testing.expect(fs.isFile(testing.io, f.path("out/Disc/Album/6ch/01.DSF")));
    try testing.expect(fs.isFile(testing.io, f.path("out/Disc/top.dff")));
}
