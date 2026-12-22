//! The user's own filename patterns. Names match ignoring case.
const std = @import("std");
const strings = @import("../../text/strings.zig");
const patterns = @import("patterns.zig");
const Pattern = patterns.Pattern;

pub const file_name = "filename-patterns.zon";

pub const required_message = "Pattern name and pattern value are required";

const File = struct { patterns: []const Pattern };

pub const UserPatterns = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Pattern) = .empty,

    pub fn init(gpa: std.mem.Allocator) UserPatterns {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *UserPatterns) void {
        self.arena.deinit();
    }

    /// A file that does not parse is an error, so it is never overwritten.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !UserPatterns {
        var self: UserPatterns = .init(gpa);
        errdefer self.deinit();
        const a = self.arena.allocator();
        const cwd = std.Io.Dir.cwd();
        if (cwd.readFileAllocOptions(io, path, a, .limited(max_size), .of(u8), 0)) |source| {
            var diagnostics: std.zon.parse.Diagnostics = .{ .errors = &.{} };
            const file = try std.zon.parse.fromSlice(File, .{ .gpa = gpa, .arena = a, .source = source, .diagnostics = &diagnostics });
            for (file.patterns) |p| try self.append(p);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        return self;
    }

    pub fn save(self: *const UserPatterns, io: std.Io, path: []const u8) !void {
        var text: std.Io.Writer.Allocating = .init(self.arena.child_allocator);
        defer text.deinit();
        try std.zon.stringify.serialize(File{ .patterns = self.items.items }, .{}, &text.writer);
        try text.writer.writeByte('\n');
        var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, text.written());
        try atomic.replace(io);
    }

    /// Replaces a pattern of the same name.
    pub fn put(self: *UserPatterns, name: []const u8, pattern: []const u8) !void {
        const n = strings.trim(name);
        const p = strings.trim(pattern);
        if (n.len == 0 or p.len == 0) return error.Required;
        const a = self.arena.allocator();
        const entry: Pattern = .{ .name = try a.dupe(u8, n), .pattern = try a.dupe(u8, p) };
        if (self.find(n)) |i| self.items.items[i] = entry else try self.items.append(a, entry);
    }

    /// True when one was there.
    pub fn remove(self: *UserPatterns, name: []const u8) bool {
        const n = strings.trim(name);
        if (n.len == 0) return false;
        const before = self.items.items.len;
        var kept: usize = 0;
        for (self.items.items) |p| {
            if (std.ascii.eqlIgnoreCase(p.name, n)) continue;
            self.items.items[kept] = p;
            kept += 1;
        }
        self.items.shrinkRetainingCapacity(kept);
        return kept != before;
    }

    pub fn isUser(self: *const UserPatterns, name: []const u8) bool {
        return !strings.isBlank(name) and self.find(strings.trim(name)) != null;
    }

    /// Built-in ones first. The caller frees the slice, not the strings.
    pub fn all(self: *const UserPatterns, gpa: std.mem.Allocator) ![]Pattern {
        return std.mem.concat(gpa, Pattern, &.{ &patterns.builtin, self.items.items });
    }

    fn find(self: *const UserPatterns, name: []const u8) ?usize {
        for (self.items.items, 0..) |p, i| {
            if (std.ascii.eqlIgnoreCase(p.name, name)) return i;
        }
        return null;
    }

    fn append(self: *UserPatterns, p: Pattern) !void {
        if (strings.isBlank(p.name) or strings.isBlank(p.pattern)) return;
        try self.items.append(self.arena.allocator(), p);
    }
};

/// A patterns file is small; a bigger one is not ours.
const max_size = 1024 * 1024;

const testing = std.testing;
const Fixture = @import("../../fs/root.zig").testing.Fixture;

fn expectPatterns(got: []const Pattern, want: []const [2][]const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w[0], g.name);
        try testing.expectEqualStrings(w[1], g.pattern);
    }
}

test "save then load gives the same patterns" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    const path = f.path("config/" ++ file_name);
    {
        var u: UserPatterns = .init(testing.allocator);
        defer u.deinit();
        try u.put("Quote \" and \\", "a\\b\n{title}");
        try u.put("Café", "{track:02d}. {title}");
        try u.save(testing.io, path);
    }
    var u: UserPatterns = try .load(testing.allocator, testing.io, path);
    defer u.deinit();
    try expectPatterns(u.items.items, &.{ .{ "Quote \" and \\", "a\\b\n{title}" }, .{ "Café", "{track:02d}. {title}" } });
}

test "a broken file is an error, and stays as it is" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = ".{ .patterns = .{ oops" });
    try testing.expectError(error.ParseZon, UserPatterns.load(testing.allocator, testing.io, f.path(file_name)));
    try testing.expectEqualStrings(".{ .patterns = .{ oops", try f.read(file_name));
}
