const std = @import("std");
const builtin = @import("builtin");
const c = @import("platform/sdl.zig").c;
const Window = @import("platform/window.zig").Window;
const Renderer = @import("platform/renderer.zig").Renderer;
const input = @import("platform/input.zig");
const png = @import("platform/png.zig");
const Event = @import("platform/event.zig").Event;
const Workbench = @import("ui/workbench.zig").Workbench;
const request = @import("app/request.zig");
const file_url = @import("app/file_url.zig");
const assets = @import("assets");
const Ui = @import("ui/context.zig").Ui;
const dialog = @import("platform/dialog.zig");
const Mailbox = @import("platform/mailbox.zig").Mailbox;
const Helpers = @import("tools/locate.zig").Helpers;
const portable = @import("tools/portable.zig");
const user_patterns = @import("domains/cue/user_patterns.zig");

/// Developer switches: BLACKBEARD_SCALE=1.5 sets the scale, BLACKBEARD_TOOL=sacd
/// the first tool, BLACKBEARD_SNAPSHOT=out.bmp saves one frame and quits.
fn envScale() ?f32 {
    const value = c.SDL_getenv("BLACKBEARD_SCALE") orelse return null;
    const scale = std.fmt.parseFloat(f32, std.mem.span(value)) catch return null;
    return if (scale >= 0.5 and scale <= 4) scale else null;
}

