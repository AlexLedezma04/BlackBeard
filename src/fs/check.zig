//! Checks before a conversion: each gives a message, or null when it passes.
const std = @import("std");
const fs = @import("root.zig");

pub fn sourceFile(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!?[]const u8 {
    const st = fs.stat(io, path) orelse return try std.fmt.allocPrint(arena, "Source file does not exist: {s}", .{path});
    if (st.kind != .file) return try std.fmt.allocPrint(arena, "Source path is not a file: {s}", .{path});
    std.Io.Dir.cwd().access(io, path, .{ .read = true }) catch return try std.fmt.allocPrint(arena, "Cannot read source file: {s}", .{path});
    if (st.size == 0) return try std.fmt.allocPrint(arena, "Source file is empty: {s}", .{path});
    return null;
}

pub fn outputDirectory(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!?[]const u8 {
    const st = fs.stat(io, path) orelse return try std.fmt.allocPrint(arena, "Output directory does not exist: {s}", .{path});
    if (st.kind != .directory) return try std.fmt.allocPrint(arena, "Output path is not a directory: {s}", .{path});
    std.Io.Dir.cwd().access(io, path, .{ .write = true }) catch return try std.fmt.allocPrint(arena, "Cannot write to output directory: {s}", .{path});
    return null;
}
