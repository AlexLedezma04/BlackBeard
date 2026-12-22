//! Finds the audio file a CUE sheet names.
const std = @import("std");
const fs = @import("../../fs/root.zig");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");
const media = @import("../../media/formats.zig");

/// Slices of `text`; the caller frees only the list.
pub fn declaredFiles(gpa: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        if (declaredName(strings.trim(raw))) |name| try list.append(gpa, name);
    }
    return list.toOwnedSlice(gpa);
}

fn declaredName(line: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, "FILE")) return null;
    const after = line["FILE".len..];
    if (after.len == 0 or !strings.isRegexSpace(after[0])) return null;

    var start: usize = 0;
    while (start < after.len and strings.isRegexSpace(after[start])) start += 1;
    const rest = after[start..];

    const name = if (rest.len > 0 and rest[0] == '"') quoted(rest[1..]) else typeless(rest);
    const trimmed = strings.trim(name);
    return if (trimmed.len == 0) null else trimmed;
}

fn quoted(body: []const u8) []const u8 {
    return body[0 .. std.mem.indexOfScalar(u8, body, '"') orelse body.len];
}

/// The last word is the file type (WAVE, MP3...).
fn typeless(rest: []const u8) []const u8 {
    var word = rest.len;
    while (word > 0 and !strings.isRegexSpace(rest[word - 1])) word -= 1;
    if (word == 0) return rest;
    var end = word;
    while (end > 0 and strings.isRegexSpace(rest[end - 1])) end -= 1;
    return rest[0..end];
}

/// The audio file's path, or why there is none. Both owned.
pub const Resolved = union(enum) {
    audio: []u8,
    missing: []u8,

    pub fn deinit(r: Resolved, gpa: std.mem.Allocator) void {
        switch (r) {
            inline else => |owned| gpa.free(owned),
        }
    }
};

pub fn resolve(gpa: std.mem.Allocator, io: std.Io, cue_path: []const u8, text: []const u8) !Resolved {
    const dir = std.fs.path.dirname(cue_path) orelse ".";
    const declared = try declaredFiles(gpa, text);
    defer gpa.free(declared);
    if (declared.len == 0) return .{ .missing = try gpa.dupe(u8, "No FILE entry found in CUE sheet") };

    for (declared) |raw| {
        const name = try normalize(gpa, raw);
        defer gpa.free(name);
        if (try find(gpa, io, dir, name)) |path| return .{ .audio = path };

        const base = names.baseName(name);
        for (std.enums.values(media.AudioFormat)) |format| {
            const candidate = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ base, format.extension() });
            defer gpa.free(candidate);
            if (try find(gpa, io, dir, candidate)) |path| return .{ .audio = path };
        }
    }
    return .{ .missing = try notFoundMessage(gpa, io, dir, declared) };
}

fn normalize(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    const buf = try gpa.dupe(u8, raw);
    std.mem.replaceScalar(u8, buf, '\\', '/');
    return buf;
}

/// Matches exactly first, then ignoring case.
fn find(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !?[]u8 {
    const exact = try std.fs.path.join(gpa, &.{ dir, name });
    if (fs.stat(io, exact) != null) return exact;
    gpa.free(exact);
    return findIgnoringCase(gpa, io, dir, name);
}

fn findIgnoringCase(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !?[]u8 {
    var opened = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer opened.close(io);
    var it = opened.iterate();
    while (try it.next(io)) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.name, name)) continue;
        const path = try std.fs.path.join(gpa, &.{ dir, entry.name });
        if (isRegularFile(io, entry, path)) return path;
        gpa.free(path);
    }
    return null;
}

/// Links and unknown kinds are checked by their path.
fn isRegularFile(io: std.Io, entry: std.Io.Dir.Entry, path: []const u8) bool {
    return switch (entry.kind) {
        .file => true,
        .sym_link, .unknown => fs.isFile(io, path),
        else => false,
    };
}

fn notFoundMessage(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, declared: []const []const u8) ![]u8 {
    var msg: std.ArrayList(u8) = .empty;
    errdefer msg.deinit(gpa);
    try msg.appendSlice(gpa, "Audio file not found. Declared in CUE: ");
    for (declared, 0..) |name, i| {
        if (i > 0) try msg.appendSlice(gpa, ", ");
        try msg.appendSlice(gpa, name);
    }

    const available = try availableAudio(gpa, io, dir);
    defer gpa.free(available);
    if (available.len > 0) {
        try msg.appendSlice(gpa, ". Available audio files in directory: ");
        try msg.appendSlice(gpa, available);
    }
    return msg.toOwnedSlice(gpa);
}

fn availableAudio(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var opened = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return out.toOwnedSlice(gpa);
    defer opened.close(io);
    var it = opened.iterate();
    while (try it.next(io)) |entry| {
        if (media.AudioFormat.fromExtension(names.extensionNoDot(entry.name)) == null) continue;
        const path = try std.fs.path.join(gpa, &.{ dir, entry.name });
        defer gpa.free(path);
        if (!isRegularFile(io, entry, path)) continue;
        if (out.items.len > 0) try out.appendSlice(gpa, ", ");
        try out.appendSlice(gpa, entry.name);
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;

fn expectAudio(want: []const u8, r: Resolved) !void {
    defer r.deinit(testing.allocator);
    switch (r) {
        .audio => |path| try testing.expectEqualStrings(want, path),
        .missing => |msg| {
            std.debug.print("unexpected missing: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

fn expectMissing(want: []const u8, r: Resolved) !void {
    defer r.deinit(testing.allocator);
    switch (r) {
        .missing => |msg| try testing.expectEqualStrings(want, msg),
        .audio => |path| {
            std.debug.print("unexpected audio: {s}\n", .{path});
            return error.TestUnexpectedResult;
        },
    }
}

test "declaredFiles: quoted names keep their spaces" {
    const got = try declaredFiles(testing.allocator, "FILE \"my song.wav\" WAVE");
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("my song.wav", got[0]);
}

test "resolve: the case of the name does not matter" {
    var f: Fixture = try .init(&.{ "album/x.cue", "album/My Song.wav" });
    defer f.deinit();
    // Windows and macOS open the name as the CUE has it; elsewhere it is the real one.
    const as_declared = fs.isFile(testing.io, f.path("album/my song.WAV"));
    const want = if (as_declared) "album/my song.WAV" else "album/My Song.wav";
    try expectAudio(f.path(want), try resolve(testing.allocator, testing.io, f.path("album/x.cue"), "FILE \"my song.WAV\" WAVE"));
}

test "resolve: extension fallback to another audio format" {
    var f: Fixture = try .init(&.{ "album/x.cue", "album/a.flac" });
    defer f.deinit();
    try expectAudio(f.path("album/a.flac"), try resolve(testing.allocator, testing.io, f.path("album/x.cue"), "FILE \"a.wav\" WAVE"));
}

test "resolve: not found lists the audio files in the folder" {
    var f: Fixture = try .init(&.{ "album/x.cue", "album/other.mp3", "album/notes.txt" });
    defer f.deinit();
    try expectMissing(
        "Audio file not found. Declared in CUE: gone.wav. Available audio files in directory: other.mp3",
        try resolve(testing.allocator, testing.io, f.path("album/x.cue"), "FILE \"gone.wav\" WAVE"),
    );
}
