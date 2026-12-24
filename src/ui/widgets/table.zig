//! A table that asks its `Source` only for the rows on screen. A double click
//! edits an editable cell; Escape is the only way out that does not keep the text.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const common = @import("common.zig");
const label = @import("label.zig");
const progress = @import("progress.zig");
const text_field = @import("text_field.zig");
const scrollbar = @import("scrollbar.zig");
const Ui = @import("../context.zig").Ui;
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;
const TextField = text_field.TextField;

pub const Column = struct {
    title: []const u8,
    width: f32,
    editable: bool = false,
    min_width: f32 = 40,
    /// `width` before a filling table fitted it.
    base: f32 = 0,
};

/// A null color is the default text color. `progress` (0..1) draws a bar under the text.
pub const Cell = struct { text: []const u8, color: ?theme.Color = null, progress: ?f32 = null };

pub const Source = struct { ctx: *anyopaque, rows: usize, cell: *const fn (ctx: *anyopaque, row: usize, col: usize) Cell };

/// `text` is valid until the next `table` call.
pub const Edit = struct { row: usize, col: usize, text: []const u8 };

pub const Table = struct {
    columns: []Column,
    scroll: scrollbar.Scroll = .{},
    selected: std.DynamicBitSetUnmanaged = .{},
    anchor: usize = 0, // row a shift-click extends from
    cursor: usize = 0, // row the last click or key went to
    editing: ?struct { row: usize, col: usize } = null,
    editor: TextField = .{},
    resizing: ?usize = null, // column whose right edge is being dragged
    /// Spread the columns over the table's width whenever it changes.
    fill: bool = false,
    fitted_w: f32 = 0,

    pub fn deinit(self: *Table, gpa: std.mem.Allocator) void {
        self.selected.deinit(gpa);
        self.editor.editor.deinit(gpa);
    }

    pub fn isSelected(self: *const Table, row: usize) bool {
        return row < self.selected.bit_length and self.selected.isSet(row);
    }
};

const row_pad = 10;
const head_extra = 4;
const cell_pad = 8;
const wheel_rows = 3;
const bar_gap = 4;
/// A press this close to a column's right edge starts a resize.
const grab_w = 4;

const Layout = struct {
    row_h: f32,
    head: Rect,
    body: Rect,
    bar: ?Rect,
    content_h: f32,
};

fn layout(canvas: Canvas, r: Rect, rows: usize) Layout {
    const row_h = canvas.lineHeight(.body) + row_pad;
    const head_h = row_h + head_extra;
    const inner = r.inset(theme.metrics.border);
    const body_h = @max(0, inner.h - head_h);
    const content_h = @as(f32, @floatFromInt(rows)) * row_h;
    const scrolls = content_h > body_h;
    const body: Rect = .{
        .x = inner.x,
        .y = inner.y + head_h,
        .w = if (scrolls) @max(0, inner.w - scrollbar.width) else inner.w,
        .h = body_h,
    };
    return .{
        .row_h = row_h,
        .head = .{ .x = inner.x, .y = inner.y, .w = inner.w, .h = head_h },
        .body = body,
        .bar = if (scrolls) .{ .x = body.x + body.w, .y = body.y, .w = scrollbar.width, .h = body_h } else null,
        .content_h = content_h,
    };
}

