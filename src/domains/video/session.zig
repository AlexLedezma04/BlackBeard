//! The videos to convert, in the order they were added. Strings live in one arena
//! until `clear`, as a running conversion points into it.
const std = @import("std");
const names = @import("../../text/names.zig");
const strings = @import("../../text/strings.zig");
const batch = @import("../../jobs/batch.zig");
const fs = @import("../../fs/root.zig");
const probe = @import("../../media/probe.zig");
const info_text = @import("../../media/info_text.zig");
const Config = @import("config.zig").Config;
const service = @import("service.zig");
const tracks = @import("tracks.zig");

pub const Row = struct {
    source: []const u8,
    /// Of the source.
    bytes: u64,
    info: ?probe.MediaInfo = null,
    info_text: []const u8 = "Reading\u{2026}",
    /// One for each track.
    keep: []bool = &.{},
    /// What the samples say.
    estimate: ?u64 = null,
    state: batch.State = .{},
};

pub const extensions = "mkv;mp4;m4v;mov;avi;webm;ts;m2ts;mts;mpg;mpeg;vob;wmv;asf;flv;3gp;ogv";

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

    /// The settings stay.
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
                try batch.setStatus(a, row, .failed, why);
            },
            .info => |info| {
                row.info = try info.dupe(a);
                row.info_text = if (info.video() == null) "No video" else strings.trim(try info_text.alloc(a, info));
                row.keep = try a.alloc(bool, info.tracks.len);
                @memset(row.keep, true);
            },
        }
    }

    /// What was done or estimated was for other settings.
    pub fn setConfig(self: *Session, config: Config) void {
        self.config = config;
        for (self.rows.items) |*row| row.estimate = null;
        batch.restart(self.rows.items);
    }

    /// Returns how many of the other files have the same tracks and took the
    /// choice too, when `all` asks for that.
    pub fn setKeep(self: *Session, index: usize, keep: []const bool, all: bool) usize {
        const chosen = self.rows.items[index].info.?.tracks;
        var others: usize = 0;
        for (self.rows.items, 0..) |*row, i| {
            if (i != index and !all) continue;
            if (!tracks.sameLayout(chosen, (row.info orelse continue).tracks)) continue;
            if (i != index) others += 1;
            if (std.mem.eql(bool, row.keep, keep)) continue;
            @memcpy(row.keep, keep);
            row.estimate = null;
            row.state = .{};
        }
        return others;
    }

    /// Every file was read, so all can be converted.
    pub fn ready(self: *const Session) bool {
        for (self.rows.items) |row| if (row.info == null and row.state.status != .failed) return false;
        return true;
    }

    /// The slice is in `gpa`; the strings stay the session's.
    pub fn items(self: *const Session, gpa: std.mem.Allocator) ![]service.Item {
        const out = try gpa.alloc(service.Item, self.rows.items.len);
        for (self.rows.items, out) |row, *item| {
            item.* = .{ .source = row.source, .info = row.info orelse .{}, .keep = row.keep, .done = row.state.status == .completed };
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

test "a choice of tracks goes to the files with the same tracks" {
    var f: fs.testing.Fixture = try .init(&.{ "1.mkv", "2.mkv", "3.mkv", "notes.txt" });
    defer f.deinit();
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    for ([_][]const u8{ "1.mkv", "2.mkv", "3.mkv" }) |name| try testing.expect(try s.add(testing.io, f.path(name)));
    try testing.expect(!try s.add(testing.io, f.path("1.mkv")));
    try testing.expect(!try s.add(testing.io, f.path("notes.txt")));
    try testing.expect(!s.ready());
    const video: probe.Track = .{ .kind = .video };
    const eng: probe.Track = .{ .kind = .audio, .language = "eng" };
    const fra: probe.Track = .{ .kind = .audio, .language = "fra" };
    try s.analyzed(f.path("1.mkv"), .{ .info = .{ .tracks = &.{ video, eng, fra } } });
    try s.analyzed(f.path("2.mkv"), .{ .info = .{ .tracks = &.{ video, eng, fra } } });
    try s.analyzed(f.path("3.mkv"), .{ .info = .{ .tracks = &.{ video, fra, eng } } });
    try testing.expect(s.ready());

    s.rows.items[1].state.status = .completed;
    try testing.expectEqual(@as(usize, 0), s.setKeep(0, &.{ true, false, true }, false));
    try testing.expectEqual(batch.Status.completed, s.rows.items[1].state.status);
    try testing.expectEqual(@as(usize, 1), s.setKeep(0, &.{ true, false, true }, true));
    try testing.expectEqualSlices(bool, &.{ true, false, true }, s.rows.items[1].keep);
    try testing.expectEqualSlices(bool, &.{ true, true, true }, s.rows.items[2].keep);
    try testing.expectEqual(batch.Status.pending, s.rows.items[1].state.status);
}
