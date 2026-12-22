//! The process runner against tests/child.zig.
const std = @import("std");
const testing = std.testing;
const proc = @import("blackbeard").proc.run;
const child = @import("test_options").child;

const Collected = struct {
    lines: std.ArrayList(struct { stream: proc.Stream, text: []u8 }) = .empty,
    /// Another thread reads it.
    ready: std.atomic.Value(bool) = .init(false),

    fn output(self: *Collected) proc.Output {
        return .{ .ctx = self, .line = line };
    }

    fn line(ctx: *anyopaque, stream: proc.Stream, text: []const u8) std.mem.Allocator.Error!void {
        const self: *Collected = @ptrCast(@alignCast(ctx));
        const copy = try testing.allocator.dupe(u8, text);
        errdefer testing.allocator.free(copy);
        try self.lines.append(testing.allocator, .{ .stream = stream, .text = copy });
        if (std.mem.eql(u8, text, "ready")) self.ready.store(true, .release);
    }

    fn deinit(self: *Collected) void {
        for (self.lines.items) |item| testing.allocator.free(item.text);
        self.lines.deinit(testing.allocator);
    }

    fn expectLines(self: *const Collected, stream: proc.Stream, want: []const []const u8) !void {
        var got: usize = 0;
        for (self.lines.items) |item| {
            if (item.stream != stream) continue;
            try testing.expect(got < want.len);
            try testing.expectEqualStrings(want[got], item.text);
            got += 1;
        }
        try testing.expectEqual(want.len, got);
    }
};

fn runChild(c: *Collected, args: []const []const u8, timeout: std.Io.Timeout) !proc.Term {
    const argv = try std.mem.concat(testing.allocator, []const u8, &.{ &.{child}, args });
    defer testing.allocator.free(argv);
    return proc.run(testing.allocator, testing.io, .{ .argv = argv, .timeout = timeout }, c.output());
}

test "1 MiB on stderr does not stop the program, and every line arrives" {
    const x_line: [1023]u8 = @splat('x');
    var want_stderr: [1024][]const u8 = undefined;
    @memset(&want_stderr, &x_line);

    var c: Collected = .{};
    defer c.deinit();
    const term = try runChild(&c, &.{ "stderr", "1048576" }, .none);
    try testing.expectEqualDeep(proc.Term{ .exited = 0 }, term);
    try c.expectLines(.stderr, &want_stderr);
    try c.expectLines(.stdout, &.{"done"});
}

test "Unicode, spaces, quotes and empty arguments pass as they are" {
    const args = [_][]const u8{
        "Café del Mar",
        "坂本龍一 — Кино",
        "with  two  spaces",
        "",
        "say \"hi\"",
        "back\\slash\\",
        "100%",
    };
    var c: Collected = .{};
    defer c.deinit();
    const term = try runChild(&c, &([_][]const u8{"echo"} ++ args), .none);
    try testing.expectEqualDeep(proc.Term{ .exited = 0 }, term);
    try c.expectLines(.stdout, &args);
}

test "cancelling the task kills the program and waits for it" {
    const give_up: std.Io.Duration = .fromSeconds(10);
    const sleep_args = [_][]const u8{"sleep"};
    var c: Collected = .{};
    defer c.deinit();
    const start = std.Io.Clock.Timestamp.now(testing.io, .awake);

    var future = try testing.io.concurrent(runChild, .{ &c, &sleep_args, .none });
    // For the failure paths: cancel before `c` is freed.
    defer _ = future.cancel(testing.io) catch {};

    while (!c.ready.load(.acquire)) {
        if (start.untilNow(testing.io).raw.nanoseconds >= give_up.nanoseconds) return error.ReadyNeverCame;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }

    try testing.expectError(error.Canceled, future.cancel(testing.io));
    try testing.expect(start.untilNow(testing.io).raw.nanoseconds < give_up.nanoseconds);
    try c.expectLines(.stdout, &.{"ready"});
}
