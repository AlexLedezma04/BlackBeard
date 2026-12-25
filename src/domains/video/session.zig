//! The videos to convert. Strings live in one arena until `clear`, as a running
//! conversion points into it.
const std = @import("std");
const names = @import("../../text/names.zig");
const strings = @import("../../text/strings.zig");
const batch = @import("../../jobs/batch.zig");
const fs = @import("../../fs/root.zig");
const probe = @import("../../media/probe.zig");
const info_text = @import("../../media/info_text.zig");
const Config = @import("config.zig").Config;
const service = @import("service.zig");
const check = @import("check.zig");
const tracks = @import("tracks.zig");

pub const Row = struct {
    source: []const u8,
    bytes: u64,
    info: ?probe.MediaInfo = null,
    info_text: []const u8 = "Reading\u{2026}",
    keep: []bool = &.{},
    estimate: ?u64 = null,
    state: batch.State = .{},
};

pub const extensions = "mkv;mk3d;mp4;m4v;mov;qt;avi;divx;webm;ts;m2t;m2ts;mts;mpg;mpeg;mpe;m2v;vob;wmv;asf;flv;f4v;3gp;3g2;ogv;ogm;rm;rmvb;dv;mxf";

pub const Session = struct {
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(Row) = .empty,
    config: Config = .{},

    pub fn init(gpa: std.mem.Allocator) Session {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Session) void {
        self.arena.deinit();
    }

    pub fn clear(self: *Session) void {
        _ = self.arena.reset(.free_all);
        self.rows = .empty;
    }

    /// False when it is no video file, or already there.
    pub fn add(self: *Session, io: std.Io, path: []const u8) !bool {
        if (!isVideo(path) or batch.find(self.rows.items, path) != null or !fs.isFile(io, path)) return false;
        const a = self.arena.allocator();
        try self.rows.append(a, .{ .source = try a.dupe(u8, path), .bytes = fs.size(io, path) });
        return true;
    }

    /// Does nothing when the file was removed meanwhile.
    pub fn analyzed(self: *Session, path: []const u8, result: probe.Result) !void {
        const row = batch.find(self.rows.items, path) orelse return;
        const a = self.arena.allocator();
        switch (result) {
            .failed => |why| {
                row.info_text = "Unreadable";
                try batch.setStatus(a, row, .skipped, why);
            },
            .info => |info| {
                row.info = try info.dupe(a);
                row.info_text = if (info.video() == null) "No video" else strings.trim(try info_text.alloc(a, info));
                row.keep = try a.alloc(bool, info.tracks.len);
                @memset(row.keep, true);
                try self.reset(row);
            },
        }
    }

    pub fn setConfig(self: *Session, config: Config) !void {
        self.config = config;
        try self.restart();
    }

    pub fn restart(self: *Session) !void {
        for (self.rows.items) |*row| try self.reset(row);
    }

    /// What was done or estimated no longer holds.
    fn reset(self: *Session, row: *Row) !void {
        const info = row.info orelse return;
        row.estimate = null;
        row.state = .{};
        if (check.source(row.source, info, row.keep, self.config)) |why| try batch.setStatus(self.arena.allocator(), row, .skipped, why);
    }

    /// Returns how many other files have the same tracks and took the choice.
    pub fn setKeep(self: *Session, index: usize, keep: []const bool, all: bool) !usize {
        const chosen = self.rows.items[index].info.?.tracks;
        var others: usize = 0;
        for (self.rows.items, 0..) |*row, i| {
            if (i != index and !all) continue;
            if (!tracks.sameLayout(chosen, (row.info orelse continue).tracks)) continue;
            if (i != index) others += 1;
            if (std.mem.eql(bool, row.keep, keep)) continue;
            @memcpy(row.keep, keep);
            try self.reset(row);
        }
        return others;
    }

    pub fn ready(self: *const Session) bool {
        for (self.rows.items) |row| if (row.info == null and row.state.status != .skipped) return false;
        return true;
    }

    /// The slice is in `gpa`.
    pub fn items(self: *const Session, gpa: std.mem.Allocator) ![]service.Item {
        const out = try gpa.alloc(service.Item, self.rows.items.len);
        for (self.rows.items, out) |row, *item| {
            item.* = .{ .source = row.source, .info = row.info orelse .{}, .keep = row.keep, .done = row.state.closed() };
        }
        return out;
    }
};

fn isVideo(path: []const u8) bool {
    const ext = names.extensionNoDot(names.fileName(path));
    var known = std.mem.splitScalar(u8, extensions, ';');
    while (known.next()) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    return false;
}

const testing = std.testing;

test "a file that cannot be converted is skipped until the settings allow it" {
    var f: fs.testing.Fixture = try .init(&.{ "fake.mkv", "a.mkv" });
    defer f.deinit();
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    for ([_][]const u8{ "fake.mkv", "a.mkv" }) |name| _ = try s.add(testing.io, f.path(name));
    try s.analyzed(f.path("fake.mkv"), .{ .info = .{} });
    try s.analyzed(f.path("a.mkv"), .{ .info = .{ .tracks = &.{.{ .kind = .video }} } });
    try testing.expectEqualStrings("fake.mkv: This is not a video, or it is damaged", s.rows.items[0].state.message);
    try s.setConfig(.{ .quality = .keep });
    try testing.expectEqual(batch.Status.skipped, s.rows.items[1].state.status);
    try s.setConfig(.{ .quality = .keep, .container = .mp4 });
    try testing.expectEqual(batch.Status.pending, s.rows.items[1].state.status);
    try testing.expectEqual(batch.Status.skipped, s.rows.items[0].state.status);
}
