//! The system's trash on macOS and Windows. On Linux it is `gio`, which not every
//! machine has, and which refuses temporary folders.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const bb = @import("blackbeard");

test "files go to the trash; only what stays is reported" {
    if (builtin.os.tag == .linux) return error.SkipZigTest;
    var f: bb.fs.testing.Fixture = try .init(&.{ "BlackBeard test é 1.txt", "BlackBeard test 2.txt", "kept.txt" });
    defer f.deinit();
    const left = try bb.fs.trash.move(testing.allocator, testing.io, &.{ f.path("BlackBeard test é 1.txt"), f.path("BlackBeard test 2.txt") });
    defer testing.allocator.free(left);
    try testing.expectEqual(@as(usize, 0), left.len);
    try f.expectNames(&.{"kept.txt"});
}
