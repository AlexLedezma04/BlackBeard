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

/// The strings live in `arena`.
const Analyzed = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    result: probe.Result,

    pub fn deinit(self: Analyzed, _: std.mem.Allocator) void {
        var arena = self.arena;
        arena.deinit();
    }
};

const Msg = union(enum) {
    progress: struct { index: usize, percent: u8 },
    /// `why` is owned.
    status: struct { index: usize, status: batch.Status, why: []u8 },
    /// Why it could not start. Owned.
    finished: ?[]u8,

    pub fn deinit(self: Msg, gpa: std.mem.Allocator) void {
        switch (self) {
            .progress => {},
            .status => |s| gpa.free(s.why),
            .finished => |failure| if (failure) |f| gpa.free(f),
        }
    }
};

pub const Convert = struct {
    env: Env,
    session: convert.session.Session,
    output: fs.OutputDir = .{},
    analysis: Jobs(Analyzed),
    /// Its own group, so Cancel never loses files still being analyzed.
    conversion: Jobs(Msg),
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
            request.dropped, add_tag => try self.add(gpa, paths),
            output_tag => if (paths.len > 0 and !self.converting) {
                try self.output.pick(gpa, paths[0]);
                batch.restart(self.session.rows.items);
            },
            else => {},
        }
    }

    fn add(self: *Convert, gpa: std.mem.Allocator, paths: []const []const u8) !void {
        if (paths.len == 0) return;
        const tools = self.env.ffmpeg orelse return self.notice.say(gpa, .failed, "{s}", .{self.env.ffmpeg_missing});
        var added: std.ArrayList([]const u8) = .empty;
        defer added.deinit(gpa);
        var skipped: std.ArrayList([]const u8) = .empty;
        defer skipped.deinit(gpa);
        const was_empty = self.session.rows.items.len == 0;
        for (paths) |p| try (if (try self.session.add(self.env.io, p)) &added else &skipped).append(gpa, p);
        try self.notice.skipped(gpa, skipped.items, "not audio, or already in the list");
        if (added.items.len == 0) return;
        if (was_empty) try self.output.follow(gpa, added.items[0]);
        try self.analyze(gpa, tools.ffprobe, added.items);
    }

    fn analyze(self: *Convert, gpa: std.mem.Allocator, ffprobe: []const u8, paths: []const []const u8) !void {
        const owned = try dupeAll(gpa, paths);
        self.analysis.start(analyzeJob, .{ self, gpa, ffprobe, owned }) catch |err| {
            freePaths(gpa, owned);
            return err;
        };
    }

    pub fn poll(self: *Convert, gpa: std.mem.Allocator) !void {
        while (self.analysis.take()) |msg| {
            defer msg.deinit(gpa);
            try self.session.analyzed(msg.path, msg.result);
        }
        while (self.conversion.take()) |msg| {
            defer msg.deinit(gpa);
            const rows = self.session.rows.items;
            switch (msg) {
                .progress => |p| rows[p.index].state.percent = p.percent,
                .status => |s| try self.session.setStatus(&rows[s.index], s.status, s.why),
                .finished => |failure| try self.finished(gpa, failure),
            }
        }
    }

    fn start(self: *Convert, gpa: std.mem.Allocator) !void {
        const tools = self.env.ffmpeg orelse return self.notice.say(gpa, .failed, "{s}", .{self.env.ffmpeg_missing});
        const items = try self.session.items(gpa);
        errdefer gpa.free(items);
        const out_dir = try gpa.dupe(u8, self.output.path);
        errdefer gpa.free(out_dir);
        try self.conversion.start(convertJob, .{ self, gpa, tools, out_dir, items, self.session.config });
        batch.start(self.session.rows.items);
        self.notice.clear();
        self.converting = true;
    }

    fn cancel(self: *Convert, gpa: std.mem.Allocator) !void {
        self.conversion.cancel();
        try self.poll(gpa);
        // It may have ended just before.
        if (!self.converting) return;
        batch.cancel(self.session.rows.items);
        try self.finished(gpa, null);
    }

    fn finished(self: *Convert, gpa: std.mem.Allocator, failure: ?[]const u8) !void {
        self.converting = false;
        if (failure) |why| return self.notice.say(gpa, .failed, "{s}", .{why});
        try self.notice.ended(gpa, "Converted", nouns, batch.count(self.session.rows.items, .in_batch));
        if (!self.trash_originals) return;
        const sources = try self.session.converted(gpa);
        defer gpa.free(sources);
        try shared.moveToTrash(gpa, self.env.io, self.env.trash, sources, &self.notice);
    }

    fn clear(self: *Convert, gpa: std.mem.Allocator) void {
        self.analysis.cancel();
        while (self.analysis.take()) |msg| msg.deinit(gpa);
        self.session.clear();
        self.table.selected.unsetAll();
        self.notice.clear();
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
        if (buttons.pullOne(ui, self, .start, &left, text, .primary, !self.converting and n.left() > 0)) try self.start(gpa);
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
                if (yes) self.clear(gpa);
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
        var i = self.session.rows.items.len;
        while (i > 0) {
            i -= 1;
            if (self.table.isSelected(i)) _ = self.session.rows.orderedRemove(i);
        }
        self.table.selected.unsetAll();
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

fn analyzeJob(self: *Convert, gpa: std.mem.Allocator, ffprobe: []const u8, paths: []const []const u8) error{Canceled}!void {
    defer freePaths(gpa, paths);
    var ctx: AnalyzeCtx = .{ .panel = self, .paths = paths };
    try service.analyzeAll(gpa, self.analysis.io, ffprobe, paths, .{ .ctx = &ctx, .send = analyzedSend });
}

const AnalyzeCtx = struct { panel: *Convert, paths: []const []const u8 };

/// Copied: the strings are valid only during the call.
fn analyzedSend(ctx: *anyopaque, index: usize, result: probe.Result) void {
    const c: *AnalyzeCtx = @ptrCast(@alignCast(ctx));
    const msg = copyAnalyzed(c.panel.analysis.mailbox.allocator, c.paths[index], result) catch return;
    c.panel.analysis.post(msg);
}

fn copyAnalyzed(gpa: std.mem.Allocator, path: []const u8, result: probe.Result) error{OutOfMemory}!Analyzed {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const p = try a.dupe(u8, path);
    const copy: probe.Result = switch (result) {
        .failed => |why| .{ .failed = try a.dupe(u8, why) },
        .info => |info| blk: {
            var i = info;
            if (info.codec) |c| i.codec = try a.dupe(u8, c);
            if (info.audio_codec) |c| i.audio_codec = try a.dupe(u8, c);
            break :blk .{ .info = i };
        },
    };
    return .{ .arena = arena, .path = p, .result = copy };
}

/// Owns `items` and `out_dir`.
fn convertJob(self: *Convert, gpa: std.mem.Allocator, tools: service.Tools, out_dir: []u8, items: []service.Item, cfg: config.Config) error{Canceled}!void {
    defer {
        gpa.free(items);
        gpa.free(out_dir);
    }
    const sink: batch.Sink = .{ .ctx = self, .send = convertSend };
    const failure: ?[]u8 = service.convert(gpa, self.conversion.io, tools, out_dir, cfg, items, sink) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // Out of memory, an empty text still ends the batch with a failure.
        error.OutOfMemory => gpa.dupe(u8, @errorName(err)) catch &[_]u8{},
    };
    self.conversion.post(.{ .finished = failure });
}

