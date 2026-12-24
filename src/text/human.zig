//! Sizes and times for people.
const std = @import("std");

/// "1.2 GB", "340 MB". Print with `{f}`.
pub const Bytes = struct {
    n: u64,

    pub fn format(self: Bytes, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const mb = self.n / 1_000_000;
        if (mb >= 1000) return w.print("{d}.{d} GB", .{ mb / 1000, mb % 1000 / 100 });
        if (mb >= 1) return w.print("{d} MB", .{mb});
        return w.print("{d} KB", .{self.n / 1000});
    }
};

/// "1 h 20 min", "5 min", "40 s". Print with `{f}`.
pub const Seconds = struct {
    n: u64,

    pub fn format(self: Seconds, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.n < 60) return w.print("{d} s", .{self.n});
        const minutes = (self.n + 30) / 60;
        if (minutes < 60) return w.print("{d} min", .{minutes});
        return w.print("{d} h {d} min", .{ minutes / 60, minutes % 60 });
    }
};

test "sizes and times" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1.2 GB", try std.fmt.bufPrint(&buf, "{f}", .{Bytes{ .n = 1_260_000_000 }}));
    try std.testing.expectEqualStrings("340 MB", try std.fmt.bufPrint(&buf, "{f}", .{Bytes{ .n = 340_900_000 }}));
    try std.testing.expectEqualStrings("40 s", try std.fmt.bufPrint(&buf, "{f}", .{Seconds{ .n = 40 }}));
    try std.testing.expectEqualStrings("1 h 20 min", try std.fmt.bufPrint(&buf, "{f}", .{Seconds{ .n = 4790 }}));
}
