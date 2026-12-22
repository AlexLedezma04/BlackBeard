const std = @import("std");
const testing = std.testing;
const bb = @import("blackbeard");
const proc = bb.proc.run;
const options = @import("test_options");

pub const Helpers = bb.tools.locate.Helpers;

pub fn findHelpers(exe_dir: []const u8) !Helpers {
    return Helpers.find(testing.allocator, testing.io, .{ .exe_dir = exe_dir, .tools_dir = options.tools_dir });
}

pub fn exitsOk(argv: []const []const u8) bool {
    const term = proc.run(testing.allocator, testing.io, .{ .argv = argv }, .{ .ctx = undefined, .line = ignoreLine }) catch return false;
    return term == .exited and term.exited == 0;
}

pub fn runOk(argv: []const []const u8) !void {
    try testing.expect(exitsOk(argv));
}

fn ignoreLine(_: *anyopaque, _: proc.Stream, _: []const u8) std.mem.Allocator.Error!void {}
