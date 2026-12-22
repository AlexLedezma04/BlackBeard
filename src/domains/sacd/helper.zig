//! Runs sacd_extract, keeping its last lines for error messages.
const std = @import("std");
const strings = @import("../../text/strings.zig");
const proc = @import("../../proc/run.zig");

const context_lines = 5;

/// The last non-empty lines. Owned.
pub const LastLines = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *LastLines) void {
        for (self.items.items) |s| self.gpa.free(s);
        self.items.deinit(self.gpa);
    }

    pub fn add(self: *LastLines, line: []const u8) !void {
        const text = strings.strip(line);
        if (text.len == 0) return;
        const copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(copy);
        if (self.items.items.len == context_lines) self.gpa.free(self.items.orderedRemove(0));
        try self.items.append(self.gpa, copy);
    }

    /// Joined by " | ". The caller frees it.
    pub fn join(self: *const LastLines, gpa: std.mem.Allocator) ![]u8 {
        return std.mem.join(gpa, " | ", self.items.items);
    }
};

/// `failed` is owned.
pub const Ran = union(enum) { exit: u32, failed: []u8 };

/// `text` is valid only during the call.
pub const OnLine = struct {
    ctx: *anyopaque,
    line: *const fn (ctx: *anyopaque, text: []const u8) std.mem.Allocator.Error!void,
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, timeout: std.Io.Timeout, on_line: OnLine, last: *LastLines) !Ran {
    var lines: Lines = .{ .on_line = on_line, .last = last };
    const term = proc.run(gpa, io, .{ .argv = argv, .timeout = timeout }, .{ .ctx = &lines, .line = Lines.line }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory, error.Timeout => return err,
        else => return .{ .failed = if (proc.isSpawnError(err))
            try std.fmt.allocPrint(gpa, "IOException: Cannot run program \"{s}\": {s}", .{ argv[0], proc.cannotRun(err) })
        else
            try failure(gpa, err) },
    };
    return .{ .exit = proc.exitCode(term) };
}

const Lines = struct {
    on_line: OnLine,
    last: *LastLines,

    fn line(ctx: *anyopaque, _: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
        const self: *Lines = @ptrCast(@alignCast(ctx));
        try self.last.add(text);
        try self.on_line.line(self.on_line.ctx, text);
    }
};

/// The caller frees it.
pub fn failure(gpa: std.mem.Allocator, err: anyerror) error{ OutOfMemory, Canceled }![]u8 {
    return switch (err) {
        error.OutOfMemory, error.Canceled => |e| e,
        else => std.fmt.allocPrint(gpa, "IOException: {s}", .{@errorName(err)}),
    };
}

/// Works even while the task is being cancelled.
pub fn deleteTree(io: std.Io, path: []const u8) void {
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    std.Io.Dir.cwd().deleteTree(io, path) catch {};
}

/// The caller frees the path.
pub fn makeTempDir(gpa: std.mem.Allocator, io: std.Io, parent: []const u8, prefix: []const u8) ![]u8 {
    while (true) {
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        const n = std.mem.readInt(u64, &bytes, .little) >> 1;
        const path = try std.fmt.allocPrint(gpa, "{s}{c}{s}{d}", .{ parent, std.fs.path.sep, prefix, n });
        std.Io.Dir.cwd().createDir(io, path, .default_dir) catch |err| {
            gpa.free(path);
            if (err == error.PathAlreadyExists) continue;
            return err;
        };
        return path;
    }
}
