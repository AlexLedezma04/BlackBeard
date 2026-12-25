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

    /// `unpacked` is the folder of the portable app's helpers.
    pub fn findForProcess(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, unpacked: ?[]const u8) !Helpers {
        const exe_dir = try std.process.executableDirPathAlloc(io, gpa);
        defer gpa.free(exe_dir);

        return find(gpa, io, .{
            .exe_dir = unpacked orelse exe_dir,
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
