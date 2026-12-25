//! The Convert Audio panel. The analysis and the batch run as jobs.
const std = @import("std");
const Rect = @import("../canvas.zig").Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const table_zig = @import("../widgets/table.zig");
const message = @import("../widgets/message.zig");
const find_replace = @import("../widgets/find_replace.zig");
const Env = @import("env.zig").Env;
const shared = @import("shared.zig");
const FormatSettings = @import("format_settings.zig").FormatSettings;
const request = @import("../../app/request.zig");
const convert = @import("../../domains/convert/root.zig");
const service = convert.service;
const config = convert.config;
const batch = @import("../../jobs/batch.zig");
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const analysis = @import("analysis.zig");
const conversion = @import("conversion.zig");
const probe = @import("../../media/probe.zig");
const fs = @import("../../fs/root.zig");
const names = @import("../../text/names.zig");

const add_tag = 1;
const output_tag = 2;

const audio_filters = [_]request.Filter{
    .{ .name = "Audio Files", .pattern = "mp3;wav;flac;ape;ogg;aac;m4a;wv;dsf;dff;aob;mlp;aiff" },
    .{ .name = "All Files", .pattern = "*" },
};

const table_min_h = 160;
const name_col = 2;
const nouns = [2][]const u8{ "file", "files" };

const Action = enum { add, remove, rename, clear, start, cancel, output, drop_zone };
const buttons = shared.Buttons(Action);

const Modal = enum { confirm_clear, rename };

