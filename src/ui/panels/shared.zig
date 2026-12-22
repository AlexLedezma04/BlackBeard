//! What the panels share.
const std = @import("std");
const Ui = @import("../context.zig").Ui;
const message = @import("../widgets/message.zig");
const fs = @import("../../fs/root.zig");
const theme = @import("../theme.zig");
const label = @import("../widgets/label.zig");
const button = @import("../widgets/button.zig");
const Rect = @import("../canvas.zig").Rect;

/// Shown one at a time, oldest first. Draw `show` last, so it is on top.
pub const Alerts = struct {
    items: std.ArrayList(Alert) = .empty,

    /// Both owned.
    pub const Alert = struct { title: []u8, text: []u8 };

    pub fn deinit(self: *Alerts, gpa: std.mem.Allocator) void {
        for (self.items.items) |a| free(gpa, a);
        self.items.deinit(gpa);
    }

    pub fn say(self: *Alerts, gpa: std.mem.Allocator, title: []const u8, comptime fmt: []const u8, args: anytype) !void {
        const t = try gpa.dupe(u8, title);
        errdefer gpa.free(t);
        const text = try std.fmt.allocPrint(gpa, fmt, args);
        errdefer gpa.free(text);
        try self.items.append(gpa, .{ .title = t, .text = text });
    }

    pub fn open(self: *const Alerts) bool {
        return self.items.items.len > 0;
    }

    pub fn show(self: *Alerts, ui: *Ui, gpa: std.mem.Allocator) void {
        if (!self.open()) return;
        const a = self.items.items[0];
        if (message.alert(ui, Ui.id(self), a.title, a.text)) free(gpa, self.items.orderedRemove(0));
    }

    fn free(gpa: std.mem.Allocator, a: Alert) void {
        gpa.free(a.title);
        gpa.free(a.text);
    }
};

/// Kept until the picker answers.
pub const PickLocation = struct {
    path: ?[:0]u8 = null,

    /// Null when `dir` is empty or not a folder.
    pub fn set(self: *PickLocation, gpa: std.mem.Allocator, io: std.Io, dir: []const u8) ?[*:0]const u8 {
        self.free(gpa);
        if (dir.len == 0 or !fs.isDir(io, dir)) return null;
        self.path = gpa.dupeSentinel(u8, dir, 0) catch return null;
        return self.path.?.ptr;
    }

    pub fn free(self: *PickLocation, gpa: std.mem.Allocator) void {
        if (self.path) |p| gpa.free(p);
        self.path = null;
    }
};

/// A read-only field; `prompt` shows when `text` is empty.
pub fn shownField(ui: *Ui, r: Rect, text: []const u8, prompt_text: []const u8, color: theme.Color) void {
    const c = ui.canvas;
    c.box(r, theme.bg_secondary, theme.border, theme.metrics.border);
    const inner: Rect = .{ .x = r.x + theme.metrics.field_pad_x, .y = r.y, .w = @max(0, r.w - 2 * theme.metrics.field_pad_x), .h = r.h };
    if (text.len == 0) label.label(ui, inner, prompt_text, .body, theme.text_muted) else label.label(ui, inner, text, .body, color);
}

/// The buttons of a panel, one per value of the enum `Action`.
pub fn Buttons(comptime Action: type) type {
    return struct {
        pub fn act(ui: *Ui, panel: anytype, a: Action, r: Rect, text: []const u8, kind: button.Kind, enabled: bool) bool {
            return button.button(ui, Ui.child(Ui.id(panel), @backingInt(a)), r, text, kind, enabled);
        }

        /// Sized to its text at `x.*`, `y`; moves `x` past it.
        pub fn push(ui: *Ui, panel: anytype, a: Action, x: *f32, y: f32, text: []const u8, kind: button.Kind, enabled: bool) bool {
            const w, const h = button.size(ui.canvas, text);
            const r: Rect = .{ .x = x.*, .y = y, .w = w, .h = h };
            x.* += w + 8;
            return act(ui, panel, a, r, text, kind, enabled);
        }
    };
}

/// One line of text at `y.*`; moves `y` past it.
pub fn line(ui: *Ui, x: f32, y: *f32, w: f32, s: []const u8, size: theme.Size, color: theme.Color) void {
    const h = ui.canvas.lineHeight(size);
    label.label(ui, .{ .x = x, .y = y.*, .w = w, .h = h }, s, size, color);
    y.* += h;
}

/// The page's title and what it does; moves `y` past them.
pub fn heading(ui: *Ui, x: f32, y: *f32, w: f32, title: []const u8, sub: []const u8) void {
    line(ui, x, y, w, title, .h1, theme.text_primary);
    y.* += 8;
    const h = label.paragraphHeight(ui.canvas, sub, .body, w);
    label.paragraph(ui, .{ .x = x, .y = y.*, .w = w, .h = h }, sub, .body, theme.text_secondary);
    y.* += h + 28;
}

/// `text` in the middle of an empty table.
pub fn placeholder(ui: *Ui, r: Rect, text: []const u8) void {
    const c = ui.canvas;
    c.text(r.x + (r.w - c.measure(text, .body)) / 2, r.y + (r.h - c.lineHeight(.body)) / 2, text, .body, theme.text_secondary);
}
