//! The loaded tracks. Strings live in one arena until `clear`, as a running
//! split points into it.
const std = @import("std");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");
const text_rename = @import("../../text/rename.zig");
const parser = @import("parser.zig");
const patterns = @import("patterns.zig");
const split = @import("split.zig");
const batch = @import("../../jobs/batch.zig");
const split_args = @import("split_args.zig");

pub const Row = struct {
    track: parser.Track,
    output_name: []const u8,
    source: []const u8,
    label: []const u8,
    state: batch.State = .{},

    pub fn fields(self: Row) patterns.Fields {
        return .{
            .number = self.track.number,
            .title = self.track.title,
            .artist = self.track.artist,
            .source = self.label,
        };
    }

    /// A track already cut is cut again under its new name.
    fn rename(self: *Row, name: []const u8) void {
        if (std.mem.eql(u8, name, self.output_name)) return;
        self.output_name = name;
        self.state = .{};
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
            const name = try patterns.render(a, fields, patterns.default.pattern, ext);
            try self.rows.append(a, .{ .track = copy, .output_name = name, .source = audio, .label = label });
        }
        if (self.sources.items.len > 1) try self.labelNames();
    }

    /// Each name once, so tracks of two CUE files do not clash.
    fn labelNames(self: *Session) !void {
        for (self.rows.items) |*row| {
            // Its file has the old name, or soon will.
            if (row.state.in_batch or row.state.status == .completed) continue;
            if (try patterns.withLabel(self.arena.allocator(), row.fields(), row.output_name)) |name| row.output_name = name;
        }
    }

    pub fn setStatus(self: *Session, row: usize, status: batch.Status, why: []const u8) !void {
        const r = &self.rows.items[row];
        const message = if (why.len == 0) "" else try std.fmt.allocPrint(self.arena.allocator(), "Track {d}: {s}", .{ r.track.number, why });
        r.state.set(status, message);
    }

    /// The caller frees it.
    fn trackName(self: *const Session, gpa: std.mem.Allocator, row: Row, pattern: []const u8) ![]u8 {
        const name = try patterns.render(gpa, row.fields(), pattern, self.extension);
        if (self.sources.items.len < 2) return name;
        errdefer gpa.free(name);
        const labelled = try patterns.withLabel(gpa, row.fields(), name) orelse return name;
        gpa.free(name);
        return labelled;
    }

    pub fn applyPattern(self: *Session, pattern: []const u8) !void {
        const a = self.arena.allocator();
        for (self.rows.items) |*row| {
            row.rename(try self.trackName(a, row.*, pattern));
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
            out[i] = try self.trackName(gpa, row, pattern);
            done += 1;
        }
        return out;
    }

    /// Returns how many names changed.
    pub fn batchRename(self: *Session, edit: text_rename.Edit) !usize {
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
            const renamed = try text_rename.renameBase(a, base, edit);
            const merged = try std.mem.concat(a, u8, &.{ renamed, extension });
            if (std.mem.eql(u8, merged, original)) continue;
            row.rename(try patterns.outputName(a, row.fields(), merged));
            updated += 1;
        }
        return updated;
    }

    pub fn setOutputName(self: *Session, row: usize, value: []const u8) !void {
        const target = &self.rows.items[row];
        target.rename(try patterns.outputName(self.arena.allocator(), target.fields(), value));
    }

    /// The strings point into the session. The caller frees the slice.
    pub fn splitItems(self: *const Session, gpa: std.mem.Allocator) ![]split.Item {
        const items = try gpa.alloc(split.Item, self.rows.items.len);
        for (self.rows.items, items) |row, *item| {
            item.* = .{ .track = row.track, .output_name = row.output_name, .source = row.source, .done = row.state.status == .completed };
        }
        return items;
    }

    /// The CUE and audio files the last batch finished: all their tracks are cut.
    /// The caller frees the slice.
    pub fn finished(self: *const Session, gpa: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        for (self.sources.items) |source| if (self.isFinished(source.audio)) try out.appendSlice(gpa, &.{ source.cue, source.audio });
        return out.toOwnedSlice(gpa);
    }

    fn isFinished(self: *const Session, audio: []const u8) bool {
        var worked = false;
        for (self.rows.items) |row| {
            if (!std.mem.eql(u8, row.source, audio)) continue;
            if (row.state.status != .completed) return false;
            worked = worked or row.state.in_batch;
        }
        return worked;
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
    try testing.expectEqualStrings("01 - Song.flac", s.rows.items[0].output_name);
    try testing.expectEqualStrings("02 - Other.flac", s.rows.items[1].output_name);
    for (s.rows.items) |row| {
        try testing.expectEqualStrings("My Album", row.label);
        try testing.expectEqualStrings("/music/album.flac", row.source);
        try testing.expectEqual(batch.Status.pending, row.state.status);
    }
    try testing.expectEqualStrings("Band", s.rows.items[0].fields().artist);
    try testing.expectEqualStrings("My Album", s.rows.items[0].fields().source);
}

test "with two sources, each name has its label once" {
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    try s.add("/m/Disc_1.cue", "/m/a.flac", &two_tracks);
    try s.add("/m/Disc_2.cue", "/m/b.flac", &two_tracks);
    try s.applyPattern("");

    try testing.expectEqualStrings("Disc 1 01 - Song.flac", s.rows.items[0].output_name);
    try testing.expectEqualStrings("Disc 1 02 - Other.flac", s.rows.items[1].output_name);
    try testing.expectEqualStrings("Disc 2 01 - Song.flac", s.rows.items[2].output_name);
    try testing.expectEqualStrings("Disc 2 02 - Other.flac", s.rows.items[3].output_name);
}

test "applyPattern renders every row, blank falls back to the default" {
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    try s.add("/m/a.cue", "/m/a.flac", &two_tracks);

    try s.applyPattern("{title}");
    try testing.expectEqualStrings("Song.flac", s.rows.items[0].output_name);
    try testing.expectEqualStrings("Other.flac", s.rows.items[1].output_name);

    try s.applyPattern("  ");
    try testing.expectEqualStrings("01 - Song.flac", s.rows.items[0].output_name);
}

test "only sources the last batch finished are given back" {
    var s: Session = .init(testing.allocator);
    defer s.deinit();
    try s.add("/m/a.cue", "/m/a.flac", &two_tracks);
    try s.add("/m/b.cue", "/m/b.flac", &two_tracks);
    batch.start(s.rows.items);
    for ([_]batch.Status{ .completed, .completed, .completed, .failed }, 0..) |status, i| try s.setStatus(i, status, "");
    try s.add("/m/c.cue", "/m/c.flac", &two_tracks);
    try expectFinished(&s, &.{ "/m/a.cue", "/m/a.flac" });

    const items = try s.splitItems(testing.allocator);
    defer testing.allocator.free(items);
    try testing.expect(items[2].done and !items[3].done);

    batch.start(s.rows.items);
    try s.setStatus(3, .completed, "");
    try expectFinished(&s, &.{ "/m/b.cue", "/m/b.flac" });
}

fn expectFinished(s: *const Session, want: []const []const u8) !void {
    const got = try s.finished(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}
