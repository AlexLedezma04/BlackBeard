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

test encode {
    const cases = [_]struct { []const u8, bool, []const u8 }{
        .{ "/music/a b#1%", false, "file:///music/a%20b%231%25" },
        .{ "/é\\x", false, "file:///%C3%A9%5Cx" },
        .{ "C:\\My Music", true, "file:///C:/My%20Music" },
        .{ "\\\\nas\\music", true, "file://nas/music" },
    };
    for (cases) |c| {
        const got = try encode(std.testing.allocator, c[0], c[1]);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(c[2], got);
    }
}
