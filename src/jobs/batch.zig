//! What every batch shares. The functions take the rows of a panel: a slice of
//! structs with a `state: State`, and a `source` path where they need one.
const std = @import("std");
const names = @import("../text/names.zig");

pub const Status = enum {
    pending,
    processing,
    completed,
    failed,
    cancelled,
    /// It cannot be processed, so no batch takes it.
    skipped,

    pub fn text(self: Status) []const u8 {
        return switch (self) {
            .pending => "Waiting",
            .processing => "Working",
            .completed => "Done",
            .failed => "Failed",
            .cancelled => "Cancelled",
            .skipped => "Skipped",
        };
    }
};

/// Called from several threads at once.
pub const Sink = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, event: Event) void,

    pub const ignore: Sink = .{ .ctx = undefined, .send = struct {
        fn send(_: *anyopaque, _: Event) void {}
    }.send };

    pub fn status(self: Sink, index: usize, value: Status, message: []const u8) void {
        self.send(self.ctx, .{ .status = .{ .index = index, .status = value, .message = message } });
    }
};

pub const Event = union(enum) {
    progress: struct { index: usize, percent: u8 },
    /// `message` says why it failed; valid only during the call.
    /// `bytes` is the size of what was written, where it is told.
    status: struct { index: usize, status: Status, message: []const u8 = "", bytes: u64 = 0 },
};

pub const State = struct {
    status: Status = .pending,
    percent: u8 = 0,
    /// Why it failed.
    message: []const u8 = "",
    bytes: u64 = 0,
    /// Part of the last batch started.
    in_batch: bool = false,

    /// No batch takes it.
    pub fn closed(self: State) bool {
        return self.status == .completed or self.status == .skipped;
    }

    /// `message` must outlive the state.
    pub fn set(self: *State, status: Status, message: []const u8) void {
        self.* = .{ .status = status, .message = message, .in_batch = self.in_batch };
    }
};

/// Everything not completed or skipped joins the batch.
pub fn start(rows: anytype) void {
    for (rows) |*row| {
        if (row.state.closed()) row.state.in_batch = false else row.state = .{ .in_batch = true };
    }
}

pub fn cancel(rows: anytype) void {
    for (rows) |*row| switch (row.state.status) {
        .pending, .processing => if (row.state.in_batch) row.state.set(.cancelled, ""),
        else => {},
    };
}

/// What was done was for other settings, so do it again.
pub fn restart(rows: anytype) void {
    for (rows) |*row| if (row.state.status != .skipped) {
        row.state = .{};
    };
}

pub const Counts = struct {
    total: usize = 0,
    completed: usize = 0,
    failed: usize = 0,
    cancelled: usize = 0,

    pub fn left(self: Counts) usize {
        return self.total - self.completed;
    }
};

pub fn count(rows: anytype, which: enum { all, in_batch }) Counts {
    var n: Counts = .{};
    for (rows) |row| {
        if (row.state.status == .skipped or (which == .in_batch and !row.state.in_batch)) continue;
        n.total += 1;
        switch (row.state.status) {
            .completed => n.completed += 1,
            .failed => n.failed += 1,
            .cancelled => n.cancelled += 1,
            else => {},
        }
    }
    return n;
}

pub fn find(rows: anytype, source: []const u8) ?@TypeOf(&rows[0]) {
    for (rows) |*row| if (std.mem.eql(u8, row.source, source)) return row;
    return null;
}

/// The message, in `arena`, starts with the file's name.
pub fn setStatus(arena: std.mem.Allocator, row: anytype, status: Status, why: []const u8) !void {
    row.state.set(status, if (why.len == 0) "" else try std.fmt.allocPrint(arena, "{s}: {s}", .{ names.fileName(row.source), why }));
}

/// The sources the last batch completed. The caller frees the slice.
pub fn completedSources(gpa: std.mem.Allocator, rows: anytype) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (rows) |row| if (row.state.in_batch and row.state.status == .completed) try out.append(gpa, row.source);
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "a retry takes only what is not completed or skipped" {
    const Row = struct { state: State };
    var rows = [_]Row{
        .{ .state = .{ .status = .completed, .in_batch = true } },
        .{ .state = .{ .status = .failed, .message = "why", .in_batch = true } },
        .{ .state = .{} },
        .{ .state = .{ .status = .skipped, .message = "no video" } },
    };
    start(&rows);
    try testing.expectEqual(State{ .status = .completed }, rows[0].state);
    try testing.expectEqual(State{ .in_batch = true }, rows[1].state);
    try testing.expectEqualStrings("no video", rows[3].state.message);
    rows[1].state.set(.completed, "");
    cancel(&rows);
    try testing.expectEqual(Counts{ .total = 2, .completed = 1, .cancelled = 1 }, count(&rows, .in_batch));
    try testing.expectEqual(@as(usize, 1), count(&rows, .all).left());
}
