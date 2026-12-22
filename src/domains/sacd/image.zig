//! An SACD disc image: its sector layout, its Master TOC, and the
//! 2048-byte-sector copies sacd_extract can read.
const std = @import("std");
const disk = @import("../../fs/disk.zig");
const strings = @import("../../text/strings.zig");

pub const sector_size = 2048;
const master_toc_sector = 510;
const signature = "SACDMTOC";
const batch_sectors = 4096;
/// Free space kept beyond a full copy.
pub const space_margin: u64 = 64 * 1024 * 1024;

pub const not_sacd_message = "Not a recognized SACD image: no SACD Master TOC found " ++
    "(checked standard 2048-byte and raw 2064-byte sector layouts).";

/// In the order they are tried.
pub const Layout = enum {
    standard,
    /// A 12-byte header, 2048 bytes of data, a 4-byte EDC.
    raw_2064,

    pub fn sectorSize(self: Layout) u64 {
        return switch (self) {
            .standard => 2048,
            .raw_2064 => 2064,
        };
    }

    fn dataOffset(self: Layout) u64 {
        return switch (self) {
            .standard => 0,
            .raw_2064 => 12,
        };
    }

    pub fn description(self: Layout) []const u8 {
        return switch (self) {
            .standard => "standard 2048-byte-sector",
            .raw_2064 => "raw 2064-byte-sector",
        };
    }
};

/// Sector numbers and lengths.
pub const MasterToc = struct {
    two_channel_toc1: u32,
    two_channel_toc2: u32,
    multichannel_toc1: u32,
    multichannel_toc2: u32,
    two_channel_toc_len: u16,
    multichannel_toc_len: u16,

    fn parse(data: *const [sector_size]u8) MasterToc {
        return .{
            .two_channel_toc1 = std.mem.readInt(u32, data[64..68], .big),
            .two_channel_toc2 = std.mem.readInt(u32, data[68..72], .big),
            .multichannel_toc1 = std.mem.readInt(u32, data[72..76], .big),
            .multichannel_toc2 = std.mem.readInt(u32, data[76..80], .big),
            .two_channel_toc_len = std.mem.readInt(u16, data[84..86], .big),
            .multichannel_toc_len = std.mem.readInt(u16, data[86..88], .big),
        };
    }
};

pub const Image = struct {
    file: std.Io.File,
    size: u64,
    layout: Layout,
    /// Where the image ended, after `error.UnexpectedEnd`.
    end_at: u64 = 0,

    /// Null when the file is not an SACD image.
    pub fn open(io: std.Io, path: []const u8) !?Image {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        const size = try file.length(io);
        for (std.enums.values(Layout)) |layout| {
            if (size % layout.sectorSize() != 0) continue;
            const at = master_toc_sector * layout.sectorSize() + layout.dataOffset();
            if (at + signature.len > size) continue;
            var head: [signature.len]u8 = undefined;
            if (try file.readPositionalAll(io, &head, at) != head.len) continue;
            if (std.mem.eql(u8, &head, signature)) return .{ .file = file, .size = size, .layout = layout };
        }
        file.close(io);
        return null;
    }

    pub fn close(self: *Image, io: std.Io) void {
        self.file.close(io);
    }

    pub fn sectors(self: *const Image) u64 {
        return self.size / self.layout.sectorSize();
    }

    pub fn standardSize(self: *const Image) u64 {
        return self.sectors() * sector_size;
    }

    pub fn masterToc(self: *Image, io: std.Io) !MasterToc {
        var data: [sector_size]u8 = undefined;
        try self.readAt(io, &data, master_toc_sector * self.layout.sectorSize() + self.layout.dataOffset());
        return .parse(&data);
    }

    pub fn endMessage(self: *const Image, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "Unexpected end of SACD image at byte {d}", .{self.end_at}) catch "Unexpected end of SACD image";
    }

    /// A sparse copy with only the lead-in and the TOCs: all sacd_extract reads to
    /// list a disc. `target` must not exist.
    pub fn writeTocOnlyCopy(self: *Image, gpa: std.mem.Allocator, io: std.Io, target: []const u8) !void {
        const toc = try self.masterToc(io);
        const out = try std.Io.Dir.cwd().createFile(io, target, .{ .exclusive = true });
        defer out.close(io);
        disk.makeSparse(out);

        var copier: Copier = try .init(gpa, self.layout);
        defer copier.deinit(gpa);
        const n = self.sectors();
        const lead_in_end: u64 = if (toc.two_channel_toc1 > master_toc_sector) toc.two_channel_toc1 else master_toc_sector + 30;
        try copier.copy(self, io, out, 0, lead_in_end, .ignore);
        const ranges = [_][2]u64{
            .{ toc.two_channel_toc1, toc.two_channel_toc_len },
            .{ toc.two_channel_toc2, toc.two_channel_toc_len },
            .{ toc.multichannel_toc1, toc.multichannel_toc_len },
            .{ toc.multichannel_toc2, toc.multichannel_toc_len },
        };
        for (ranges) |r| {
            if (r[0] > 0 and r[1] > 0 and r[0] + r[1] <= n) try copier.copy(self, io, out, r[0], r[0] + r[1], .ignore);
        }
        // Full size, so sacd_extract's size check passes; the gap stays a hole.
        try out.writePositionalAll(io, &.{0}, n * sector_size - 1);
    }

    /// `target` must not exist. When cancelled, the part written stays.
    pub fn writeStandardCopy(self: *Image, gpa: std.mem.Allocator, io: std.Io, target: []const u8) !void {
        const out = try std.Io.Dir.cwd().createFile(io, target, .{ .exclusive = true });
        defer out.close(io);
        var copier: Copier = try .init(gpa, self.layout);
        defer copier.deinit(gpa);
        try copier.copy(self, io, out, 0, self.sectors(), .check);
    }

    fn readAt(self: *Image, io: std.Io, buf: []u8, at: u64) !void {
        const got = try self.file.readPositionalAll(io, buf, at);
        if (got == buf.len) return;
        self.end_at = at + got;
        return error.UnexpectedEnd;
    }
};

