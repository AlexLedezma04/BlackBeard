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
const Video = @import("panels/video.zig").Video;
const Env = @import("panels/env.zig").Env;
const shared = @import("panels/shared.zig");
const message = @import("widgets/message.zig");
const request = @import("../app/request.zig");

/// In sidebar order. Each names a `Workbench` field.
pub const Tool = enum { cue, sacd, convert, video, rename };

const labels = [_][]const u8{ "Split Album (CUE)", "Extract SACD", "Convert Audio", "Convert Video", "Rename Files" };

const wheel_step = 60;

/// Room kept around a widget Tab scrolls to.
const reveal_gap = 24;

/// `h` is 0 when the page fits the window.
const Page = struct { scroll: scrollbar.Scroll = .{}, h: f32 = 0 };

pub const Workbench = struct {
    active: Tool = .cue,
    cue: Cue,
    sacd: Sacd,
    convert: Convert,
    video: Video,
    rename: Rename,
    pages: std.EnumArray(Tool, Page) = .initFill(.{}),
    request: ?request.Request = null,
    confirm_quit: bool = false,
    quit: bool = false,

    pub fn init(gpa: std.mem.Allocator, env: Env) Workbench {
        return .{ .cue = .init(gpa, env), .sacd = .init(gpa, env), .convert = .init(gpa, env), .video = .init(gpa, env), .rename = .init(gpa, env) };
    }

    pub fn poll(self: *Workbench, gpa: std.mem.Allocator) !void {
        inline for (comptime std.meta.tags(Tool)) |t| try @field(self, @tagName(t)).poll(gpa);
    }

    /// Asks first when a job would be lost.
    pub fn requestQuit(self: *Workbench) void {
        inline for (comptime std.meta.tags(Tool)) |t| if (@field(self, @tagName(t)).busy()) {
            self.confirm_quit = true;
            return;
        };
        self.quit = true;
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
                const view = shared.viewOf(ui.canvas, area);
                if (ui.reveal) |stop| page.scroll.offset += outside(view, stop);
                ui.reveal = null;
                page.scroll.clamp(view.h, page.h);
                if (page.h > 0) {
                    const bar: Rect = .{ .x = width - scrollbar.width, .y = 0, .w = scrollbar.width, .h = view.h };
                    scrollbar.scrollbar(ui, Ui.id(page), bar, &page.scroll, page.h);
                }
                const h = try shared.page(ui, gpa, panel, area, page.scroll.offset);
                measure(ui, page, view, h);
                if (panel.request) |r| self.request = route(t, r);
                panel.request = null;
            },
        }
        if (self.confirm_quit) {
            if (message.confirm(ui, Ui.id(&self.confirm_quit), "Quit now?", "Files are still being worked on. Those not finished will be lost; the originals stay.", "Quit")) |yes| {
                self.confirm_quit = false;
                self.quit = yes;
            }
        }
    }

    /// How far to scroll to bring `r` into `view`.
    fn outside(view: Rect, r: Rect) f32 {
        if (r.y < view.y + reveal_gap) return r.y - view.y - reveal_gap;
        return @max(0, r.y + r.h + reveal_gap - view.y - view.h);
    }

    /// Takes the wheel the panel left, for the next frame.
    fn measure(ui: *Ui, page: *Page, view: Rect, h: f32) void {
        const before = page.*;
        page.h = if (h > view.h + 1) h else 0;
        if (ui.hover(view)) page.scroll.offset -= ui.input.wheel * wheel_step;
        page.scroll.clamp(view.h, page.h);
        if (@abs(page.h - before.h) > 1 or page.scroll.offset != before.scroll.offset) ui.again = true;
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
            .open_folder => r,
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

    try clickText(&wb, &ui, &rec, "Convert Audio");
    try testing.expectEqual(Tool.convert, wb.active);
    try run(&wb, &ui, &rec);
    try testing.expectEqual(@as(usize, 0), wb.convert.session.rows.items.len);

    try clickText(&wb, &ui, &rec, "Rename Files");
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
    try testing.expectEqualStrings("/out", wb.convert.output.path);
    try testing.expectEqual(null, wb.sacd.iso);
    try wb.receive(testing.allocator, 9 << 16 | 1, &.{"/lost"});
}

test "in the smallest window the main button stays in view and the rest scrolls" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator, .width = 880, .height = 300 };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var wb: Workbench = .init(testing.allocator, .{ .io = testing.io });
    defer wb.deinit(testing.allocator);
    for ([_]Tool{ .cue, .convert }, [_][]const u8{ "Split", "Convert" }) |tool, main_button| {
        wb.active = tool;
        ui.input.mouse = .{ 205, 5 };
        try run(&wb, &ui, &rec);
        const view = shared.viewOf(ui.canvas, .{ .x = 0, .y = 0, .w = 880, .h = 300 });
        try testing.expect(rec.find(main_button).?.y > view.h);
        try testing.expect(rec.find("Output folder").?.y > view.h);
        ui.input.wheel = -100;
        try run(&wb, &ui, &rec);
        try testing.expect(ui.again);
        try run(&wb, &ui, &rec);
        try testing.expect(rec.find("Output folder").?.y < view.h);
        try testing.expect(!ui.again);
    }
    rec.height = 1000;
    try run(&wb, &ui, &rec);
    try run(&wb, &ui, &rec);
    try testing.expectEqual(@as(f32, 0), wb.pages.get(.convert).scroll.offset);
}

test "Tab scrolls to where it goes" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator, .width = 880, .height = 300 };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var wb: Workbench = .init(testing.allocator, .{ .io = testing.io });
    defer wb.deinit(testing.allocator);
    wb.active = .convert;
    try run(&wb, &ui, &rec);
    // Back from the first stop is the last one, then up into the page.
    for (0..3) |_| {
        ui.input.addKey(.{ .key = .tab, .shift = true });
        try run(&wb, &ui, &rec);
        try run(&wb, &ui, &rec);
    }
    try testing.expect(wb.pages.get(.convert).scroll.offset > 0);
}

test "quitting asks only while a job runs" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var wb: Workbench = .init(testing.allocator, .{ .io = testing.io });
    defer wb.deinit(testing.allocator);
    wb.cue.splitting = true;
    wb.active = .rename;
    wb.requestQuit();
    try testing.expect(!wb.quit);
    try run(&wb, &ui, &rec);
    try run(&wb, &ui, &rec);
    try clickText(&wb, &ui, &rec, "Cancel");
    try testing.expect(!wb.quit and !wb.confirm_quit);
    wb.cue.splitting = false;
    wb.requestQuit();
    try testing.expect(wb.quit);
}
