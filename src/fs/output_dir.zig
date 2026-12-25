//! The folder a panel writes to: next to the files, until the user picks one.
const std = @import("std");

pub const OutputDir = struct {
    path: []u8 = &.{},
    picked: bool = false,

    pub fn deinit(self: *OutputDir, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
    }

    pub fn pick(self: *OutputDir, gpa: std.mem.Allocator, dir: []const u8) !void {
        try self.set(gpa, dir);
        self.picked = true;
    }

    /// Takes the folder of `file`, unless the user picked one.
    pub fn follow(self: *OutputDir, gpa: std.mem.Allocator, file: []const u8) !void {
        if (!self.picked) try self.set(gpa, std.fs.path.dirname(file) orelse return);
    }

    fn set(self: *OutputDir, gpa: std.mem.Allocator, dir: []const u8) !void {
        const copy = try gpa.dupe(u8, dir);
        gpa.free(self.path);
        self.path = copy;
    }
};
