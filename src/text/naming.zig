//! Output names, shared with Convert Video. `ext` is the output's extension
//! without its dot. Results are in the given allocator.
const std = @import("std");
const strings = @import("strings.zig");
const names = @import("names.zig");
const sanitize = @import("sanitize.zig");

pub const Error = error{OutOfMemory};

pub fn defaultName(a: std.mem.Allocator, source_name: []const u8, ext: []const u8) Error![]u8 {
    return withExtension(a, names.baseName(source_name), ext);
}

/// A blank edit gives the default name.
pub fn normalize(a: std.mem.Allocator, value: []const u8, source_name: []const u8, ext: []const u8) Error![]u8 {
    const v = strings.trim(value);
    if (strings.isBlank(v)) return defaultName(a, source_name, ext);
    return withExtension(a, names.baseName(v), ext);
}

fn withExtension(a: std.mem.Allocator, base: []const u8, ext: []const u8) Error![]u8 {
    const clean = try sanitize.sanitize(a, base);
    return std.mem.concat(a, u8, &.{ if (strings.isBlank(clean)) "output" else clean, ".", ext });
}

pub fn outputFileName(a: std.mem.Allocator, output_name: []const u8, source_name: []const u8, ext: []const u8) Error![]u8 {
    var candidate: []const u8 = output_name;
    if (strings.isBlank(candidate)) candidate = try defaultName(a, source_name, ext);
    candidate = try sanitize.sanitizeTrimmed(a, candidate);
    if (strings.isBlank(candidate)) {
        const base = try sanitize.sanitizeTrimmed(a, names.baseName(source_name));
        candidate = try std.mem.concat(a, u8, &.{ if (strings.isBlank(base)) "output" else base, ".", ext });
    }
    const base = names.baseName(candidate);
    return std.mem.concat(a, u8, &.{ if (strings.isBlank(base)) "output" else base, ".", ext });
}

const testing = std.testing;

test "the service's file names" {
    const cases = [_][2][]const u8{
        .{ "out.wav", "out.wav" },             .{ "", "song.wav" },
        .{ "  spaced  .wav", "spaced  .wav" }, .{ "dot.", "dot.wav" },
        .{ ":?.wav", "__.wav" },               .{ ".wav", ".wav.wav" },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |c| try testing.expectEqualStrings(c[1], try outputFileName(arena.allocator(), c[0], "song.flac", "wav"));
}
