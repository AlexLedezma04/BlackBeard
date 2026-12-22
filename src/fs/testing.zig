const std = @import("std");
const testing = std.testing;

/// A tmp folder with `files` made in it, each holding its own path as content.
pub const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    pub fn init(files: []const []const u8) !Fixture {
        var f: Fixture = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator), .root = "" };
        errdefer f.deinit();
        f.root = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator());
        for (files) |file| {
            if (std.fs.path.dirname(file)) |dir| try f.tmp.dir.createDirPath(testing.io, dir);
            try f.tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = file });
        }
        return f;
    }

    pub fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    pub fn path(f: *Fixture, sub: []const u8) []const u8 {
        const a = f.arena.allocator();
        const native = a.dupe(u8, sub) catch @panic("OOM");
        std.mem.replaceScalar(u8, native, '/', std.fs.path.sep);
        return std.fs.path.join(a, &.{ f.root, native }) catch @panic("OOM");
    }

    pub fn read(f: *Fixture, sub: []const u8) ![]u8 {
        return f.tmp.dir.readFileAlloc(testing.io, sub, f.arena.allocator(), .unlimited);
    }

    pub fn expectNames(f: *Fixture, want: []const []const u8) !void {
        return f.expectNamesIn(".", want);
    }

    pub fn expectNamesIn(f: *Fixture, sub: []const u8, want: []const []const u8) !void {
        const a = f.arena.allocator();
        var got: std.ArrayList([]const u8) = .empty;
        var dir = try f.tmp.dir.openDir(testing.io, sub, .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| try got.append(a, try a.dupe(u8, entry.name));
        std.mem.sort([]const u8, got.items, {}, lessThan);
        try testing.expectEqual(want.len, got.items.len);
        for (want, got.items) |w, g| try testing.expectEqualStrings(w, g);
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }
};
