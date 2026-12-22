//! System fonts for characters Inter lacks. UI thread only.
const std = @import("std");
const builtin = @import("builtin");
const Face = @import("truetype.zig").Face;

const allocator = std.heap.c_allocator;

var known: std.AutoHashMapUnmanaged(u21, ?*const Face) = .empty;
/// Fonts stay loaded until the program ends.
var loaded: std.ArrayList(struct { path: []const u8, index: c_int, face: *const Face }) = .empty;

pub fn find(cp: u21) ?*const Face {
    if (cp < 0x100) return null;
    if (known.get(cp)) |face| return face;
    const face = for (loaded.items) |font| {
        if (font.face.glyphOf(cp) != 0) break font.face;
    } else switch (builtin.os.tag) {
        .windows => windows(cp),
        .linux => fontconfig(cp),
        else => null,
    };
    known.put(allocator, cp, face) catch {};
    return face;
}

fn load(path: []const u8, index: c_int, cp: u21) ?*const Face {
    for (loaded.items) |font| {
        if (font.index == index and std.mem.eql(u8, font.path, path)) return null;
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch return null;
    const face = allocator.create(Face) catch return null;
    face.* = Face.load(bytes, index) orelse {
        allocator.destroy(face);
        allocator.free(bytes);
        return null;
    };
    const name = allocator.dupe(u8, path) catch return null;
    loaded.append(allocator, .{ .path = name, .index = index, .face = face }) catch return null;
    return if (face.glyphOf(cp) != 0) face else null;
}

fn windows(cp: u21) ?*const Face {
    for ([_][]const u8{ "segoeui.ttf", "msyh.ttc", "YuGothM.ttc", "msgothic.ttc", "malgun.ttf", "seguisym.ttf" }) |file| {
        var buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "C:\\Windows\\Fonts\\{s}", .{file}) catch continue;
        if (load(path, 0, cp)) |face| return face;
    }
    return null;
}

const Fontconfig = struct {
    FcPatternCreate: *const fn () callconv(.c) ?*anyopaque,
    FcPatternDestroy: *const fn (*anyopaque) callconv(.c) void,
    FcPatternAddString: *const fn (*anyopaque, [*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    FcPatternAddBool: *const fn (*anyopaque, [*:0]const u8, c_int) callconv(.c) c_int,
    FcPatternAddCharSet: *const fn (*anyopaque, [*:0]const u8, *anyopaque) callconv(.c) c_int,
    FcPatternGetString: *const fn (*anyopaque, [*:0]const u8, c_int, *[*:0]const u8) callconv(.c) c_int,
    FcPatternGetInteger: *const fn (*anyopaque, [*:0]const u8, c_int, *c_int) callconv(.c) c_int,
    FcCharSetCreate: *const fn () callconv(.c) ?*anyopaque,
    FcCharSetAddChar: *const fn (*anyopaque, u32) callconv(.c) c_int,
    FcCharSetDestroy: *const fn (*anyopaque) callconv(.c) void,
    FcConfigSubstitute: *const fn (?*anyopaque, *anyopaque, c_int) callconv(.c) c_int,
    FcDefaultSubstitute: *const fn (*anyopaque) callconv(.c) void,
    FcFontMatch: *const fn (?*anyopaque, *anyopaque, *c_int) callconv(.c) ?*anyopaque,

    var state: ?Fontconfig = null;
    var tried = false;

    fn get() ?*const Fontconfig {
        if (!tried) {
            tried = true;
            var lib = std.DynLib.open("libfontconfig.so.1") catch return null;
            var found: Fontconfig = undefined;
            inline for (@typeInfo(Fontconfig).@"struct".field_names) |name| {
                @field(found, name) = lib.lookup(@FieldType(Fontconfig, name), name ++ "") orelse return null;
            }
            state = found;
        }
        return if (state) |*found| found else null;
    }
};

fn fontconfig(cp: u21) ?*const Face {
    var index: c_int = 0;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = match("sans-serif", cp, "outline", &buffer, &index) orelse return null;
    // The high half picks a style of a variable font.
    return load(path, index & 0xffff, cp);
}

fn match(family: [*:0]const u8, cp: u21, want: [*:0]const u8, buffer: []u8, index: *c_int) ?[]const u8 {
    const fc = Fontconfig.get() orelse return null;
    const pattern = fc.FcPatternCreate() orelse return null;
    defer fc.FcPatternDestroy(pattern);
    const chars = fc.FcCharSetCreate() orelse return null;
    defer fc.FcCharSetDestroy(chars);
    _ = fc.FcCharSetAddChar(chars, cp);
    _ = fc.FcPatternAddCharSet(pattern, "charset", chars);
    _ = fc.FcPatternAddString(pattern, "family", family);
    _ = fc.FcPatternAddBool(pattern, want, 1);
    _ = fc.FcConfigSubstitute(null, pattern, 0);
    fc.FcDefaultSubstitute(pattern);
    var result: c_int = 0;
    const found = fc.FcFontMatch(null, pattern, &result) orelse return null;
    defer fc.FcPatternDestroy(found);
    var file: [*:0]const u8 = undefined;
    if (fc.FcPatternGetString(found, "file", 0, &file) != 0) return null;
    _ = fc.FcPatternGetInteger(found, "index", 0, index);
    // The string lives only as long as the match.
    const path = std.mem.span(file);
    if (path.len > buffer.len) return null;
    @memcpy(buffer[0..path.len], path);
    return buffer[0..path.len];
}
