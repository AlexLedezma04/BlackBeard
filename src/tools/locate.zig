//! Finds the helper programs at startup: the shipped copy, then
//! BLACKBEARD_TOOLS_DIR, then PATH (debug builds only).
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/root.zig");

pub const Helper = enum { ffmpeg, ffprobe, sacd_extract };

/// The two programs of our ffmpeg build.
pub const Ffmpeg = struct {
    ffmpeg: []const u8,
    ffprobe: []const u8,
};

pub const Search = struct {
    exe_dir: []const u8,
    tools_dir: ?[]const u8 = null,
    path: ?[]const u8 = null,
    os: std.Target.Os.Tag = builtin.os.tag,
};

pub const Helpers = struct {
    found: std.EnumArray(Helper, ?[]u8),
    /// The shipped folder, named in the missing message.
    home: []u8,

    pub fn find(gpa: std.mem.Allocator, io: std.Io, search: Search) !Helpers {
        var helpers: Helpers = .{
            .found = .initFill(null),
            .home = try homeFolder(gpa, search),
        };
        errdefer helpers.deinit(gpa);

        for (std.enums.values(Helper)) |helper| {
            helpers.found.set(helper, try locate(gpa, io, search, helpers.home, helper));
        }
        return helpers;
    }

    pub fn findForProcess(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Helpers {
        const exe_dir = try std.process.executableDirPathAlloc(io, gpa);
        defer gpa.free(exe_dir);

        return find(gpa, io, .{
            .exe_dir = exe_dir,
            .tools_dir = nonEmpty(environ.get("BLACKBEARD_TOOLS_DIR")),
            .path = if (builtin.mode == .debug) nonEmpty(environ.get("PATH")) else null,
        });
    }

    pub fn deinit(self: *Helpers, gpa: std.mem.Allocator) void {
        var it = self.found.iterator();
        while (it.next()) |entry| {
            if (entry.value.*) |p| gpa.free(p);
        }
        gpa.free(self.home);
        self.* = undefined;
    }

    pub fn path(self: *const Helpers, helper: Helper) ?[]const u8 {
        return self.found.get(helper);
    }

    /// A `buf` too small gets a cut-off message.
    pub fn missing(self: *const Helpers, buf: []u8, helper: Helper) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        w.print("{s} BlackBeard looks for it in {s}. Reinstall BlackBeard, or set BLACKBEARD_TOOLS_DIR to a folder that has it.", .{
            reason(helper),
            self.home,
        }) catch {};
        return w.buffered();
    }
};

pub fn fileName(helper: Helper, os: std.Target.Os.Tag) []const u8 {
    return switch (helper) {
        inline else => |h| if (os == .windows) @tagName(h) ++ ".exe" else @tagName(h),
    };
}

fn reason(helper: Helper) []const u8 {
    return switch (helper) {
        .ffmpeg => "ffmpeg was not found, so files cannot be split or converted.",
        .ffprobe => "ffprobe was not found, so files cannot be analyzed.",
        .sacd_extract => "sacd_extract was not found, so SACD images cannot be extracted.",
    };
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len > 0) v else null;
}

/// `bin/` next to the exe; `Contents/Helpers/` on macOS.
fn homeFolder(gpa: std.mem.Allocator, search: Search) ![]u8 {
    if (search.os == .macos) {
        const contents = std.fs.path.dirname(search.exe_dir) orelse search.exe_dir;
        return std.fs.path.join(gpa, &.{ contents, "Helpers" });
    }
    return std.fs.path.join(gpa, &.{ search.exe_dir, "bin" });
}

fn locate(gpa: std.mem.Allocator, io: std.Io, search: Search, home: []const u8, helper: Helper) !?[]u8 {
    const name = fileName(helper, search.os);

    if (try inFolder(gpa, io, home, name)) |p| return p;
    if (search.tools_dir) |dir| {
        if (try inFolder(gpa, io, dir, name)) |p| return p;
    }
    if (search.path) |list| {
        const sep: u8 = if (search.os == .windows) ';' else ':';
        var entries = std.mem.splitScalar(u8, list, sep);
        while (entries.next()) |dir| {
            if (dir.len == 0) continue;
            if (try inFolder(gpa, io, dir, name)) |p| return p;
        }
    }
    return null;
}

fn inFolder(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !?[]u8 {
    const p = try std.fs.path.join(gpa, &.{ dir, name });
    errdefer gpa.free(p);
    if (fs.isFile(io, p)) return p;
    gpa.free(p);
    return null;
}

const testing = std.testing;
const Fixture = @import("../fs/root.zig").testing.Fixture;

fn findIn(search: Search) !Helpers {
    return Helpers.find(testing.allocator, testing.io, search);
}

test "the shipped bin folder wins over the override and PATH" {
    var f: Fixture = try .init(&.{ "exe/bin/ffmpeg", "override/ffmpeg", "pathdir/ffmpeg" });
    defer f.deinit();
    var helpers = try findIn(.{ .exe_dir = f.path("exe"), .tools_dir = f.path("override"), .path = f.path("pathdir"), .os = .linux });
    defer helpers.deinit(testing.allocator);
    try testing.expectEqualStrings(f.path("exe/bin/ffmpeg"), helpers.path(.ffmpeg).?);
}

test "macOS looks in Contents/Helpers and not in bin" {
    var f: Fixture = try .init(&.{ "Contents/MacOS/bin/ffmpeg", "Contents/Helpers/ffprobe" });
    defer f.deinit();
    var helpers = try findIn(.{ .exe_dir = f.path("Contents/MacOS"), .os = .macos });
    defer helpers.deinit(testing.allocator);
    try testing.expect(helpers.path(.ffmpeg) == null);
    try testing.expectEqualStrings(f.path("Contents/Helpers/ffprobe"), helpers.path(.ffprobe).?);
    try testing.expectEqualStrings(f.path("Contents/Helpers"), helpers.home);
}

test "windows adds .exe and splits PATH on ';'" {
    try testing.expectEqualStrings("ffmpeg.exe", fileName(.ffmpeg, .windows));
    try testing.expectEqualStrings("ffmpeg", fileName(.ffmpeg, .linux));

    var f: Fixture = try .init(&.{"pathdir/ffprobe.exe"});
    defer f.deinit();
    const list = try std.fmt.allocPrint(f.arena.allocator(), ";{s};", .{f.path("pathdir")});

    var win = try findIn(.{ .exe_dir = f.path("exe"), .path = list, .os = .windows });
    defer win.deinit(testing.allocator);
    try testing.expectEqualStrings(f.path("pathdir/ffprobe.exe"), win.path(.ffprobe).?);

    var linux = try findIn(.{ .exe_dir = f.path("exe"), .path = list, .os = .linux });
    defer linux.deinit(testing.allocator);
    try testing.expect(linux.path(.ffprobe) == null);
}
