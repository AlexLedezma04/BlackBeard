//! What every widget gets. State that outlives a frame lives in the caller.
const std = @import("std");
const canvas_zig = @import("canvas.zig");
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;
const Input = @import("input.zig").Input;

/// 0 is no widget. `Ui.id(&state)` names a widget with state.
pub const Id = usize;

/// Drawn above everything after the frame, like an open list. It gets the pointer
/// first.
pub const Overlay = struct {
    id: Id,
    rect: Rect,
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, ui: *Ui) void,
};

pub const Ui = struct {
    canvas: Canvas,
    input: Input = .{},
    /// The widget the button went down on, until it comes up.
    active: Id = 0,
    focus: Id = 0,
    /// `main.zig` puts it on the clipboard.
    copied: ?[]const u8 = null,
    /// Asks for one more frame.
    again: bool = false,
    overlay: ?Overlay = null,
    /// Where last frame's overlay was.
    blocked: ?Rect = null,
    in_overlay: bool = false,
    focus_taken: bool = false,
    /// 0 is the page; each open dialog adds one.
    layer: u8 = 0,
    /// The highest layer of the last frame: only it gets input.
    top: u8 = 0,
    top_now: u8 = 0,

    pub fn id(ptr: anytype) Id {
        return @intFromPtr(ptr);
    }

    /// Mixed, not added, so it does not land on another widget's address.
    pub fn child(parent: Id, i: usize) Id {
        return std.hash.int(parent ^ std.hash.int(i +% 1)) | 1;
    }

    pub fn begin(self: *Ui, canvas: Canvas) void {
        self.canvas = canvas;
        self.copied = null;
        self.again = false;
        self.focus_taken = false;
        self.blocked = if (self.overlay) |o| o.rect else null;
        self.overlay = null;
        self.top = self.top_now;
        self.top_now = 0;
        self.layer = 0;
    }

    /// Call after every widget.
    pub fn end(self: *Ui) void {
        if (self.overlay) |o| {
            self.in_overlay = true;
            o.run(o.ctx, self);
            self.in_overlay = false;
        }
        if (self.input.pressed and !self.focus_taken) self.focus = 0;
        if (self.input.released) self.active = 0;
        self.input.next();
    }

    pub fn hover(self: *const Ui, r: Rect) bool {
        if (!self.in_overlay) {
            if (!self.onTop()) return false;
            if (self.blocked) |b| if (b.contains(self.input.mouse)) return false;
        }
        return r.contains(self.input.mouse);
    }

    /// True on the frame the button goes down.
    pub fn press(self: *Ui, w: Id, r: Rect, focusable: bool) bool {
        if (!(self.input.pressed and self.hover(r))) return false;
        self.active = w;
        if (focusable) self.takeFocus(w);
        return true;
    }

    pub fn click(self: *Ui, w: Id, r: Rect) bool {
        _ = self.press(w, r, false);
        return self.input.released and self.active == w and self.hover(r);
    }

    pub fn takeFocus(self: *Ui, w: Id) void {
        self.focus = w;
        self.focus_taken = true;
    }

    pub fn focused(self: *const Ui, w: Id) bool {
        return self.focus == w and (self.in_overlay or self.onTop());
    }

    pub fn keys(self: *const Ui) []const @import("input.zig").KeyPress {
        return if (self.in_overlay or self.onTop()) self.input.pressedKeys() else &.{};
    }

    /// Blocks input to everything drawn before, from the next frame on.
    pub fn beginLayer(self: *Ui) void {
        self.layer += 1;
        self.top_now = @max(self.top_now, self.layer);
    }

    pub fn endLayer(self: *Ui) void {
        self.layer -= 1;
    }

    fn onTop(self: *const Ui) bool {
        return self.layer >= self.top;
    }

    pub fn setOverlay(self: *Ui, o: Overlay) void {
        self.overlay = o;
    }
};

const testing = std.testing;

fn testUi(rec: *canvas_zig.Recorder) Ui {
    return .{ .canvas = rec.canvas() };
}

test "a click is press then release over the same widget" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui = testUi(&rec);
    const r: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    ui.input.mouse = .{ 5, 5 };
    ui.input.pressed = true;
    ui.begin(rec.canvas());
    try testing.expect(!ui.click(1, r));
    ui.end();
    ui.input.released = true;
    ui.begin(rec.canvas());
    try testing.expect(ui.click(1, r));
    ui.end();
    try testing.expectEqual(@as(Id, 0), ui.active);
}

test "a layer takes the pointer and keys from what is below it" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui = testUi(&rec);
    const r: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    ui.input.mouse = .{ 5, 5 };
    ui.focus = 3;
    for (0..2) |_| {
        ui.begin(rec.canvas());
        ui.beginLayer();
        try testing.expect(ui.hover(r));
        ui.endLayer();
        ui.end();
    }
    ui.begin(rec.canvas());
    try testing.expect(!ui.hover(r));
    try testing.expect(!ui.focused(3));
    ui.end();
    ui.begin(rec.canvas());
    try testing.expect(ui.hover(r));
    try testing.expect(ui.focused(3));
    ui.end();
}
