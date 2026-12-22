//! The loaded tracks. Strings live in one arena until `clear`, as a running
//! split points into it.
const std = @import("std");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");
const rename = @import("../../text/rename.zig");
const parser = @import("parser.zig");
const patterns = @import("patterns.zig");
const split = @import("split.zig");
const split_args = @import("split_args.zig");
const fs = @import("../../fs/root.zig");

pub const Row = struct {
    track: parser.Track,
    output_name: []const u8,
    source: []const u8,
    label: []const u8,
    status: split.Status = .pending,

    pub fn fields(self: Row) patterns.Fields {
        return .{
            .number = self.track.number,
            .title = self.track.title,
            .artist = self.track.artist,
            .source = self.label,
        };
    }
};

pub const Loaded = struct { cue: []const u8, audio: []const u8, label: []const u8 };

const preview_rows = 5;

pub const Session = struct {
    arena: std.heap.ArenaAllocator,
    sources: std.ArrayList(Loaded) = .empty,
    rows: std.ArrayList(Row) = .empty,
    /// With its dot.
    extension: []const u8 = ".flac",
    output_dir: []const u8 = "",

    pub fn init(gpa: std.mem.Allocator) Session {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Session) void {
        self.arena.deinit();
    }

    pub fn clear(self: *Session) void {
        _ = self.arena.reset(.free_all);
        self.sources = .empty;
        self.rows = .empty;
        self.extension = ".flac";
        self.output_dir = "";
    }

    /// The extension comes from the first CUE file only.
    pub fn add(self: *Session, cue_path: []const u8, audio_path: []const u8, tracks: []const parser.Track) !void {
        const a = self.arena.allocator();
        const cue = try a.dupe(u8, cue_path);
        const audio = try a.dupe(u8, audio_path);
        const label = try patterns.sourceLabel(a, cue);
        try self.sources.append(a, .{ .cue = cue, .audio = audio, .label = label });
        if (tracks.len == 0) return;

        const ext = try split_args.currentExtension(a, audio);
        if (self.sources.items.len == 1) self.extension = ext;
        for (tracks) |track| {
            var copy = track;
            copy.title = try a.dupe(u8, track.title);
            copy.artist = try a.dupe(u8, track.artist);
            const fields: patterns.Fields = .{ .number = copy.number, .title = copy.title, .artist = copy.artist, .source = label };
            const name = try patterns.render(a, fields, patterns.default.pattern, ext, .track);
            try self.rows.append(a, .{ .track = copy, .output_name = name, .source = audio, .label = label });
        }
    }

    /// Sets the output folder when blank, and labels names when there are several
    /// sources.
    pub fn finishLoad(self: *Session, io: std.Io, first_cue: []const u8) !void {
        if (strings.isBlank(self.output_dir)) {
            if (std.fs.path.dirname(first_cue)) |dir| {
                if (fs.isDir(io, dir)) try self.setOutputDir(dir);
            }
        }
        if (self.sources.items.len == 0) self.output_dir = "";

        if (self.sources.items.len > 1) {
            const a = self.arena.allocator();
            for (self.rows.items) |*row| {
                if (try patterns.withLabel(a, row.fields(), row.output_name)) |name| row.output_name = name;
            }
        }
    }

    pub fn setOutputDir(self: *Session, path: []const u8) !void {
        self.output_dir = try self.arena.allocator().dupe(u8, path);
    }

    pub fn applyPattern(self: *Session, pattern: []const u8) !void {
        const a = self.arena.allocator();
        for (self.rows.items) |*row| {
            row.output_name = try patterns.render(a, row.fields(), pattern, self.extension, .track);
        }
    }

    /// The caller frees each string and the slice.
    pub fn preview(self: *const Session, gpa: std.mem.Allocator, pattern: []const u8) ![][]u8 {
        const n = @min(preview_rows, self.rows.items.len);
        const out = try gpa.alloc([]u8, n);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |name| gpa.free(name);
            gpa.free(out);
        }
        for (self.rows.items[0..n], 0..) |row, i| {
            out[i] = try patterns.render(gpa, row.fields(), pattern, self.extension, .preview);
            done += 1;
        }
        return out;
    }

    /// Returns how many names changed.
    pub fn batchRename(self: *Session, find: []const u8, replace: []const u8) !usize {
        const a = self.arena.allocator();
        var updated: usize = 0;
        for (self.rows.items) |*row| {
            const original = row.output_name;
            if (strings.isBlank(original)) continue;

            var base = original;
            var extension = self.extension;
            if (std.mem.lastIndexOfScalar(u8, original, '.')) |dot| {
                if (dot > 0) {
                    base = original[0..dot];
                    extension = original[dot..];
                }
            }
            const renamed = try rename.renameBase(a, base, find, replace);
            const merged = try std.mem.concat(a, u8, &.{ renamed, extension });
            if (std.mem.eql(u8, merged, original)) continue;
            row.output_name = try patterns.outputName(a, row.fields(), merged);
            updated += 1;
        }
        return updated;
    }

    pub fn setOutputName(self: *Session, row: usize, value: []const u8) !void {
        const target = &self.rows.items[row];
        target.output_name = try patterns.outputName(self.arena.allocator(), target.fields(), value);
    }

    pub fn isReady(self: *const Session) bool {
        return self.sources.items.len > 0 and
            self.rows.items.len > 0 and
            strings.trim(self.output_dir).len > 0;
    }

    /// The strings point into the session. The caller frees the slice.
    pub fn splitItems(self: *const Session, gpa: std.mem.Allocator) ![]split.Item {
        const items = try gpa.alloc(split.Item, self.rows.items.len);
        for (self.rows.items, items) |row, *item| {
            item.* = .{ .track = row.track, .output_name = row.output_name, .source = row.source };
        }
        return items;
    }

    /// The caller frees the slice.
    pub fn originals(self: *const Session, gpa: std.mem.Allocator) ![]split.Source {
        const out = try gpa.alloc(split.Source, self.sources.items.len);
        for (self.sources.items, out) |source, *item| {
            item.* = .{ .cue = source.cue, .audio = source.audio };
        }
        return out;
    }

    pub fn audioSummary(self: *const Session, buf: []u8) []const u8 {
        const n = self.sources.items.len;
        if (n == 0) return "";
        if (n == 1) return names.fileName(self.sources.items[0].audio);
        return std.fmt.bufPrint(buf, "{d} audio files resolved", .{n}) catch "";
    }
};

