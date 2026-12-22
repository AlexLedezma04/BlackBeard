//! Which areas a disc has, read from `sacd_extract -P`.
const std = @import("std");
const strings = @import("../../text/strings.zig");
const helper = @import("helper.zig");
const image_zig = @import("image.zig");

pub const timeout_seconds = 30;

pub const Areas = struct {
    stereo: bool = false,
    multichannel: bool = false,
    stereo_tracks: u32 = 0,
    multichannel_tracks: u32 = 0,
};

pub const Result = union(enum) {
    sacd: Areas,
    /// No area found, or sacd_extract is missing.
    undetected,
    /// Owned.
    failed: []u8,

    pub fn deinit(self: Result, gpa: std.mem.Allocator) void {
        if (self == .failed) gpa.free(self.failed);
    }
};

pub const Parser = struct {
    areas: Areas = .{},
    /// The last track count seen: it may come before or after its area's line.
    pending: u32 = 0,
    current: ?enum { stereo, multichannel } = null,

    pub fn line(self: *Parser, text: []const u8) void {
        if (contains(text, "area information")) {
            self.pending = 0;
            self.current = null;
        }
        if (trackCount(text)) |n| self.pending = n;
        if (contains(text, "speaker config: 2") or contains(text, "speaker config:2") or contains(text, "2 channel area")) {
            self.areas.stereo = true;
            self.current = .stereo;
        }
        if (contains(text, "speaker config: 6") or contains(text, "speaker config:6") or
            contains(text, "multi channel area") or contains(text, "multichannel area") or contains(text, "multi-channel area"))
        {
            self.areas.multichannel = true;
            self.current = .multichannel;
        }
        if (self.pending > 0) switch (self.current orelse return) {
            .stereo => self.areas.stereo_tracks = self.pending,
            .multichannel => self.areas.multichannel_tracks = self.pending,
        };
    }

    pub fn finish(self: *const Parser, gpa: std.mem.Allocator, exit_code: u32, last: *const helper.LastLines) !Result {
        if (self.areas.stereo or self.areas.multichannel) return .{ .sacd = self.areas };
        if (exit_code == 0) return .undetected;
        const lines = try last.join(gpa);
        defer gpa.free(lines);
        return .{ .failed = try std.fmt.allocPrint(gpa, "IOException: sacd_extract could not read this image (exit code {d}): {s}", .{ exit_code, lines }) };
    }
};

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

/// A count too big for an i32 is ignored.
fn trackCount(text: []const u8) ?u32 {
    const key = "track count:";
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, from, key)) |at| : (from = at + 1) {
        var i = at + key.len;
        while (i < text.len and strings.isRegexSpace(text[i])) i += 1;
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == start) continue;
        return std.fmt.parseInt(u31, text[start..i], 10) catch null;
    }
    return null;
}

/// A raw image is probed through a TOC-only copy in `temp_root`.
pub fn probe(gpa: std.mem.Allocator, io: std.Io, sacd_extract: ?[]const u8, iso: []const u8, temp_root: []const u8) !Result {
    const exe = sacd_extract orelse return .undetected;
    var image = (image_zig.Image.open(io, iso) catch |err| return .{ .failed = try openFailed(gpa, iso, err) }) orelse
        return .{ .failed = try gpa.dupe(u8, "IOException: " ++ image_zig.not_sacd_message) };
    defer image.close(io);
    if (image.layout == .standard) return run(gpa, io, exe, iso);

    const dir = helper.makeTempDir(gpa, io, temp_root, "sacd_probe_") catch |err| return .{ .failed = try helper.failure(gpa, err) };
    defer gpa.free(dir);
    defer helper.deleteTree(io, dir);
    const copy = try std.fs.path.join(gpa, &.{ dir, "normalized.iso" });
    defer gpa.free(copy);
    image.writeTocOnlyCopy(gpa, io, copy) catch |err| return .{ .failed = try copyFailed(gpa, &image, err) };
    return run(gpa, io, exe, copy);
}

fn run(gpa: std.mem.Allocator, io: std.Io, exe: []const u8, iso: []const u8) !Result {
    var parser: Parser = .{};
    var last: helper.LastLines = .{ .gpa = gpa };
    defer last.deinit();
    const on_line: helper.OnLine = .{ .ctx = &parser, .line = struct {
        fn line(ctx: *anyopaque, text: []const u8) std.mem.Allocator.Error!void {
            const p: *Parser = @ptrCast(@alignCast(ctx));
            p.line(text);
        }
    }.line };
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(timeout_seconds), .clock = .awake } };
    const ran = helper.run(gpa, io, &.{ exe, "-P", "-i", iso }, timeout, on_line, &last) catch |err| switch (err) {
        error.Timeout => return .{ .failed = try std.fmt.allocPrint(gpa, "IOException: Reading the SACD table of contents timed out after {d} seconds.", .{timeout_seconds}) },
        else => return err,
    };
    return switch (ran) {
        .failed => |why| .{ .failed = why },
        .exit => |code| parser.finish(gpa, code, &last),
    };
}

