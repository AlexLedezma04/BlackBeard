//! One panel's background work. A job never touches UI state: it posts messages,
//! and `wake` tells the UI thread to take them.
const std = @import("std");
const Mailbox = @import("../platform/mailbox.zig").Mailbox;

/// `Msg` must have `deinit(self, gpa)`.
pub fn Jobs(comptime Msg: type) type {
    return struct {
        io: std.Io,
        group: std.Io.Group = .init,
        mailbox: Mailbox(Msg),

        const Self = @This();

        /// `wake` must be safe to call from any thread.
        pub fn init(gpa: std.mem.Allocator, io: std.Io, wake: *const fn () void) Self {
            return .{ .io = io, .mailbox = .{ .allocator = gpa, .io = io, .wake = wake } };
        }

        /// Cancels and joins every job first.
        pub fn deinit(self: *Self) void {
            self.cancel();
            while (self.mailbox.take()) |msg| msg.deinit(self.mailbox.allocator);
            self.mailbox.deinit();
        }

        /// Runs `function(args)` on its own thread. It reports by posting, not returning.
        pub fn start(self: *Self, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) std.Io.ConcurrentError!void {
            return self.group.concurrent(self.io, function, args);
        }

        /// Any thread. Out of memory, the message is freed and lost.
        pub fn post(self: *Self, msg: Msg) void {
            self.mailbox.post(msg) catch msg.deinit(self.mailbox.allocator);
        }

        pub fn take(self: *Self) ?Msg {
            return self.mailbox.take();
        }

        /// Returns when all jobs have ended. Their messages stay in the mailbox.
        pub fn cancel(self: *Self) void {
            self.group.cancel(self.io);
        }
    };
}

const testing = std.testing;

const Note = struct {
    n: u32,
    fn deinit(_: Note, _: std.mem.Allocator) void {}
};

var woken: std.atomic.Value(u32) = .init(0);

fn countWake() void {
    _ = woken.fetchAdd(1, .monotonic);
}

fn count(jobs: *Jobs(Note), first: u32, n: u32) void {
    for (first..first + n) |i| jobs.post(.{ .n = @intCast(i) });
}

fn waitForCancel(jobs: *Jobs(Note), io: std.Io) error{Canceled}!void {
    io.sleep(.fromSeconds(60), .awake) catch |err| {
        jobs.post(.{ .n = 99 });
        return err;
    };
}

test "messages of jobs on other threads arrive, each waking the UI" {
    woken.store(0, .monotonic);
    var jobs: Jobs(Note) = .init(testing.allocator, testing.io, countWake);
    defer jobs.deinit();
    try jobs.start(count, .{ &jobs, 0, 50 });
    try jobs.start(count, .{ &jobs, 50, 50 });
    try jobs.group.await(testing.io);

    var seen: [100]bool = @splat(false);
    while (jobs.take()) |note| seen[note.n] = true;
    for (seen) |s| try testing.expect(s);
    try testing.expectEqual(@as(u32, 100), woken.load(.monotonic));
}

test "cancel stops a waiting job and waits for it" {
    var jobs: Jobs(Note) = .init(testing.allocator, testing.io, countWake);
    defer jobs.deinit();
    try jobs.start(waitForCancel, .{ &jobs, testing.io });
    jobs.cancel();
    try testing.expectEqual(@as(u32, 99), jobs.take().?.n);
    try testing.expect(jobs.take() == null);
}
