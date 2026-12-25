//! The portable Windows app is one file, with its helpers in a zip at the end of
//! the exe. Windows only runs programs that are files, so they are unpacked.
const std = @import("std");

/// The folder with the helpers' `bin`, or null when this exe has none in it.
/// Each version has its own. The caller frees it.
pub fn unpack(gpa: std.mem.Allocator, io: std.Io, app_data: []const u8, version: []const u8) !?[]u8 {
    const exe = try std.process.openExecutable(io, .{});
    defer exe.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = exe.reader(io, &buffer);
    var entries = std.zip.Iterator.init(&reader) catch return null;

    const path = try std.fs.path.join(gpa, &.{ app_data, "BlackBeard", version });
    errdefer gpa.free(path);
    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try entries.next()) |entry| {
        const name = try entry.getFilename(&reader, &name_buf, .{});
        if (dir.statFile(io, name, .{})) |stat| {
            if (stat.size == entry.uncompressed_size) continue;
            // An earlier start was cut off.
            try dir.deleteFile(io, name);
        } else |_| {}
        try entry.extract(&reader, .{}, &name_buf, dir);
    }
    return path;
}
