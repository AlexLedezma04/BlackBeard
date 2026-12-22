//! The sidebar and the active tool's panel. Panels live as long as the app, so
//! switching tools keeps their state.
const std = @import("std");
const theme = @import("theme.zig");
const Rect = @import("canvas.zig").Rect;
const Ui = @import("context.zig").Ui;
const sidebar = @import("widgets/sidebar.zig");
const scrollbar = @import("widgets/scrollbar.zig");
const Rename = @import("panels/rename.zig").Rename;
const Cue = @import("panels/cue.zig").Cue;
const Sacd = @import("panels/sacd.zig").Sacd;
const Convert = @import("panels/convert.zig").Convert;
const Env = @import("panels/env.zig").Env;
const request = @import("../app/request.zig");

/// In sidebar order. Each names a `Workbench` field.
pub const Tool = enum { cue, sacd, convert, rename };

const labels = [_][]const u8{ "CUE Splitter", "SACD Extractor", "Audio Formatter", "Batch Rename" };

const wheel_step = 60;

/// `h` is 0 when the page fits the window.
const Page = struct { scroll: scrollbar.Scroll = .{}, h: f32 = 0 };

pub const Workbench = struct {
    active: Tool = .cue,
    cue: Cue,
    sacd: Sacd,
    convert: Convert,
    rename: Rename,
    pages: std.EnumArray(Tool, Page) = .initFill(.{}),
    request: ?request.Request = null,

    pub fn init(gpa: std.mem.Allocator, env: Env) Workbench {
        return .{ .cue = .init(gpa, env), .sacd = .init(gpa, env), .convert = .init(gpa, env), .rename = .{ .io = env.io } };
    }

    pub fn poll(self: *Workbench, gpa: std.mem.Allocator) !void {
        try self.cue.poll(gpa);
        try self.sacd.poll(gpa);
        try self.convert.poll(gpa);
    }

    /// Panels cancel and join their jobs first.
    pub fn deinit(self: *Workbench, gpa: std.mem.Allocator) void {
        inline for (comptime std.meta.tags(Tool)) |t| @field(self, @tagName(t)).deinit(gpa);
    }

    pub fn frame(self: *Workbench, ui: *Ui, gpa: std.mem.Allocator) !void {
        const width, const height = ui.canvas.size();
        const side = @min(width, theme.metrics.sidebar_w);
        const nav: Rect = .{ .x = 0, .y = 0, .w = side, .h = height };
        if (sidebar.sidebar(ui, Ui.id(self), nav, &labels, @backingInt(self.active))) |i| self.active = @fromBackingInt(@intCast(i));

        const area: Rect = .{ .x = side, .y = 0, .w = width - side, .h = height };
        switch (self.active) {
            inline else => |t| {
                const panel = &@field(self, @tagName(t));
                const page = self.pages.getPtr(t);
                ui.canvas.fillRect(area, theme.bg_primary);
                if (page.h > 0) {
                    const bar: Rect = .{ .x = width - scrollbar.width, .y = 0, .w = scrollbar.width, .h = height };
                    scrollbar.scrollbar(ui, Ui.id(page), bar, &page.scroll, page.h);
                }
                const h = try panel.frame(ui, gpa, .{ .x = area.x, .y = -page.scroll.offset, .w = area.w, .h = height });
                measure(ui, page, area, h);
                if (panel.request) |r| self.request = route(t, r);
                panel.request = null;
            },
        }
    }

    /// Takes the wheel the panel left, for the next frame.
    fn measure(ui: *Ui, page: *Page, area: Rect, h: f32) void {
        const before = page.*;
        page.h = if (h > area.h + 1) h else 0;
        if (ui.hover(area)) page.scroll.offset -= ui.input.wheel * wheel_step;
        page.scroll.clamp(area.h, page.h);
        ui.again = @abs(page.h - before.h) > 1 or page.scroll.offset != before.scroll.offset;
    }

    /// A drop goes to the active panel, a pick's answer to the one that asked.
    pub fn receive(self: *Workbench, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        const tool: Tool = if (tag == request.dropped) self.active else std.enums.fromInt(Tool, tag >> 16) orelse return;
        const own: u32 = if (tag == request.dropped) tag else tag & 0xffff;
        switch (tool) {
            inline else => |t| try @field(self, @tagName(t)).receive(gpa, own, paths),
        }
    }

    /// Puts the asking panel in the top bits of the tag.
    fn route(tool: Tool, r: request.Request) request.Request {
        return switch (r) {
            .pick => |p| blk: {
                std.debug.assert(p.tag != request.dropped and p.tag <= 0xffff);
                var routed = p;
                routed.tag = @as(u32, @backingInt(tool)) << 16 | p.tag;
                break :blk .{ .pick = routed };
            },
        };
    }
};

