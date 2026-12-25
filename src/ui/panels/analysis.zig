//! Reads the files added to a panel in the background. The panel has a `session`
//! of files and an `analysis: Jobs(Analyzed)`.
const std = @import("std");
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const probe = @import("../../media/probe.zig");

/// The strings live in `arena`.
pub const Analyzed = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    result: probe.Result,

    pub fn copy(gpa: std.mem.Allocator, path: []const u8, result: probe.Result) error{OutOfMemory}!Analyzed {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const p = try a.dupe(u8, path);
        const r: probe.Result = switch (result) {
            .failed => |why| .{ .failed = try a.dupe(u8, why) },
            .info => |info| .{ .info = try info.dupe(a) },
        };
        return .{ .arena = arena, .path = p, .result = r };
    }

    pub fn deinit(self: Analyzed, _: std.mem.Allocator) void {
        var arena = self.arena;
        arena.deinit();
    }
};

/// `why` says what is wrong with a file that is not taken.
pub fn add(panel: anytype, gpa: std.mem.Allocator, paths: []const []const u8, why: []const u8) !void {
    if (paths.len == 0) return;
    const tools = panel.env.ffmpeg orelse return panel.notice.say(gpa, .failed, "{s}", .{panel.env.ffmpeg_missing});
    var added: std.ArrayList([]const u8) = .empty;
    defer added.deinit(gpa);
    var skipped: std.ArrayList([]const u8) = .empty;
    defer skipped.deinit(gpa);
    const was_empty = panel.session.rows.items.len == 0;
    for (paths) |p| try (if (try panel.session.add(panel.env.io, p)) &added else &skipped).append(gpa, p);
    try panel.notice.skipped(gpa, skipped.items, why);
    if (added.items.len == 0) return;
    if (was_empty) try panel.output.follow(gpa, added.items[0]);
    try start(&panel.analysis, gpa, tools.ffprobe, added.items);
}

pub fn poll(panel: anytype, gpa: std.mem.Allocator) !void {
    while (panel.analysis.take()) |msg| {
        defer msg.deinit(gpa);
        try panel.session.analyzed(msg.path, msg.result);
    }
}

pub fn clear(panel: anytype, gpa: std.mem.Allocator) void {
    panel.analysis.cancel();
    while (panel.analysis.take()) |msg| msg.deinit(gpa);
    panel.session.clear();
    panel.table.selected.unsetAll();
    panel.notice.clear();
}

pub fn start(jobs: *Jobs(Analyzed), gpa: std.mem.Allocator, ffprobe: []const u8, paths: []const []const u8) !void {
    const owned = try dupeAll(gpa, paths);
    errdefer freePaths(gpa, owned);
    try jobs.start(job, .{ jobs, gpa, ffprobe, owned });
}

fn job(jobs: *Jobs(Analyzed), gpa: std.mem.Allocator, ffprobe: []const u8, paths: []const []const u8) error{Canceled}!void {
    defer freePaths(gpa, paths);
    var ctx: Ctx = .{ .jobs = jobs, .paths = paths };
    try probe.analyzeAll(gpa, jobs.io, ffprobe, paths, .{ .ctx = &ctx, .send = Ctx.send });
}

const Ctx = struct {
    jobs: *Jobs(Analyzed),
    paths: []const []const u8,

    /// Copied: the strings are valid only during the call.
    fn send(ctx: *anyopaque, index: usize, result: probe.Result) void {
        const c: *Ctx = @ptrCast(@alignCast(ctx));
        c.jobs.post(Analyzed.copy(c.jobs.mailbox.allocator, c.paths[index], result) catch return);
    }
};

fn dupeAll(gpa: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, paths.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |p| gpa.free(p);
        gpa.free(out);
    }
    while (n < paths.len) : (n += 1) out[n] = try gpa.dupe(u8, paths[n]);
    return out;
}

fn freePaths(gpa: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}