pub const Convert = struct {
    env: Env,
    session: convert.session.Session,
    output: fs.OutputDir = .{},
    analysis: Jobs(analysis.Analyzed),
    /// Its own group, so Cancel never loses files still being analyzed.
    conversion: Jobs(conversion.Msg),
    notice: shared.Notice = .{},
    location: shared.PickLocation = .{},
    settings: FormatSettings,
    trash_originals: bool = false,
    columns: [4]table_zig.Column = .{
        .{ .title = "File", .width = 190, .min_width = 120 },
        .{ .title = "Source", .width = 220, .min_width = 120 },
        .{ .title = "New name", .width = 190, .min_width = 130, .editable = true },
        .{ .title = "Status", .width = 100, .min_width = 90 },
    },
    table: table_zig.Table = .{ .columns = &.{}, .fill = true },
    modal: ?Modal = null,
    find_replace: find_replace.FindReplace = .{},
    converting: bool = false,
    frame_arena: std.heap.ArenaAllocator,
    request: ?request.Request = null,

    pub fn init(gpa: std.mem.Allocator, env: Env) Convert {
        const session: convert.session.Session = .init(gpa);
        return .{
            .env = env,
            .session = session,
            .settings = .init(session.config, true),
            .analysis = .init(gpa, env.io, env.wake),
            .conversion = .init(gpa, env.io, env.wake),
            .frame_arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Convert, gpa: std.mem.Allocator) void {
        self.analysis.deinit();
        self.conversion.deinit();
        self.notice.deinit(gpa);
        self.output.deinit(gpa);
        self.location.free(gpa);
        self.session.deinit();
        self.table.deinit(gpa);
        self.find_replace.deinit(gpa);
        self.frame_arena.deinit();
    }

    pub fn busy(self: *const Convert) bool {
        return self.converting;
    }

    pub fn receive(self: *Convert, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        if (tag != request.dropped) self.location.free(gpa);
        switch (tag) {
            request.dropped, add_tag => try analysis.add(self, gpa, paths, "not audio, or already in the list"),
            output_tag => if (paths.len > 0 and !self.converting) {
                try self.output.pick(gpa, paths[0]);
                batch.restart(self.session.rows.items);
            },
            else => {},
        }
    }

    pub fn poll(self: *Convert, gpa: std.mem.Allocator) !void {
        try analysis.poll(self, gpa);
        try conversion.poll(self, gpa);
    }

    fn cancel(self: *Convert, gpa: std.mem.Allocator) !void {
        self.conversion.cancel();
        try self.poll(gpa);
        // It may have ended just before.
        if (!self.converting) return;
        batch.cancel(self.session.rows.items);
        try self.finished(gpa, null);
    }

    pub fn finished(self: *Convert, gpa: std.mem.Allocator, failure: ?[]const u8) !void {
        self.converting = false;
        if (failure) |why| return self.notice.say(gpa, .failed, "{s}", .{why});
        try self.notice.ended(gpa, "Converted", nouns, batch.count(self.session.rows.items, .in_batch));
        try conversion.trashOriginals(self, gpa);
    }

    /// Returns where it ends, which can be below `r`.
    pub fn body(self: *Convert, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !f32 {
        _ = self.frame_arena.reset(.retain_capacity);
        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const rows = self.session.rows.items.len;
        const idle = !self.converting;
        var y = r.y;

        shared.heading(ui, r, &y, "Convert Audio", "Convert audio files to another format.");

        var bx = r.x;
        if (buttons.push(ui, self, .add, &bx, y, "Add files\u{2026}", true)) self.pickFiles();
        if (buttons.push(ui, self, .remove, &bx, y, "Remove", idle and self.table.selected.count() > 0)) self.removeSelected();
        if (buttons.push(ui, self, .clear, &bx, y, "Clear list", idle and rows > 0)) self.modal = .confirm_clear;
        if (buttons.push(ui, self, .rename, &bx, y, "Find and replace\u{2026}", idle and rows > 0)) self.openRename(gpa);
        if (rows > 0) shared.rightLabel(ui, .{ .x = r.x, .y = y, .w = r.w, .h = ctl_h }, self.print("{d} {s}", .{ rows, shared.plural(rows, "file", "files") }));
        y += ctl_h + 12;

        const below = 16 + self.settings.height(c) + 16 + shared.Output.height(c, true);
        const table_r: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = @max(table_min_h, r.y + r.h - below - y) };
        if (rows == 0) {
            if (shared.dropZone(ui, buttons.id(self, .drop_zone), table_r, "Drop audio files here, or click to add them")) self.pickFiles();
        } else {
            self.table.columns = &self.columns;
            self.columns[name_col].editable = idle;
            if (try table_zig.table(ui, gpa, &self.table, table_r, .{ .ctx = self, .rows = rows, .cell = cell })) |edit| {
                if (idle) try self.session.setOutputName(edit.row, edit.text);
            }
            if (idle and table_zig.deletePressed(ui, &self.table)) self.removeSelected();
        }
        y += table_r.h + 16;

        if (self.settings.frame(ui, r.x, &y, r.w, idle)) |cfg| try self.session.setConfig(cfg);
        y += 16;
        if (shared.Output.frame(ui, buttons.id(self, .output), r.x, &y, r.w, &self.output, &self.trash_originals, idle)) |action| switch (action) {
            .change => self.request = .{ .pick = .{ .tag = output_tag, .folder = true, .location = self.location.set(gpa, self.env.io, self.output.path) } },
            .open => self.request = .{ .open_folder = self.output.path },
        };
        return y;
    }

    pub fn footer(self: *Convert, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !void {
        const n = batch.count(self.session.rows.items, .all);
        var left = r;
        const text = shared.startText(try self.frame_arena.allocator().alloc(u8, 96), "Convert", nouns, n, self.trash_originals);
        if (buttons.pullOne(ui, self, .start, &left, text, .primary, !self.converting and n.left() > 0)) self.converting = try conversion.start(self, gpa, service);
        if (self.converting and buttons.pullOne(ui, self, .cancel, &left, "Cancel", .secondary, true)) try self.cancel(gpa);
        self.notice.frame(ui, left, self.shown());
    }

    fn shown(self: *Convert) shared.Notice.Shown {
        if (self.converting) {
            const n = batch.count(self.session.rows.items, .in_batch);
            return .{ .text = self.print("Converting\u{2026} {d} of {d} done", .{ n.completed + n.failed, n.total }) };
        }
        return shared.failureOr(&self.notice, &self.table, self.session.rows.items);
    }

    pub fn dialogs(self: *Convert, ui: *Ui, gpa: std.mem.Allocator) !void {
        if (self.modal) |m| switch (m) {
            .confirm_clear => if (message.confirm(ui, Ui.id(&self.modal), "Clear the list?", "The files stay on disk.", "Clear list")) |yes| {
                self.modal = null;
                if (yes) analysis.clear(self, gpa);
            },
            .rename => if (try find_replace.findReplace(ui, gpa, &self.find_replace)) |result| {
                self.modal = null;
                if (result) |edit| {
                    const n = try self.session.batchRename(edit);
                    try self.notice.say(gpa, .info, "Changed {d} {s}.", .{ n, shared.plural(n, "name", "names") });
                }
            },
        };
        self.notice.dialog(ui, self.shown());
    }

    fn pickFiles(self: *Convert) void {
        self.request = .{ .pick = .{ .tag = add_tag, .many = true, .filters = &audio_filters } };
    }

    fn openRename(self: *Convert, gpa: std.mem.Allocator) void {
        self.find_replace.reset(gpa);
        self.modal = .rename;
    }

    fn removeSelected(self: *Convert) void {
        shared.removeSelected(&self.table, &self.session.rows);
    }

    fn print(self: *Convert, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.frame_arena.allocator(), fmt, args) catch "";
    }

    fn cell(ctx: *anyopaque, row: usize, col: usize) table_zig.Cell {
        const self: *Convert = @ptrCast(@alignCast(ctx));
        const r = self.session.rows.items[row];
        return switch (col) {
            0 => .{ .text = names.fileName(r.source) },
            1 => .{ .text = r.info_text },
            name_col => .{ .text = r.output_name },
            else => shared.statusCell(r.state, self.frame_arena.allocator().alloc(u8, 8) catch &.{}),
        };
    }
};

const testing = std.testing;

test "with the box ticked only completed originals go to the trash" {
    var h: @import("testing.zig").Harness(Convert) = undefined;
    h.init(try .init(&.{ "a.flac", "b.flac" }), undefined);
    h.p = .init(testing.allocator, .{ .io = testing.io, .trash = @import("testing.zig").trash, .ffmpeg = .{ .ffmpeg = "ffmpeg", .ffprobe = "no-ffprobe" } });
    defer h.deinit();
    h.p.trash_originals = true;
    try h.give(request.dropped, &.{ "a.flac", "b.flac" });
    batch.start(h.p.session.rows.items);
    h.p.converting = true;
    h.p.conversion.post(.{ .status = .{ .index = 0, .status = .completed, .why = &.{} } });
    h.p.conversion.post(.{ .status = .{ .index = 1, .status = .failed, .why = try testing.allocator.dupe(u8, "bad data") } });
    h.p.conversion.post(.{ .finished = null });
    try h.p.poll(testing.allocator);
    try h.run();
    try testing.expect(!fs.isFile(testing.io, h.f.path("a.flac")));
    try testing.expect(fs.isFile(testing.io, h.f.path("b.flac")));
    try testing.expect(h.drawn("Retry 1 file, trash originals"));
}
