//! Find and replace on a base name: literal and case-sensitive.
const std = @import("std");
const strings = @import("strings.zig");

pub fn replaceLiteral(allocator: std.mem.Allocator, source: []const u8, find: []const u8, replace: []const u8) ![]u8 {
    if (find.len == 0) return allocator.dupe(u8, source);
    return std.mem.replaceOwned(u8, allocator, source, find, replace);
}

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

/// Keeps the old base name when the result is blank.
pub fn renameBase(allocator: std.mem.Allocator, base: []const u8, find: []const u8, replace: []const u8) ![]u8 {
    const replaced = try replaceLiteral(allocator, base, find, replace);
    defer allocator.free(replaced);
    const collapsed = try collapseWhitespace(allocator, replaced);
    if (!strings.isBlank(collapsed)) return collapsed;
    allocator.free(collapsed);
    return allocator.dupe(u8, base);
}

const testing = std.testing;

test renameBase {
    const a = testing.allocator;
    const out = try renameBase(a, "01_-_Song", "_", " ");
    defer a.free(out);
    try testing.expectEqualStrings("01 - Song", out);
    const kept = try renameBase(a, "___", "_", " ");
    defer a.free(kept);
    try testing.expectEqualStrings("___", kept);
}
