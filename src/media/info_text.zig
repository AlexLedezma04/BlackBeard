//! Source info, like "96kHz 24bit 2ch (FLAC) ~2304kbps".
const std = @import("std");
const strings = @import("../text/strings.zig");
const MediaInfo = @import("probe.zig").MediaInfo;

pub fn write(w: *std.Io.Writer, info: MediaInfo) std.Io.Writer.Error!void {
    var buffer: [400]u8 = undefined;
    if (info.width != null and info.height != null) {
        try w.print("{d}x{d}", .{ info.width.?, info.height.? });
        if (info.frame_rate) |fps| try w.print(" @{s}fps", .{strings.formatFixed(&buffer, fps, 0)});
        if (info.codec) |c| try w.print(" ({f})", .{upper(c)});
        return;
    }
    const dsd = std.mem.startsWith(u8, info.codec orelse "", "dsd_");
    if (info.sample_rate) |sr| {
        if (sr >= 1_000_000)
            try w.print("{s}MHz", .{strings.formatFixed(&buffer, @as(f64, @floatFromInt(sr)) / 1_000_000.0, 1)})
        else
            try w.print("{d}kHz", .{sr / 1000});
    }
    if (dsd) try w.writeAll(" DSD") else if (info.bit_depth) |bd| try w.print(" {d}bit", .{bd});
    if (info.channels) |ch| try w.print(" {d}ch", .{ch});
    if (info.codec) |c| if (dsd) try w.writeAll(" (DSD)") else try w.print(" ({f})", .{upper(c)});
    if (info.bitrate) |br| if (br > 0) try w.print(" ~{d}kbps", .{br / 1000});
}

pub fn alloc(gpa: std.mem.Allocator, info: MediaInfo) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(&out.writer, info) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn upper(s: []const u8) Upper {
    return .{ .s = s };
}

const Upper = struct {
    s: []const u8,
    pub fn format(self: Upper, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.s) |c| try w.writeByte(std.ascii.toUpper(c));
    }
};
