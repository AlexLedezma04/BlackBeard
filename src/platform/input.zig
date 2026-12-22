//! Turns SDL events into plain app events.
const std = @import("std");
const c = @import("sdl.zig").c;
const Event = @import("event.zig").Event;
const Key = @import("../ui/input.zig").Key;

/// Sleeps until an event arrives.
pub fn wait() Event {
    var ev: c.SDL_Event = undefined;
    while (true) {
        if (!c.SDL_WaitEvent(&ev)) return .quit;
        if (translate(ev)) |translated| return translated;
    }
}

pub fn poll() ?Event {
    var ev: c.SDL_Event = undefined;
    while (c.SDL_PollEvent(&ev)) {
        if (translate(ev)) |translated| return translated;
    }
    return null;
}

/// Makes `wait` return. Safe from any thread.
pub fn wake() void {
    var ev = std.mem.zeroes(c.SDL_Event);
    ev.type = c.SDL_EVENT_USER;
    _ = c.SDL_PushEvent(&ev);
}

fn translate(ev: c.SDL_Event) ?Event {
    return switch (ev.type) {
        c.SDL_EVENT_QUIT, c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => .quit,
        c.SDL_EVENT_WINDOW_EXPOSED,
        c.SDL_EVENT_WINDOW_RESIZED,
        c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED,
        c.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED,
        => .redraw,
        c.SDL_EVENT_WINDOW_MOUSE_LEAVE => .{ .mouse_move = null },
        c.SDL_EVENT_MOUSE_MOTION => .{ .mouse_move = .{ ev.motion.x, ev.motion.y } },
        c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => if (ev.button.button == c.SDL_BUTTON_LEFT)
            .{ .mouse_button = .{
                .pos = .{ ev.button.x, ev.button.y },
                .down = ev.button.down,
                .clicks = ev.button.clicks,
                .shift = c.SDL_GetModState() & c.SDL_KMOD_SHIFT != 0,
                .ctrl = c.SDL_GetModState() & (c.SDL_KMOD_CTRL | c.SDL_KMOD_GUI) != 0,
            } }
        else
            null,
        c.SDL_EVENT_MOUSE_WHEEL => .{ .wheel = ev.wheel.y },
        c.SDL_EVENT_KEY_DOWN => key(ev.key),
        c.SDL_EVENT_TEXT_INPUT => if (ev.text.text) |t| .{ .text = std.mem.span(t) } else null,
        c.SDL_EVENT_DROP_BEGIN => .drop_begin,
        c.SDL_EVENT_DROP_FILE => if (ev.drop.data) |data| .{ .drop_file = std.mem.span(data) } else null,
        c.SDL_EVENT_DROP_COMPLETE => .drop_complete,
        c.SDL_EVENT_USER => .wake,
        else => null,
    };
}

fn key(k: c.SDL_KeyboardEvent) ?Event {
    // Ctrl on Windows and Linux, Cmd on macOS.
    const ctrl = k.mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_GUI) != 0;
    const shift = k.mod & c.SDL_KMOD_SHIFT != 0;
    const mapped: Key = switch (k.key) {
        c.SDLK_LEFT => .left,
        c.SDLK_RIGHT => .right,
        c.SDLK_UP => .up,
        c.SDLK_DOWN => .down,
        c.SDLK_HOME => .home,
        c.SDLK_END => .end,
        c.SDLK_PAGEUP => .page_up,
        c.SDLK_PAGEDOWN => .page_down,
        c.SDLK_BACKSPACE => .backspace,
        c.SDLK_DELETE => .delete,
        c.SDLK_RETURN, c.SDLK_KP_ENTER => .enter,
        c.SDLK_ESCAPE => .escape,
        c.SDLK_TAB => .tab,
        c.SDLK_SPACE => .space,
        c.SDLK_A => if (ctrl) .select_all else return null,
        c.SDLK_C => if (ctrl) .copy else return null,
        c.SDLK_X => if (ctrl) .cut else return null,
        c.SDLK_V => if (ctrl) .paste else return null,
        else => return null,
    };
    return .{ .key = .{ .key = mapped, .shift = shift, .ctrl = ctrl } };
}

/// Free with `freeText`.
pub fn clipboardText() ?[]const u8 {
    if (!c.SDL_HasClipboardText()) return null;
    const t: [*:0]u8 = @ptrCast(c.SDL_GetClipboardText() orelse return null);
    return std.mem.span(t);
}

pub fn freeText(s: []const u8) void {
    c.SDL_free(@constCast(s.ptr));
}

pub fn setClipboardText(s: []const u8) void {
    const z = std.heap.c_allocator.dupeSentinel(u8, s, 0) catch return;
    defer std.heap.c_allocator.free(z);
    _ = c.SDL_SetClipboardText(z);
}