/// `buf` needs at least 32 bytes.
pub fn formatSeconds(buf: []u8, seconds: f64) []const u8 {
    const minutes: u32 = @intFromFloat(@trunc(seconds / 60));
    const secs: u32 = @intFromFloat(@trunc(@rem(seconds, 60)));
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ minutes, secs }) catch unreachable;
}

/// `buf` needs at least 32 bytes.
pub fn durationText(buf: []u8, track: parser.Track) []const u8 {
    const end = track.end orelse return "Until end";
    return formatSeconds(buf, end - track.start);
}

const testing = std.testing;

fn mk(number: i32, title: []const u8, start: f64, end: ?f64) parser.Track {
    return .{ .number = number, .title = title, .artist = "Band", .start = start, .end = end };
}

const two_tracks = [_]parser.Track{
    mk(1, "Song", 0, 60),
    mk(2, "Other", 60, null),
};

test "add copies the cue, names rows with the default pattern and the label" {
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    try s.add("/music/My_Album.cue", "/music/album.flac", &two_tracks);

    try testing.expectEqual(@as(usize, 1), s.sources.items.len);
    const source = s.sources.items[0];
    try testing.expectEqualStrings("/music/My_Album.cue", source.cue);
    try testing.expectEqualStrings("/music/album.flac", source.audio);
    try testing.expectEqualStrings("My Album", source.label);

    try testing.expectEqual(@as(usize, 2), s.rows.items.len);
    try testing.expectEqualStrings("1 - Song.flac", s.rows.items[0].output_name);
    try testing.expectEqualStrings("2 - Other.flac", s.rows.items[1].output_name);
    for (s.rows.items) |row| {
        try testing.expectEqualStrings("My Album", row.label);
        try testing.expectEqualStrings("/music/album.flac", row.source);
        try testing.expectEqual(split.Status.pending, row.status);
    }
    try testing.expectEqualStrings("Band", s.rows.items[0].fields().artist);
    try testing.expectEqualStrings("My Album", s.rows.items[0].fields().source);
}

test "finishLoad adds each label once with two sources" {
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    try s.add("/m/Disc_1.cue", "/m/a.flac", &two_tracks);
    try s.add("/m/Disc_2.cue", "/m/b.flac", &two_tracks);
    try s.finishLoad(testing.io, "/m/Disc_1.cue");
    try s.finishLoad(testing.io, "/m/Disc_1.cue");

    try testing.expectEqualStrings("Disc 1 1 - Song.flac", s.rows.items[0].output_name);
    try testing.expectEqualStrings("Disc 1 2 - Other.flac", s.rows.items[1].output_name);
    try testing.expectEqualStrings("Disc 2 1 - Song.flac", s.rows.items[2].output_name);
    try testing.expectEqualStrings("Disc 2 2 - Other.flac", s.rows.items[3].output_name);
}

test "applyPattern renders every row, blank falls back to the default" {
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    try s.add("/m/a.cue", "/m/a.flac", &two_tracks);

    try s.applyPattern("{title}");
    try testing.expectEqualStrings("Song.flac", s.rows.items[0].output_name);
    try testing.expectEqualStrings("Other.flac", s.rows.items[1].output_name);

    try s.applyPattern("  ");
    try testing.expectEqualStrings("01 - Band - Song.flac", s.rows.items[0].output_name);
}

test "splitItems and originals mirror the session" {
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    try s.add("/m/a.cue", "/m/a.flac", &two_tracks);

    const items = try s.splitItems(testing.allocator);
    defer testing.allocator.free(items);
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("1 - Song.flac", items[0].output_name);
    try testing.expectEqualStrings("/m/a.flac", items[1].source);
    try testing.expectEqual(@as(i32, 2), items[1].track.number);

    const origins = try s.originals(testing.allocator);
    defer testing.allocator.free(origins);
    try testing.expectEqual(@as(usize, 1), origins.len);
    try testing.expectEqualStrings("/m/a.cue", origins[0].cue);
    try testing.expectEqualStrings("/m/a.flac", origins[0].audio);
}
