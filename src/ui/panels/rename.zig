//! The Batch Rename panel.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const Rect = canvas_zig.Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const label = @import("../widgets/label.zig");
const button = @import("../widgets/button.zig");
const text_field = @import("../widgets/text_field.zig");
const table_zig = @import("../widgets/table.zig");
const message = @import("../widgets/message.zig");
const shared = @import("shared.zig");
const request = @import("../../app/request.zig");
const rename = @import("../../domains/rename/root.zig");
const fs = @import("../../fs/root.zig");
const strings = @import("../../text/strings.zig");

const browse_tag = 1;
const all_files = [_]request.Filter{.{ .name = "All Files", .pattern = "*" }};

const placeholder = "No files loaded. Add files to start renaming.";
const table_min_h = 220;
const start_w = 180;
const bottom_gap = 20;

const Action = enum { apply, browse, remove, clear, start };
const buttons = shared.Buttons(Action);

const Modal = enum { confirm_clear, confirm_start };

pub const Rename = struct {
    io: std.Io,
    queue: rename.queue.Queue = .{},
    find: text_field.TextField = .{ .placeholder = "Text to find" },
    replace: text_field.TextField = .{ .placeholder = "Leave empty to remove" },
    columns: [4]table_zig.Column = .{
        .{ .title = "Current Name", .width = 260, .min_width = 180 },
        .{ .title = "New Name", .width = 260, .min_width = 180 },
        .{ .title = "Folder", .width = 340, .min_width = 220 },
        .{ .title = "Status", .width = 120, .min_width = 100 },
    },
    table: table_zig.Table = .{ .columns = &.{}, .fill = true },
    alerts: shared.Alerts = .{},
    modal: ?Modal = null,
    request: ?request.Request = null,
    count_buf: [32]u8 = undefined,

    pub fn deinit(self: *Rename, gpa: std.mem.Allocator) void {
        self.queue.deinit(gpa);
        self.alerts.deinit(gpa);
        self.table.deinit(gpa);
        self.find.editor.deinit(gpa);
        self.replace.editor.deinit(gpa);
    }

    /// A drop keeps only regular files; a pick adds all.
    pub fn receive(self: *Rename, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        if (tag == browse_tag) return self.add(gpa, paths);
        if (tag != request.dropped) return;
        var files: std.ArrayList([]const u8) = .empty;
        defer files.deinit(gpa);
        for (paths) |p| if (fs.isFile(self.io, p)) try files.append(gpa, p);
        if (files.items.len == 0) return self.alerts.say(gpa, "No files", "No valid files were detected.", .{});
        try self.add(gpa, files.items);
    }

    fn add(self: *Rename, gpa: std.mem.Allocator, paths: []const []const u8) !void {
        const skipped = try self.queue.add(gpa, self.io, paths);
        if (skipped > 0) try self.alerts.say(gpa, "Skipped files", "{d} file(s) skipped (invalid or duplicate).", .{skipped});
    }

    /// Returns the page's height, which can be more than `area` has.
    pub fn frame(self: *Rename, ui: *Ui, gpa: std.mem.Allocator, area: Rect) !f32 {
        const c = ui.canvas;
        const has_files = self.queue.items.items.len > 0;
        const ctl_h = common.controlHeight(c);
        const x = area.x + theme.metrics.page_pad_x;
        const w = @max(0, area.w - 2 * theme.metrics.page_pad_x);
        var y = area.y + theme.metrics.page_pad_y;

        shared.heading(ui, x, &y, w, "Batch Rename", "Rename multiple files in place using find and replace.");

        const head = "Rename Queue";
        const head_h = c.lineHeight(.section);
        label.label(ui, .{ .x = x, .y = y, .w = w, .h = head_h }, head, .section, theme.text_primary);
        const n = self.queue.items.items.len;
        const count = std.fmt.bufPrint(&self.count_buf, "{d} {s}", .{ n, if (n == 1) "file" else "files" }) catch unreachable;
        const count_x = x + c.measure(head, .section) + 12;
        const count_r: Rect = .{ .x = count_x, .y = y, .w = @max(0, x + w - count_x), .h = head_h };
        c.text(count_x, common.textY(c, count_r, .body), count, .body, theme.text_count);
        y += head_h + 12;

        const bar: Rect = .{ .x = x, .y = y, .w = w, .h = ctl_h + 16 };
        c.fillRect(bar, theme.border);
        c.fillRect(.{ .x = bar.x + 1, .y = bar.y + 1, .w = @max(0, bar.w - 2), .h = bar.h - 1 }, theme.bg_tertiary);
        if (try self.toolbar(ui, gpa, bar, has_files)) try self.apply(gpa);
        y += bar.h + 12;

        const below = 12 + ctl_h + 28 + ctl_h + bottom_gap + theme.metrics.page_pad_y;
        const table_r: Rect = .{ .x = x, .y = y, .w = w, .h = @max(table_min_h, area.y + area.h - below - y) };
        self.table.columns = &self.columns;
        _ = try table_zig.table(ui, gpa, &self.table, table_r, .{ .ctx = self, .rows = n, .cell = cell });
        if (!has_files) shared.placeholder(ui, table_r, placeholder);
        y += table_r.h + 12;

        var bx = x;
        if (buttons.push(ui, self, .browse, &bx, y, "Browse...", .primary, true)) {
            self.request = .{ .pick = .{ .tag = browse_tag, .many = true, .filters = &all_files } };
        }
        bx += 12 - 8;
        if (buttons.push(ui, self, .remove, &bx, y, "Remove Selected", .secondary, has_files)) self.removeSelected(gpa);
        y += ctl_h + 28;

        const clear_w = button.size(c, "Clear All")[0];
        const run_w = @max(start_w, button.size(c, "Start Rename")[0]);
        const ax = x + (w - (clear_w + 16 + run_w)) / 2;
        if (buttons.act(ui, self, .clear, .{ .x = ax, .y = y, .w = clear_w, .h = ctl_h }, "Clear All", .secondary, has_files)) {
            self.modal = .confirm_clear;
        }
        if (buttons.act(ui, self, .start, .{ .x = ax + clear_w + 16, .y = y, .w = run_w, .h = ctl_h }, "Start Rename", .primary, has_files)) {
            self.modal = .confirm_start;
        }

        if (self.modal) |m| try self.showModal(ui, gpa, m);
        self.alerts.show(ui, gpa);
        return y + ctl_h + theme.metrics.page_pad_y - area.y;
    }

    fn toolbar(self: *Rename, ui: *Ui, gpa: std.mem.Allocator, bar: Rect, enabled: bool) !bool {
        const c = ui.canvas;
        const h = common.controlHeight(c);
        const y = bar.y + 8;
        const find_w = c.measure("Find:", .label);
        const replace_w = c.measure("Replace:", .label);
        const apply_w = button.size(c, "Apply")[0];
        const field_w = @max(0, (bar.w - 24 - find_w - replace_w - apply_w - 4 * 8) / 2);

        var fx = bar.x + 12;
        label.label(ui, .{ .x = fx, .y = y, .w = find_w, .h = h }, "Find:", .label, theme.text_primary);
        fx += find_w + 8;
        _ = try text_field.field(ui, gpa, &self.find, .{ .x = fx, .y = y, .w = field_w, .h = h });
        fx += field_w + 8;
        label.label(ui, .{ .x = fx, .y = y, .w = replace_w, .h = h }, "Replace:", .label, theme.text_primary);
        fx += replace_w + 8;
        _ = try text_field.field(ui, gpa, &self.replace, .{ .x = fx, .y = y, .w = field_w, .h = h });
        fx += field_w + 8;
        return buttons.push(ui, self, .apply, &fx, y, "Apply", .primary, enabled);
    }

    fn apply(self: *Rename, gpa: std.mem.Allocator) !void {
        const find = self.find.editor.text.items;
        if (strings.isBlank(find)) return self.alerts.say(gpa, "Find text required", "Enter text to find.", .{});
        const n = try self.queue.findReplace(gpa, find, self.replace.editor.text.items);
        try self.alerts.say(gpa, "Batch Rename", "Updated {d} file name(s).", .{n});
    }

    fn removeSelected(self: *Rename, gpa: std.mem.Allocator) void {
        self.queue.remove(gpa, self.table.selected);
        self.table.selected.unsetAll();
    }

    fn showModal(self: *Rename, ui: *Ui, gpa: std.mem.Allocator, m: Modal) !void {
        const id = Ui.id(&self.modal);
        switch (m) {
            .confirm_clear => {
                const yes = message.confirm(ui, id, "Clear All", "Clear all loaded files?") orelse return;
                self.modal = null;
                if (!yes) return;
                self.queue.clear(gpa);
                self.table.selected.unsetAll();
            },
            .confirm_start => {
                const yes = message.confirm(ui, id, "Start Rename", "Rename files on disk now?") orelse return;
                self.modal = null;
                if (!yes) return;
                const s = try rename.execute.run(gpa, self.io, self.queue.items.items);
                try self.alerts.say(gpa, "Batch Rename", "Rename finished\n\nRenamed: {d}\nSkipped: {d}\nFailed: {d}", .{ s.renamed, s.skipped, s.failed });
            },
        }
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

pub fn statusColor(status: rename.plan.Status) theme.Color {
    return switch (status) {
        .renamed => theme.status_done,
        .failed, .missing_source, .target_exists, .duplicate_target => theme.status_failed,
        .unchanged, .skipped => theme.status_warning,
        .pending => theme.status_pending,
    };
}

const testing = std.testing;

const Harness = @import("testing.zig").Harness(Rename);

fn open(h: *Harness, files: []const []const u8) !void {
    h.init(try .init(files), .{ .io = testing.io });
}

test "Start Rename asks, renames on disk, and shows the summary" {
    var h: Harness = undefined;
    try open(&h, &.{ "01 song.flac", "02 song.flac", "x.flac" });
    defer h.deinit();
    try h.give(request.dropped, &.{ "01 song.flac", "02 song.flac", "x.flac" });
    try h.p.find.editor.set(testing.allocator, "song");
    try h.p.replace.editor.set(testing.allocator, "track");
    try h.click("Apply");
    try h.click("OK");

    try h.click("Start Rename");
    try testing.expect(h.drawn("Rename files on disk now?"));
    try h.click("Yes");
    try h.f.expectNames(&.{ "01 track.flac", "02 track.flac", "x.flac" });
    try testing.expect(h.drawn("Renamed: 2"));
    try testing.expect(h.drawn("Skipped: 1"));
    try testing.expect(h.drawn("Failed: 0"));

    var renamed: usize = 0;
    for (h.rec.texts.items) |t| {
        if (std.mem.eql(u8, t.text, "Renamed") and std.meta.eql(t.color, theme.status_done)) renamed += 1;
    }
    try testing.expectEqual(@as(usize, 2), renamed);
}

test "answering No changes nothing" {
    var h: Harness = undefined;
    try open(&h, &.{ "a.flac", "b.flac" });
    defer h.deinit();
    try h.give(request.dropped, &.{ "a.flac", "b.flac" });

    try h.click("Clear All");
    try testing.expect(h.drawn("Clear all loaded files?"));
    try h.click("No");
    try testing.expectEqual(@as(usize, 2), h.p.queue.items.items.len);

    try h.click("Clear All");
    try h.click("Yes");
    try testing.expectEqual(@as(usize, 0), h.p.queue.items.items.len);
    try testing.expect(h.drawn("0 files"));
}
