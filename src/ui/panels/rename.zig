//! The Rename Files panel. The new names follow the typing.
const std = @import("std");
const theme = @import("../theme.zig");
const Rect = @import("../canvas.zig").Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const label = @import("../widgets/label.zig");
const checkbox = @import("../widgets/checkbox.zig");
const text_field = @import("../widgets/text_field.zig");
const table_zig = @import("../widgets/table.zig");
const Env = @import("env.zig").Env;
const shared = @import("shared.zig");
const request = @import("../../app/request.zig");
const rename = @import("../../domains/rename/root.zig");

const add_tag = 1;
const all_files = [_]request.Filter{.{ .name = "All Files", .pattern = "*" }};

const table_min_h = 160;
const ignore_text = "Ignore case";

const Action = enum { add, remove, clear, start, drop_zone };
const buttons = shared.Buttons(Action);

pub const Rename = struct {
    io: std.Io,
    queue: rename.queue.Queue = .{},
    find: text_field.TextField = .{ .placeholder = "Text to find" },
    replace: text_field.TextField = .{ .placeholder = "Leave empty to remove" },
    ignore_case: bool = false,
    columns: [4]table_zig.Column = .{
        .{ .title = "Current name", .width = 260, .min_width = 150 },
        .{ .title = "New name", .width = 260, .min_width = 150 },
        .{ .title = "Folder", .width = 240, .min_width = 120 },
        .{ .title = "Status", .width = 130, .min_width = 120 },
    },
    table: table_zig.Table = .{ .columns = &.{}, .fill = true },
    notice: shared.Notice = .{},
    request: ?request.Request = null,
    frame_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, env: Env) Rename {
        return .{ .io = env.io, .frame_arena = .init(gpa) };
    }

    pub fn deinit(self: *Rename, gpa: std.mem.Allocator) void {
        self.queue.deinit(gpa);
        self.notice.deinit(gpa);
        self.table.deinit(gpa);
        self.find.editor.deinit(gpa);
        self.replace.editor.deinit(gpa);
        self.frame_arena.deinit();
    }

    /// Renaming is over within a frame.
    pub fn busy(_: *const Rename) bool {
        return false;
    }

    pub fn poll(_: *Rename, _: std.mem.Allocator) !void {}

    pub fn receive(self: *Rename, gpa: std.mem.Allocator, _: u32, paths: []const []const u8) !void {
        if (paths.len == 0) return;
        var skipped: std.ArrayList([]const u8) = .empty;
        defer skipped.deinit(gpa);
        for (paths) |p| if (!try self.queue.add(gpa, self.io, p)) try skipped.append(gpa, p);
        try self.notice.skipped(gpa, skipped.items, "not a file, or already in the list");
        try self.preview(gpa);
    }

    fn preview(self: *Rename, gpa: std.mem.Allocator) !void {
        try rename.plan.preview(gpa, self.queue.items.items, .{
            .find = self.find.editor.text.items,
            .replace = self.replace.editor.text.items,
            .ignore_case = self.ignore_case,
        });
    }

    /// Returns where it ends, which can be below `r`.
    pub fn body(self: *Rename, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !f32 {
        _ = self.frame_arena.reset(.retain_capacity);
        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const n = self.queue.items.items.len;
        var y = r.y;

        shared.heading(ui, r, &y, "Rename Files", "Find and replace text in the names of many files at once.");

        var bx = r.x;
        if (buttons.push(ui, self, .add, &bx, y, "Add files\u{2026}", true)) self.pickFiles();
        if (buttons.push(ui, self, .remove, &bx, y, "Remove", self.table.selected.count() > 0)) try self.removeSelected(gpa);
        if (buttons.push(ui, self, .clear, &bx, y, "Clear list", n > 0)) {
            self.queue.clear(gpa);
            self.table.selected.unsetAll();
            self.notice.clear();
        }
        if (n > 0) shared.rightLabel(ui, .{ .x = r.x, .y = y, .w = r.w, .h = ctl_h }, self.print("{d} {s}", .{ n, shared.plural(n, "file", "files") }));
        y += ctl_h + 12;

        if (try self.fields(ui, gpa, .{ .x = r.x, .y = y, .w = r.w, .h = ctl_h })) {
            self.notice.clear();
            try self.preview(gpa);
        }
        y += ctl_h + 12;

        const table_r: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = @max(table_min_h, r.y + r.h - y) };
        if (n == 0) {
            if (shared.dropZone(ui, buttons.id(self, .drop_zone), table_r, "Drop files here, or click to add them")) self.pickFiles();
        } else {
            self.table.columns = &self.columns;
            _ = try table_zig.table(ui, gpa, &self.table, table_r, .{ .ctx = self, .rows = n, .cell = cell });
            if (table_zig.deletePressed(ui, &self.table)) try self.removeSelected(gpa);
        }
        return y + table_r.h;
    }

    /// True when the new names must follow a change.
    fn fields(self: *Rename, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !bool {
        const c = ui.canvas;
        const find = "Find";
        const replace = "Replace with";
        const find_w = c.measure(find, .label);
        const replace_w = c.measure(replace, .label);
        const cs = checkbox.size(c, ignore_text);
        const field_w = @max(0, (r.w - find_w - replace_w - cs[0] - 2 * 8 - 2 * 16) / 2);

        var x = r.x;
        label.label(ui, .{ .x = x, .y = r.y, .w = find_w, .h = r.h }, find, .label, theme.text_primary);
        x += find_w + 8;
        var changed = try text_field.field(ui, gpa, &self.find, .{ .x = x, .y = r.y, .w = field_w, .h = r.h });
        x += field_w + 16;
        label.label(ui, .{ .x = x, .y = r.y, .w = replace_w, .h = r.h }, replace, .label, theme.text_primary);
        x += replace_w + 8;
        changed = try text_field.field(ui, gpa, &self.replace, .{ .x = x, .y = r.y, .w = field_w, .h = r.h }) or changed;
        x += field_w + 16;
        return checkbox.checkbox(ui, Ui.id(&self.ignore_case), .{ .x = x, .y = r.y + (r.h - cs[1]) / 2, .w = cs[0], .h = cs[1] }, &self.ignore_case, ignore_text) or changed;
    }

    pub fn footer(self: *Rename, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !void {
        const items = self.queue.items.items;
        const n = rename.plan.countMoves(items);
        var left = r;
        const text = if (n == 0) "Rename" else self.print("Rename {d} {s}", .{ n, shared.plural(n, "file", "files") });
        if (buttons.pullOne(ui, self, .start, &left, text, .primary, n > 0)) try self.start(gpa);
        self.notice.frame(ui, left, self.notice.shown());
    }

    pub fn dialogs(self: *Rename, ui: *Ui, _: std.mem.Allocator) !void {
        self.notice.dialog(ui, self.notice.shown());
    }

    fn start(self: *Rename, gpa: std.mem.Allocator) !void {
        const s = try rename.execute.run(gpa, self.io, self.queue.items.items);
        try self.notice.say(gpa, if (s.failed > 0) .failed else .done, "Renamed {d} {s}.", .{ s.renamed, shared.plural(s.renamed, "file", "files") });
        if (s.failed > 0) try self.notice.text.print(gpa, " {d} could not be renamed: see Status.", .{s.failed});
    }

    fn pickFiles(self: *Rename) void {
        self.request = .{ .pick = .{ .tag = add_tag, .many = true, .filters = &all_files } };
    }

    fn removeSelected(self: *Rename, gpa: std.mem.Allocator) !void {
        self.queue.remove(gpa, self.table.selected);
        self.table.selected.unsetAll();
        try self.preview(gpa);
    }

    fn print(self: *Rename, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.frame_arena.allocator(), fmt, args) catch "";
    }

    fn cell(ctx: *anyopaque, row: usize, col: usize) table_zig.Cell {
        const self: *Rename = @ptrCast(@alignCast(ctx));
        const item = self.queue.items.items[row];
        return switch (col) {
            0 => .{ .text = item.name() },
            1 => .{ .text = item.new_name },
            2 => .{ .text = item.folder() },
            else => .{ .text = item.status.label(), .color = statusColor(item.status) },
        };
    }
};

