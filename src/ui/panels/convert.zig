//! The Audio Formatter panel. The analysis and the batch run as jobs.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const Rect = canvas_zig.Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const label = @import("../widgets/label.zig");
const button = @import("../widgets/button.zig");
const checkbox = @import("../widgets/checkbox.zig");
const table_zig = @import("../widgets/table.zig");
const message = @import("../widgets/message.zig");
const find_replace = @import("../widgets/find_replace.zig");
const Env = @import("env.zig").Env;
const shared = @import("shared.zig");
const FormatSettings = @import("format_settings.zig").FormatSettings;
const request = @import("../../app/request.zig");
const convert = @import("../../domains/convert/root.zig");
const session_zig = convert.session;
const service = convert.service;
const config = convert.config;
const queue = convert.queue;
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const probe = @import("../../media/probe.zig");
const fs = @import("../../fs/root.zig");
const names = @import("../../text/names.zig");
const strings = @import("../../text/strings.zig");

const browse_tag = 1;
const output_tag = 2;

const audio_filters = [_]request.Filter{
    .{ .name = "Audio Files", .pattern = "mp3;wav;flac;ape;ogg;aac;m4a;wv;dsf;dff;aob;mlp;aiff;aif" },
    .{ .name = "All Files", .pattern = "*" },
};

const placeholder = "No files. Drop audio files here or browse for them.";
const table_min_h = 200;
const start_w = 200;
const delete_text = "Delete original files after conversion";

const Action = enum { batch_rename, browse_files, remove, clear, start, cancel, browse_output };
const buttons = shared.Buttons(Action);

const Modal = enum { confirm_clear, batch_rename };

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

const Event = union(enum) {
    progress: struct { index: usize, percent: u8 },
    status: struct { index: usize, status: service.Status },
    /// `out_dir` and `failure` are owned.
    finished: struct { out_dir: []u8, failure: ?[]u8 },

    pub fn deinit(self: Event, gpa: std.mem.Allocator) void {
        if (self == .finished) {
            gpa.free(self.finished.out_dir);
            if (self.finished.failure) |f| gpa.free(f);
        }
    }
};

