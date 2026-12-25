//! A stand-in for the helper programs. Its first argument says what it does.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buf: [4096]u8 = undefined;
    var err_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    var stderr = std.Io.File.stderr().writer(init.io, &err_buf);

    const code = try run(init.io, args, &stdout.interface, &stderr.interface);
    try stdout.interface.flush();
    try stderr.interface.flush();
    std.process.exit(code);
}

fn run(io: std.Io, args: []const [:0]const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    // A copy named "sleep…" sleeps whatever its arguments.
    const self_name = std.fs.path.basename(args[0]);
    // A copy named "hang…" acts like an ffmpeg stuck at 10%.
    if (std.mem.startsWith(u8, self_name, "hang")) {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = args[args.len - 1], .data = "partial" });
        try out.writeAll("  Duration: 00:00:10.00, start: 0.000000, bitrate: 1411 kb/s\n");
        try out.writeAll("out_time=00:00:01.000000\n");
        try out.flush();
        try io.sleep(.fromSeconds(60), .awake);
        return 0;
    }
    const cmd = if (std.mem.startsWith(u8, self_name, "sleep")) "sleep" else if (args.len > 1) args[1] else "";
    const rest = if (args.len > 2) args[2..] else args[0..0];

    if (std.mem.eql(u8, cmd, "echo")) {
        for (rest) |arg| try out.print("{s}\n", .{arg});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "sleep")) {
        try out.writeAll("ready\n");
        try out.flush();
        try io.sleep(.fromSeconds(60), .awake);
        return 0;
    }
    try err.writeAll("unknown command\n");
    return 2;
}