/// Returns the cell edit committed this frame.
pub fn table(ui: *Ui, gpa: std.mem.Allocator, state: *Table, r: Rect, src: Source) !?Edit {
    const canvas = ui.canvas;
    const tid = Ui.id(state);
    const editor_id = Ui.id(&state.editor);

    try state.selected.resize(gpa, src.rows, false);
    const last = src.rows -| 1;
    state.anchor = @min(state.anchor, last);
    state.cursor = @min(state.cursor, last);
    var result: ?Edit = null;
    const lay = layout(canvas, r, src.rows);
    clampScroll(state, lay);
    if (state.editing) |ed| {
        const cell = cellRect(lay, state, ed.row, ed.col);
        const visible = cell.y >= lay.body.y and cell.y + cell.h <= lay.body.y + lay.body.h;
        const left = !ui.focused(editor_id) or (ui.input.pressed and !cell.contains(ui.input.mouse));
        if (ed.row >= src.rows) state.editing = null else if (left or !visible) result = commit(state);
    }
    if (state.fill and lay.body.w != state.fitted_w) {
        fit(state.columns, lay.body.w);
        state.fitted_w = lay.body.w;
    }

    canvas.box(r, theme.bg_secondary, theme.border, theme.metrics.border);

    // The page gets the wheel when all rows fit.
    if (lay.bar) |bar| {
        if (ui.hover(r)) {
            state.scroll.offset -= ui.input.wheel * wheel_rows * lay.row_h;
            clampScroll(state, lay);
            ui.input.wheel = 0;
        }
        scrollbar.scrollbar(ui, Ui.child(tid, state.columns.len), bar, &state.scroll, lay.content_h);
    }

    var left = lay.head.x;
    for (state.columns, 0..) |col, i| {
        const right = left + col.width;
        const zone: Rect = .{ .x = right - grab_w, .y = lay.head.y, .w = 2 * grab_w, .h = lay.head.h };
        if (ui.press(Ui.child(tid, i), zone, false)) state.resizing = i;
        left = right;
    }
    if (state.resizing) |i| {
        if (ui.input.down) {
            const col = &state.columns[i];
            col.width = @max(col.min_width, ui.input.mouse[0] - colLeft(lay.head.x, state.columns, i));
            for (state.columns) |*other| other.base = other.width;
        } else {
            state.resizing = null;
        }
    }

    if (src.rows > 0) ui.tabStop(tid, r);
    if (ui.press(tid, lay.body, true)) {
        const row = rowAt(lay, state.scroll.offset, ui.input.mouse[1]);
        if (row < src.rows) {
            pick(state, row, if (ui.input.ctrl) .toggle else if (ui.input.shift) .extend else .only);
            if (ui.input.clicks >= 2 and result == null) try startEdit(ui, gpa, state, src, lay, row, ui.input.mouse[0]);
        } else {
            state.selected.unsetAll();
        }
    }

    if (state.editing == null and ui.focused(tid)) {
        for (ui.keys()) |k| switch (k.key) {
            .up => if (src.rows > 0) moveTo(state, lay, state.cursor -| 1, k.shift),
            .down => if (src.rows > 0) moveTo(state, lay, @min(state.cursor + 1, last), k.shift),
            .select_all => state.selected.setRangeValue(.{ .start = 0, .end = src.rows }, true),
            else => {},
        };
    }

    canvas.fillRect(lay.head, theme.bg_tertiary);
    left = lay.head.x;
    for (state.columns) |col| {
        const cell: Rect = .{ .x = left, .y = lay.head.y, .w = col.width, .h = lay.head.h };
        canvas.clip(Rect.intersect(cell, lay.head));
        canvas.text(left + cell_pad, common.textY(canvas, cell, .body), col.title, .body, theme.text_primary);
        left += col.width;
    }
    canvas.clip(null);

    const first: usize = @intFromFloat(@floor(state.scroll.offset / lay.row_h));
    const end: usize = @min(src.rows, @as(usize, @intFromFloat(@ceil((state.scroll.offset + lay.body.h) / lay.row_h))));
    var row = first;
    while (row < end) : (row += 1) drawRow(ui, src, state, lay, row);
    canvas.clip(null);

    // The editor takes this frame's typing first, so Enter commits all of it.
    if (state.editing) |ed| {
        _ = try text_field.field(ui, gpa, &state.editor, cellRect(lay, state, ed.row, ed.col));
        if (ui.takeKey(.enter)) result = commit(state) else if (ui.takeKey(.escape)) state.editing = null;
        if (state.editing == null) ui.takeFocus(tid);
    }
    ui.focusRing(tid, r);

    return result;
}

fn commit(state: *Table) Edit {
    const ed = state.editing.?;
    state.editing = null;
    return .{ .row = ed.row, .col = ed.col, .text = state.editor.editor.text.items };
}

/// True when Delete was pressed on the table. Call it after `table`.
pub fn deletePressed(ui: *Ui, state: *const Table) bool {
    return state.editing == null and ui.focused(Ui.id(state)) and ui.takeKey(.delete);
}

