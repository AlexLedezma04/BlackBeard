//! Runs a helper program and hands over its output line by line.
//! Both pipes are read at once, so neither can fill up and block it.
const std = @import("std");
const builtin = @import("builtin");
const Lines = @import("lines.zig").Lines;

pub const Stream = enum { stdout, stderr };

/// `text` is valid only during the call.
pub const Output = struct {
    ctx: *anyopaque,
    line: *const fn (ctx: *anyopaque, stream: Stream, text: []const u8) std.mem.Allocator.Error!void,
};

pub const Options = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    timeout: std.Io.Timeout = .none,
};

pub const Term = std.process.Child.Term;

/// On any error the program is killed and waited for.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options, out: Output) !Term {
    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = if (options.cwd) |path| .{ .path = path } else .inherit,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    lowerPriority(child.id.?);
    defer child.kill(io);

    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    // Before `deinit`, which on Windows waits until the program writes or exits.
    defer if (child.id) |id| forceKill(id);

    var lines: [2]Lines = .{ .{}, .{} };
    const deadline = options.timeout.toDeadline(io);
    while (reader.fill(64, deadline)) |_| {
        for (&lines, 0..) |*l, i| try send(l, reader.reader(i), @fromBackingInt(@intCast(i)), out, false);
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try reader.checkAnyError();
    for (&lines, 0..) |*l, i| try send(l, reader.reader(i), @fromBackingInt(@intCast(i)), out, true);
    return child.wait(io);
}

/// std's kill sends SIGTERM, which a program may ignore.
fn forceKill(id: std.process.Child.Id) void {
    if (builtin.os.tag == .windows) {
        _ = struct {
            extern "kernel32" fn TerminateProcess(process: std.os.windows.HANDLE, code: c_uint) callconv(.winapi) c_int;
        }.TerminateProcess(id, 1);
    } else {
        _ = std.posix.system.kill(id, .KILL);
    }
}

/// Other programs go first when the machine is busy.
fn lowerPriority(id: std.process.Child.Id) void {
    if (builtin.os.tag == .windows) {
        const below_normal = 0x4000;
        _ = struct {
            extern "kernel32" fn SetPriorityClass(process: std.os.windows.HANDLE, class: u32) callconv(.winapi) c_int;
        }.SetPriorityClass(id, below_normal);
    } else {
        const which_process = 0;
        _ = struct {
            extern "c" fn setpriority(which: c_int, who: c_uint, nice: c_int) c_int;
        }.setpriority(which_process, @intCast(id), 10);
    }
}

fn send(lines: *Lines, r: *std.Io.Reader, stream: Stream, out: Output, end: bool) !void {
    while (true) {
        const step = lines.next(r.buffered());
        r.toss(step.used);
        try out.line(out.ctx, stream, step.line orelse break);
    }
    if (end) if (lines.rest(r.buffered())) |last| {
        r.toss(last.len);
        try out.line(out.ctx, stream, last);
    };
}

/// 128 + the signal when one killed it.
pub fn exitCode(term: Term) u32 {
    return switch (term) {
        .exited => |c| c,
        .signal => |sig| 128 + @as(u32, @intCast(@backingInt(sig))),
        else => 1,
    };
}

/// The OS's message, by its errno.
pub fn cannotRun(err: anyerror) []const u8 {
    const windows = @import("builtin").os.tag == .windows;
    return switch (err) {
        error.FileNotFound => if (windows) "CreateProcess error=2, The system cannot find the file specified" else "Exec failed, error: 2 (No such file or directory) ",
        error.AccessDenied, error.PermissionDenied => if (windows) "CreateProcess error=5, Access is denied" else "Exec failed, error: 13 (Permission denied) ",
        else => @errorName(err),
    };
}

/// The program never ran.
pub fn isSpawnError(err: anyerror) bool {
    inline for (@typeInfo(std.process.SpawnError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return true;
    }
    return false;
}

pub fn failureMessage(a: std.mem.Allocator, program: []const u8, err: anyerror) error{OutOfMemory}![]u8 {
    if (isSpawnError(err)) return std.fmt.allocPrint(a, "Cannot run program \"{s}\": {s}", .{ program, cannotRun(err) });
    return a.dupe(u8, @errorName(err));
}
