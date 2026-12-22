//! The audio inputs the tests share: generated ones and downloaded samples.
const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const Fixture = bb.fs.testing.Fixture;
const options = @import("test_options");
const tools = @import("tools.zig");

const Encode = struct { name: []const u8, from: []const u8, args: []const []const u8 };

const encodes = [_]Encode{
    .{ .name = "tone.mp3", .from = "tone.wav", .args = &.{ "-c:a", "libmp3lame", "-q:a", "0" } },
    .{ .name = "tone-aac.m4a", .from = "tone.wav", .args = &.{ "-c:a", "aac", "-b:a", "256k" } },
    .{ .name = "hires-alac.m4a", .from = "hires.wav", .args = &.{ "-c:a", "alac" } },
    .{ .name = "hires.flac", .from = "hires.wav", .args = &.{ "-c:a", "flac" } },
    .{ .name = "tone.wv", .from = "tone.wav", .args = &.{ "-c:a", "wavpack" } },
    .{ .name = "tone.aiff", .from = "tone.wav", .args = &.{ "-c:a", "pcm_s16le", "-f", "aiff" } },
    .{ .name = "surround51.flac", .from = "surround51.wav", .args = &.{ "-c:a", "flac" } },
    .{ .name = "surround71.flac", .from = "surround71.wav", .args = &.{ "-c:a", "flac" } },
};

pub const made = [_][]const u8{ "tone.wav", "hires.wav", "mono.wav", "surround51.wav", "surround71.wav", "tone-be.aiff", "dsd.dsf", "dsd.dff" } ++
    blk: {
        var list: [encodes.len][]const u8 = undefined;
        for (encodes, 0..) |e, i| list[i] = e.name;
        break :blk list;
    } ++ [_][]const u8{"cover.flac"};

pub const samples = [_][]const u8{ "mp3-cover.mp3", "m4a-alac.m4a", "aob-lpcm.aob", "ape-24bit-stereo.ape", "dff-dst.dff", "mlp.mlp", "ogg-opus.ogg", "ogg-vorbis.ogg" };

/// Skips the test when they are not built.
pub const Helpers = struct {
    helpers: tools.Helpers,
    ffmpeg: []const u8,
    ffprobe: []const u8,

    pub fn find(f: *Fixture) !Helpers {
        var helpers = try tools.findHelpers(f.root);
        errdefer helpers.deinit(testing.allocator);
        return .{
            .ffmpeg = helpers.path(.ffmpeg) orelse return error.SkipZigTest,
            .ffprobe = helpers.path(.ffprobe) orelse return error.SkipZigTest,
            .helpers = helpers,
        };
    }

    pub fn deinit(self: *Helpers) void {
        self.helpers.deinit(testing.allocator);
    }
};

/// Skips the test when python3 is missing.
pub fn make(f: *Fixture, ffmpeg: []const u8) !void {
    if (!tools.exitsOk(&.{ "python3", options.make_inputs, f.root })) return error.SkipZigTest;
    const a = f.arena.allocator();
    for (encodes) |e| {
        try tools.runOk(try std.mem.concat(a, []const u8, &.{ &.{ ffmpeg, "-v", "error", "-y", "-i", f.path(e.from) }, e.args, &.{f.path(e.name)} }));
    }
    const cover = try samplePath(a, "mp3-cover.mp3");
    if (bb.fs.isFile(testing.io, cover)) try tools.runOk(&.{ ffmpeg, "-v", "error", "-y", "-i", f.path("tone.wav"), "-i", cover, "-map", "0:a", "-map", "1:v", "-c:a", "flac", "-c:v", "copy", "-disposition:v", "attached_pic", f.path("cover.flac") });
}

pub fn samplePath(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ options.fixtures_dir, name });
}

pub fn all(f: *Fixture) ![]const []const u8 {
    const a = f.arena.allocator();
    var list: std.ArrayList([]const u8) = .empty;
    for (made) |name| if (bb.fs.isFile(testing.io, f.path(name))) try list.append(a, f.path(name));
    for (samples) |name| {
        const path = try samplePath(a, name);
        if (bb.fs.isFile(testing.io, path)) try list.append(a, path);
    }
    return list.items;
}