fn drawRow(ui: *Ui, src: Source, state: *const Table, lay: Layout, row: usize) void {
    const canvas = ui.canvas;
    const body = lay.body;
    const y = rowTop(lay, state.scroll.offset, row);
    const selected = state.isSelected(row);
    const full: Rect = .{ .x = body.x, .y = y, .w = body.w, .h = lay.row_h };
    const visible = Rect.intersect(full, body);
    canvas.clip(body);
    if (selected) {
        canvas.fillRect(visible, theme.accent_primary);
    } else if (ui.hover(visible)) {
        canvas.fillRect(visible, theme.bg_elevated);
    }
    canvas.fillRect(Rect.intersect(.{ .x = body.x, .y = y + lay.row_h - 1, .w = body.w, .h = 1 }, body), theme.border_subtle);

    var left = body.x;
    for (state.columns, 0..) |col, c| {
        const cell_r: Rect = .{ .x = left, .y = y, .w = col.width, .h = lay.row_h };
        canvas.clip(Rect.intersect(cell_r, body));
        const cell = src.cell(src.ctx, row, c);
        // Coloured text cannot be read on the selection.
        const color = if (selected) theme.white else cell.color orelse theme.text_primary;
        const text_r: Rect = .{ .x = cell_r.x + cell_pad, .y = y, .w = @max(0, col.width - 2 * cell_pad), .h = lay.row_h };
        if (cell.progress) |f| {
            progress.bar(ui, .{ .x = text_r.x, .y = y + bar_gap, .w = text_r.w, .h = lay.row_h - 2 * bar_gap }, f);
            canvas.text(text_r.x + (text_r.w - canvas.measure(cell.text, .label)) / 2, common.textY(canvas, cell_r, .label), cell.text, .label, theme.white);
        } else if (label.fitted(canvas, text_r, cell.text, .body, color) and ui.hover(Rect.intersect(cell_r, body))) ui.tip = cell.text;
        left += col.width;
    }
}

fn rowTop(lay: Layout, scroll: f32, row: usize) f32 {
    return lay.body.y + @as(f32, @floatFromInt(row)) * lay.row_h - scroll;
}

fn cellRect(lay: Layout, state: *const Table, row: usize, col: usize) Rect {
    return .{
        .x = colLeft(lay.body.x, state.columns, col),
        .y = rowTop(lay, state.scroll.offset, row),
        .w = state.columns[col].width,
        .h = lay.row_h,
    };
}

/// Below their full widths, columns give up what they have over their minimums.
fn fit(columns: []Column, width: f32) void {
    var full: f32 = 0;
    var least: f32 = 0;
    for (columns) |*col| {
        if (col.base == 0) col.base = col.width;
        full += col.base;
        least += col.min_width;
    }
    for (columns) |*col| col.width = if (width >= full)
        col.base * width / full
    else if (width <= least)
        col.min_width * width / least
    else
        col.min_width + (col.base - col.min_width) * (width - least) / (full - least);
}

fn colLeft(x0: f32, columns: []const Column, i: usize) f32 {
    var left = x0;
    for (columns[0..i]) |col| left += col.width;
    return left;
}

fn columnAt(x0: f32, columns: []const Column, x: f32) ?usize {
    var left = x0;
    for (columns, 0..) |col, i| {
        if (x >= left and x < left + col.width) return i;
        left += col.width;
    }
    return null;
}

fn rowAt(lay: Layout, scroll: f32, y: f32) usize {
    const f = @floor((y - lay.body.y + scroll) / lay.row_h);
    return @intFromFloat(@max(0, f));
}

fn clampScroll(state: *Table, lay: Layout) void {
    state.scroll.clamp(lay.body.h, lay.content_h);
}

/// Scrolls the least that brings `row` fully into view.
fn reveal(state: *Table, lay: Layout, row: usize) void {
    const top = @as(f32, @floatFromInt(row)) * lay.row_h;
    const bottom = top + lay.row_h;
    if (top < state.scroll.offset) state.scroll.offset = top;
    if (bottom > state.scroll.offset + lay.body.h) state.scroll.offset = bottom - lay.body.h;
    clampScroll(state, lay);
}

