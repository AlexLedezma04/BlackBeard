//! A one-line text field: `Editor` is the editing state, `field` the widget.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const input = @import("../input.zig");
const Ui = @import("../context.zig").Ui;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;
const KeyPress = input.KeyPress;

/// Offsets are bytes on UTF-8 boundaries. The selection runs from `anchor` to
/// `cursor`.
pub const Editor = struct {
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    anchor: usize = 0,
    /// The last text copied or cut, kept so `key` can return it.
    clip: std.ArrayList(u8) = .empty,
    /// Counts the changes to `text`.
    edits: usize = 0,

    pub fn deinit(self: *Editor, gpa: std.mem.Allocator) void {
        self.text.deinit(gpa);
        self.clip.deinit(gpa);
    }

    pub fn set(self: *Editor, gpa: std.mem.Allocator, s: []const u8) !void {
        self.text.clearRetainingCapacity();
        self.cursor = 0;
        self.anchor = 0;
        self.edits += 1;
        try self.insert(gpa, s);
    }

    pub fn selection(self: *const Editor) []const u8 {
        const lo, const hi = self.bounds();
        return self.text.items[lo..hi];
    }

    pub fn hasSelection(self: *const Editor) bool {
        return self.cursor != self.anchor;
    }

    /// Line breaks are dropped.
    pub fn insert(self: *Editor, gpa: std.mem.Allocator, s: []const u8) !void {
        if (s.len == 0) return;
        try self.deleteSelection(gpa);
        var parts = std.mem.tokenizeAny(u8, s, "\r\n");
        while (parts.next()) |part| {
            try self.text.insertSlice(gpa, self.cursor, part);
            self.cursor += part.len;
            self.edits += 1;
        }
        self.anchor = self.cursor;
    }

    /// Returns the text to copy, valid until the next copy or cut.
    pub fn key(self: *Editor, gpa: std.mem.Allocator, k: KeyPress) !?[]const u8 {
        switch (k.key) {
            .left, .right, .home, .end => self.move(k),
            .backspace => try self.deleteTo(gpa, if (k.ctrl) self.wordStart(self.cursor) else self.prev(self.cursor)),
            .delete => try self.deleteTo(gpa, if (k.ctrl) self.wordEnd(self.cursor) else self.next(self.cursor)),
            .select_all => {
                self.anchor = 0;
                self.cursor = self.text.items.len;
            },
            .copy, .cut => if (self.hasSelection()) {
                self.clip.clearRetainingCapacity();
                try self.clip.appendSlice(gpa, self.selection());
                if (k.key == .cut) try self.deleteSelection(gpa);
                return self.clip.items;
            },
            else => {},
        }
        return null;
    }

    fn bounds(self: *const Editor) [2]usize {
        return .{ @min(self.cursor, self.anchor), @max(self.cursor, self.anchor) };
    }

    fn deleteSelection(self: *Editor, gpa: std.mem.Allocator) !void {
        const lo, const hi = self.bounds();
        if (lo == hi) return;
        try self.text.replaceRange(gpa, lo, hi - lo, &.{});
        self.cursor = lo;
        self.anchor = lo;
        self.edits += 1;
    }

    fn deleteTo(self: *Editor, gpa: std.mem.Allocator, to: usize) !void {
        if (!self.hasSelection()) self.anchor = to;
        try self.deleteSelection(gpa);
    }

    /// Without shift, a selection collapses to its nearer end.
    fn move(self: *Editor, k: KeyPress) void {
        const lo, const hi = self.bounds();
        const collapse = !k.shift and self.hasSelection();
        const to: usize = switch (k.key) {
            .left => if (collapse) lo else if (k.ctrl) self.wordStart(self.cursor) else self.prev(self.cursor),
            .right => if (collapse) hi else if (k.ctrl) self.wordEnd(self.cursor) else self.next(self.cursor),
            .home => 0,
            else => self.text.items.len,
        };
        self.cursor = to;
        if (!k.shift) self.anchor = to;
    }

    fn prev(self: *const Editor, i: usize) usize {
        if (i == 0) return 0;
        var j = i - 1;
        while (j > 0 and (self.text.items[j] & 0xC0) == 0x80) j -= 1;
        return j;
    }

    /// An invalid lead byte counts as one byte.
    fn next(self: *const Editor, i: usize) usize {
        const len = self.text.items.len;
        if (i >= len) return len;
        const n = std.unicode.utf8ByteSequenceLength(self.text.items[i]) catch 1;
        return @min(len, i + n);
    }

    /// Spaces first, then the word.
    fn wordStart(self: *const Editor, i: usize) usize {
        var j = i;
        while (j > 0 and self.text.items[j - 1] == ' ') j -= 1;
        while (j > 0 and self.text.items[j - 1] != ' ') j = self.prev(j);
        return j;
    }

    /// Spaces first, then the word.
    fn wordEnd(self: *const Editor, i: usize) usize {
        const text = self.text.items;
        var j = i;
        while (j < text.len and text[j] == ' ') j += 1;
        while (j < text.len and text[j] != ' ') j = self.next(j);
        return j;
    }
};

