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