/// Raw sectors in, user data out.
const Copier = struct {
    raw: []u8,
    data: []u8,

    fn init(gpa: std.mem.Allocator, layout: Layout) !Copier {
        const raw = try gpa.alloc(u8, layout.sectorSize() * batch_sectors);
        errdefer gpa.free(raw);
        return .{ .raw = raw, .data = try gpa.alloc(u8, sector_size * batch_sectors) };
    }

    fn deinit(self: *Copier, gpa: std.mem.Allocator) void {
        gpa.free(self.raw);
        gpa.free(self.data);
    }

    /// Sectors `[from, to)`.
    fn copy(self: *Copier, image: *Image, io: std.Io, out: std.Io.File, from: u64, to: u64, cancel: enum { ignore, check }) !void {
        const size = image.layout.sectorSize();
        const offset = image.layout.dataOffset();
        var sector = from;
        while (sector < to) : (sector += batch_sectors) {
            if (cancel == .check) try io.checkCancel();
            const count: usize = @intCast(@min(batch_sectors, to - sector));
            try image.readAt(io, self.raw[0 .. count * size], sector * size);
            for (0..count) |i| {
                @memcpy(self.data[i * sector_size ..][0..sector_size], self.raw[i * size + offset ..][0..sector_size]);
            }
            try out.writePositionalAll(io, self.data[0 .. count * sector_size], sector * sector_size);
        }
    }
};

/// Null when there is room for a full copy, else a message the caller frees.
pub fn checkSpace(gpa: std.mem.Allocator, image: *const Image, temp_dir: []const u8) !?[]u8 {
    if (image.layout == .standard) return null;
    const needed = image.standardSize() + space_margin;
    const available = try disk.usableSpace(temp_dir);
    if (available >= needed) return null;
    return try spaceMessage(gpa, image.layout, needed, available, std.fs.path.dirname(temp_dir) orelse "");
}

pub fn spaceMessage(gpa: std.mem.Allocator, layout: Layout, needed: u64, available: u64, folder: []const u8) ![]u8 {
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    return std.fmt.allocPrint(gpa, "Not enough disk space to convert this {s} image: {s} GB needed, {s} GB free in {s}", .{
        layout.description(),
        strings.formatFixed(&a, @as(f64, @floatFromInt(needed)) / 1e9, 1),
        strings.formatFixed(&b, @as(f64, @floatFromInt(available)) / 1e9, 1),
        folder,
    });
}

const testing = std.testing;
const Fixture = @import("../../fs/testing.zig").Fixture;

/// User byte i of sector s is (s*7 + i*13) & 0xff.
fn makeImage(f: *Fixture, name: []const u8, layout: Layout, n: u64, toc: MasterToc) !void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    for (0..n) |s| {
        var data: [sector_size]u8 = undefined;
        for (&data, 0..) |*b, i| b.* = @truncate(s * 7 + i * 13);
        if (s == master_toc_sector) {
            @memcpy(data[0..8], signature);
            std.mem.writeInt(u32, data[64..68], toc.two_channel_toc1, .big);
            std.mem.writeInt(u32, data[68..72], toc.two_channel_toc2, .big);
            std.mem.writeInt(u32, data[72..76], toc.multichannel_toc1, .big);
            std.mem.writeInt(u32, data[76..80], toc.multichannel_toc2, .big);
            std.mem.writeInt(u16, data[84..86], toc.two_channel_toc_len, .big);
            std.mem.writeInt(u16, data[86..88], toc.multichannel_toc_len, .big);
        }
        if (layout == .raw_2064) for (0..12) |i| try bytes.append(testing.allocator, @truncate(0xA0 + ((s + i) & 15)));
        try bytes.appendSlice(testing.allocator, &data);
        if (layout == .raw_2064) try bytes.appendNTimes(testing.allocator, 0xEE, 4);
    }
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes.items });
}

