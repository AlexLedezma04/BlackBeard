//! Find and replace on a base name.
const std = @import("std");
const strings = @import("strings.zig");

pub const Edit = struct {
    find: []const u8,
    replace: []const u8 = "",
    /// Of ASCII letters only.
    ignore_case: bool = false,

    fn next(self: Edit, s: []const u8, from: usize) ?usize {
        return if (self.ignore_case) std.ascii.findIgnoreCasePos(s, from, self.find) else std.mem.indexOfPos(u8, s, from, self.find);
    }
};

pub fn collapseWhitespace(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) {
        if (strings.isRegexSpace(s[i])) {
            try out.append(allocator, ' ');
            while (i < s.len and strings.isRegexSpace(s[i])) i += 1;
        } else {
            try out.append(allocator, s[i]);
            i += 1;
        }
    }
    const trimmed = strings.trim(out.items);
    const start = @intFromPtr(trimmed.ptr) - @intFromPtr(out.items.ptr);
    std.mem.copyForwards(u8, out.items[0..trimmed.len], out.items[start..][0..trimmed.len]);
    out.shrinkRetainingCapacity(trimmed.len);
    return out.toOwnedSlice(allocator);
}

/// Keeps the old base name when `find` is not in it, or nothing would be left.
pub fn renameBase(allocator: std.mem.Allocator, base: []const u8, edit: Edit) ![]u8 {
    var replaced: std.ArrayList(u8) = .empty;
    defer replaced.deinit(allocator);
    var from: usize = 0;
    if (edit.find.len > 0) while (edit.next(base, from)) |at| {
        try replaced.appendSlice(allocator, base[from..at]);
        try replaced.appendSlice(allocator, edit.replace);
        from = at + edit.find.len;
    };
    if (from == 0) return allocator.dupe(u8, base);
    try replaced.appendSlice(allocator, base[from..]);
    const collapsed = try collapseWhitespace(allocator, replaced.items);
    if (!strings.isBlank(collapsed)) return collapsed;
    allocator.free(collapsed);
    return allocator.dupe(u8, base);
}

const testing = std.testing;

test renameBase {
    const cases = [_]struct { []const u8, Edit, []const u8 }{
        .{ "01_-_Song", .{ .find = "_", .replace = " " }, "01 - Song" },
        .{ "___", .{ .find = "_", .replace = " " }, "___" },
        .{ "a  b", .{ .find = "x" }, "a  b" },
        .{ "a  b", .{ .find = "" }, "a  b" },
        .{ "Song song", .{ .find = "SONG", .replace = "x" }, "Song song" },
        .{ "Song song", .{ .find = "SONG", .replace = "x", .ignore_case = true }, "x x" },
    };
    for (cases) |c| {
        const out = try renameBase(testing.allocator, c[0], c[1]);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(c[2], out);
    }
}
