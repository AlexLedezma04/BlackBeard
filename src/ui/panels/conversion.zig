//! A panel's running conversion: its `Jobs(Msg)`.
const std = @import("std");
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const batch = @import("../../jobs/batch.zig");

pub const Msg = union(enum) {
    progress: struct { index: usize, percent: u8 },
    /// `why` is owned.
    status: struct { index: usize, status: batch.Status, why: []u8, bytes: u64 = 0 },
    /// Why it could not start. Owned.
    finished: ?[]u8,

    pub fn deinit(self: Msg, gpa: std.mem.Allocator) void {
        switch (self) {
            .progress => {},
            .status => |s| gpa.free(s.why),
            .finished => |failure| if (failure) |f| gpa.free(f),
        }
    }
};

/// Posts what the batch reports.
pub fn sink(jobs: *Jobs(Msg)) batch.Sink {
    return .{ .ctx = jobs, .send = send };
}

fn send(ctx: *anyopaque, event: batch.Event) void {
    const jobs: *Jobs(Msg) = @ptrCast(@alignCast(ctx));
    jobs.post(switch (event) {
        .progress => |p| .{ .progress = .{ .index = p.index, .percent = p.percent } },
        .status => |s| .{ .status = .{ .index = s.index, .status = s.status, .bytes = s.bytes, .why = jobs.mailbox.allocator.dupe(u8, s.message) catch &[_]u8{} } },
    });
}

/// Posts how the batch ended.
pub fn finish(jobs: *Jobs(Msg), result: error{ OutOfMemory, Canceled }!?[]u8) error{Canceled}!void {
    jobs.post(.{
        .finished = result catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // Out of memory, an empty text still ends the batch with a failure.
            error.OutOfMemory => jobs.mailbox.allocator.dupe(u8, @errorName(err)) catch &[_]u8{},
        },
    });
}