pub const TextField = struct {
    editor: Editor = .{},
    scroll: f32 = 0,
    placeholder: []const u8 = "",
    /// Holding a double click must not drag a selection over the select-all.
    double: bool = false,
};

/// True when the text changed this frame.
pub fn field(ui: *Ui, gpa: std.mem.Allocator, state: *TextField, r: Rect) !bool {
    const w = Ui.id(state);
    const canvas = ui.canvas;
    const ed = &state.editor;
    const edits_before = ed.edits;
    const origin = r.x + theme.metrics.field_pad_x;
    const view_w = @max(0, r.w - 2 * theme.metrics.field_pad_x);

    ui.tabStop(w, r);
    if (ui.press(w, r, true)) {
        const pos = caretAt(canvas, ed, ui.input.mouse[0] - origin + state.scroll);
        state.double = ui.input.clicks >= 2;
        if (state.double) {
            ed.anchor = 0;
            ed.cursor = ed.text.items.len;
        } else {
            ed.cursor = pos;
            ed.anchor = pos;
        }
    } else if (ui.active == w and ui.input.down and !state.double) {
        ed.cursor = caretAt(canvas, ed, ui.input.mouse[0] - origin + state.scroll);
    }

    const focused = ui.focused(w);
    if (focused) {
        for (ui.keys()) |k| {
            if (k.key == .paste) {
                if (ui.input.paste) |p| try ed.insert(gpa, p);
            } else if (try ed.key(gpa, k)) |copied| {
                ui.copied = copied;
            }
        }
        try ed.insert(gpa, ui.input.text());
    }

    const caret_x = canvas.measure(ed.text.items[0..ed.cursor], .body);
    const total = canvas.measure(ed.text.items, .body);
    if (caret_x < state.scroll) state.scroll = caret_x;
    if (caret_x > state.scroll + view_w) state.scroll = caret_x - view_w;
    state.scroll = @min(@max(state.scroll, 0), @max(0, total - view_w));

    canvas.box(r, theme.bg_secondary, theme.border, theme.metrics.border);
    if (focused) canvas.outline(r, theme.metrics.focus_border, theme.accent_primary);

    const x = origin - state.scroll;
    const y = common.textY(canvas, r, .body);
    const line_h = canvas.lineHeight(.body);
    const text = ed.text.items;
    canvas.clip(r.inset(theme.metrics.border));
    if (text.len == 0 and !focused) {
        canvas.text(x, y, state.placeholder, .body, theme.text_muted);
    } else {
        if (ed.hasSelection()) {
            const lo, const hi = ed.bounds();
            const x0 = x + canvas.measure(text[0..lo], .body);
            const x1 = x + canvas.measure(text[0..hi], .body);
            canvas.fillRect(.{ .x = x0, .y = y, .w = x1 - x0, .h = line_h }, theme.accent_primary);
        }
        if (text.len > 0) canvas.text(x, y, text, .body, theme.text_primary);
        if (focused) canvas.fillRect(.{ .x = x + caret_x, .y = y, .w = 1, .h = line_h }, theme.text_primary);
    }
    canvas.clip(null);
    return ed.edits != edits_before;
}

