const std = @import("std");
const names = @import("../text/names.zig");

pub const check = @import("check.zig");
pub const disk = @import("disk.zig");
pub const testing = @import("testing.zig");
pub const trash = @import("trash.zig");
pub const OutputDir = @import("output_dir.zig").OutputDir;

pub fn stat(io: std.Io, path: []const u8) ?std.Io.Dir.Stat {
    return std.Io.Dir.cwd().statFile(io, path, .{}) catch null;
}

/// 0 when it is not there.
pub fn size(io: std.Io, path: []const u8) u64 {
    return if (stat(io, path)) |s| s.size else 0;
}

pub fn isFile(io: std.Io, path: []const u8) bool {
    const s = stat(io, path) orelse return false;
    return s.kind == .file;
}

pub fn isDir(io: std.Io, path: []const u8) bool {
    const s = stat(io, path) orelse return false;
    return s.kind == .directory;
}

/// `folder/name`, or `folder/<base>_N<ext>` when it is taken. Creates it empty, so
/// nothing is overwritten and a job running at the same time takes another.
pub fn reserve(a: std.mem.Allocator, io: std.Io, folder: []const u8, name: []const u8) (error{OutOfMemory} || std.Io.Cancelable)![]u8 {
    var path = try std.fs.path.join(a, &.{ folder, name });
    var n: usize = 1;
    while (true) : (n += 1) {
        if (std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true })) |file| {
            file.close(io);
            return path;
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            error.Canceled => return error.Canceled,
            // ffmpeg will say why.
            else => return path,
        }
        const other = try std.fmt.allocPrint(a, "{s}_{d}{s}", .{ names.baseName(name), n, names.extension(name) });
        path = try std.fs.path.join(a, &.{ folder, other });
    }
}

/// Deletes a half-written output, also while the task is being cancelled.
pub fn discard(io: std.Io, path: []const u8) void {
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

test {
    std.testing.refAllDecls(@This());
}

test "a taken name gets _N" {
    var f: testing.Fixture = try .init(&.{ "x.wav", "x_1.wav", "x_2.wav", "y.wav" });
    defer f.deinit();
    const cases = [_][2][]const u8{ .{ "x.wav", "x_3.wav" }, .{ "y.wav", "y_1.wav" }, .{ "z.wav", "z.wav" }, .{ "z.wav", "z_1.wav" }, .{ "x_1.wav", "x_1_1.wav" } };
    for (cases) |c| {
        const path = try reserve(f.arena.allocator(), std.testing.io, f.root, c[0]);
        try std.testing.expectEqualStrings(c[1], names.fileName(path));
    }
}
