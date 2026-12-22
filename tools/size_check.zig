//! Usage: size_check <limit_bytes> (<name> <exe_path>)...
//! Sizes that share a name are added up.
const std = @import("std");

const Total = struct { bytes: u64 = 0, missing: bool = false };

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const limit = try std.fmt.parseInt(u64, args[1], 10);

    var totals: std.array_hash_map.String(Total) = .empty;
    var failed = false;
    var i: usize = 2;
    while (i + 1 < args.len) : (i += 2) {
        const name, const path = .{ args[i], args[i + 1] };
        const entry = try totals.getOrPut(gpa, name);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const stat = std.Io.Dir.cwd().statFile(init.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                std.debug.print("FAIL {s}: {s} is missing\n", .{ name, path });
                entry.value_ptr.missing = true;
                failed = true;
                continue;
            },
            else => return err,
        };
        entry.value_ptr.bytes += stat.size;
    }

    for (totals.keys(), totals.values()) |name, total| {
        if (total.missing) continue;
        if (total.bytes > limit) {
            failed = true;
            std.debug.print("FAIL {s}: {d} bytes, {d} over the {d} byte limit\n", .{ name, total.bytes, total.bytes - limit, limit });
        } else {
            std.debug.print("ok   {s}: {d} bytes, {d} left\n", .{ name, total.bytes, limit - total.bytes });
        }
    }
    if (failed) std.process.exit(1);
}