fn caretAt(canvas: Canvas, ed: *const Editor, x: f32) usize {
    const text = ed.text.items;
    var best: usize = 0;
    var best_d: f32 = std.math.inf(f32);
    var i: usize = 0;
    while (true) : (i = ed.next(i)) {
        const d = @abs(canvas.measure(text[0..i], .body) - x);
        if (d < best_d) {
            best = i;
            best_d = d;
        }
        if (i == text.len) break;
    }
    return best;
}

const testing = std.testing;

fn press(ed: *Editor, k: KeyPress) !void {
    _ = try ed.key(testing.allocator, k);
}

test "insert replaces the selection and puts the caret after it" {
    var ed: Editor = .{};
    defer ed.deinit(testing.allocator);
    try ed.insert(testing.allocator, "abc");
    try press(&ed, .{ .key = .select_all, .ctrl = true });
    try ed.insert(testing.allocator, "x");
    try testing.expectEqualStrings("x", ed.text.items);
    try testing.expectEqual(@as(usize, 1), ed.cursor);
    try testing.expect(!ed.hasSelection());
}

test "left and right step over whole UTF-8 characters" {
    var ed: Editor = .{};
    defer ed.deinit(testing.allocator);
    try ed.set(testing.allocator, "é坂");
    try testing.expectEqual(@as(usize, 5), ed.cursor);
    try press(&ed, .{ .key = .left });
    try testing.expectEqual(@as(usize, 2), ed.cursor);
    try press(&ed, .{ .key = .left });
    try testing.expectEqual(@as(usize, 0), ed.cursor);
    try press(&ed, .{ .key = .right });
    try testing.expectEqual(@as(usize, 2), ed.cursor);
    try press(&ed, .{ .key = .right });
    try testing.expectEqual(@as(usize, 5), ed.cursor);
    try press(&ed, .{ .key = .backspace });
    try testing.expectEqualStrings("é", ed.text.items);
}

test "backspace and delete remove a character or a word" {
    var ed: Editor = .{};
    defer ed.deinit(testing.allocator);
    try ed.set(testing.allocator, "ab cd");
    try press(&ed, .{ .key = .backspace, .ctrl = true });
    try testing.expectEqualStrings("ab ", ed.text.items);
    try press(&ed, .{ .key = .home });
    try press(&ed, .{ .key = .delete });
    try testing.expectEqualStrings("b ", ed.text.items);
    try press(&ed, .{ .key = .delete, .ctrl = true });
    try testing.expectEqualStrings(" ", ed.text.items);
}

const Frames = struct {
    fn frame(ui: *Ui, rec: *canvas_zig.Recorder, state: *TextField, r: Rect) !bool {
        ui.begin(rec.canvas());
        const changed = try field(ui, testing.allocator, state, r);
        ui.end();
        return changed;
    }
};

test "typing appends at the caret and reports the change" {
    var rec: canvas_zig.Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var state: TextField = .{};
    defer state.editor.deinit(testing.allocator);
    try state.editor.set(testing.allocator, "abcdef");
    const r: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 36 };
    ui.takeFocus(Ui.id(&state));
    state.editor.cursor = 3;
    state.editor.anchor = 3;

    ui.input.addText("xy");
    try testing.expect(try Frames.frame(&ui, &rec, &state, r));
    try testing.expectEqualStrings("abcxydef", state.editor.text.items);
    try testing.expect(!try Frames.frame(&ui, &rec, &state, r));
}
