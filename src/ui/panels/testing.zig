//! For tests only: a panel drawn on a Recorder, driven by clicks on its texts.
const std = @import("std");
const testing = std.testing;
const canvas = @import("../canvas.zig");
const Ui = @import("../context.zig").Ui;
const fs = @import("../../fs/root.zig");
const Fixture = fs.testing.Fixture;
const shared = @import("shared.zig");

/// Stands in for the real trash, which tests must not fill.
pub fn trash(gpa: std.mem.Allocator, io: std.Io, paths: []const []const u8) error{OutOfMemory}![]const []const u8 {
    for (paths) |path| std.Io.Dir.cwd().deleteFile(io, path) catch {};
    return gpa.alloc([]const u8, 0);
}

pub fn Harness(comptime Panel: type) type {
    return struct {
        const Self = @This();

        rec: canvas.Recorder,
        ui: Ui,
        p: Panel,
        f: Fixture,
        area: canvas.Rect = .{ .x = 200, .y = 0, .w = 900, .h = 1000 },

        /// In place, as `ui` points at `rec`. Owns `f` and `panel`.
        pub fn init(h: *Self, f: Fixture, panel: Panel) void {
            h.* = .{ .rec = .{ .allocator = testing.allocator }, .ui = undefined, .p = panel, .f = f };
            h.ui = .{ .canvas = h.rec.canvas() };
        }

        pub fn deinit(h: *Self) void {
            h.p.deinit(testing.allocator);
            h.rec.deinit();
            h.f.deinit();
        }

        pub fn run(h: *Self) !void {
            h.rec.clear();
            h.ui.begin(h.rec.canvas());
            _ = try shared.page(&h.ui, testing.allocator, &h.p, h.area, 0);
            h.ui.end();
        }

        /// Clicks the topmost text `s`. The second frame draws a dialog it opened.
        pub fn click(h: *Self, s: []const u8) !void {
            var i = h.rec.texts.items.len;
            const t = while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, h.rec.texts.items[i].text, s)) break h.rec.texts.items[i];
            } else return error.TestTextNotDrawn;
            h.ui.input.mouse = .{ t.x + 1, t.y + 1 };
            h.ui.input.pressed = true;
            h.ui.input.released = true;
            try h.run();
            try h.run();
        }

        /// Gives the panel files of the fixture, as a drop or a pick does.
        pub fn give(h: *Self, tag: u32, names: []const []const u8) !void {
            var paths: [8][]const u8 = undefined;
            for (names, 0..) |n, i| paths[i] = h.f.path(n);
            try h.p.receive(testing.allocator, tag, paths[0..names.len]);
            try h.run();
        }

        pub fn write(h: *Self, name: []const u8, data: []const u8) !void {
            try h.f.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        }

        pub fn drawn(h: *const Self, s: []const u8) bool {
            return h.rec.find(s) != null;
        }
    };
}