const Pick = enum { only, toggle, extend };

fn pick(state: *Table, row: usize, how: Pick) void {
    switch (how) {
        .only => {
            state.selected.unsetAll();
            state.selected.set(row);
            state.anchor = row;
        },
        .toggle => {
            state.selected.toggle(row);
            state.anchor = row;
        },
        .extend => {
            const lo = @min(state.anchor, row);
            const hi = @max(state.anchor, row);
            state.selected.unsetAll();
            state.selected.setRangeValue(.{ .start = lo, .end = hi + 1 }, true);
        },
    }
    state.cursor = row;
}

fn moveTo(state: *Table, lay: Layout, row: usize, extend: bool) void {
    pick(state, row, if (extend) .extend else .only);
    reveal(state, lay, row);
}

fn startEdit(ui: *Ui, gpa: std.mem.Allocator, state: *Table, src: Source, lay: Layout, row: usize, x: f32) !void {
    const col = columnAt(lay.body.x, state.columns, x) orelse return;
    if (!state.columns[col].editable) return;
    state.editing = .{ .row = row, .col = col };
    try state.editor.editor.set(gpa, src.cell(src.ctx, row, col).text);
    // All selected, so typing replaces the text.
    state.editor.editor.anchor = 0;
    ui.takeFocus(Ui.id(&state.editor));
}

const testing = std.testing;
const Recorder = canvas_zig.Recorder;

const names: [20][]const u8 = blk: {
    var n: [20][]const u8 = undefined;
    for (&n, 0..) |*s, i| s.* = std.fmt.comptimePrint("row {d}", .{i});
    break :blk n;
};

const Rows = struct {
    count: usize,
    calls: usize = 0,
    status_row: ?usize = null,

    fn source(self: *Rows) Source {
        return .{ .ctx = self, .rows = self.count, .cell = cell };
    }

    fn cell(ctx: *anyopaque, row: usize, col: usize) Cell {
        const self: *Rows = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (col == 1) return .{ .text = "v", .color = if (self.status_row == row) theme.status_failed else null };
        return .{ .text = if (row < names.len) names[row] else "many" };
    }
};

const test_rect: Rect = .{ .x = 0, .y = 0, .w = 300, .h = 120 };

fn frame(ui: *Ui, rec: *Recorder, gpa: std.mem.Allocator, state: *Table, src: Source) !?Edit {
    return frameIn(ui, rec, gpa, state, src, test_rect);
}

fn frameIn(ui: *Ui, rec: *Recorder, gpa: std.mem.Allocator, state: *Table, src: Source, r: Rect) !?Edit {
    rec.rects.clearRetainingCapacity();
    rec.texts.clearRetainingCapacity();
    ui.begin(rec.canvas());
    const edit = try table(ui, gpa, state, r, src);
    ui.end();
    return edit;
}

const Mods = struct { shift: bool = false, ctrl: bool = false, clicks: u8 = 1 };

fn click(ui: *Ui, rec: *Recorder, gpa: std.mem.Allocator, state: *Table, src: Source, p: [2]f32, mods: Mods) !void {
    ui.input.mouse = p;
    ui.input.pressed = true;
    ui.input.down = true;
    ui.input.shift = mods.shift;
    ui.input.ctrl = mods.ctrl;
    ui.input.clicks = mods.clicks;
    _ = try frame(ui, rec, gpa, state, src);
    ui.input.pressed = false;
    ui.input.down = false;
    ui.input.released = true;
    _ = try frame(ui, rec, gpa, state, src);
}

fn rowPoint(row: usize, x: f32) [2]f32 {
    return .{ x, 29 + 24 * @as(f32, @floatFromInt(row)) + 10 };
}

const name_x: f32 = 50;
const value_x: f32 = 150;

fn testColumns() [2]Column {
    return .{
        .{ .title = "Name", .width = 100 },
        .{ .title = "Value", .width = 100, .editable = true },
    };
}

