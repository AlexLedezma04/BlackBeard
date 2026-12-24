//! What the panels get from the app at startup.
const std = @import("std");
const Ffmpeg = @import("../../tools/locate.zig").Ffmpeg;
const fs = @import("../../fs/root.zig");

pub const Env = struct {
    io: std.Io,
    /// Safe from any thread.
    wake: *const fn () void = noWake,
    trash: *const @TypeOf(fs.trash.move) = fs.trash.move,
    /// Null when ffmpeg is missing; `ffmpeg_missing` says so.
    ffmpeg: ?Ffmpeg = null,
    ffmpeg_missing: []const u8 = "",
    /// Empty when there is no config folder.
    patterns_path: []const u8 = "",
    /// Null when it is missing; `sacd_missing` says so.
    sacd_extract: ?[]const u8 = null,
    sacd_missing: []const u8 = "",
    temp_dir: []const u8 = "",
};

fn noWake() void {}
