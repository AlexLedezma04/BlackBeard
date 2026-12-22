const std = @import("std");
const decode = @import("../../text/decode.zig");

/// A CUE sheet is small; a file past this is not one.
const max_size = 16 * 1024 * 1024;

/// Decoded to UTF-8. The caller frees it.
pub fn read(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_size));
    defer gpa.free(bytes);
    return (try decode.decode(gpa, bytes)).text;
}

test read {
    var f: @import("../../fs/root.zig").testing.Fixture = try .init(&.{});
    defer f.deinit();
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.cue", .data = "FILE \"Caf\xe9.wav\" WAVE" });
    const text = try read(std.testing.allocator, std.testing.io, f.path("a.cue"));
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("FILE \"Café.wav\" WAVE", text);
}
