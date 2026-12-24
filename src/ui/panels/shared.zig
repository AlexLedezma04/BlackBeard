//! What the panels share: the page they are laid out on and its parts.
const std = @import("std");
const Ui = @import("../context.zig").Ui;
const theme = @import("../theme.zig");
const fs = @import("../../fs/root.zig");
const batch = @import("../../jobs/batch.zig");
const names = @import("../../text/names.zig");
const common = @import("../widgets/common.zig");
const label = @import("../widgets/label.zig");
const button = @import("../widgets/button.zig");
const combo = @import("../widgets/combo.zig");
const checkbox = @import("../widgets/checkbox.zig");
const message = @import("../widgets/message.zig");
const table_zig = @import("../widgets/table.zig");
const canvas_zig = @import("../canvas.zig");
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;

const m = theme.metrics;

/// The part of `area` that scrolls: all but the footer.
pub fn viewOf(c: Canvas, area: Rect) Rect {
    return .{ .x = area.x, .y = area.y, .w = area.w, .h = @max(0, area.h - common.controlHeight(c) - 2 * m.footer_pad_y) };
}

/// Draws a panel: its `body` scrolled by `offset`, the footer over it, then its
/// dialogs. Returns the body's height.
pub fn page(ui: *Ui, gpa: std.mem.Allocator, panel: anytype, area: Rect, offset: f32) !f32 {
    const c = ui.canvas;
    const view = viewOf(c, area);
    ui.view = view;
    const top = view.y - offset;
    const w = @max(0, view.w - 2 * m.page_pad_x);
    const bottom = try panel.body(ui, gpa, .{ .x = view.x + m.page_pad_x, .y = top + m.page_pad_y, .w = w, .h = @max(0, view.h - 2 * m.page_pad_y) });
    ui.view = null;

    const foot: Rect = .{ .x = view.x, .y = view.y + view.h, .w = view.w, .h = area.h - view.h };
    c.fillRect(foot, theme.bg_secondary);
    c.fillRect(.{ .x = foot.x, .y = foot.y, .w = foot.w, .h = m.border }, theme.border);
    try panel.footer(ui, gpa, .{ .x = view.x + m.page_pad_x, .y = foot.y + m.footer_pad_y, .w = w, .h = common.controlHeight(c) });
    try panel.dialogs(ui, gpa);
    return bottom + m.page_pad_y - top;
}

/// The page's title and what it does; moves `y` past them.
pub fn heading(ui: *Ui, r: Rect, y: *f32, title: []const u8, sub: []const u8) void {
    line(ui, r.x, y, r.w, title, .h1, theme.text_primary);
    y.* += 4;
    line(ui, r.x, y, r.w, sub, .body, theme.text_secondary);
    y.* += 20;
}

/// One line of text at `y.*`; moves `y` past it.
pub fn line(ui: *Ui, x: f32, y: *f32, w: f32, s: []const u8, size: theme.Size, color: theme.Color) void {
    const h = ui.canvas.lineHeight(size);
    label.label(ui, .{ .x = x, .y = y.*, .w = w, .h = h }, s, size, color);
    y.* += h;
}

/// `text` at the right end of a row of buttons.
pub fn rightLabel(ui: *Ui, r: Rect, text: []const u8) void {
    const w = ui.canvas.measure(text, .body);
    label.label(ui, .{ .x = r.x + r.w - w, .y = r.y, .w = w, .h = r.h }, text, .body, theme.text_secondary);
}

/// A read-only field; `prompt` shows when `text` is empty.
pub fn shownField(ui: *Ui, r: Rect, text: []const u8, prompt_text: []const u8) void {
    const c = ui.canvas;
    c.box(r, theme.bg_secondary, theme.border, m.border);
    const inner: Rect = .{ .x = r.x + m.field_pad_x, .y = r.y, .w = @max(0, r.w - 2 * m.field_pad_x), .h = r.h };
    if (text.len == 0) label.label(ui, inner, prompt_text, .body, theme.text_muted) else label.label(ui, inner, text, .body, theme.text_primary);
}

