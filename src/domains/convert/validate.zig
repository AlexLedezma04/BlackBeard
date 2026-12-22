//! Checks before a conversion: each gives a message, or null when it passes.
const std = @import("std");
const fs = @import("../../fs/root.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const MediaInfo = @import("../../media/probe.zig").MediaInfo;
const config_zig = @import("config.zig");
const Config = config_zig.Config;

pub const Error = error{OutOfMemory};

pub const Task = struct {
    path: []const u8,
    format: AudioFormat,
    info: ?MediaInfo,
    config: Config,
};

pub fn task(arena: std.mem.Allocator, io: std.Io, t: Task) Error!?[]const u8 {
    if (try sourceFile(arena, io, t.path)) |why| return why;
    if (outputFormat(t.config.format)) |why| return why;
    if (try noUpgrade(arena, t.config, t.info)) |why| return why;
    return try lossyToLossless(arena, t);
}

pub fn sourceFile(arena: std.mem.Allocator, io: std.Io, path: []const u8) Error!?[]const u8 {
    const st = fs.stat(io, path) orelse return try std.fmt.allocPrint(arena, "Source file does not exist: {s}", .{path});
    if (st.kind != .file) return try std.fmt.allocPrint(arena, "Source path is not a file: {s}", .{path});
    std.Io.Dir.cwd().access(io, path, .{ .read = true }) catch return try std.fmt.allocPrint(arena, "Cannot read source file: {s}", .{path});
    if (st.size == 0) return try std.fmt.allocPrint(arena, "Source file is empty: {s}", .{path});
    return null;
}

pub fn outputDirectory(arena: std.mem.Allocator, io: std.Io, path: []const u8) Error!?[]const u8 {
    const st = fs.stat(io, path) orelse return try std.fmt.allocPrint(arena, "Output directory does not exist: {s}", .{path});
    if (st.kind != .directory) return try std.fmt.allocPrint(arena, "Output path is not a directory: {s}", .{path});
    std.Io.Dir.cwd().access(io, path, .{ .write = true }) catch return try std.fmt.allocPrint(arena, "Cannot write to output directory: {s}", .{path});
    return null;
}

/// Reachable when the settings were synced from a queue of these.
fn outputFormat(f: AudioFormat) ?[]const u8 {
    return switch (f) {
        .ape => "APE format is not supported as output. FFmpeg can only decode APE files, not encode to APE. Please choose another format like FLAC for lossless compression.",
        .dsf, .dff => "DSF/DFF output is only available through SACD ISO extraction. Select a standard audio format like FLAC, WAV, or MP3.",
        .ogg => "OGG output is not supported. Select a lossy format like MP3 or AAC instead.",
        .aob, .mlp => "AOB/MLP output is not supported. Select a standard audio format like FLAC, WAV, or MP3.",
        else => null,
    };
}

fn noUpgrade(arena: std.mem.Allocator, c: Config, info: ?MediaInfo) Error!?[]const u8 {
    const i = info orelse return null;
    if (c.sample_rate) |to| if (i.sample_rate) |from| if (to > from)
        return try std.fmt.allocPrint(arena, "Cannot upgrade sample rate from {d} Hz to {d} Hz. Upsampling does not improve quality. Original: {d} Hz", .{ from, to, from });
    if (c.bit_depth) |to| if (i.bit_depth) |from| if (to > from)
        return try std.fmt.allocPrint(arena, "Cannot upgrade bit depth from {d}-bit to {d}-bit. Increasing bit depth does not improve quality. Original: {d}-bit", .{ from, to, from });
    if (c.channels) |to| if (i.channels) |from| if (to > from) {
        const was = config_zig.channelsLabel(from);
        return try std.fmt.allocPrint(arena, "Cannot upmix channels from {f} to {f}. Upmixing does not improve quality. Original: {f}", .{ was, config_zig.channelsLabel(to), was });
    };
    return null;
}

/// An `.m4a` whose codec is known and is not ALAC is lossy too.
fn lossyToLossless(arena: std.mem.Allocator, t: Task) Error!?[]const u8 {
    if (!isLossySource(t) or config_zig.isLossySource(t.config.format)) return null;
    return try std.fmt.allocPrint(arena, "Converting {f} (lossy) to {f} (lossless) increases file size without improving quality. Choose a lossy output format like MP3 or AAC to preserve space, or keep the original file.", .{ upper(t.format), upper(t.config.format) });
}

fn isLossySource(t: Task) bool {
    if (config_zig.isLossySource(t.format)) return true;
    const codec = (t.info orelse return false).codec orelse return false;
    return t.format == .alac and !std.ascii.eqlIgnoreCase(codec, "alac");
}

fn upper(f: AudioFormat) Upper {
    return .{ .f = f };
}

const Upper = struct {
    f: AudioFormat,
    pub fn format(self: Upper, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.f.extension()) |c| try w.writeByte(std.ascii.toUpper(c));
    }
};
