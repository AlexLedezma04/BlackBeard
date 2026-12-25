//! Splits output into lines ended by "\n", "\r" or "\r\n", without copying.
const std = @import("std");

/// Longer lines are cut here, so one endless line cannot fill memory.
pub const max_line = 64 * 1024;

pub const Lines = struct {
    /// The last line ended in '\r': a '\n' that comes next belongs to it.
    after_cr: bool = false,

    pub const Step = struct {
        line: ?[]const u8,
        /// Bytes of `data` used up; the caller drops them.
        used: usize,
    };

    /// Call again with `data[used..]` until `line` is null.
    pub fn next(self: *Lines, data: []const u8) Step {
        var skip: usize = 0;
        if (self.after_cr) {
            if (data.len == 0) return .{ .line = null, .used = 0 };
            self.after_cr = false;
            if (data[0] == '\n') skip = 1;
        }
        const body = data[skip..];
        if (std.mem.indexOfAny(u8, body, "\r\n")) |i| {
            if (body[i] == '\r') self.after_cr = true;
            return .{ .line = body[0..i], .used = skip + i + 1 };
        }
        if (body.len >= max_line) {
            return .{ .line = body[0..max_line], .used = skip + max_line };
        }
        return .{ .line = null, .used = skip };
    }

    /// The last line at the end of the output, if it has no line end.
    pub fn rest(self: *Lines, data: []const u8) ?[]const u8 {
        var body = data;
        if (self.after_cr) {
            self.after_cr = false;
            if (body.len > 0 and body[0] == '\n') body = body[1..];
        }
        return if (body.len == 0) null else body;
    }
};
