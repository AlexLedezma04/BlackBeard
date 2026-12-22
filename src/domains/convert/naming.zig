//! Output names. Results are in the given allocator.
const std = @import("std");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");
const sanitize = @import("../../text/sanitize.zig");
const fs = @import("../../fs/root.zig");
const AudioFormat = @import("../../media/formats.zig").AudioFormat;

pub const Error = error{OutOfMemory};

/// The output format's, else the source's own, else ".out".
fn targetExtension(a: std.mem.Allocator, source_name: []const u8, target: ?AudioFormat) Error![]const u8 {
    if (target) |f| return std.mem.concat(a, u8, &.{ ".", f.extension() });
    const ext = names.extensionNoDot(source_name);
    if (strings.isBlank(ext)) return ".out";
    return std.mem.concat(a, u8, &.{ ".", try std.ascii.allocLowerString(a, ext) });
}

pub fn defaultName(a: std.mem.Allocator, source_name: []const u8, target: ?AudioFormat) Error![]u8 {
    return withExtension(a, names.baseName(source_name), source_name, target);
}

/// A blank edit gives the default name.
pub fn normalize(a: std.mem.Allocator, value: []const u8, source_name: []const u8, target: ?AudioFormat) Error![]u8 {
    const v = strings.trim(value);
    if (strings.isBlank(v)) return defaultName(a, source_name, target);
    return withExtension(a, names.baseName(v), source_name, target);
}

fn withExtension(a: std.mem.Allocator, base: []const u8, source_name: []const u8, target: ?AudioFormat) Error![]u8 {
    const clean = try sanitize.sanitize(a, base);
    return std.mem.concat(a, u8, &.{ if (strings.isBlank(clean)) "output" else clean, try targetExtension(a, source_name, target) });
}

pub fn outputFileName(a: std.mem.Allocator, output_name: []const u8, source_name: []const u8, target: AudioFormat) Error![]u8 {
    var candidate: []const u8 = output_name;
    if (strings.isBlank(candidate)) candidate = try defaultName(a, source_name, target);
    candidate = try sanitize.sanitizeTrimmed(a, candidate);
    if (strings.isBlank(candidate)) {
        const base = try sanitize.sanitizeTrimmed(a, names.baseName(source_name));
        candidate = try std.mem.concat(a, u8, &.{ if (strings.isBlank(base)) "output" else base, ".", target.extension() });
    }
    const base = names.baseName(candidate);
    return std.mem.concat(a, u8, &.{ if (strings.isBlank(base)) "output" else base, ".", target.extension() });
}

/// `folder/name`, or `folder/<base>_N.<ext>` when it is taken. Creates it empty, so
/// a conversion running at the same time takes another.
pub fn reservePath(a: std.mem.Allocator, io: std.Io, folder: []const u8, file_name: []const u8, target: AudioFormat) (Error || std.Io.Cancelable)![]u8 {
    var path = try std.fs.path.join(a, &.{ folder, file_name });
    var n: usize = 1;
    while (true) : (n += 1) {
        if (std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true })) |file| {
            file.close(io);
            return path;
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            error.Canceled => return error.Canceled,
            // ffmpeg will say why.
            else => return path,
        }
        const name = try std.fmt.allocPrint(a, "{s}_{d}.{s}", .{ names.baseName(file_name), n, target.extension() });
        path = try std.fs.path.join(a, &.{ folder, name });
    }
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
    for (cases) |c| try testing.expectEqualStrings(c[1], try outputFileName(arena.allocator(), c[0], "song.flac", .wav));
}

test "a taken name gets _N" {
    var f: fs.testing.Fixture = try .init(&.{ "x.wav", "x_1.wav", "x_2.wav", "y.wav" });
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{ .{ "x.wav", "x_3.wav" }, .{ "y.wav", "y_1.wav" }, .{ "z.wav", "z.wav" }, .{ "z.wav", "z_1.wav" }, .{ "x_1.wav", "x_1_1.wav" } };
    for (cases) |c| {
        const path = try reservePath(arena.allocator(), testing.io, f.root, c[0], .wav);
        try testing.expectEqualStrings(c[1], names.fileName(path));
    }
}