/// A list with its name above `r`.
pub fn choice(ui: *Ui, state: *combo.Combo, name: []const u8, r: Rect, items: []const []const u8, enabled: bool) bool {
    const h = ui.canvas.lineHeight(.label);
    label.label(ui, .{ .x = r.x, .y = r.y - h - 8, .w = r.w, .h = h }, name, .label, theme.text_primary);
    if (enabled) return combo.combo(ui, state, r, items);
    shownField(ui, r, "", items[state.selected]);
    return false;
}

/// Stands where the files will be. True when clicked.
pub fn dropZone(ui: *Ui, id: usize, r: Rect, text: []const u8) bool {
    const c = ui.canvas;
    const clicked = ui.activate(id, r);
    const hovered = ui.hover(r);
    c.box(r, if (hovered) theme.bg_tertiary else theme.bg_secondary, if (hovered) theme.accent_primary else theme.border, m.border);
    const h = c.lineHeight(.h3);
    c.text(r.x + (r.w - c.measure(text, .h3)) / 2, r.y + (r.h - h) / 2, text, .h3, theme.text_secondary);
    ui.focusRing(id, r);
    return clicked;
}

/// The output folder and, when there are originals to move, that choice.
pub const Output = struct {
    const change = "Change folder\u{2026}";
    const open = "Open";
    const trash_text = "Move originals to the trash when done";

    pub fn height(c: Canvas, has_trash: bool) f32 {
        const field = c.lineHeight(.label) + 8 + common.controlHeight(c);
        return if (has_trash) field + 12 + checkbox.size(c, trash_text)[1] else field;
    }

    pub const Action = enum { change, open };

    pub fn frame(ui: *Ui, id: usize, x: f32, y: *f32, w: f32, dir: *const fs.OutputDir, trash: ?*bool, enabled: bool) ?Action {
        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        line(ui, x, y, w, "Output folder", .label, theme.text_primary);
        y.* += 8;
        var left: Rect = .{ .x = x, .y = y.*, .w = w, .h = ctl_h };
        var action: ?Action = null;
        if (pull(ui, Ui.child(id, 0), &left, open, .secondary, dir.path.len > 0)) action = .open;
        if (pull(ui, Ui.child(id, 1), &left, change, .secondary, enabled)) action = .change;
        shownField(ui, left, dir.path, "Same folder as the files");
        y.* += ctl_h;
        if (trash) |value| {
            y.* += 12;
            const cs = checkbox.size(c, trash_text);
            _ = checkbox.checkbox(ui, Ui.child(id, 2), .{ .x = x, .y = y.*, .w = cs[0], .h = cs[1] }, value, trash_text);
            y.* += cs[1];
        }
        return action;
    }
};

