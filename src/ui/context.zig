//! What every widget gets. State that outlives a frame lives in the caller.
const std = @import("std");
const theme = @import("theme.zig");
const canvas_zig = @import("canvas.zig");
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;
const input_zig = @import("input.zig");
const Input = input_zig.Input;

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

/// A widget Tab stops at.
const Stop = struct { id: Id, rect: Rect, scrolls: bool };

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
    /// Tab moved the focus last, so it is drawn.
    focus_shown: bool = false,
    /// This frame's stops around the focus, for Tab.
    first: ?Stop = null,
    before: ?Stop = null,
    after: ?Stop = null,
    last: ?Stop = null,
    passed_focus: bool = false,
    /// Where Tab went, until the page has scrolled there.
    reveal: ?Rect = null,
    /// The part of the page that takes the pointer; null is all of it.
    view: ?Rect = null,
    /// Drawn at the pointer, above everything. Valid for this frame.
    tip: ?[]const u8 = null,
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
        if (self.input.pressed) self.focus_shown = false;
        self.first = null;
        self.before = null;
        self.after = null;
        self.last = null;
        self.passed_focus = false;
        self.view = null;
        self.tip = null;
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
        if (self.tip) |s| self.drawTip(s);
        if (self.input.pressed and !self.focus_taken) self.focus = 0;
        self.moveFocus();
        if (self.input.released) self.active = 0;
        self.input.next();
    }

    pub fn hover(self: *const Ui, r: Rect) bool {
        if (!self.in_overlay) {
            if (!self.onTop()) return false;
            if (self.blocked) |b| if (b.contains(self.input.mouse)) return false;
            if (self.layer == 0) if (self.view) |v| if (!v.contains(self.input.mouse)) return false;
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

    /// A click, or Enter or Space on the focused widget.
    pub fn activate(self: *Ui, w: Id, r: Rect) bool {
        self.tabStop(w, r);
        return self.click(w, r) or (self.focused(w) and (self.takeKey(.enter) or self.takeKey(.space)));
    }

    /// Tab goes through the stops in the order they are drawn.
    pub fn tabStop(self: *Ui, w: Id, r: Rect) void {
        if (!self.onTop()) return;
        const stop: Stop = .{ .id = w, .rect = r, .scrolls = self.layer == 0 and self.view != null };
        if (self.first == null) self.first = stop;
        if (self.passed_focus and self.after == null) self.after = stop;
        if (w == self.focus) {
            self.before = self.last;
            self.passed_focus = true;
        }
        self.last = stop;
    }

    fn moveFocus(self: *Ui) void {
        const back = for (self.input.pressedKeys()) |k| {
            if (k.key == .tab) break k.shift;
        } else return;
        const to = (if (back) self.before orelse self.last else self.after orelse self.first) orelse return;
        self.focus = to.id;
        self.focus_shown = true;
        self.reveal = if (to.scrolls) to.rect else null;
        self.again = true;
    }

    /// Outlines the focused widget once Tab is used.
    pub fn focusRing(self: *const Ui, w: Id, r: Rect) void {
        if (self.focus_shown and self.focused(w)) self.canvas.outline(r, theme.metrics.focus_border, theme.focus);
    }

    fn drawTip(self: *const Ui, s: []const u8) void {
        const c = self.canvas;
        const w = c.measure(s, .label) + 2 * tip_pad;
        const h = c.lineHeight(.label) + 2 * tip_pad;
        const width, const height = c.size();
        const x = @max(0, @min(self.input.mouse[0], width - w));
        const below = self.input.mouse[1] + tip_drop;
        const y = if (below + h > height) self.input.mouse[1] - h - tip_pad else below;
        c.box(.{ .x = x, .y = y, .w = w, .h = h }, theme.bg_elevated, theme.border, theme.metrics.border);
        c.text(x + tip_pad, y + tip_pad, s, .label, theme.text_primary);
    }

    pub fn takeFocus(self: *Ui, w: Id) void {
        self.focus = w;
        self.focus_taken = true;
    }

    pub fn focused(self: *const Ui, w: Id) bool {
        return self.focus == w and (self.in_overlay or self.onTop());
    }

    /// True once per press: nothing else sees the key.
    pub fn takeKey(self: *Ui, key: input_zig.Key) bool {
        return (self.in_overlay or self.onTop()) and self.input.takeKey(key);
    }

    pub fn keys(self: *const Ui) []const input_zig.KeyPress {
        return if (self.in_overlay or self.onTop()) self.input.pressedKeys() else &.{};
    }

    /// Blocks input to everything drawn before, from the next frame on.
    pub fn beginLayer(self: *Ui) void {
        self.top_now += 1;
        self.layer = self.top_now;
    }

    pub fn endLayer(self: *Ui) void {
        self.layer = 0;
    }

    fn onTop(self: *const Ui) bool {
        return self.layer >= self.top;
    }

    pub fn setOverlay(self: *Ui, o: Overlay) void {
        self.overlay = o;
    }
};

const tip_pad = 6;
/// Clear of the pointer.
const tip_drop = 20;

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

test "Tab goes through the stops in order, and wraps" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui = testUi(&rec);
    const r: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    for ([_]bool{ false, false, false, false, true, true }, [_]Id{ 1, 2, 3, 1, 3, 2 }) |back, want| {
        ui.input.addKey(.{ .key = .tab, .shift = back });
        ui.begin(rec.canvas());
        for ([_]Id{ 1, 2, 3 }) |w| ui.tabStop(w, r);
        ui.end();
        try testing.expectEqual(want, ui.focus);
    }
}

test "a key acts once, and only on the top layer" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui = testUi(&rec);
    for (0..2) |_| {
        ui.begin(rec.canvas());
        ui.beginLayer();
        ui.endLayer();
        ui.beginLayer();
        ui.endLayer();
        ui.end();
    }
    ui.input.addKey(.{ .key = .enter });
    ui.begin(rec.canvas());
    ui.beginLayer();
    try testing.expect(!ui.takeKey(.enter));
    ui.endLayer();
    ui.beginLayer();
    try testing.expect(ui.takeKey(.enter));
    try testing.expect(!ui.takeKey(.enter));
    ui.endLayer();
    ui.end();
}