fn convertSend(ctx: *anyopaque, event: batch.Event) void {
    const self: *Convert = @ptrCast(@alignCast(ctx));
    const gpa = self.conversion.mailbox.allocator;
    self.conversion.post(switch (event) {
        .progress => |p| .{ .progress = .{ .index = p.index, .percent = p.percent } },
        .status => |s| .{ .status = .{ .index = s.index, .status = s.status, .why = gpa.dupe(u8, s.message) catch &[_]u8{} } },
    });
}

fn dupeAll(gpa: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, paths.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |p| gpa.free(p);
        gpa.free(out);
    }
    while (n < paths.len) : (n += 1) out[n] = try gpa.dupe(u8, paths[n]);
    return out;
}

fn freePaths(gpa: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;

const Harness = @import("testing.zig").Harness(Convert);

fn open(h: *Harness) !void {
    const f: Fixture = try .init(&.{ "a.flac", "b.flac", "c.mp3", "notes.txt" });
    h.init(f, undefined);
    h.p = .init(testing.allocator, .{ .io = testing.io, .trash = @import("testing.zig").trash, .ffmpeg = .{ .ffmpeg = "ffmpeg", .ffprobe = "no-ffprobe" } });
}

fn postAnalyzed(h: *Harness, name: []const u8, info: probe.MediaInfo) !void {
    h.p.analysis.post(try copyAnalyzed(testing.allocator, h.f.path(name), .{ .info = info }));
    try h.p.poll(testing.allocator);
    try h.run();
}

test "files of any kind join in order, and the format stays" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.run();
    try testing.expect(h.drawn("Drop audio files here, or click to add them"));
    try h.give(request.dropped, &.{ "b.flac", "notes.txt", "c.mp3", "a.flac" });
    try postAnalyzed(&h, "a.flac", .{ .codec = "flac", .sample_rate = 96000, .bit_depth = 24, .channels = 2 });

    try testing.expect(h.drawn("3 files"));
    try testing.expect(h.drawn("96kHz 24bit 2ch (FLAC)"));
    for (h.p.session.rows.items, [_][]const u8{ "b.mp3", "c.mp3", "a.mp3" }) |row, want| try testing.expectEqualStrings(want, row.output_name);
    try testing.expect(h.drawn("MP3"));
    try testing.expect(h.drawn("Convert 3 files"));
    try testing.expect(h.drawn("Skipped 1 file (not audio, or already in the list): notes.txt"));
    try testing.expectEqualStrings(h.f.root, h.p.output.path);
}

fn finishBatch(h: *Harness) !void {
    try h.give(request.dropped, &.{ "a.flac", "b.flac" });
    batch.start(h.p.session.rows.items);
    h.p.converting = true;
    h.p.conversion.post(.{ .status = .{ .index = 0, .status = .completed, .why = &.{} } });
    h.p.conversion.post(.{ .status = .{ .index = 1, .status = .failed, .why = try testing.allocator.dupe(u8, "bad data") } });
    h.p.conversion.post(.{ .finished = null });
    try h.p.poll(testing.allocator);
    try h.run();
}

test "originals stay unless asked, and a failed file says why" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try finishBatch(&h);
    try testing.expect(!h.p.converting);
    try testing.expect(fs.isFile(testing.io, h.f.path("a.flac")));
    try testing.expect(h.drawn("Converted 1 of 2 files. 1 failed: select it to see why."));
    try testing.expect(h.drawn("Retry 1 file"));
    try h.click("Failed");
    try testing.expect(h.drawn("b.flac: bad data"));
}

test "with the box ticked only completed originals go to the trash" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.p.trash_originals = true;
    try finishBatch(&h);
    try testing.expect(!fs.isFile(testing.io, h.f.path("a.flac")));
    try testing.expect(fs.isFile(testing.io, h.f.path("b.flac")));
    try testing.expect(h.drawn("Retry 1 file, trash originals"));
}
