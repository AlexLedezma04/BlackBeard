//! Batch Rename's rules that need no disk.
const std = @import("std");
const text = @import("../../text/root.zig");

pub const Status = enum {
    pending,
    missing_source,
    skipped,
    unchanged,
    duplicate_target,
    target_exists,
    renamed,
    failed,

    pub fn label(status: Status) []const u8 {
        return switch (status) {
            .pending => "Pending",
            .missing_source => "Missing source",
            .skipped => "Skipped",
            .unchanged => "Unchanged",
            .duplicate_target => "Duplicate target",
            .target_exists => "Target exists",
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
    status: Status = .pending,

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

/// Edits base names only. Returns how many names changed.
pub fn applyFindReplace(gpa: std.mem.Allocator, items: []Item, find: []const u8, replace: []const u8) !usize {
    var updated: usize = 0;
    for (items) |*item| {
        const original = item.new_name;
        if (text.strings.isBlank(original)) continue;

        const base = text.names.baseName(original);
        const renamed = try text.rename.renameBase(gpa, base, find, replace);
        defer gpa.free(renamed);
        const merged = try std.mem.concat(gpa, u8, &.{ renamed, text.names.extension(original) });
        text.sanitize.sanitizeInPlace(merged[0..renamed.len]);
        if (std.mem.eql(u8, merged, original)) {
            gpa.free(merged);
            continue;
        }
        item.setNewName(gpa, merged);
        item.status = .pending;
        updated += 1;
    }
    return updated;
}

/// A change of case is a move, also on file systems that ignore case.
pub fn moves(item: Item) bool {
    return !text.strings.isBlank(item.new_name) and !std.mem.eql(u8, item.new_name, item.name());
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
    if (text.strings.isBlank(item.new_name)) return .skipped;
    if (std.mem.eql(u8, item.new_name, item.name())) return .unchanged;
    if (duplicate) return .duplicate_target;
    return null;
}

const testing = std.testing;

fn makeItems(names: []const []const u8) ![]Item {
    const items = try testing.allocator.alloc(Item, names.len);
    for (items, names) |*item, n| {
        const path = try std.fs.path.join(testing.allocator, &.{ "/music", n });
        defer testing.allocator.free(path);
        item.* = try .init(testing.allocator, path);
    }
    return items;
}

fn freeItems(items: []Item) void {
    for (items) |item| item.deinit(testing.allocator);
    testing.allocator.free(items);
}

fn expectFindReplace(names: []const []const u8, find: []const u8, replace: []const u8, want: []const []const u8, want_updated: usize) !void {
    const items = try makeItems(names);
    defer freeItems(items);
    try testing.expectEqual(want_updated, try applyFindReplace(testing.allocator, items, find, replace));
    for (items, want) |item, w| try testing.expectEqualStrings(w, item.new_name);
}

test "Find/Replace: literal, case-sensitive, on the base name only" {
    try expectFindReplace(&.{ "01 song.flac", "02 song.flac" }, "song", "track", &.{ "01 track.flac", "02 track.flac" }, 2);
    try expectFindReplace(&.{"a.flac"}, "zzz", "y", &.{"a.flac"}, 0);
    try expectFindReplace(&.{ "Song.flac", "song.wav" }, "song", "tune", &.{ "Song.flac", "tune.wav" }, 1);
    try expectFindReplace(&.{"flac.flac"}, "flac", "wav", &.{"wav.flac"}, 1);
    try expectFindReplace(&.{"a.b.flac"}, ".", "_", &.{"a_b.flac"}, 1);
}

test "duplicate targets: every item moving onto the same name, in the same folder" {
    const items = try makeItems(&.{ "a1.flac", "a 1.flac", "b.flac", "a.flac" });
    defer freeItems(items);
    _ = try applyFindReplace(testing.allocator, items, "1", "");
    const dup = try duplicateTargets(testing.allocator, items);
    defer testing.allocator.free(dup);
    try testing.expectEqualSlices(bool, &.{ true, true, false, false }, dup);
}