fn statusColor(status: rename.plan.Status) theme.Color {
    return switch (status) {
        .renamed => theme.status_done,
        .failed, .missing_source, .target_exists, .duplicate_target => theme.status_failed,
        .unchanged => theme.text_muted,
        .pending => theme.status_info,
    };
}

const testing = std.testing;

const Harness = @import("testing.zig").Harness(Rename);

fn open(h: *Harness, files: []const []const u8) !void {
    h.init(try .init(files), .init(testing.allocator, .{ .io = testing.io }));
}

fn typeIn(h: *Harness, field: *text_field.TextField, s: []const u8) !void {
    h.ui.takeFocus(Ui.id(field));
    h.ui.input.addText(s);
    try h.run();
    try h.run();
}

test "typing previews the names, and the button renames on disk" {
    var h: Harness = undefined;
    try open(&h, &.{ "01 song.flac", "02 song.flac", "x.flac" });
    defer h.deinit();
    try h.give(request.dropped, &.{ "01 song.flac", "02 song.flac", "x.flac" });
    try typeIn(&h, &h.p.find, "SONG");
    try typeIn(&h, &h.p.replace, "track");
    try testing.expect(h.drawn("Rename"));
    try h.click(ignore_text);
    try testing.expect(h.drawn("01 track.flac"));
    try testing.expect(h.drawn("Will rename"));
    try testing.expect(h.drawn("No change"));

    try h.click("Rename 2 files");
    try h.f.expectNames(&.{ "01 track.flac", "02 track.flac", "x.flac" });
    try testing.expect(h.drawn("Renamed 2 files."));
    try testing.expect(h.drawn("Renamed"));
    try testing.expect(h.drawn("Rename"));
}

test "Delete removes the selected file from the list only" {
    var h: Harness = undefined;
    try open(&h, &.{ "a.flac", "b.flac" });
    defer h.deinit();
    try h.give(request.dropped, &.{ "a.flac", "b.flac" });
    try h.click("a.flac");
    h.ui.input.addKey(.{ .key = .delete });
    try h.run();
    try h.run();
    try testing.expect(h.drawn("1 file"));
    try testing.expect(!h.drawn("a.flac"));
    try h.f.expectNames(&.{ "a.flac", "b.flac" });
}
