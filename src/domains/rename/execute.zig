//! Moves the files. The target is checked first, because a POSIX rename
//! overwrites it.
const std = @import("std");
const plan = @import("plan.zig");
const fs = @import("../../fs/root.zig");

pub const Summary = struct { renamed: usize = 0, skipped: usize = 0, failed: usize = 0 };

/// A failed move is the item's status, not an error.
pub fn run(gpa: std.mem.Allocator, io: std.Io, items: []plan.Item) !Summary {
    const dup = try plan.duplicateTargets(gpa, items);
    defer gpa.free(dup);

    var summary: Summary = .{};
    for (items, dup) |*item, is_dup| {
        item.status = try moveItem(gpa, io, item, is_dup);
        switch (item.status) {
            .renamed => summary.renamed += 1,
            .skipped, .unchanged => summary.skipped += 1,
            else => summary.failed += 1,
        }
    }
    return summary;
}

fn moveItem(gpa: std.mem.Allocator, io: std.Io, item: *plan.Item, duplicate: bool) !plan.Status {
    const source = fs.stat(io, item.path) orelse return .missing_source;
    if (plan.decide(item.*, duplicate)) |status| return status;

    const target = try std.fs.path.join(gpa, &.{ item.folder(), item.new_name });
    if (targetTaken(io, target, source.inode)) {
        gpa.free(target);
        return .target_exists;
    }
    std.Io.Dir.renameAbsolute(item.path, target, io) catch {
        gpa.free(target);
        return .failed;
    };
    gpa.free(item.path);
    item.path = target;
    return .renamed;
}

/// A target with the source's inode is the source itself: only its case changes.
fn targetTaken(io: std.Io, target: []const u8, source_inode: std.Io.File.INode) bool {
    const existing = fs.stat(io, target) orelse return false;
    return existing.inode != source_inode;
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;

fn makeItems(f: *Fixture, names: []const []const u8) ![]plan.Item {
    const items = try testing.allocator.alloc(plan.Item, names.len);
    for (items, names) |*item, name| item.* = try .init(testing.allocator, f.path(name));
    return items;
}

fn freeItems(items: []plan.Item) void {
    for (items) |item| item.deinit(testing.allocator);
    testing.allocator.free(items);
}

fn rename(item: *plan.Item, new_name: []const u8) !void {
    item.setNewName(testing.allocator, try testing.allocator.dupe(u8, new_name));
}

test "literal replace: both renamed, contents kept, item names follow" {
    var f: Fixture = try .init(&.{ "a.flac", "b.flac" });
    defer f.deinit();
    const items = try makeItems(&f, &.{ "a.flac", "b.flac" });
    defer freeItems(items);
    try rename(&items[0], "x.flac");
    try rename(&items[1], "y.flac");

    const summary = try run(testing.allocator, testing.io, items);
    try testing.expectEqual(Summary{ .renamed = 2, .skipped = 0, .failed = 0 }, summary);
    try testing.expectEqual(plan.Status.renamed, items[0].status);
    try testing.expectEqual(plan.Status.renamed, items[1].status);
    try testing.expectEqualStrings("x.flac", items[0].name());
    try testing.expectEqualStrings("y.flac", items[1].name());
    try f.expectNames(&.{ "x.flac", "y.flac" });
    try testing.expectEqualStrings("a.flac", try f.read("x.flac"));
}

test "duplicate targets fail and leave the files untouched" {
    var f: Fixture = try .init(&.{ "a1.flac", "a 1.flac", "b.flac" });
    defer f.deinit();
    const items = try makeItems(&f, &.{ "a1.flac", "a 1.flac", "b.flac" });
    defer freeItems(items);
    try rename(&items[0], "a.flac");
    try rename(&items[1], "a.flac");

    const summary = try run(testing.allocator, testing.io, items);
    try testing.expectEqual(plan.Status.duplicate_target, items[0].status);
    try testing.expectEqual(plan.Status.duplicate_target, items[1].status);
    try testing.expectEqual(plan.Status.unchanged, items[2].status);
    try testing.expectEqual(Summary{ .renamed = 0, .skipped = 1, .failed = 2 }, summary);
    try f.expectNames(&.{ "a 1.flac", "a1.flac", "b.flac" });
}

test "an existing target is never overwritten" {
    var f: Fixture = try .init(&.{ "a.flac", "b.flac" });
    defer f.deinit();
    const items = try makeItems(&f, &.{"a.flac"});
    defer freeItems(items);
    try rename(&items[0], "b.flac");

    _ = try run(testing.allocator, testing.io, items);
    try testing.expectEqual(plan.Status.target_exists, items[0].status);
    try f.expectNames(&.{ "a.flac", "b.flac" });
    try testing.expectEqualStrings("a.flac", try f.read("a.flac"));
    try testing.expectEqualStrings("b.flac", try f.read("b.flac"));
}

test "a chain runs in list order: the first waits for the second to move" {
    var f: Fixture = try .init(&.{ "a.flac", "b.flac" });
    defer f.deinit();
    const items = try makeItems(&f, &.{ "a.flac", "b.flac" });
    defer freeItems(items);
    try rename(&items[0], "b.flac");
    try rename(&items[1], "c.flac");

    _ = try run(testing.allocator, testing.io, items);
    try testing.expectEqual(plan.Status.target_exists, items[0].status);
    try testing.expectEqual(plan.Status.renamed, items[1].status);
    try f.expectNames(&.{ "a.flac", "c.flac" });
}

test "a change of case alone is renamed on every file system" {
    var f: Fixture = try .init(&.{"Song.flac"});
    defer f.deinit();
    const items = try makeItems(&f, &.{"Song.flac"});
    defer freeItems(items);
    try rename(&items[0], "song.flac");

    _ = try run(testing.allocator, testing.io, items);
    try testing.expectEqual(plan.Status.renamed, items[0].status);
    try f.expectNames(&.{"song.flac"});
}