/// What the footer says. Its first line is enough to go on; "Details" has the rest.
pub const Notice = struct {
    kind: Kind = .info,
    text: std.ArrayList(u8) = .empty,
    details: bool = false,

    pub const Kind = enum { info, done, failed };
    pub const Shown = struct { kind: Kind = .info, text: []const u8 = "" };

    pub fn deinit(self: *Notice, gpa: std.mem.Allocator) void {
        self.text.deinit(gpa);
    }

    pub fn clear(self: *Notice) void {
        self.kind = .info;
        self.text.clearRetainingCapacity();
    }

    pub fn say(self: *Notice, gpa: std.mem.Allocator, kind: Kind, comptime fmt: []const u8, args: anytype) !void {
        self.clear();
        self.kind = kind;
        try self.text.print(gpa, fmt, args);
    }

    /// Adds a line about a problem.
    pub fn warn(self: *Notice, gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        self.kind = .failed;
        if (self.text.items.len > 0) try self.text.append(gpa, '\n');
        try self.text.print(gpa, fmt, args);
    }

    /// `what` is why, like "not audio, or already in the list". Says nothing when
    /// `paths` is empty.
    pub fn skipped(self: *Notice, gpa: std.mem.Allocator, paths: []const []const u8, what: []const u8) !void {
        self.clear();
        if (paths.len == 0) return;
        try self.warn(gpa, "Skipped {d} {s} ({s}): ", .{ paths.len, plural(paths.len, "file", "files"), what });
        for (paths, 0..) |p, i| try self.text.print(gpa, "{s}{s}", .{ if (i > 0) ", " else "", names.fileName(p) });
    }

    /// How a batch ended, like "Converted 2 of 3 files. 1 failed: select it to see why."
    pub fn ended(self: *Notice, gpa: std.mem.Allocator, verb: []const u8, noun: [2][]const u8, n: batch.Counts) !void {
        const all = n.completed == n.total;
        try self.say(gpa, if (n.failed > 0) .failed else if (all) .done else .info, "{s} {d}", .{ verb, n.completed });
        if (!all) try self.text.print(gpa, " of {d}", .{n.total});
        try self.text.print(gpa, " {s}.", .{plural(n.total, noun[0], noun[1])});
        if (n.failed > 0) try self.text.print(gpa, " {d} failed: select {s} to see why.", .{ n.failed, plural(n.failed, "it", "one") });
        if (n.cancelled > 0) try self.text.print(gpa, " {d} cancelled.", .{n.cancelled});
    }

    /// For a problem the user must see now, over any open dialog.
    pub fn alert(self: *Notice, gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        try self.say(gpa, .failed, fmt, args);
        self.details = true;
    }

    pub fn shown(self: *const Notice) Shown {
        return .{ .kind = self.kind, .text = self.text.items };
    }

    /// Draws `s` in `r`.
    pub fn frame(self: *Notice, ui: *Ui, r: Rect, s: Shown) void {
        const c = ui.canvas;
        const first = std.mem.sliceTo(s.text, '\n');
        var left = r;
        if (first.len < s.text.len or c.measure(first, .body) > left.w) {
            if (pull(ui, Ui.id(&self.text), &left, "Details", .secondary, true)) self.details = true;
        }
        const color = switch (s.kind) {
            .info => theme.text_secondary,
            .done => theme.status_done,
            .failed => theme.status_failed,
        };
        label.label(ui, left, first, .body, color);
    }

    pub fn dialog(self: *Notice, ui: *Ui, s: Shown) void {
        if (self.details and message.alert(ui, Ui.id(&self.details), "Details", s.text)) self.details = false;
    }
};

/// Why the selected row failed, else the notice.
pub fn failureOr(notice: *const Notice, table: *const table_zig.Table, rows: anytype) Notice.Shown {
    for (rows, 0..) |row, i| {
        if (table.isSelected(i) and row.state.message.len > 0) return .{ .kind = .failed, .text = row.state.message };
    }
    return notice.shown();
}

/// `rows` is the list behind the table.
pub fn removeSelected(table: *table_zig.Table, rows: anytype) void {
    var i = rows.items.len;
    while (i > 0) {
        i -= 1;
        if (table.isSelected(i)) _ = rows.orderedRemove(i);
    }
    table.selected.unsetAll();
}

/// Moves files to the trash, and says in the notice what stayed.
pub fn moveToTrash(gpa: std.mem.Allocator, io: std.Io, trash: *const @TypeOf(fs.trash.move), paths: []const []const u8, notice: *Notice) !void {
    const left = try trash(gpa, io, paths);
    defer gpa.free(left);
    for (left) |path| try notice.warn(gpa, "Could not move to the trash: {s}", .{names.fileName(path)});
}

