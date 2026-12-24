//! The files to convert, in the order they were added. Strings live in one arena
//! until `clear`, as a running conversion points into it.
const std = @import("std");
const names = @import("../../text/names.zig");
const strings = @import("../../text/strings.zig");
const rename = @import("../../text/rename.zig");
const batch = @import("../../jobs/batch.zig");
const fs = @import("../../fs/root.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const probe = @import("../../media/probe.zig");
const info_text = @import("../../media/info_text.zig");
const config_zig = @import("config.zig");
const Config = config_zig.Config;
const naming = @import("naming.zig");
const service = @import("service.zig");

pub const Row = struct {
    source: []const u8,
    format: AudioFormat,
    /// Null until analyzed; the service analyzes it when it comes first.
    info: ?probe.MediaInfo = null,
    info_text: []const u8 = "Reading\u{2026}",
    output_name: []const u8,
    state: batch.State = .{},
};

pub const Session = struct {
    arena: std.heap.ArenaAllocator,
    rows: std.ArrayList(Row) = .empty,
    config: Config = config_zig.fromSettings(config_zig.output_formats[0], null, null, null),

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

    /// False when it is no audio file, or already there.
    pub fn add(self: *Session, io: std.Io, path: []const u8) !bool {
        const name = names.fileName(path);
        const format = AudioFormat.fromExtension(names.extensionNoDot(name)) orelse return false;
        if (format == .iso or self.find(path) != null or !fs.isFile(io, path)) return false;
        const a = self.arena.allocator();
        try self.rows.append(a, .{
            .source = try a.dupe(u8, path),
            .format = format,
            .output_name = try naming.defaultName(a, name, self.config.format),
        });
        return true;
    }

    /// Does nothing when the file was removed meanwhile.
    pub fn analyzed(self: *Session, path: []const u8, result: probe.Result) !void {
        const row = self.find(path) orelse return;
        const a = self.arena.allocator();
        switch (result) {
            .failed => |why| {
                row.info_text = "Unreadable";
                try self.setStatus(row, .failed, why);
            },
            .info => |info| {
                row.info_text = strings.trim(try info_text.alloc(a, info));
                row.info = info;
                if (info.codec) |c| row.info.?.codec = try a.dupe(u8, c);
                if (info.audio_codec) |c| row.info.?.audio_codec = try a.dupe(u8, c);
            },
        }
    }

    pub fn setStatus(self: *Session, row: *Row, status: batch.Status, why: []const u8) !void {
        const message = if (why.len == 0) "" else try std.fmt.allocPrint(self.arena.allocator(), "{s}: {s}", .{ names.fileName(row.source), why });
        row.state.set(status, message);
    }

    /// Names take the new extension, and files already converted convert again.
    pub fn setConfig(self: *Session, config: Config) !void {
        self.config = config;
        for (0..self.rows.items.len) |i| try self.setOutputName(i, self.rows.items[i].output_name);
        batch.restart(self.rows.items);
    }

    pub fn setOutputName(self: *Session, row: usize, value: []const u8) !void {
        const r = &self.rows.items[row];
        const name = try naming.normalize(self.arena.allocator(), value, names.fileName(r.source), self.config.format);
        if (std.mem.eql(u8, name, r.output_name)) return;
        r.output_name = name;
        // A file already converted converts again under its new name.
        r.state = .{};
    }

    /// Returns how many names changed.
    pub fn batchRename(self: *Session, edit: rename.Edit) !usize {
        const a = self.arena.allocator();
        var updated: usize = 0;
        for (self.rows.items, 0..) |row, i| {
            const base = try rename.renameBase(a, names.baseName(row.output_name), edit);
            if (std.mem.eql(u8, base, names.baseName(row.output_name))) continue;
            try self.setOutputName(i, try std.mem.concat(a, u8, &.{ base, names.extension(row.output_name) }));
            updated += 1;
        }
        return updated;
    }

    /// The slice is in `gpa`; the strings stay the session's.
    pub fn items(self: *const Session, gpa: std.mem.Allocator) ![]service.Item {
        const out = try gpa.alloc(service.Item, self.rows.items.len);
        for (self.rows.items, out) |row, *item| {
            item.* = .{ .source = row.source, .format = row.format, .info = row.info, .output_name = row.output_name, .done = row.state.status == .completed };
        }
        return out;
    }

    /// The sources the last batch converted. The caller frees the slice.
    pub fn converted(self: *const Session, gpa: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        for (self.rows.items) |row| if (row.state.in_batch and row.state.status == .completed) try out.append(gpa, row.source);
        return out.toOwnedSlice(gpa);
    }

    fn find(self: *const Session, path: []const u8) ?*Row {
        for (self.rows.items) |*row| if (std.mem.eql(u8, row.source, path)) return row;
        return null;
    }
};

const testing = std.testing;

test "the picked format stays when files are added; names follow it" {
    var f: fs.testing.Fixture = try .init(&.{ "a.flac", "b.mp3", "c.txt" });
    defer f.deinit();
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    try s.setConfig(config_zig.fromSettings(.wav, null, null, null));
    try testing.expect(try s.add(testing.io, f.path("a.flac")));
    try testing.expect(try s.add(testing.io, f.path("b.mp3")));
    try testing.expect(!try s.add(testing.io, f.path("b.mp3")));
    try testing.expect(!try s.add(testing.io, f.path("c.txt")));
    try s.analyzed(f.path("a.flac"), .{ .info = .{ .codec = "flac", .sample_rate = 96000, .bit_depth = 24, .channels = 2 } });
    try testing.expectEqual(AudioFormat.wav, s.config.format);
    try testing.expectEqualStrings("a.wav", s.rows.items[0].output_name);

    s.rows.items[0].state.status = .completed;
    try s.setConfig(config_zig.fromSettings(.aac, null, null, null));
    try testing.expectEqualStrings("a.aac", s.rows.items[0].output_name);
    try testing.expectEqual(batch.Status.pending, s.rows.items[0].state.status);
}

test "an unreadable file says why, with its name" {
    var f: fs.testing.Fixture = try .init(&.{"a.flac"});
    defer f.deinit();
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    _ = try s.add(testing.io, f.path("a.flac"));
    try s.analyzed(f.path("a.flac"), .{ .failed = "bad header" });
    try testing.expectEqualStrings("a.flac: bad header", s.rows.items[0].state.message);
}
