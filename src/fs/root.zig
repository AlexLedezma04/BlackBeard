const std = @import("std");

pub const disk = @import("disk.zig");
pub const testing = @import("testing.zig");

pub fn stat(io: std.Io, path: []const u8) ?std.Io.Dir.Stat {
    return std.Io.Dir.cwd().statFile(io, path, .{}) catch null;
}

pub fn isFile(io: std.Io, path: []const u8) bool {
    const s = stat(io, path) orelse return false;
    return s.kind == .file;
}

pub fn isDir(io: std.Io, path: []const u8) bool {
    const s = stat(io, path) orelse return false;
    return s.kind == .directory;
}

test {
    std.testing.refAllDecls(@This());
}
