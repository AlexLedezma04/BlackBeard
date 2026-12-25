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
