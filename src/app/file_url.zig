//! The `file://` address of a path, for the system to open.
const std = @import("std");
const builtin = @import("builtin");

/// The caller frees it.
pub fn alloc(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}![:0]u8 {
    return encode(gpa, path, builtin.os.tag == .windows);
}

fn encode(gpa: std.mem.Allocator, path: []const u8, windows: bool) error{OutOfMemory}![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // `\\server\share` has its own slashes, `C:\` none.
    const share = windows and std.mem.startsWith(u8, path, "\\\\");
    try out.appendSlice(gpa, if (share) "file:" else if (windows) "file:///" else "file://");
    for (path) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '-', '_', '.', '~' => try out.append(gpa, b),
        else => if (windows and (b == '\\' or b == ':'))
            try out.append(gpa, if (b == '\\') '/' else ':')
        else
            try out.print(gpa, "%{X:0>2}", .{b}),
    };
    return out.toOwnedSliceSentinel(gpa, 0);
}
