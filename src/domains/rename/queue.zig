//! The files waiting to be renamed.
const std = @import("std");
const plan = @import("plan.zig");
const fs = @import("../../fs/root.zig");

pub const Queue = struct {
    items: std.ArrayList(plan.Item) = .empty,

    pub fn deinit(self: *Queue, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.items.deinit(gpa);
    }

    /// Returns how many were skipped: not a regular file, or already queued.
    pub fn add(self: *Queue, gpa: std.mem.Allocator, io: std.Io, paths: []const []const u8) !usize {
        var skipped: usize = 0;
        for (paths) |path| {
            const normalized = try std.fs.path.resolveAlloc(gpa, &.{path});
            defer gpa.free(normalized);
            if (self.contains(normalized) or !fs.isFile(io, normalized)) {
                skipped += 1;
                continue;
            }
            var item = try plan.Item.init(gpa, normalized);
            errdefer item.deinit(gpa);
            try self.items.append(gpa, item);
        }
        return skipped;
    }

    /// Bits past the last item are ignored.
    pub fn remove(self: *Queue, gpa: std.mem.Allocator, selected: std.DynamicBitSetUnmanaged) void {
        var kept: usize = 0;
        for (self.items.items, 0..) |item, i| {
            if (i < selected.bit_length and selected.isSet(i)) {
                item.deinit(gpa);
            } else {
                self.items.items[kept] = item;
                kept += 1;
            }
        }
        self.items.shrinkRetainingCapacity(kept);
    }

    pub fn clear(self: *Queue, gpa: std.mem.Allocator) void {
        for (self.items.items) |item| item.deinit(gpa);
        self.items.clearRetainingCapacity();
    }

    /// Returns how many names changed.
    pub fn findReplace(self: *Queue, gpa: std.mem.Allocator, find: []const u8, replace: []const u8) !usize {
        return plan.applyFindReplace(gpa, self.items.items, find, replace);
    }

    fn contains(self: *const Queue, path: []const u8) bool {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.path, path)) return true;
        }
        return false;
    }
};