test "only the rows on screen are asked for, however many there are" {
    const gpa = testing.allocator;
    var rec: Recorder = .{ .allocator = gpa };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var cols = testColumns();
    for ([_]usize{ 20, 10000 }) |n| {
        var state: Table = .{ .columns = &cols };
        defer state.deinit(gpa);
        var rows: Rows = .{ .count = n };
        _ = try frame(&ui, &rec, gpa, &state, rows.source());
        try testing.expectEqual(@as(usize, 8), rows.calls);
    }
}

test "a click selects one row; ctrl toggles; shift extends from the anchor" {
    const gpa = testing.allocator;
    var rec: Recorder = .{ .allocator = gpa };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var cols = testColumns();
    var state: Table = .{ .columns = &cols };
    defer state.deinit(gpa);
    var rows: Rows = .{ .count = 20 };

    try click(&ui, &rec, gpa, &state, rows.source(), rowPoint(0, name_x), .{});
    try testing.expect(state.isSelected(0));
    try click(&ui, &rec, gpa, &state, rows.source(), rowPoint(2, name_x), .{ .ctrl = true });
    try testing.expect(state.isSelected(0) and state.isSelected(2));
    try click(&ui, &rec, gpa, &state, rows.source(), rowPoint(3, name_x), .{ .shift = true });
    try testing.expect(!state.isSelected(0));
    try testing.expect(state.isSelected(2) and state.isSelected(3));
}

test "a double click edits an editable cell; enter returns the typed text" {
    const gpa = testing.allocator;
    var rec: Recorder = .{ .allocator = gpa };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var cols = testColumns();
    var state: Table = .{ .columns = &cols };
    defer state.deinit(gpa);
    var rows: Rows = .{ .count = 20 };

    try click(&ui, &rec, gpa, &state, rows.source(), rowPoint(1, value_x), .{ .clicks = 2 });
    try testing.expect(state.editing != null);
    try testing.expectEqualStrings("v", state.editor.editor.text.items);

    ui.input.addText("xyz");
    ui.input.addKey(.{ .key = .enter });
    const edit = (try frame(&ui, &rec, gpa, &state, rows.source())).?;
    try testing.expectEqual(@as(usize, 1), edit.row);
    try testing.expectEqual(@as(usize, 1), edit.col);
    try testing.expectEqualStrings("xyz", edit.text);
    try testing.expect(state.editing == null);
}

test "clicking elsewhere keeps the typed text; Escape does not" {
    const gpa = testing.allocator;
    var rec: Recorder = .{ .allocator = gpa };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var cols = testColumns();
    var state: Table = .{ .columns = &cols };
    defer state.deinit(gpa);
    var rows: Rows = .{ .count = 20 };

    try click(&ui, &rec, gpa, &state, rows.source(), rowPoint(1, value_x), .{ .clicks = 2 });
    ui.input.addText("xyz");
    try testing.expectEqual(null, try frame(&ui, &rec, gpa, &state, rows.source()));
    ui.input.mouse = .{ 800, 800 };
    ui.input.pressed = true;
    const edit = (try frame(&ui, &rec, gpa, &state, rows.source())).?;
    try testing.expectEqual(@as(usize, 1), edit.row);
    try testing.expectEqualStrings("xyz", edit.text);

    try click(&ui, &rec, gpa, &state, rows.source(), rowPoint(1, value_x), .{ .clicks = 2 });
    ui.input.addText("no");
    ui.input.addKey(.{ .key = .escape });
    try testing.expectEqual(null, try frame(&ui, &rec, gpa, &state, rows.source()));
    try testing.expect(state.editing == null);
}

test "a narrow filling table keeps its columns at their minimums, and grows back" {
    const start: [2]Column = .{
        .{ .title = "Name", .width = 300, .min_width = 100 },
        .{ .title = "Value", .width = 100, .min_width = 90 },
    };
    var cols = start;
    for ([_]f32{ 200, 100, 400 }, [_]f32{ 90, 47.37, 100 }) |width, value| {
        fit(&cols, width);
        try testing.expectApproxEqAbs(width, cols[0].width + cols[1].width, 0.01);
        try testing.expect(cols[1].width >= value - 0.01);
    }
    try testing.expectApproxEqAbs(start[0].width, cols[0].width, 0.01);
}
