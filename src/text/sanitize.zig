//! What Windows does not allow in a name becomes `_`, so the length never changes.
const std = @import("std");
const strings = @import("strings.zig");

pub fn isInvalid(byte: u8) bool {
    return switch (byte) {
        0...31, '\\', '/', ':', '*', '?', '"', '<', '>', '|' => true,
        else => false,
    };
}

pub fn sanitizeInPlace(name: []u8) void {
    for (name) |*byte| {
        if (isInvalid(byte.*)) byte.* = '_';
    }
    if (deviceLen(name)) |len| name[len - 1] = '_';
}

/// Windows opens a device for "con" or "NUL.flac", not a file.
fn deviceLen(name: []const u8) ?usize {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    const stem = std.mem.trimEnd(u8, name[0..dot], " ");
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |device| {
        if (std.ascii.eqlIgnoreCase(stem, device)) return stem.len;
    }
    if (stem.len != 4 or stem[3] < '1' or stem[3] > '9') return null;
    const port = std.ascii.startsWithIgnoreCase(stem, "com") or std.ascii.startsWithIgnoreCase(stem, "lpt");
    return if (port) stem.len else null;
}

pub fn sanitize(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, name);
    sanitizeInPlace(out);
    return out;
}

pub fn sanitizeTrimmed(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return sanitize(allocator, strings.trim(name));
}

test sanitize {
    const a = std.testing.allocator;
    const out = try sanitize(a, " AC/DC: Back?<In>|\"Black\"*\\ ");
    defer a.free(out);
    try std.testing.expectEqualStrings(" AC_DC_ Back__In___Black___ ", out);
    const devices = [_][2][]const u8{
        .{ "Con", "Co_" },            .{ "NUL.flac", "NU_.flac" }, .{ "com1 .x.mp3", "com_ .x.mp3" },
        .{ "Control", "Control" },    .{ "COM0", "COM0" },         .{ "01 - Aux.flac", "01 - Aux.flac" },
        .{ "Tab\there", "Tab_here" }, .{ "", "" },
    };
    for (devices) |d| {
        const name = try sanitize(a, d[0]);
        defer a.free(name);
        try std.testing.expectEqualStrings(d[1], name);
    }
    const trimmed = try sanitizeTrimmed(a, "  Café: Olé \n");
    defer a.free(trimmed);
    try std.testing.expectEqualStrings("Café_ Olé", trimmed);
}
