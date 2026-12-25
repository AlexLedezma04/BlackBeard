//! A panel's running conversion. The panel has a `session` of files and a
//! `conversion: Jobs(Msg)`.
const std = @import("std");
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const batch = @import("../../jobs/batch.zig");
const shared = @import("shared.zig");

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

/// False when there is no ffmpeg, which the notice then tells.
pub fn start(panel: anytype, gpa: std.mem.Allocator, comptime service: type) !bool {
    const tools = panel.env.ffmpeg orelse {
        try panel.notice.say(gpa, .failed, "{s}", .{panel.env.ffmpeg_missing});
        return false;
    };
    const items = try panel.session.items(gpa);
    errdefer gpa.free(items);
    const out_dir = try gpa.dupe(u8, panel.output.path);
    errdefer gpa.free(out_dir);
    try panel.conversion.start(Job(service).run, .{ &panel.conversion, gpa, tools, out_dir, items, panel.session.config });
    batch.start(panel.session.rows.items);
    panel.notice.clear();
    return true;
}

pub fn poll(panel: anytype, gpa: std.mem.Allocator) !void {
    while (panel.conversion.take()) |msg| {
        defer msg.deinit(gpa);
        const rows = panel.session.rows.items;
        switch (msg) {
            .progress => |p| rows[p.index].state.percent = p.percent,
            .status => |s| {
                try batch.setStatus(panel.session.arena.allocator(), &rows[s.index], s.status, s.why);
                rows[s.index].state.bytes = s.bytes;
            },
            .finished => |failure| try panel.finished(gpa, failure),
        }
    }
}

pub fn trashOriginals(panel: anytype, gpa: std.mem.Allocator) !void {
    if (!panel.trash_originals) return;
    const sources = try batch.completedSources(gpa, panel.session.rows.items);
    defer gpa.free(sources);
    try shared.moveToTrash(gpa, panel.env.io, panel.env.trash, sources, &panel.notice);
}

fn Job(comptime service: type) type {
    return struct {
        /// Owns `items` and `out_dir`.
        fn run(jobs: *Jobs(Msg), gpa: std.mem.Allocator, tools: service.Tools, out_dir: []u8, items: []service.Item, config: service.Config) error{Canceled}!void {
            defer {
                gpa.free(items);
                gpa.free(out_dir);
            }
            const failure: ?[]u8 = service.convert(gpa, jobs.io, tools, out_dir, config, items, .{ .ctx = jobs, .send = send }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                // An empty text still ends the batch with a failure.
                error.OutOfMemory => gpa.dupe(u8, "Out of memory") catch &[_]u8{},
            };
            jobs.post(.{ .finished = failure });
        }
    };
}

fn send(ctx: *anyopaque, event: batch.Event) void {
    const jobs: *Jobs(Msg) = @ptrCast(@alignCast(ctx));
    jobs.post(switch (event) {
        .progress => |p| .{ .progress = .{ .index = p.index, .percent = p.percent } },
        .status => |s| .{ .status = .{ .index = s.index, .status = s.status, .bytes = s.bytes, .why = jobs.mailbox.allocator.dupe(u8, s.message) catch &[_]u8{} } },
    });
}