fn mtoc(t1: u32, t2: u32, m1: u32, m2: u32, l2: u16, lm: u16) MasterToc {
    return .{ .two_channel_toc1 = t1, .two_channel_toc2 = t2, .multichannel_toc1 = m1, .multichannel_toc2 = m2, .two_channel_toc_len = l2, .multichannel_toc_len = lm };
}

fn sha256(f: *Fixture, name: []const u8) ![64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try f.read(name), &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

const Case = struct {
    name: []const u8,
    layout: Layout,
    sectors: u64,
    toc: MasterToc,
    toc_copy: []const u8,
    full_copy: []const u8,
};

const cases = [_]Case{
    .{ .name = "std", .layout = .standard, .sectors = 600, .toc = mtoc(520, 530, 540, 550, 5, 3), .toc_copy = "dc993b5060f3dd60ce49b29ad920015bd1713472768917a576c8b3b85c9e4250", .full_copy = "1e519679b60cb43161be7d7a0e5dab4903449efec4524cb5a4b13c051a22fa0f" },
    .{ .name = "raw", .layout = .raw_2064, .sectors = 600, .toc = mtoc(520, 530, 540, 550, 5, 3), .toc_copy = "dc993b5060f3dd60ce49b29ad920015bd1713472768917a576c8b3b85c9e4250", .full_copy = "1e519679b60cb43161be7d7a0e5dab4903449efec4524cb5a4b13c051a22fa0f" },
    .{ .name = "raw_low", .layout = .raw_2064, .sectors = 600, .toc = mtoc(100, 0, 0, 0, 5, 0), .toc_copy = "6c1d18f81c84c3a4d38a3a5786548863dd10e4d98928f1af6e1c743d2f95d49b", .full_copy = "625f6a5a72112b02ffe110ccd048fb201063cbbfdc3d7f1268d226a5ae8166db" },
    .{ .name = "raw_out", .layout = .raw_2064, .sectors = 600, .toc = mtoc(520, 598, 0, 700, 5, 4), .toc_copy = "03989a0eff325b73c44d079453ce857bdbb37257afb076bbd3269bf536c785c5", .full_copy = "336fe93afcdeaa1351c8c0b52443b9b3a5936946d0160cf112652d9efe7088ce" },
    .{ .name = "raw_last", .layout = .raw_2064, .sectors = 600, .toc = mtoc(520, 0, 595, 0, 0, 5), .toc_copy = "bc92d4a8c69c61d93ab1679ef5485f78a328c016d204cf5a77f71f3c4fa2c25d", .full_copy = "d15af4cbe45a13a14e87433dd8295e82234c28257a8bca65470183ee364308a3" },
    .{ .name = "raw_short", .layout = .raw_2064, .sectors = 560, .toc = mtoc(580, 0, 0, 0, 5, 0), .toc_copy = "Unexpected end of SACD image at byte 1155840", .full_copy = "f74e04866491ee782cadb652d55269c9f692550dc8ee23349dae84d48b2fb8c6" },
};

test "both copies, byte for byte" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    const io = testing.io;
    for (cases) |c| {
        const iso = try std.fmt.allocPrint(f.arena.allocator(), "{s}.iso", .{c.name});
        try makeImage(&f, iso, c.layout, c.sectors, c.toc);
        var image = (try Image.open(io, f.path(iso))).?;
        defer image.close(io);
        try testing.expectEqual(c.layout, image.layout);
        try testing.expectEqual(c.sectors * sector_size, image.standardSize());

        const toc_name = try std.fmt.allocPrint(f.arena.allocator(), "{s}.toc", .{c.name});
        if (image.writeTocOnlyCopy(testing.allocator, io, f.path(toc_name))) {
            try testing.expectEqualStrings(c.toc_copy, &try sha256(&f, toc_name));
        } else |err| {
            try testing.expectEqual(error.UnexpectedEnd, err);
            var buf: [64]u8 = undefined;
            try testing.expectEqualStrings(c.toc_copy, image.endMessage(&buf));
        }
        const full_name = try std.fmt.allocPrint(f.arena.allocator(), "{s}.full", .{c.name});
        try image.writeStandardCopy(testing.allocator, io, f.path(full_name));
        try testing.expectEqualStrings(c.full_copy, &try sha256(&f, full_name));
    }
}

test "a copy never replaces a file" {
    var f: Fixture = try .init(&.{"taken"});
    defer f.deinit();
    try makeImage(&f, "raw.iso", .raw_2064, 600, cases[1].toc);
    var image = (try Image.open(testing.io, f.path("raw.iso"))).?;
    defer image.close(testing.io);
    try testing.expectError(error.PathAlreadyExists, image.writeStandardCopy(testing.allocator, testing.io, f.path("taken")));
}

test checkSpace {
    var f: Fixture = try .init(&.{"std.iso"});
    defer f.deinit();
    const io = testing.io;
    try makeImage(&f, "raw.iso", .raw_2064, 600, cases[1].toc);
    var image = (try Image.open(io, f.path("raw.iso"))).?;
    defer image.close(io);
    try testing.expectEqual(null, try checkSpace(testing.allocator, &image, f.root));
}
