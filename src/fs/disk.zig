//! Free disk space and sparse files, which std does not cover.
const std = @import("std");
const builtin = @import("builtin");
const os = builtin.os.tag;
const windows = std.os.windows;

pub const Error = error{ Unexpected, OutOfMemory, InvalidUtf8, NameTooLong };

pub fn usableSpace(path: []const u8) Error!u64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (os == .windows) {
        var wide: [std.fs.max_path_bytes:0]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&wide, path) catch return error.InvalidUtf8;
        wide[n] = 0;
        var free: u64 = 0;
        if (!GetDiskFreeSpaceExW(wide[0..n :0], &free, null, null).toBool()) return error.Unexpected;
        return free;
    }
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return error.NameTooLong;
    if (os.isDarwin()) {
        var s: DarwinStatfs = undefined;
        if (darwin_statfs(z, &s) != 0) return error.Unexpected;
        return s.bavail * s.bsize;
    }
    var s: Statvfs = undefined;
    if (statvfs(z, &s) != 0) return error.Unexpected;
    return s.bavail * s.frsize;
}

/// Best effort. Only Windows needs it: elsewhere a gap is already a hole.
pub fn makeSparse(file: std.Io.File) void {
    if (os != .windows) return;
    var returned: u32 = 0;
    _ = DeviceIoControl(file.handle, fsctl_set_sparse, null, 0, null, 0, &returned, null);
}

/// The start of 64-bit glibc and musl's `struct statvfs`; the rest is room.
const Statvfs = extern struct {
    bsize: c_ulong,
    frsize: c_ulong,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    rest: [128]u8,
};
extern "c" fn statvfs(path: [*:0]const u8, buf: *Statvfs) c_int;

/// The start of macOS's 64-bit-inode `struct statfs`; the rest is room.
const DarwinStatfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    rest: [2136]u8,
};
/// x86_64 macOS keeps the old layout under plain `statfs`.
const darwin_statfs = @extern(*const fn (path: [*:0]const u8, buf: *DarwinStatfs) callconv(.c) c_int, .{
    .name = if (builtin.cpu.arch == .x86_64) "statfs$INODE64" else "statfs",
});

const fsctl_set_sparse: u32 = 0x000900C4;
extern "kernel32" fn GetDiskFreeSpaceExW(dir: [*:0]const u16, free_to_caller: ?*u64, total: ?*u64, total_free: ?*u64) callconv(.winapi) windows.BOOL;
extern "kernel32" fn DeviceIoControl(device: windows.HANDLE, code: u32, in: ?*anyopaque, in_size: u32, out: ?*anyopaque, out_size: u32, returned: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) windows.BOOL;