pub fn main(init: std.process.Init) !void {
    const snapshot: ?[:0]const u8 = if (c.SDL_getenv("BLACKBEARD_SNAPSHOT")) |p| std.mem.span(p) else null;
    var window = try Window.init(.{ .hidden = snapshot != null });
    defer window.deinit();
    const gpa = std.heap.c_allocator;
    if (png.decode(gpa, assets.icon)) |icon| {
        window.setIcon(icon);
        icon.deinit(gpa);
    } else |_| {}
    var renderer = try Renderer.init(&window);
    defer renderer.deinit();
    renderer.scale = envScale() orelse window.displayScale();
    if (png.decode(gpa, assets.mark)) |mark| {
        renderer.setImage(.mark, mark);
        mark.deinit(gpa);
    } else |_| {}

    var ui: Ui = .{ .canvas = renderer.canvas() };
    const unpacked = unpackHelpers(gpa, init);
    defer if (unpacked) |dir| gpa.free(dir);
    var helpers: Helpers = try .findForProcess(gpa, init.io, init.environ_map, unpacked);
    defer helpers.deinit(gpa);
    var missing_buf: [512]u8 = undefined;
    var sacd_missing_buf: [512]u8 = undefined;
    const patterns_path = try configFile(gpa, user_patterns.file_name);
    defer gpa.free(patterns_path);
    var workbench: Workbench = .init(gpa, .{
        .io = init.io,
        .wake = input.wake,
        .ffmpeg = if (helpers.path(.ffmpeg)) |ffmpeg| .{ .ffmpeg = ffmpeg, .ffprobe = helpers.path(.ffprobe) orelse "ffprobe" } else null,
        .ffmpeg_missing = helpers.missing(&missing_buf, .ffmpeg),
        .patterns_path = patterns_path,
        .sacd_extract = helpers.path(.sacd_extract),
        .sacd_missing = helpers.missing(&sacd_missing_buf, .sacd_extract),
        .temp_dir = tempDir(init.environ_map),
    });
    defer workbench.deinit(gpa);
    if (c.SDL_getenv("BLACKBEARD_TOOL")) |name| {
        if (std.meta.stringToEnum(@TypeOf(workbench.active), std.mem.span(name))) |tool| workbench.active = tool;
    }
    // Pickers may answer on another thread.
    var picks: Mailbox(dialog.Picked) = .{ .allocator = gpa, .io = init.io, .wake = input.wake };
    defer {
        while (picks.take()) |p| p.deinit(gpa);
        picks.deinit();
    }

    // Sleeps until an event comes and draws only when something changed.
    var dirty = true;
    var paste: ?[]const u8 = null;
    var drop: std.ArrayList([]const u8) = .empty;
    defer {
        freeDrop(gpa, &drop);
        drop.deinit(gpa);
    }
    while (!workbench.quit) {
        if (dirty) {
            // Input can change what an earlier widget shows, so draw once more.
            const acted = ui.input.pressed or ui.input.released or ui.input.key_count > 0;
            ui.input.paste = paste;
            ui.begin(renderer.canvas());
            try workbench.frame(&ui, gpa);
            ui.end();
            if (ui.copied) |s| input.setClipboardText(s);
            if (workbench.request) |req| switch (req) {
                .pick => |pick| dialog.show(&window, pick, gpa, &picks),
                .open_folder => |path| {
                    const url = try file_url.alloc(gpa, path);
                    defer gpa.free(url);
                    if (!c.SDL_OpenURL(url)) std.debug.print("cannot open {s}: {s}\n", .{ url, c.SDL_GetError() });
                },
            };
            workbench.request = null;
            if (paste) |p| input.freeText(p);
            paste = null;
            if (snapshot) |path| {
                try renderer.saveFrame(path);
                return;
            }
            renderer.present();
            dirty = acted or ui.again;
            if (dirty) continue;
        }
        var next: ?Event = input.wait();
        while (next) |ev| : (next = input.poll()) {
            // Pointer positions come in window coordinates.
            const to_units = window.pixelDensity() / renderer.scale;
            switch (ev) {
                .quit => workbench.requestQuit(),
                .redraw => {
                    renderer.scale = envScale() orelse window.displayScale();
                },
                .mouse_move => |pos| ui.input.mouse = if (pos) |p| .{ p[0] * to_units, p[1] * to_units } else .{ -1e9, -1e9 },
                .mouse_button => |b| {
                    ui.input.mouse = .{ b.pos[0] * to_units, b.pos[1] * to_units };
                    ui.input.down = b.down;
                    if (b.down) {
                        ui.input.pressed = true;
                        ui.input.clicks = b.clicks;
                        ui.input.shift = b.shift;
                        ui.input.ctrl = b.ctrl;
                    } else ui.input.released = true;
                },
                .wheel => |w| ui.input.wheel += w,
                .key => |k| {
                    ui.input.addKey(k);
                    if (k.key == .paste and paste == null) paste = input.clipboardText();
                },
                .text => |t| ui.input.addText(t),
                .wake => {
                    while (picks.take()) |p| {
                        defer p.deinit(gpa);
                        try workbench.receive(gpa, p.tag, p.paths);
                    }
                    try workbench.poll(gpa);
                },
                .drop_begin => freeDrop(gpa, &drop),
                .drop_file => |path| try drop.append(gpa, try gpa.dupe(u8, path)),
                .drop_complete => {
                    defer freeDrop(gpa, &drop);
                    try workbench.receive(gpa, request.dropped, drop.items);
                },
            }
            dirty = true;
        }
    }
}

/// Null when it is not the portable app. If it fails, the helpers are missing,
/// which the tools say.
fn unpackHelpers(gpa: std.mem.Allocator, init: std.process.Init) ?[]u8 {
    if (builtin.os.tag != .windows) return null;
    const app_data = init.environ_map.get("LOCALAPPDATA") orelse return null;
    return portable.unpack(gpa, init.io, app_data, @import("build_options").version) catch null;
}

fn tempDir(environ: *const std.process.Environ.Map) []const u8 {
    return switch (builtin.os.tag) {
        .windows => environ.get("TMP") orelse environ.get("TEMP") orelse "C:\\Windows\\Temp",
        .macos => environ.get("TMPDIR") orelse "/tmp",
        else => "/tmp",
    };
}

/// "" when SDL cannot give a folder.
fn configFile(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    const dir = c.SDL_GetPrefPath("BlackBeard", "BlackBeard") orelse return gpa.dupe(u8, "");
    defer c.SDL_free(dir);
    return std.mem.concat(gpa, u8, &.{ std.mem.span(dir), name });
}

fn freeDrop(gpa: std.mem.Allocator, drop: *std.ArrayList([]const u8)) void {
    for (drop.items) |p| gpa.free(p);
    drop.clearRetainingCapacity();
}
