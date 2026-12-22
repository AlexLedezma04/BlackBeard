//! File name parts. A leading dot starts no extension: ".hidden" has none.
const std = @import("std");

fn dotIndex(name: []const u8) ?usize {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    return if (dot > 0) dot else null;
}

pub fn baseName(name: []const u8) []const u8 {
    return if (dotIndex(name)) |dot| name[0..dot] else name;
}

/// With its dot, or "".
pub fn extension(name: []const u8) []const u8 {
    return if (dotIndex(name)) |dot| name[dot..] else "";
}

pub fn extensionNoDot(name: []const u8) []const u8 {
    return if (dotIndex(name)) |dot| name[dot + 1 ..] else "";
}

/// Both '/' and '\' separate.
pub fn fileName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[slash + 1 ..];
}