/// The caller frees it.
pub fn openFailed(gpa: std.mem.Allocator, path: []const u8, err: anyerror) ![]u8 {
    if (err == error.FileNotFound) return std.fmt.allocPrint(gpa, "NoSuchFileException: {s}", .{path});
    return helper.failure(gpa, err);
}

/// The caller frees it.
pub fn copyFailed(gpa: std.mem.Allocator, image: *const image_zig.Image, err: anyerror) ![]u8 {
    if (err != error.UnexpectedEnd) return helper.failure(gpa, err);
    var buf: [96]u8 = undefined;
    return std.fmt.allocPrint(gpa, "IOException: {s}", .{image.endMessage(&buf)});
}

const testing = std.testing;

const Case = struct { name: []const u8, text: []const u8, exit: u32, want: union(enum) { sacd: Areas, undetected, failed: []const u8 } };

fn areas(stereo: bool, multichannel: bool, st: u32, mc: u32) Areas {
    return .{ .stereo = stereo, .multichannel = multichannel, .stereo_tracks = st, .multichannel_tracks = mc };
}

const cases = [_]Case{
    .{ .name = "count_first", .text = "Area Information [0]:\n\tTrack Count: 5\n\tSpeaker config: 2 Channel\n", .exit = 0, .want = .{ .sacd = areas(true, false, 5, 0) } },
    .{ .name = "type_first", .text = "Area Information [0]:\n\tSpeaker config: 6 Channel\n\tTrack Count: 3\n", .exit = 0, .want = .{ .sacd = areas(false, true, 0, 3) } },
    .{ .name = "both_areas", .text = "Area Information [0]:\nTrack Count: 4\nSpeaker config: 2 Channel\nArea Information [1]:\nArea Description: Multichannel area\nTrack Count: 9\nSpeaker config: 6 Channel\n", .exit = 0, .want = .{ .sacd = areas(true, true, 4, 9) } },
    .{ .name = "variants", .text = "AREA INFORMATION\nTRACK COUNT:12\nThis is a 2 CHANNEL AREA\narea information\ntrack count:   7\nmulti-channel area here\n", .exit = 0, .want = .{ .sacd = areas(true, true, 12, 7) } },
    .{ .name = "reset_count", .text = "Track Count: 8\nArea Information\nSpeaker config:2\n", .exit = 0, .want = .{ .sacd = areas(true, false, 0, 0) } },
    .{ .name = "no_space", .text = "speaker config:6\ntrack count:\t11\n", .exit = 0, .want = .{ .sacd = areas(false, true, 0, 11) } },
    .{ .name = "zero_count", .text = "Speaker config: 2\nTrack Count: 0\n", .exit = 0, .want = .{ .sacd = areas(true, false, 0, 0) } },
    .{ .name = "carry", .text = "Track Count: 6\nSpeaker config: 2\nSpeaker config: 6\n", .exit = 0, .want = .{ .sacd = areas(true, true, 6, 6) } },
    .{ .name = "multichannel_word", .text = "multichannel area\nTrack Count: 2\n", .exit = 0, .want = .{ .sacd = areas(false, true, 0, 2) } },
    .{ .name = "undetected", .text = "sacd_extract client\nnothing here\n", .exit = 0, .want = .undetected },
    .{ .name = "failed", .text = "line 1\n\n  line 2  \nline 3\n   \nline 4\nline 5\nline 6\n\tline 7\t\n", .exit = 3, .want = .{ .failed = "IOException: sacd_extract could not read this image (exit code 3): line 3 | line 4 | line 5 | line 6 | line 7" } },
    .{ .name = "failed_short", .text = "only one\n", .exit = 1, .want = .{ .failed = "IOException: sacd_extract could not read this image (exit code 1): only one" } },
    .{ .name = "detected_fail", .text = "Speaker config: 2\nTrack Count: 1\nboom\n", .exit = 2, .want = .{ .sacd = areas(true, false, 1, 0) } },
    .{ .name = "crlf", .text = "Area Information\r\nTrack Count: 3\r\nSpeaker config: 2 Channel\r\n", .exit = 0, .want = .{ .sacd = areas(true, false, 3, 0) } },
    .{ .name = "unicode", .text = "\u{2003}em\u{2003}\nlast\u{3000}\n", .exit = 4, .want = .{ .failed = "IOException: sacd_extract could not read this image (exit code 4): em | last" } },
};

test "the parser on each kind of output" {
    for (cases) |c| {
        var parser: Parser = .{};
        var last: helper.LastLines = .{ .gpa = testing.allocator };
        defer last.deinit();
        var it = std.mem.tokenizeAny(u8, c.text, "\r\n");
        while (it.next()) |l| {
            parser.line(l);
            try last.add(l);
        }
        const got = try parser.finish(testing.allocator, c.exit, &last);
        defer got.deinit(testing.allocator);
        switch (c.want) {
            .sacd => |want| try testing.expectEqual(want, got.sacd),
            .undetected => try testing.expect(got == .undetected),
            .failed => |want| try testing.expectEqualStrings(want, got.failed),
        }
    }
}
