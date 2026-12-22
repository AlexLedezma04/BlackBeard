//! The Audio Formatter's queue. A file joins only once analyzed and only if it
//! fits, so every row shares one profile. Strings live in one arena until `clear`,
//! as a running conversion points into it.
const std = @import("std");
const names = @import("../../text/names.zig");
const rename = @import("../../text/rename.zig");
const fs = @import("../../fs/root.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;
const MediaInfo = @import("../../media/probe.zig").MediaInfo;
const info_text = @import("../../media/info_text.zig");
const config_zig = @import("config.zig");
const Config = config_zig.Config;
const naming = @import("naming.zig");
const queue = @import("queue.zig");
const service = @import("service.zig");
const validate = @import("validate.zig");

pub const Row = struct {
    source: []const u8,
    format: AudioFormat,
    info: MediaInfo,
    info_text: []const u8,
    output_name: []const u8,
    /// The format the name's extension follows; the source's own until Start.
    target: ?AudioFormat = null,
    status: service.Status = .pending,
    percent: u8 = 0,
};

pub const Refusal = struct { title: []const u8, text: []const u8 };

const default_config = config_zig.fromSettings(
    config_zig.output_formats[0],
    config_zig.default_sample_rate,
    config_zig.default_bit_depth,
    config_zig.default_channels,
);

pub const Session = struct {
    arena: std.heap.ArenaAllocator,
    /// Borrowed.
    home_dir: []const u8,
    output_dir: []const u8,
    rows: std.ArrayList(Row) = .empty,
    config: Config = default_config,

    pub fn init(gpa: std.mem.Allocator, home_dir: []const u8) Session {
        return .{ .arena = .init(gpa), .home_dir = home_dir, .output_dir = home_dir };
    }

    pub fn deinit(self: *Session) void {
        self.arena.deinit();
    }

    pub fn clear(self: *Session) void {
        _ = self.arena.reset(.free_all);
        self.rows = .empty;
        self.config = default_config;
        self.output_dir = self.home_dir;
    }

    pub fn setOutputDir(self: *Session, path: []const u8) !void {
        self.output_dir = try self.arena.allocator().dupe(u8, path);
    }

    pub fn accepts(self: *const Session, path: []const u8) bool {
        if (formatOf(path) == null) return false;
        for (self.rows.items) |row| if (std.mem.eql(u8, row.source, path)) return false;
        return true;
    }

    /// Returns why the file does not fit the queue.
    pub fn add(self: *Session, path: []const u8, info: MediaInfo) !?[]const u8 {
        if (!self.accepts(path)) return null;
        const a = self.arena.allocator();
        const format = formatOf(path).?;
        const profile: queue.Profile = .of(format, info);
        if (try queue.mismatch(a, self.queueProfile(), profile)) |why| return why;

        var row: Row = .{
            .source = try a.dupe(u8, path),
            .format = format,
            .info = info,
            .info_text = try info_text.alloc(a, info),
            .output_name = try naming.defaultName(a, names.fileName(path), null),
        };
        if (info.codec) |c| row.info.codec = try a.dupe(u8, c);
        if (info.audio_codec) |c| row.info.audio_codec = try a.dupe(u8, c);
        try self.rows.append(a, row);
        self.config = queue.synced(profile);
        return null;
    }

    fn queueProfile(self: *const Session) ?queue.Profile {
        if (self.rows.items.len == 0) return null;
        const first = self.rows.items[0];
        return .of(first.format, first.info);
    }

    pub fn setOutputName(self: *Session, row: usize, value: []const u8) !void {
        const r = &self.rows.items[row];
        r.output_name = try naming.normalize(self.arena.allocator(), value, names.fileName(r.source), r.target);
    }

    /// Returns how many names changed.
    pub fn batchRename(self: *Session, find: []const u8, replace: []const u8) !usize {
        const a = self.arena.allocator();
        var updated: usize = 0;
        for (self.rows.items, 0..) |row, i| {
            const base = try rename.renameBase(a, names.baseName(row.output_name), find, replace);
            const merged = try std.mem.concat(a, u8, &.{ base, names.extension(row.output_name) });
            if (std.mem.eql(u8, merged, row.output_name)) continue;
            try self.setOutputName(i, merged);
            updated += 1;
        }
        return updated;
    }

    /// Start's checks; null when the batch may start. Rows take the new extension
    /// even when a later check refuses.
    pub fn prepare(self: *Session, io: std.Io) !?Refusal {
        const a = self.arena.allocator();
        if (fs.stat(io, self.output_dir) == null)
            return .{ .title = "Audio Formatter", .text = "Please select a valid output directory" };
        if (try validate.outputDirectory(a, io, self.output_dir)) |why|
            return .{ .title = "Validation Error", .text = why };
        if (queue.isNoOp(self.config, self.queueProfile(), try self.renamed()))
            return .{ .title = queue.no_op_title, .text = queue.no_op_message };

        for (self.rows.items, 0..) |*row, i| {
            row.target = self.config.format;
            try self.setOutputName(i, row.output_name);
        }
        for (self.rows.items) |row| {
            if (row.status == .completed) continue;
            if (try validate.task(a, io, .{ .path = row.source, .format = row.format, .info = row.info, .config = self.config })) |why|
                return .{ .title = "Validation Error", .text = why };
        }
        return null;
    }

    fn renamed(self: *Session) !bool {
        for (self.rows.items) |row| {
            const default = try naming.defaultName(self.arena.allocator(), names.fileName(row.source), row.target);
            if (!std.mem.eql(u8, row.output_name, default)) return true;
        }
        return false;
    }

    /// The slice is in `gpa`; the strings stay the session's.
    pub fn items(self: *const Session, gpa: std.mem.Allocator) ![]service.Item {
        const out = try gpa.alloc(service.Item, self.rows.items.len);
        for (self.rows.items, out) |row, *item| {
            item.* = .{ .source = row.source, .format = row.format, .info = row.info, .output_name = row.output_name };
        }
        return out;
    }

    pub fn statuses(self: *const Session, gpa: std.mem.Allocator) ![]service.Status {
        const out = try gpa.alloc(service.Status, self.rows.items.len);
        for (self.rows.items, out) |row, *status| status.* = row.status;
        return out;
    }

    pub fn completed(self: *const Session) usize {
        var n: usize = 0;
        for (self.rows.items) |row| n += @intFromBool(row.status == .completed);
        return n;
    }
};

fn formatOf(path: []const u8) ?AudioFormat {
    return .fromExtension(names.extensionNoDot(names.fileName(path)));
}

/// ".aif" is accepted here but is no known format, so it counts as skipped.
pub fn isDroppable(io: std.Io, path: []const u8) bool {
    const ext = names.extensionNoDot(names.fileName(path));
    const known = if (AudioFormat.fromExtension(ext)) |f| f != .iso else std.ascii.eqlIgnoreCase(ext, "aif");
    return known and fs.isFile(io, path);
}

const testing = std.testing;

test "prepare refuses lossy to lossless and skips completed rows" {
    var f: fs.testing.Fixture = try .init(&.{"a.mp3"});
    defer f.deinit();
    var s: Session = .init(testing.allocator, "/home/me");
    defer s.deinit();
    _ = try s.add(f.path("a.mp3"), .{ .sample_rate = 44100, .channels = 2 });
    try s.setOutputDir(f.root);
    s.config.format = .flac;

    const why = (try s.prepare(testing.io)).?;
    try testing.expectEqualStrings("Validation Error", why.title);
    try testing.expect(std.mem.startsWith(u8, why.text, "Converting MP3 (lossy) to FLAC (lossless)"));

    s.rows.items[0].status = .completed;
    try f.tmp.dir.deleteFile(testing.io, "a.mp3");
    try testing.expectEqual(null, try s.prepare(testing.io));
}
