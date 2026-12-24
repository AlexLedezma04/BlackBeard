//! Moves files to the system's trash, which std does not cover.
const std = @import("std");
const builtin = @import("builtin");
const proc = @import("../proc/run.zig");
const fs = @import("root.zig");

/// Returns the paths still there: nothing is ever deleted for good. The caller
/// frees the slice, not the strings.
pub fn move(gpa: std.mem.Allocator, io: std.Io, paths: []const []const u8) error{OutOfMemory}![]const []const u8 {
    // What went wrong shows in what is left.
    if (paths.len > 0) moveAll(gpa, io, paths) catch {};
    var left: std.ArrayList([]const u8) = .empty;
    errdefer left.deinit(gpa);
    for (paths) |path| if (fs.stat(io, path) != null) try left.append(gpa, path);
    return left.toOwnedSlice(gpa);
}

fn moveAll(gpa: std.mem.Allocator, io: std.Io, paths: []const []const u8) !void {
    if (builtin.os.tag == .windows) return recycle(gpa, paths);
    const argv = try std.mem.concat(gpa, []const u8, &.{ program, paths });
    defer gpa.free(argv);
    _ = try proc.run(gpa, io, .{ .argv = argv }, .{ .ctx = undefined, .line = ignore });
}

const program: []const []const u8 = if (builtin.os.tag == .macos) &.{
    "/usr/bin/osascript", "-l", "JavaScript", "-e",
    \\ObjC.import("Foundation");
    \\function run(paths) {
    \\  for (const p of paths) $.NSFileManager.defaultManager.trashItemAtURLResultingItemURLError($.NSURL.fileURLWithPath(p), null, null);
    \\}
} else &.{ "gio", "trash", "--" };

fn ignore(_: *anyopaque, _: proc.Stream, _: []const u8) std.mem.Allocator.Error!void {}

/// The paths must be absolute, else Windows deletes them for good.
fn recycle(gpa: std.mem.Allocator, paths: []const []const u8) !void {
    var list: std.ArrayList(u16) = .empty;
    defer list.deinit(gpa);
    for (paths) |path| {
        if (!std.fs.path.isAbsolute(path)) return error.NotAbsolute;
        const wide = try std.unicode.utf8ToUtf16LeAlloc(gpa, path);
        defer gpa.free(wide);
        std.mem.replaceScalar(u16, wide, '/', '\\');
        try list.appendSlice(gpa, wide);
        try list.append(gpa, 0);
    }
    try list.append(gpa, 0);
    var op: FileOp = .{ .from = list.items.ptr };
    if (SHFileOperationW(&op) != 0) return error.Unexpected;
}

const fo_delete = 3;
/// ALLOWUNDO, NOCONFIRMATION, SILENT, NOERRORUI, and WANTNUKEWARNING: with no
/// dialogs, that one refuses what the bin cannot take.
const fof_to_bin = 0x40 | 0x10 | 0x4 | 0x400 | 0x4000;

/// SHFILEOPSTRUCTW on 64-bit Windows.
const FileOp = extern struct {
    window: ?*anyopaque = null,
    func: u32 = fo_delete,
    from: [*]const u16,
    to: ?[*]const u16 = null,
    flags: u16 = fof_to_bin,
    aborted: c_int = 0,
    mappings: ?*anyopaque = null,
    title: ?[*]const u16 = null,
};
extern "shell32" fn SHFileOperationW(op: *FileOp) callconv(.winapi) c_int;