/// What pressing the main button does, like "Retry 2 files, trash originals".
pub fn startText(buf: []u8, verb: []const u8, noun: [2][]const u8, n: batch.Counts, trash: bool) []const u8 {
    const left = n.left();
    if (left == 0) return verb;
    const what = if (n.failed + n.cancelled == left) "Retry" else verb;
    return std.fmt.bufPrint(buf, "{s} {d} {s}{s}", .{ what, left, plural(left, noun[0], noun[1]), if (trash) ", trash originals" else "" }) catch verb;
}

pub fn statusCell(state: batch.State, buf: []u8) table_zig.Cell {
    if (state.status == .processing and state.percent > 0) return .{
        .text = std.fmt.bufPrint(buf, "{d}%", .{state.percent}) catch "",
        .progress = @as(f32, @floatFromInt(state.percent)) / 100,
    };
    return .{ .text = state.status.text(), .color = switch (state.status) {
        .pending => theme.text_muted,
        .processing => theme.status_info,
        .completed => theme.status_done,
        .failed => theme.status_failed,
        .cancelled => theme.status_warning,
    } };
}

pub fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// A button at the right end of `r`; takes its room from `r`.
fn pull(ui: *Ui, id: usize, r: *Rect, text: []const u8, kind: button.Kind, enabled: bool) bool {
    const w = button.size(ui.canvas, text)[0];
    r.w = @max(0, r.w - w);
    const at: Rect = .{ .x = r.x + r.w, .y = r.y, .w = w, .h = r.h };
    r.w = @max(0, r.w - 8);
    return button.button(ui, id, at, text, kind, enabled);
}

/// The buttons of a panel, one per value of the enum `Action`.
pub fn Buttons(comptime Action: type) type {
    return struct {
        pub fn id(panel: anytype, a: Action) usize {
            return Ui.child(Ui.id(panel), @backingInt(a));
        }

        /// Sized to its text at `x.*`, `y`; moves `x` past it.
        pub fn push(ui: *Ui, panel: anytype, a: Action, x: *f32, y: f32, text: []const u8, enabled: bool) bool {
            const w, const h = button.size(ui.canvas, text);
            const r: Rect = .{ .x = x.*, .y = y, .w = w, .h = h };
            x.* += w + 8;
            return button.button(ui, id(panel, a), r, text, .secondary, enabled);
        }

        /// At the right end of the footer; takes its room from `r`.
        pub fn pullOne(ui: *Ui, panel: anytype, a: Action, r: *Rect, text: []const u8, kind: button.Kind, enabled: bool) bool {
            return pull(ui, id(panel, a), r, text, kind, enabled);
        }
    };
}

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

const testing = std.testing;

test "the main button says what it will do" {
    var buf: [96]u8 = undefined;
    const files = [2][]const u8{ "file", "files" };
    try testing.expectEqualStrings("Convert", startText(&buf, "Convert", files, .{ .total = 2, .completed = 2 }, true));
    try testing.expectEqualStrings("Convert 1 file", startText(&buf, "Convert", files, .{ .total = 1 }, false));
    try testing.expectEqualStrings("Convert 3 files, trash originals", startText(&buf, "Convert", files, .{ .total = 3, .failed = 1 }, true));
    try testing.expectEqualStrings("Retry 2 files", startText(&buf, "Convert", files, .{ .total = 3, .completed = 1, .failed = 1, .cancelled = 1 }, false));
}

test "a batch's end in words" {
    const gpa = testing.allocator;
    var notice: Notice = .{};
    defer notice.deinit(gpa);
    const files = [2][]const u8{ "file", "files" };
    try notice.ended(gpa, "Converted", files, .{ .total = 2, .completed = 2 });
    try testing.expectEqualStrings("Converted 2 files.", notice.shown().text);
    try notice.ended(gpa, "Converted", files, .{ .total = 3, .completed = 1, .failed = 1, .cancelled = 1 });
    try testing.expectEqualStrings("Converted 1 of 3 files. 1 failed: select it to see why. 1 cancelled.", notice.shown().text);
}
