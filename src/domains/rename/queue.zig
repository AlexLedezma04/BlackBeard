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

    /// False when it is not a regular file, or already queued.
    pub fn add(self: *Queue, gpa: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
        const normalized = try std.fs.path.resolveAlloc(gpa, &.{path});
        defer gpa.free(normalized);
        if (self.contains(normalized) or !fs.isFile(io, normalized)) return false;
        var item = try plan.Item.init(gpa, normalized);
        errdefer item.deinit(gpa);
        try self.items.append(gpa, item);
        return true;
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

    fn contains(self: *const Queue, path: []const u8) bool {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.path, path)) return true;
        }
        return false;
    }
};