pub const Convert = struct {
    env: Env,
    session: session_zig.Session,
    analysis: Jobs(Analyzed),
    /// Its own group, so Cancel never loses files still being analyzed.
    conversion: Jobs(Event),
    alerts: shared.Alerts = .{},
    location: shared.PickLocation = .{},
    settings: FormatSettings = .{},
    delete_originals: bool = true,
    columns: [7]table_zig.Column = .{
        .{ .title = "File Name", .width = 180, .min_width = 120 },
        .{ .title = "From", .width = 70, .min_width = 50 },
        .{ .title = "Source Info", .width = 150, .min_width = 100 },
        .{ .title = "To", .width = 60, .min_width = 50 },
        .{ .title = "Output Filename", .width = 220, .min_width = 130, .editable = true },
        .{ .title = "Progress", .width = 130, .min_width = 80 },
        .{ .title = "Status", .width = 125, .min_width = 80 },
    },
    table: table_zig.Table = .{ .columns = &.{}, .fill = true },
    modal: ?Modal = null,
    find_replace: find_replace.FindReplace = .{},
    converting: bool = false,
    /// The batch converts the first `batch` rows; rows added later come after them.
    batch: usize = 0,
    frame_arena: std.heap.ArenaAllocator,
    request: ?request.Request = null,

    pub fn init(gpa: std.mem.Allocator, env: Env) Convert {
        var self: Convert = .{
            .env = env,
            .session = .init(gpa, env.home_dir),
            .analysis = .init(gpa, env.io, env.wake),
            .conversion = .init(gpa, env.io, env.wake),
            .frame_arena = .init(gpa),
        };
        self.settings.show(self.session.config);
        return self;
    }

    pub fn deinit(self: *Convert, gpa: std.mem.Allocator) void {
        self.analysis.deinit();
        self.conversion.deinit();
        self.alerts.deinit(gpa);
        self.location.free(gpa);
        self.session.deinit();
        self.table.deinit(gpa);
        self.find_replace.deinit(gpa);
        self.frame_arena.deinit();
    }

    pub fn receive(self: *Convert, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        if (tag != request.dropped) self.location.free(gpa);
        switch (tag) {
            request.dropped => try self.drop(gpa, paths),
            browse_tag => try self.add(gpa, paths),
            output_tag => if (paths.len > 0) try self.session.setOutputDir(paths[0]),
            else => {},
        }
    }

    fn drop(self: *Convert, gpa: std.mem.Allocator, paths: []const []const u8) !void {
        var kept: std.ArrayList([]const u8) = .empty;
        defer kept.deinit(gpa);
        for (paths) |p| if (session_zig.isDroppable(self.env.io, p)) try kept.append(gpa, p);
        if (kept.items.len == 0) return self.alerts.say(gpa, "Invalid Files", "No valid audio files detected. Supported formats: mp3, wav, flac, ape, ogg, aac, m4a, wv, dsf, dff", .{});
        try self.add(gpa, kept.items);
    }

    /// The first file to an empty queue sets the output folder.
    fn add(self: *Convert, gpa: std.mem.Allocator, paths: []const []const u8) !void {
        const tools = self.env.ffmpeg orelse return self.alerts.say(gpa, "Error", "{s}", .{self.env.ffmpeg_missing});
        var accepted: std.ArrayList([]const u8) = .empty;
        defer accepted.deinit(gpa);
        var skipped: usize = 0;
        for (paths) |p| {
            if (self.session.accepts(p) and !contains(accepted.items, p)) {
                try accepted.append(gpa, p);
            } else {
                skipped += 1;
            }
        }
        if (accepted.items.len > 0) {
            if (self.session.rows.items.len == 0) {
                if (std.fs.path.dirname(accepted.items[0])) |dir| {
                    if (fs.isDir(self.env.io, dir)) try self.session.setOutputDir(dir);
                }
            }
            try self.analyze(gpa, tools.ffprobe, accepted.items);
        }
        if (skipped > 0) try self.alerts.say(gpa, "Audio Formatter", "{d} file(s) skipped (invalid or duplicate)", .{skipped});
    }

    fn analyze(self: *Convert, gpa: std.mem.Allocator, ffprobe: []const u8, paths: []const []const u8) !void {
        const owned = try dupeAll(gpa, paths);
        self.analysis.start(analyzeJob, .{ self, gpa, ffprobe, owned }) catch |err| {
            freePaths(gpa, owned);
            return err;
        };
    }

    /// Analyses first, so a file's row is there before the batch's messages about it.
    pub fn poll(self: *Convert, gpa: std.mem.Allocator) !void {
        while (self.analysis.take()) |msg| {
            defer msg.deinit(gpa);
            try self.analyzed(gpa, msg);
        }
        while (self.conversion.take()) |msg| {
            defer msg.deinit(gpa);
            switch (msg) {
                .progress => |p| if (p.index < self.session.rows.items.len) {
                    self.session.rows.items[p.index].percent = p.percent;
                },
                .status => |s| if (s.index < self.session.rows.items.len) {
                    const row = &self.session.rows.items[s.index];
                    row.status = s.status;
                    if (s.status == .processing) row.percent = 0;
                },
                .finished => |f| try self.finished(gpa, f.out_dir, f.failure),
            }
        }
    }

    fn analyzed(self: *Convert, gpa: std.mem.Allocator, msg: Analyzed) !void {
        switch (msg.result) {
            .failed => |why| {
                const text = try service.analyzeErrorMessage(gpa, msg.path, why);
                defer gpa.free(text);
                try self.alerts.say(gpa, service.analyze_error_title, "{s}", .{text});
            },
            .info => |info| {
                if (try self.session.add(msg.path, info)) |why| try self.alerts.say(gpa, queue.mismatch_title, "{s}", .{why});
                self.settings.show(self.session.config);
            },
        }
    }

    fn start(self: *Convert, gpa: std.mem.Allocator) !void {
        const tools = self.env.ffmpeg orelse return self.alerts.say(gpa, "Error", "{s}", .{self.env.ffmpeg_missing});
        if (try self.session.prepare(self.env.io)) |why| return self.alerts.say(gpa, why.title, "{s}", .{why.text});
        const items = try self.session.items(gpa);
        errdefer gpa.free(items);
        const out_dir = try gpa.dupe(u8, self.session.output_dir);
        errdefer gpa.free(out_dir);
        try self.conversion.start(convertJob, .{ self, gpa, tools, out_dir, items, self.session.config });
        self.batch = items.len;
        self.converting = true;
    }

    fn cancel(self: *Convert, gpa: std.mem.Allocator) !void {
        self.conversion.cancel();
        try self.poll(gpa);
        self.converting = false;
    }

    fn finished(self: *Convert, gpa: std.mem.Allocator, out_dir: []const u8, failure: ?[]const u8) !void {
        self.converting = false;
        if (failure) |why| return self.alerts.say(gpa, service.conversion_error_title, "{s}", .{why});
        const statuses = try self.session.statuses(gpa);
        defer gpa.free(statuses);
        const batch = statuses[0..self.batch];
        const sum = try service.summary(gpa, batch, out_dir);
        defer gpa.free(sum.text);
        try self.alerts.say(gpa, sum.header, "{s}", .{sum.text});
        if (self.delete_originals) {
            const items = try self.session.items(gpa);
            defer gpa.free(items);
            if (try service.deleteOriginals(gpa, self.env.io, items[0..self.batch], batch)) |msg| {
                defer gpa.free(msg);
                try self.alerts.say(gpa, "Audio Formatter", "{s}", .{msg});
            }
        }
    }

    fn clearAll(self: *Convert, gpa: std.mem.Allocator) void {
        self.analysis.cancel();
        while (self.analysis.take()) |msg| msg.deinit(gpa);
        self.session.clear();
        self.table.selected.unsetAll();
        self.settings.show(self.session.config);
    }

    /// Returns the page's height, which can be more than `area` has.
    pub fn frame(self: *Convert, ui: *Ui, gpa: std.mem.Allocator, area: Rect) !f32 {
        _ = self.frame_arena.reset(.retain_capacity);
        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const lab_h = c.lineHeight(.label);
        const x = area.x + theme.metrics.page_pad_x;
        const w = @max(0, area.w - 2 * theme.metrics.page_pad_x);
        var y = area.y + theme.metrics.page_pad_y;
        const rows = self.session.rows.items.len;
        const busy = self.converting;

        shared.line(ui, x, &y, w, "Audio Conversion Settings", .h2, theme.text_primary);
        y += 12;
        self.settings.frame(ui, x, &y, w, &self.session.config);
        y += 16;

        const head: Rect = .{ .x = x, .y = y, .w = w, .h = ctl_h };
        const queue_title = "Conversion Queue";
        c.text(x, common.textY(c, head, .section), queue_title, .section, theme.text_primary);
        const count = self.print("{d} / {d} files", .{ self.session.completed(), rows });
        c.text(x + c.measure(queue_title, .section) + 12, common.textY(c, head, .body), count, .body, theme.text_count);
        const brw = button.size(c, "Batch Rename...")[0];
        if (buttons.act(ui, self, .batch_rename, .{ .x = x + w - brw, .y = y, .w = brw, .h = ctl_h }, "Batch Rename...", .secondary, true)) try self.openBatchRename(gpa);
        y += ctl_h + 12;

        const check_h = checkbox.size(c, delete_text)[1];
        const below = 12 + ctl_h + 16 + lab_h + 8 + ctl_h + 16 + check_h + 16 + ctl_h + theme.metrics.page_pad_y;
        const table_r: Rect = .{ .x = x, .y = y, .w = w, .h = @max(table_min_h, area.y + area.h - below - y) };
        self.table.columns = &self.columns;
        if (try table_zig.table(ui, gpa, &self.table, table_r, .{ .ctx = self, .rows = rows, .cell = cell })) |edit| {
            if (edit.col == 4) try self.session.setOutputName(edit.row, edit.text);
        }
        if (rows == 0) shared.placeholder(ui, table_r, placeholder);
        y += table_r.h + 12;

        var bx = x;
        if (buttons.push(ui, self, .browse_files, &bx, y, "Browse...", .primary, true)) {
            self.request = .{ .pick = .{ .tag = browse_tag, .many = true, .filters = &audio_filters } };
        }
        bx += 12 - 8;
        if (buttons.push(ui, self, .remove, &bx, y, "Remove Selected", .secondary, rows > 0)) try self.removeSelected(gpa);
        y += ctl_h + 16;

        label.label(ui, .{ .x = x, .y = y, .w = w, .h = lab_h }, "Output Directory", .label, theme.text_primary);
        y += lab_h + 8;
        const browse_w = button.size(c, "Browse...")[0];
        shared.shownField(ui, .{ .x = x, .y = y, .w = @max(0, w - browse_w - 12), .h = ctl_h }, self.session.output_dir, "Select output folder", theme.text_primary);
        if (buttons.act(ui, self, .browse_output, .{ .x = x + w - browse_w, .y = y, .w = browse_w, .h = ctl_h }, "Browse...", .primary, true)) {
            self.request = .{ .pick = .{ .tag = output_tag, .folder = true, .location = self.location.set(gpa, self.env.io, self.session.output_dir) } };
        }
        y += ctl_h + 16;

        const cs = checkbox.size(c, delete_text);
        _ = checkbox.checkbox(ui, Ui.id(&self.delete_originals), .{ .x = x, .y = y, .w = cs[0], .h = cs[1] }, &self.delete_originals, delete_text);
        y += cs[1] + 16;

        const clear_w = button.size(c, "Clear All")[0];
        const run_w = @max(start_w, button.size(c, "Start Batch Conversion")[0]);
        const cancel_w = button.size(c, "Cancel")[0];
        const total = clear_w + 16 + run_w + (if (busy) 16 + cancel_w else 0);
        bx = x + (w - total) / 2;
        if (buttons.act(ui, self, .clear, .{ .x = bx, .y = y, .w = clear_w, .h = ctl_h }, "Clear All", .secondary, true)) try self.askClear(gpa);
        bx += clear_w + 16;
        if (buttons.act(ui, self, .start, .{ .x = bx, .y = y, .w = run_w, .h = ctl_h }, "Start Batch Conversion", .primary, rows > 0 and !busy)) try self.start(gpa);
        bx += run_w + 16;
        if (busy and buttons.act(ui, self, .cancel, .{ .x = bx, .y = y, .w = cancel_w, .h = ctl_h }, "Cancel", .secondary, true)) try self.cancel(gpa);

        try self.showDialogs(ui, gpa);
        return y + ctl_h + theme.metrics.page_pad_y - area.y;
    }

    fn showDialogs(self: *Convert, ui: *Ui, gpa: std.mem.Allocator) !void {
        if (self.modal) |m| try self.showModal(ui, gpa, m);
        self.alerts.show(ui, gpa);
    }

    fn showModal(self: *Convert, ui: *Ui, gpa: std.mem.Allocator, m: Modal) !void {
        const id = Ui.id(&self.modal);
        switch (m) {
            .confirm_clear => {
                const yes = message.confirm(ui, id, "Clear", "Clear all queued files, settings, and output directory?") orelse return;
                self.modal = null;
                if (yes) self.clearAll(gpa);
            },
            .batch_rename => {
                const result = try find_replace.findReplace(ui, gpa, &self.find_replace) orelse return;
                self.modal = null;
                switch (result) {
                    .cancel => {},
                    .apply => |r| {
                        if (strings.isBlank(r.find)) return self.alerts.say(gpa, "Find text required", "Enter text to find.", .{});
                        const n = try self.session.batchRename(r.find, r.replace);
                        try self.alerts.say(gpa, "Audio Formatter", "Updated {d} file name(s).", .{n});
                    },
                }
            },
        }
    }

    fn openBatchRename(self: *Convert, gpa: std.mem.Allocator) !void {
        if (self.session.rows.items.len == 0) return self.alerts.say(gpa, "No files", "Add files first.", .{});
        self.find_replace.deinit(gpa);
        self.find_replace = .{};
        self.modal = .batch_rename;
    }

    fn askClear(self: *Convert, gpa: std.mem.Allocator) !void {
        if (self.converting) return self.alerts.say(gpa, "Audio Formatter", "Cannot clear while conversions are in progress", .{});
        self.modal = .confirm_clear;
    }

    fn removeSelected(self: *Convert, gpa: std.mem.Allocator) !void {
        if (self.converting) return self.alerts.say(gpa, "Audio Formatter", "Cannot remove file while processing", .{});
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

    fn upperText(self: *Convert, s: []const u8) []const u8 {
        return std.ascii.allocUpperString(self.frame_arena.allocator(), s) catch "";
    }

    fn cell(ctx: *anyopaque, row: usize, col: usize) table_zig.Cell {
        const self: *Convert = @ptrCast(@alignCast(ctx));
        const r = self.session.rows.items[row];
        return switch (col) {
            0 => .{ .text = names.fileName(r.source) },
            1 => .{ .text = self.upperText(r.format.extension()) },
            2 => .{ .text = r.info_text },
            3 => .{ .text = self.upperText(self.session.config.format.extension()) },
            4 => .{ .text = r.output_name },
            5 => .{ .text = self.progressText(r), .color = statusColor(r.status) },
            else => .{ .text = r.status.text(), .color = statusColor(r.status) },
        };
    }

    fn progressText(self: *Convert, r: session_zig.Row) []const u8 {
        return switch (r.status) {
            .pending => "Pending",
            .processing => self.print("{d}%", .{r.percent}),
            .completed => "100%",
            .failed => self.print("{d}% (Failed)", .{r.percent}),
            .cancelled => "Cancelled",
        };
    }
};

pub fn statusColor(status: service.Status) theme.Color {
    return switch (status) {
        .pending => theme.status_pending,
        .processing => theme.status_info,
        .completed => theme.status_done,
        .failed => theme.status_failed,
        .cancelled => theme.status_warning,
    };
}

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

/// Owns `items` and `out_dir`; `out_dir` goes with the finished message.
fn convertJob(self: *Convert, gpa: std.mem.Allocator, tools: service.Tools, out_dir: []u8, items: []service.Item, cfg: config.Config) error{Canceled}!void {
    defer gpa.free(items);
    const sink: service.Sink = .{ .ctx = self, .send = convertSend };
    const failure: ?[]u8 = service.convert(gpa, self.conversion.io, tools, out_dir, cfg, items, sink) catch |err| switch (err) {
        error.Canceled => {
            gpa.free(out_dir);
            return error.Canceled;
        },
        // Out of memory, an empty text still ends the batch with a failure.
        error.OutOfMemory => gpa.dupe(u8, @errorName(err)) catch &[_]u8{},
    };
    self.conversion.post(.{ .finished = .{ .out_dir = out_dir, .failure = failure } });
}

fn convertSend(ctx: *anyopaque, event: service.Event) void {
    const self: *Convert = @ptrCast(@alignCast(ctx));
    switch (event) {
        .progress => |p| self.conversion.post(.{ .progress = .{ .index = p.index, .percent = p.percent } }),
        .status => |s| self.conversion.post(.{ .status = .{ .index = s.index, .status = s.status } }),
    }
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

fn contains(list: []const []const u8, path: []const u8) bool {
    for (list) |p| if (std.mem.eql(u8, p, path)) return true;
    return false;
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;

const flac96: probe.MediaInfo = .{ .codec = "flac", .sample_rate = 96000, .bit_depth = 24, .channels = 2, .duration_seconds = 200 };

const Harness = @import("testing.zig").Harness(Convert);

fn open(h: *Harness) !void {
    const f: Fixture = try .init(&.{ "a.flac", "b.flac", "notes.txt", "home/x" });
    h.init(f, undefined);
    h.p = .init(testing.allocator, .{ .io = testing.io, .home_dir = h.f.path("home"), .ffmpeg = .{ .ffmpeg = "ffmpeg", .ffprobe = "ffprobe" }, .ffmpeg_missing = "FFmpeg is missing." });
}

fn postAnalyzed(h: *Harness, name: []const u8, info: probe.MediaInfo) !void {
    h.p.analysis.post(try copyAnalyzed(testing.allocator, h.f.path(name), .{ .info = info }));
    try h.p.poll(testing.allocator);
    try h.run();
}

test "an analyzed file joins the queue, and the settings follow it" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try postAnalyzed(&h, "a.flac", flac96);

    try testing.expectEqual(@as(usize, 1), h.p.session.rows.items.len);
    try testing.expect(h.drawn("0 / 1 files"));
    try testing.expect(h.drawn("a.flac"));
    try testing.expect(h.drawn("FLAC"));
    try testing.expect(h.drawn("96000"));
    try testing.expectEqual(@as(?u32, 96000), h.p.session.config.sample_rate);
    try testing.expectEqual(@as(usize, 3), h.p.settings.rate.selected);
    try testing.expectEqual(@as(usize, 1), h.p.settings.depth.selected);
    try testing.expectEqual(@as(usize, 1), h.p.settings.channels.selected);
}

test "a finished batch deletes only the completed source and shows the summary" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try postAnalyzed(&h, "a.flac", flac96);
    try postAnalyzed(&h, "b.flac", flac96);

    h.p.converting = true;
    h.p.batch = 2;
    h.p.conversion.post(.{ .status = .{ .index = 0, .status = .completed } });
    h.p.conversion.post(.{ .progress = .{ .index = 1, .percent = 40 } });
    h.p.conversion.post(.{ .status = .{ .index = 1, .status = .failed } });
    h.p.conversion.post(.{ .finished = .{ .out_dir = try testing.allocator.dupe(u8, h.f.root), .failure = null } });
    try h.p.poll(testing.allocator);
    try h.run();

    try testing.expect(!h.p.converting);
    try testing.expect(h.drawn("Completed"));
    try testing.expect(h.drawn("40% (Failed)"));
    try testing.expect(fs.stat(testing.io, h.f.path("a.flac")) == null);
    try testing.expect(fs.isFile(testing.io, h.f.path("b.flac")));
    try testing.expectEqualStrings("Conversion finished", h.p.alerts.items.items[0].title);
    try testing.expect(std.mem.startsWith(u8, h.p.alerts.items.items[0].text, "Completed: 1\nFailed: 1\nCancelled: 0\nTotal: 2\n\nOutput: "));
    try h.click("OK");
    try testing.expectEqual(@as(usize, 0), h.p.alerts.items.items.len);
}
