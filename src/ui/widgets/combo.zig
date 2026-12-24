//! A drop-down box. Its list is an overlay that runs in `ui.end()`, so a pick is
//! reported on the next call.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const context = @import("../context.zig");
const common = @import("common.zig");
const Canvas = canvas_zig.Canvas;
const Rect = canvas_zig.Rect;
const Ui = context.Ui;

pub const Combo = struct {
    selected: usize = 0,
    open: bool = false,
    /// The highlighted row of the open list.
    hovered: usize = 0,
    list: Rect = undefined,
    /// Of the last call, read by the overlay.
    items: []const []const u8 = &.{},
    changed: bool = false,
};

const arrow_w = [_]f32{ 9, 5, 1 };
const arrow_row_h: f32 = 2;
const arrow_h: f32 = 6;
const arrow_inset = 12;
const arrow_room = 24;

/// True when the selection changed.
pub fn combo(ui: *Ui, state: *Combo, r: Rect, items: []const []const u8) bool {
    const id = Ui.id(state);
    const canvas = ui.canvas;
    const can_open = items.len > 0;
    var changed = state.changed;
    state.changed = false;
    state.items = items;
    if (state.selected >= items.len) state.selected = 0;
    if (!can_open) state.open = false;

    const m = ui.input.mouse;
    if (state.open and ui.input.pressed and !r.contains(m) and !state.list.contains(m)) state.open = false;
    if (state.open and !ui.focused(id)) state.open = false;

    if (can_open) {
        ui.tabStop(id, r);
        _ = ui.press(id, r, true);
        if (ui.click(id, r)) {
            if (state.open) {
                state.open = false;
            } else {
                openList(state);
            }
        }
    }

    if (ui.focused(id)) {
        while (ui.takeKey(.up)) if (state.open) {
            state.hovered -|= 1;
        } else if (state.selected > 0) {
            changed = choose(state, state.selected - 1) or changed;
        };
        while (ui.takeKey(.down)) if (state.open) {
            if (state.hovered + 1 < items.len) state.hovered += 1;
        } else if (state.selected + 1 < items.len) {
            changed = choose(state, state.selected + 1) or changed;
        };
        if (can_open and (ui.takeKey(.enter) or ui.takeKey(.space))) {
            if (state.open) {
                changed = choose(state, state.hovered) or changed;
            } else openList(state);
        }
        if (state.open and ui.takeKey(.escape)) state.open = false;
    }

    const border = if (ui.hover(r) or state.open) theme.accent_primary else theme.border;
    canvas.box(r, theme.bg_secondary, border, theme.metrics.border);
    if (can_open) {
        canvas.clip(r);
        canvas.text(r.x + theme.metrics.field_pad_x, common.textY(canvas, r, .body), items[state.selected], .body, theme.text_primary);
        canvas.clip(null);
    }
    drawArrow(canvas, r);
    ui.focusRing(id, r);

    if (state.open) {
        state.list = listRect(canvas, r, items.len);
        ui.setOverlay(.{ .id = id, .rect = state.list, .ctx = state, .run = runList });
    }
    return changed;
}

pub fn size(canvas: Canvas, items: []const []const u8) [2]f32 {
    var widest: f32 = 0;
    for (items) |item| widest = @max(widest, canvas.measure(item, .body));
    return .{ widest + 2 * theme.metrics.field_pad_x + arrow_room, common.controlHeight(canvas) };
}

/// Picks on a press in the list, so the click that opened it picks none.
fn runList(ctx: *anyopaque, ui: *Ui) void {
    const state: *Combo = @ptrCast(@alignCast(ctx));
    const canvas = ui.canvas;
    // Inside the Combo's own memory, so no other widget has this id.
    const list_id = Ui.id(state) + 1;
    // The list closes when the box loses the focus.
    if (ui.press(list_id, state.list, false)) ui.takeFocus(Ui.id(state));
    canvas.box(state.list, theme.bg_secondary, theme.border, theme.metrics.border);
    for (state.items, 0..) |item, i| {
        const row = rowRect(canvas, state.list, i);
        const hovered = ui.hover(row);
        if (hovered) state.hovered = i;
        if (hovered and ui.input.released and ui.active == list_id and choose(state, i)) state.changed = true;

        const selected = i == state.selected;
        if (i == state.hovered) {
            canvas.fillRect(row, theme.bg_elevated);
        } else if (selected) {
            canvas.fillRect(row, theme.accent_primary);
        }
        const color = if (selected) theme.white else theme.text_primary;
        canvas.text(row.x + theme.metrics.field_pad_x, common.textY(canvas, row, .body), item, .body, color);
    }
}

fn openList(state: *Combo) void {
    state.open = true;
    state.hovered = state.selected;
}

fn choose(state: *Combo, i: usize) bool {
    state.open = false;
    if (state.selected == i) return false;
    state.selected = i;
    return true;
}

/// Above the box when the list would run past the bottom.
fn listRect(canvas: Canvas, r: Rect, n: usize) Rect {
    const h = @as(f32, @floatFromInt(n)) * common.controlHeight(canvas);
    const below = r.y + r.h;
    const y = if (below + h > canvas.size()[1]) r.y - h else below;
    return .{ .x = r.x, .y = y, .w = r.w, .h = h };
}

fn rowRect(canvas: Canvas, list: Rect, i: usize) Rect {
    const h = common.controlHeight(canvas);
    return .{ .x = list.x, .y = list.y + @as(f32, @floatFromInt(i)) * h, .w = list.w, .h = h };
}

fn drawArrow(canvas: Canvas, r: Rect) void {
    const cx = r.x + r.w - arrow_inset - arrow_w[0] / 2;
    const top = r.y + (r.h - arrow_h) / 2;
    for (arrow_w, 0..) |w, i| {
        const y = top + arrow_row_h * @as(f32, @floatFromInt(i));
        canvas.fillRect(.{ .x = cx - w / 2, .y = y, .w = w, .h = arrow_row_h }, theme.text_secondary);
    }
}

const testing = std.testing;
const Recorder = canvas_zig.Recorder;

const box: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 36 };
const three = [_][]const u8{ "one", "two", "three" };

fn frame(ui: *Ui, rec: *Recorder, state: *Combo, r: Rect, list: []const []const u8) bool {
    ui.begin(rec.canvas());
    const changed = combo(ui, state, r, list);
    ui.end();
    return changed;
}

fn click(ui: *Ui, rec: *Recorder, state: *Combo, r: Rect, list: []const []const u8, p: [2]f32) void {
    ui.input.mouse = p;
    ui.input.pressed = true;
    ui.input.down = true;
    _ = frame(ui, rec, state, r, list);
    ui.input.pressed = false;
    ui.input.down = false;
    ui.input.released = true;
    _ = frame(ui, rec, state, r, list);
}

test "a click on row 2 selects it, reported by the next call, and closes" {
    var rec: Recorder = .{ .allocator = testing.allocator };
    defer rec.deinit();
    var ui: Ui = .{ .canvas = rec.canvas() };
    var state: Combo = .{};
    click(&ui, &rec, &state, box, &three, .{ 50, 28 });
    click(&ui, &rec, &state, box, &three, .{ 50, 136 });
    try testing.expect(!state.open);
    try testing.expectEqual(@as(usize, 2), state.selected);
    try testing.expect(frame(&ui, &rec, &state, box, &three));
    try testing.expect(!frame(&ui, &rec, &state, box, &three));
}
