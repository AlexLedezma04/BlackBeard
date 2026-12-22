//! Runs a batch a few items at a time.
const std = @import("std");

const max_workers = 4;

/// At most half the cores, so other programs keep room.
fn workers() usize {
    return std.math.clamp((std.Thread.getCpuCount() catch 1) / 2, 1, max_workers);
}

/// Calls `function(ctx, index)` for every index below `count`, from several
/// threads, in order of start. Returns when all have ended.
pub fn forEach(io: std.Io, count: usize, ctx: anytype, comptime function: fn (@TypeOf(ctx), usize) error{Canceled}!void) error{Canceled}!void {
    const Worker = struct {
        fn run(c: @TypeOf(ctx), n: usize, next: *std.atomic.Value(usize)) error{Canceled}!void {
            while (true) {
                const i = next.fetchAdd(1, .monotonic);
                if (i >= n) return;
                try function(c, i);
            }
        }
    };
    var next: std.atomic.Value(usize) = .init(0);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (0..@min(workers(), count)) |_| group.async(io, Worker.run, .{ ctx, count, &next });
    try group.await(io);
}

const testing = std.testing;

test "every index is visited once" {
    const Seen = struct {
        counts: [100]std.atomic.Value(u8) = @splat(.init(0)),
        fn visit(self: *@This(), i: usize) error{Canceled}!void {
            _ = self.counts[i].fetchAdd(1, .monotonic);
        }
    };
    var seen: Seen = .{};
    try forEach(testing.io, seen.counts.len, &seen, Seen.visit);
    for (&seen.counts) |*n| try testing.expectEqual(@as(u8, 1), n.load(.monotonic));
}
