const std = @import("std");
const c = @import("sdl.zig").c;
const Image = @import("png.zig").Image;

/// Wayland app id, X11 WM_CLASS and .desktop file name.
pub const app_id = "blackbeard";

pub const Window = struct {
    handle: *c.SDL_Window,

    pub const Options = struct {
        title: [:0]const u8 = "BlackBeard",
        width: c_int = 900,
        height: c_int = 850,
        min_width: c_int = 880,
        min_height: c_int = 500,
        hidden: bool = false,
    };

    pub fn init(opts: Options) !Window {
        _ = c.SDL_SetAppMetadata("BlackBeard", @import("build_options").version, app_id);
        if (!c.SDL_Init(c.SDL_INIT_VIDEO)) {
            std.debug.print("SDL_Init failed: {s}\n", .{c.SDL_GetError()});
            return error.SdlInit;
        }
        errdefer c.SDL_Quit();

        var flags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (opts.hidden) flags |= c.SDL_WINDOW_HIDDEN;
        const handle = c.SDL_CreateWindow(opts.title, opts.width, opts.height, flags) orelse {
            std.debug.print("SDL_CreateWindow failed: {s}\n", .{c.SDL_GetError()});
            return error.Window;
        };
        _ = c.SDL_SetWindowMinimumSize(handle, opts.min_width, opts.min_height);
        _ = c.SDL_StartTextInput(handle);
        return .{ .handle = handle };
    }

    pub fn setIcon(self: *Window, image: Image) void {
        const surface = c.SDL_CreateSurfaceFrom(@intCast(image.width), @intCast(image.height), c.SDL_PIXELFORMAT_RGBA32, image.pixels.ptr, @intCast(image.width * 4)) orelse return;
        defer c.SDL_DestroySurface(surface);
        _ = c.SDL_SetWindowIcon(self.handle, surface);
    }

    /// 1 on a normal screen, 1.5 or 2 on a high-DPI one.
    pub fn displayScale(self: *const Window) f32 {
        const scale = c.SDL_GetWindowDisplayScale(self.handle);
        return if (scale > 0) scale else 1;
    }

    /// 1, except on macOS and Wayland high-DPI screens.
    pub fn pixelDensity(self: *const Window) f32 {
        const d = c.SDL_GetWindowPixelDensity(self.handle);
        return if (d > 0) d else 1;
    }

    pub fn deinit(self: *Window) void {
        c.SDL_DestroyWindow(self.handle);
        c.SDL_Quit();
    }
};
