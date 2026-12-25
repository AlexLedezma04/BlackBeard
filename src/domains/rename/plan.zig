//! The rules of Rename Files that need no disk.
const std = @import("std");
const text = @import("../../text/root.zig");

pub const Status = enum {
    pending,
    missing_source,
    unchanged,
    duplicate_target,
    target_exists,
    renamed,
    failed,

    pub fn label(status: Status) []const u8 {
        return switch (status) {
            .pending => "Will rename",
            .missing_source => "File is gone",
            .unchanged => "No change",
            .duplicate_target => "Same name twice",
            .target_exists => "Name is taken",
            .renamed => "Renamed",
            .failed => "Failed",
        };
    }
};

pub const Item = struct {
    /// Absolute and normalized. Owned.
    path: []u8,
    /// Owned.
    new_name: []u8,
    status: Status = .unchanged,

    pub fn init(gpa: std.mem.Allocator, path: []const u8) !Item {
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        return .{ .path = owned, .new_name = try gpa.dupe(u8, std.fs.path.basename(path)) };
    }

    pub fn deinit(item: Item, gpa: std.mem.Allocator) void {
        gpa.free(item.path);
        gpa.free(item.new_name);
    }

    pub fn name(item: Item) []const u8 {
        return std.fs.path.basename(item.path);
    }

    pub fn folder(item: Item) []const u8 {
        return std.fs.path.dirname(item.path) orelse "";
    }

    /// Takes ownership of `new_name`.
    pub fn setNewName(item: *Item, gpa: std.mem.Allocator, new_name: []u8) void {
        gpa.free(item.new_name);
        item.new_name = new_name;
    }
};

/// The new names `edit` gives, from the current ones. Edits base names only.
pub fn preview(gpa: std.mem.Allocator, items: []Item, edit: text.rename.Edit) !void {
    for (items) |*item| {
        const base = text.names.baseName(item.name());
        const renamed = try text.rename.renameBase(gpa, base, edit);
        defer gpa.free(renamed);
        // An odd name that is not edited stays as it is.
        if (!std.mem.eql(u8, renamed, base)) text.sanitize.sanitizeInPlace(renamed);
        item.setNewName(gpa, try std.mem.concat(gpa, u8, &.{ renamed, text.names.extension(item.name()) }));
    }
    const dup = try duplicateTargets(gpa, items);
    defer gpa.free(dup);
    for (items, dup) |*item, is_dup| item.status = decide(item.*, is_dup) orelse .pending;
}

/// How many files a run would try to move.
pub fn countMoves(items: []const Item) usize {
    var n: usize = 0;
    for (items) |item| n += @intFromBool(moves(item) and item.status != .duplicate_target);
    return n;
}

/// A change of case is a move, also on file systems that ignore case.
pub fn moves(item: Item) bool {
    return !std.mem.eql(u8, item.new_name, item.name());
}

/// The caller frees the result.
pub fn duplicateTargets(gpa: std.mem.Allocator, items: []const Item) ![]bool {
    const dup = try gpa.alloc(bool, items.len);
    @memset(dup, false);
    for (items, 0..) |a, i| {
        if (!moves(a)) continue;
        for (items[i + 1 ..], i + 1..) |b, j| {
            if (moves(b) and std.mem.eql(u8, a.folder(), b.folder()) and std.mem.eql(u8, a.new_name, b.new_name)) {
                dup[i] = true;
                dup[j] = true;
            }
        }
    }
    return dup;
}

/// Null when only the disk can tell.
pub fn decide(item: Item, duplicate: bool) ?Status {
    if (!moves(item)) return .unchanged;
    if (duplicate) return .duplicate_target;
    return null;
}
