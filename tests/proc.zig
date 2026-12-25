//! The process runner against tests/child.zig.
const std = @import("std");
const testing = std.testing;
const proc = @import("blackbeard").proc.run;
const child = @import("test_options").child;

const Expected = struct {
    lines: []const []const u8,

    fn line(ctx: *anyopaque, _: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
        const self: *Expected = @ptrCast(@alignCast(ctx));
        if (self.lines.len > 0 and std.mem.eql(u8, self.lines[0], text)) self.lines = self.lines[1..];
    }
};

test "Unicode, spaces, quotes and empty arguments pass as they are" {
    const args = [_][]const u8{ "Café del Mar", "坂本龍一 — Кино", "with  two  spaces", "", "say \"hi\"", "back\\slash\\", "100%" };
    var expected: Expected = .{ .lines = &args };
    const term = try proc.run(testing.allocator, testing.io, .{ .argv = &([_][]const u8{ child, "echo" } ++ args) }, .{ .ctx = &expected, .line = Expected.line });
    try testing.expectEqualDeep(proc.Term{ .exited = 0 }, term);
    try testing.expectEqual(0, expected.lines.len);
}