const testing = std.testing;
const canvas_zig = @import("canvas.zig");
const fs = @import("../fs/root.zig");

fn run(wb: *Workbench, ui: *Ui, rec: *canvas_zig.Recorder) !void {
    rec.clear();
    ui.begin(rec.canvas());
    try wb.frame(ui, testing.allocator);
    ui.end();
}

fn clickText(wb: *Workbench, ui: *Ui, rec: *canvas_zig.Recorder, s: []const u8) !void {
    const t = rec.find(s).?;
    ui.input.mouse = .{ t.x + 1, t.y + 1 };
    ui.input.pressed = true;
    ui.input.released = true;
    try run(wb, ui, rec);
}

fn pickTag(tool: Tool, tag: u32) u32 {
    return @as(u32, @backingInt(tool)) << 16 | tag;
}

test "switching tools keeps each panel's files" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var wb: Workbench = .init(testing.allocator, .{ .io = testing.io });
    defer wb.deinit(testing.allocator);
    wb.active = .rename;
    try run(&wb, &ui, &rec);
    var f: fs.testing.Fixture = try .init(&.{ "a.flac", "b.flac" });
    defer f.deinit();
    try wb.receive(testing.allocator, pickTag(.rename, 1), &.{ f.path("a.flac"), f.path("b.flac") });

    try clickText(&wb, &ui, &rec, "Audio Formatter");
    try testing.expectEqual(Tool.convert, wb.active);
    try run(&wb, &ui, &rec);
    try testing.expectEqual(@as(usize, 0), wb.convert.session.rows.items.len);

    try clickText(&wb, &ui, &rec, "Batch Rename");
    try run(&wb, &ui, &rec);
    try testing.expect(rec.find("a.flac") != null);
    try testing.expectEqual(@as(usize, 2), wb.rename.queue.items.items.len);
}

test "a pick's answer reaches the panel that asked, after a switch" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var wb: Workbench = .init(testing.allocator, .{ .io = testing.io });
    defer wb.deinit(testing.allocator);
    wb.active = .convert;
    wb.convert.request = .{ .pick = .{ .tag = 2, .folder = true } };
    try run(&wb, &ui, &rec);
    try testing.expect(wb.convert.request == null);
    const tag = wb.request.?.pick.tag;
    try testing.expect(tag != request.dropped);

    wb.active = .sacd;
    try wb.receive(testing.allocator, tag, &.{"/out"});
    try testing.expectEqualStrings("/out", wb.convert.session.output_dir);
    try testing.expectEqual(null, wb.sacd.iso);
    try wb.receive(testing.allocator, 9 << 16 | 1, &.{"/lost"});
}

test "every tool's last button can be reached in the smallest window" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator, .width = 880, .height = 300 };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var wb: Workbench = .init(testing.allocator, .{ .io = testing.io });
    defer wb.deinit(testing.allocator);
    for ([_]Tool{ .cue, .convert, .rename }, [_][]const u8{ "Start Split", "Start Batch Conversion", "Start Rename" }) |tool, last| {
        wb.active = tool;
        ui.input.mouse = .{ 205, 5 };
        try run(&wb, &ui, &rec);
        try testing.expect(rec.find(last).?.y > rec.height);
        ui.input.wheel = -100;
        try run(&wb, &ui, &rec);
        try testing.expect(ui.again);
        try run(&wb, &ui, &rec);
        try testing.expect(rec.find(last).?.y < rec.height - theme.metrics.page_pad_y);
        try testing.expect(!ui.again);
    }
    rec.height = 1000;
    try run(&wb, &ui, &rec);
    try run(&wb, &ui, &rec);
    try testing.expectEqual(@as(f32, 0), wb.pages.get(.rename).scroll.offset);
}
