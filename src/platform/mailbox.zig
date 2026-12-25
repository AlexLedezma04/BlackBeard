const std = @import("std");

/// A thread-safe queue. The main thread owns and frees every item it takes.
pub fn Mailbox(comptime T: type) type {
    return struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        /// Must be safe to call from any thread.
        wake: *const fn () void,
        mutex: std.Io.Mutex = .init,
        items: std.ArrayList(T) = .empty,

        const Self = @This();

        pub fn deinit(self: *Self) void {
            self.items.deinit(self.allocator);
        }

        /// On failure the caller still owns `item`.
        pub fn post(self: *Self, item: T) !void {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                try self.items.append(self.allocator, item);
            }
            self.wake();
        }

        pub fn take(self: *Self) ?T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return if (self.items.items.len > 0) self.items.orderedRemove(0) else null;
        }
    };
}
