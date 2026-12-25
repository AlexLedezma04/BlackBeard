//! The Convert Video panel.
const std = @import("std");
const theme = @import("../theme.zig");
const Rect = @import("../canvas.zig").Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const check_list = @import("../widgets/check_list.zig");
const combo = @import("../widgets/combo.zig");
const dialog = @import("../widgets/dialog.zig");
const label = @import("../widgets/label.zig");
const message = @import("../widgets/message.zig");
const scrollbar = @import("../widgets/scrollbar.zig");
const table_zig = @import("../widgets/table.zig");
const Env = @import("env.zig").Env;
const shared = @import("shared.zig");
const analysis = @import("analysis.zig");
const conversion = @import("conversion.zig");
const request = @import("../../app/request.zig");
const video = @import("../../domains/video/root.zig");
const service = video.service;
const Config = video.config.Config;
const batch = @import("../../jobs/batch.zig");
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const fs = @import("../../fs/root.zig");
const names = @import("../../text/names.zig");
const human = @import("../../text/human.zig");

const add_tag = 1;
const output_tag = 2;

const filters = [_]request.Filter{
    .{ .name = "Video Files", .pattern = video.session.extensions },
    .{ .name = "All Files", .pattern = "*" },
};

const table_min_h = 160;
const nouns = [2][]const u8{ "video", "videos" };
const tracks_w = 720;
const tracks_shown = 12;
const gap = 16;

const container_labels = labels(video.config.Container);
const quality_labels = labels(video.config.Quality);
const audio_labels = labels(video.config.Audio);

/// In the order of the enum.
fn labels(comptime E: type) [std.enums.values(E).len][]const u8 {
    var out: [std.enums.values(E).len][]const u8 = undefined;
    for (std.enums.values(E), &out) |v, *text| text.* = v.label();
    return out;
}

const Action = enum { add, remove, clear, tracks, estimate, start, cancel, output, drop_zone, track_list };
const buttons = shared.Buttons(Action);

const Estimated = struct {
    /// Null when all are done.
    index: ?usize,
    bytes: ?u64 = null,

    pub fn deinit(_: Estimated, _: std.mem.Allocator) void {}
};

const Choice = struct {
    row: usize,
    /// Owned.
    keep: []bool,
    scroll: scrollbar.Scroll = .{},
};

pub const Video = struct {
    env: Env,
    session: video.session.Session,
    output: fs.OutputDir = .{},
    analysis: Jobs(analysis.Analyzed),
    estimation: Jobs(Estimated),
    conversion: Jobs(conversion.Msg),
    notice: shared.Notice = .{},
    location: shared.PickLocation = .{},
    container: combo.Combo = .{ .selected = @backingInt((Config{}).container) },
    quality: combo.Combo = .{ .selected = @backingInt((Config{}).quality) },
    audio: combo.Combo = .{ .selected = @backingInt((Config{}).audio) },
    trash_originals: bool = false,
    columns: [5]table_zig.Column = .{
        .{ .title = "File", .width = 150, .min_width = 110 },
        .{ .title = "Video", .width = 211, .min_width = 110 },
        .{ .title = "Size", .width = 70, .min_width = 70 },
        .{ .title = "New size", .width = 125, .min_width = 120 },
        .{ .title = "Status", .width = 80, .min_width = 80 },
    },
    table: table_zig.Table = .{ .columns = &.{}, .fill = true },
    confirm_clear: bool = false,
    choice: ?Choice = null,
    work: enum { none, estimating, converting } = .none,
    started: std.Io.Clock.Timestamp = undefined,
    frame_arena: std.heap.ArenaAllocator,
    request: ?request.Request = null,

    pub fn init(gpa: std.mem.Allocator, env: Env) Video {
        return .{
            .env = env,
            .session = .init(gpa),
            .analysis = .init(gpa, env.io, env.wake),
            .estimation = .init(gpa, env.io, env.wake),
            .conversion = .init(gpa, env.io, env.wake),
            .frame_arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Video, gpa: std.mem.Allocator) void {
        self.analysis.deinit();
        self.estimation.deinit();
        self.conversion.deinit();
        self.notice.deinit(gpa);
        self.output.deinit(gpa);
        self.location.free(gpa);
        self.closeTracks(gpa);
        self.session.deinit();
        self.table.deinit(gpa);
        self.frame_arena.deinit();
    }

    pub fn busy(self: *const Video) bool {
        return self.work == .converting;
    }

    pub fn receive(self: *Video, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        if (tag != request.dropped) self.location.free(gpa);
        switch (tag) {
            request.dropped, add_tag => try analysis.add(self, gpa, paths, "not video, or already in the list"),
            output_tag => if (paths.len > 0 and self.work != .converting) {
                try self.output.pick(gpa, paths[0]);
                try self.session.restart();
            },
            else => {},
        }
    }

    pub fn poll(self: *Video, gpa: std.mem.Allocator) !void {
        try analysis.poll(self, gpa);
        while (self.estimation.take()) |msg| {
            if (msg.index) |i| self.session.rows.items[i].estimate = msg.bytes else self.work = .none;
        }
        try conversion.poll(self, gpa);
    }

    fn start(self: *Video, gpa: std.mem.Allocator) !void {
        if (!try conversion.start(self, gpa, service)) return;
        self.started = .now(self.env.io, .awake);
        self.work = .converting;
    }

    fn estimate(self: *Video, gpa: std.mem.Allocator) !void {
        const tools = self.env.ffmpeg orelse return self.notice.say(gpa, .failed, "{s}", .{self.env.ffmpeg_missing});
        const items = try self.session.items(gpa);
        errdefer gpa.free(items);
        try self.estimation.start(estimateJob, .{ self, gpa, tools.ffmpeg, items, self.session.config });
        self.notice.clear();
        self.work = .estimating;
    }

    fn cancel(self: *Video, gpa: std.mem.Allocator) !void {
        self.estimation.cancel();
        self.conversion.cancel();
        try self.poll(gpa);
        // It may have ended just before.
        if (self.work == .converting) {
            batch.cancel(self.session.rows.items);
            try self.finished(gpa, null);
        }
        self.work = .none;
    }

    pub fn finished(self: *Video, gpa: std.mem.Allocator, failure: ?[]const u8) !void {
        self.work = .none;
        if (failure) |why| return self.notice.say(gpa, .failed, "{s}", .{why});
        const rows = self.session.rows.items;
        try self.notice.ended(gpa, "Converted", nouns, batch.count(rows, .in_batch));
        var before: u64 = 0;
        var after: u64 = 0;
        for (rows) |row| if (row.state.in_batch and row.state.status == .completed) {
            before += row.bytes;
            after += row.state.bytes;
        };
        if (after < before) try self.notice.text.print(gpa, " {f} saved.", .{human.Bytes{ .n = before - after }});
        try conversion.trashOriginals(self, gpa);
    }

    /// Returns where it ends, which can be below `r`.
    pub fn body(self: *Video, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !f32 {
        _ = self.frame_arena.reset(.retain_capacity);
        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const rows = self.session.rows.items.len;
        const idle = self.work == .none;
        var y = r.y;

        shared.heading(ui, r, &y, "Convert Video", "Make videos smaller at nearly the same quality, or just change their file type.");

        var bx = r.x;
        if (buttons.push(ui, self, .add, &bx, y, "Add files\u{2026}", true)) self.pickFiles();
        if (buttons.push(ui, self, .remove, &bx, y, "Remove", idle and self.table.selected.count() > 0)) self.removeSelected();
        if (buttons.push(ui, self, .clear, &bx, y, "Clear list", idle and rows > 0)) self.confirm_clear = true;
        const chosen = self.chosenRow();
        if (buttons.push(ui, self, .tracks, &bx, y, "Tracks\u{2026}", idle and chosen != null)) {
            self.choice = .{ .row = chosen.?, .keep = try gpa.dupe(bool, self.session.rows.items[chosen.?].keep) };
        }
        if (buttons.push(ui, self, .estimate, &bx, y, "Estimate size", idle and rows > 0 and self.session.ready())) try self.estimate(gpa);
        if (rows > 0) shared.rightLabel(ui, .{ .x = r.x, .y = y, .w = r.w, .h = ctl_h }, self.print("{d} {s}", .{ rows, shared.plural(rows, nouns[0], nouns[1]) }));
        y += ctl_h + 12;

        const hint_h = c.lineHeight(.body);
        const settings_h = c.lineHeight(.label) + 8 + ctl_h + 8 + hint_h;
        const below = gap + settings_h + gap + shared.Output.height(c, true);
        const table_r: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = @max(table_min_h, r.y + r.h - below - y) };
        if (rows == 0) {
            if (shared.dropZone(ui, buttons.id(self, .drop_zone), table_r, "Drop videos here, or click to add them")) self.pickFiles();
        } else {
            self.table.columns = &self.columns;
            _ = try table_zig.table(ui, gpa, &self.table, table_r, .{ .ctx = self, .rows = rows, .cell = cell });
            if (idle and table_zig.deletePressed(ui, &self.table)) self.removeSelected();
        }
        y += table_r.h + gap;

        y += c.lineHeight(.label) + 8;
        var box: Rect = .{ .x = r.x, .y = y, .w = @max(0, (r.w - 2 * gap) / 3), .h = ctl_h };
        var changed = shared.choice(ui, &self.container, "File type", box, &container_labels, idle);
        box.x += box.w + gap;
        changed = shared.choice(ui, &self.quality, "Video", box, &quality_labels, idle) or changed;
        box.x += box.w + gap;
        changed = shared.choice(ui, &self.audio, "Audio", box, &audio_labels, idle) or changed;
        if (changed) try self.session.setConfig(.{
            .quality = @fromBackingInt(@intCast(self.quality.selected)),
            .container = @fromBackingInt(@intCast(self.container.selected)),
            .audio = @fromBackingInt(@intCast(self.audio.selected)),
        });
        y += ctl_h + 8;
        label.label(ui, .{ .x = r.x, .y = y, .w = r.w, .h = hint_h }, self.hint(), .body, theme.text_secondary);
        y += hint_h + gap;

        if (shared.Output.frame(ui, buttons.id(self, .output), r.x, &y, r.w, &self.output, &self.trash_originals, idle)) |action| switch (action) {
            .change => self.request = .{ .pick = .{ .tag = output_tag, .folder = true, .location = self.location.set(gpa, self.env.io, self.output.path) } },
            .open => self.request = .{ .open_folder = self.output.path },
        };
        return y;
    }

    fn hint(self: *Video) []const u8 {
        const cfg = self.session.config;
        const file_type = cfg.container.label();
        var skipped: usize = 0;
        var lost: usize = 0;
        var encoded: usize = 0;
        var small: usize = 0;
        for (self.session.rows.items) |row| {
            if (row.state.status == .skipped) skipped += 1;
            const info = row.info orelse continue;
            for (info.tracks, row.keep) |t, keep| if (keep) switch (video.tracks.action(t, cfg)) {
                .leave_out => if (t.kind != .data) {
                    lost += 1;
                },
                .convert => if (t.kind == .video) {
                    encoded += 1;
                    if (std.mem.eql(u8, t.codec, "hevc") or std.mem.eql(u8, t.codec, "av1")) small += 1;
                },
                .copy => {},
            };
        }
        if (skipped > 0) return self.print("{d} {s} will be skipped: select {s} to see why.", .{ skipped, shared.plural(skipped, nouns[0], nouns[1]), shared.plural(skipped, "it", "one") });
        if (lost > 0) return self.print("{s} cannot hold {d} of the tracks: see Tracks\u{2026}", .{ file_type, lost });
        if (cfg.keepsVideo()) {
            if (encoded > 0) return self.print("{s} cannot hold {d} of the videos as they are: they become {s}.", .{ file_type, encoded, if (cfg.container.holdsAv1()) "AV1, which takes longer" else "MPEG-4, which makes big files" });
            if (cfg.quality != .keep) return self.print("{s} only changes the file type here. For smaller files, choose MKV, MP4 or WebM.", .{file_type});
            return "Only the file type and the tracks change: it is quick, and the picture stays the same.";
        }
        if (small > 0) return self.print("{d} {s} HEVC or AV1 already, so there is little to gain.", .{ small, shared.plural(small, "video is", "videos are") });
        return "Makes AV1 video. Older TVs may not play it: Keep as is only changes the file type.";
    }

    pub fn footer(self: *Video, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !void {
        const n = batch.count(self.session.rows.items, .all);
        var left = r;
        const text = shared.startText(try self.frame_arena.allocator().alloc(u8, 96), "Convert", nouns, n, self.trash_originals);
        if (buttons.pullOne(ui, self, .start, &left, text, .primary, self.work == .none and n.left() > 0 and self.session.ready())) try self.start(gpa);
        if (self.work != .none and buttons.pullOne(ui, self, .cancel, &left, "Cancel", .secondary, true)) try self.cancel(gpa);
        self.notice.frame(ui, left, self.shown());
    }

    fn shown(self: *Video) shared.Notice.Shown {
        switch (self.work) {
            .none => return shared.failureOr(&self.notice, &self.table, self.session.rows.items),
            .estimating => return .{ .text = "Converting short samples\u{2026}" },
            .converting => {
                const n = batch.count(self.session.rows.items, .in_batch);
                const elapsed: u64 = @intCast(@max(0, self.started.untilNow(self.env.io).raw.toSeconds()));
                const left = if (self.timeLeft(elapsed)) |s| self.print(", about {f} left", .{human.Seconds{ .n = s }}) else "";
                return .{ .text = self.print("Converting\u{2026} {d} of {d} done{s}", .{ n.completed + n.failed, n.total, left }) };
            },
        }
    }

    fn timeLeft(self: *const Video, elapsed: u64) ?u64 {
        var total: u64 = 0;
        var done: u64 = 0;
        for (self.session.rows.items) |row| {
            if (!row.state.in_batch) continue;
            // In hundredths of a second of video.
            const length = 100 * ((row.info orelse continue).duration_seconds orelse 0);
            switch (row.state.status) {
                .failed => continue,
                .completed => done += length,
                else => done += length * row.state.percent / 100,
            }
            total += length;
        }
        return if (done == 0) null else elapsed * (total - done) / done;
    }

    pub fn dialogs(self: *Video, ui: *Ui, gpa: std.mem.Allocator) !void {
        if (self.confirm_clear) if (message.confirm(ui, Ui.id(&self.confirm_clear), "Clear the list?", "The files stay on disk.", "Clear list")) |yes| {
            self.confirm_clear = false;
            if (yes) analysis.clear(self, gpa);
        };
        if (self.choice != null) try self.tracksWindow(ui, gpa);
        self.notice.dialog(ui, self.shown());
    }

    fn tracksWindow(self: *Video, ui: *Ui, gpa: std.mem.Allocator) !void {
        const choice = &self.choice.?;
        const a = self.frame_arena.allocator();
        const cfg = self.session.config;
        const tracks = self.session.rows.items[choice.row].info.?.tracks;
        const items = try a.alloc(check_list.Item, tracks.len);
        for (tracks, choice.keep, items) |t, *keep, *item| item.* = .{
            .text = try video.tracks.describe(a, t),
            .note = video.tracks.outcome(t, cfg),
            .value = if (video.tracks.action(t, cfg) == .leave_out) null else keep,
        };
        const f = dialog.begin(ui, Ui.id(&self.choice), "Tracks to keep", tracks_w, check_list.height(ui.canvas, @min(items.len, tracks_shown)));
        check_list.checkList(ui, buttons.id(self, .track_list), f.content, &choice.scroll, items);
        const several = self.session.rows.items.len > 1;
        const all: []const dialog.Button = &.{ .{ .text = "Cancel" }, .{ .text = "Use for all files" }, .{ .text = "Apply" } };
        const one: []const dialog.Button = &.{ .{ .text = "Cancel" }, .{ .text = "Apply" } };
        const picked = dialog.buttons(ui, f, if (several) all else one);
        dialog.end(ui);
        const button = picked orelse return;
        defer self.closeTracks(gpa);
        if (button == 0) return;
        const for_all = several and button == 1;
        const others = try self.session.setKeep(choice.row, choice.keep, for_all);
        if (!for_all) return;
        const rest = self.session.rows.items.len - 1 - others;
        try self.notice.say(gpa, .info, "Used for {d} other {s}.", .{ others, shared.plural(others, nouns[0], nouns[1]) });
        if (rest > 0) try self.notice.text.print(gpa, " {d} {s} other tracks and did not change.", .{ rest, shared.plural(rest, "has", "have") });
    }

    fn closeTracks(self: *Video, gpa: std.mem.Allocator) void {
        if (self.choice) |choice| gpa.free(choice.keep);
        self.choice = null;
    }

    fn chosenRow(self: *const Video) ?usize {
        const rows = self.session.rows.items;
        const i = if (rows.len == 1) 0 else if (self.table.selected.count() == 1) self.table.selected.findFirstSet().? else return null;
        return if (i < rows.len and rows[i].keep.len > 0) i else null;
    }

    fn pickFiles(self: *Video) void {
        self.request = .{ .pick = .{ .tag = add_tag, .many = true, .filters = &filters } };
    }

    fn removeSelected(self: *Video) void {
        shared.removeSelected(&self.table, &self.session.rows);
    }

    fn print(self: *Video, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.frame_arena.allocator(), fmt, args) catch "";
    }

    fn cell(ctx: *anyopaque, row: usize, col: usize) table_zig.Cell {
        const self: *Video = @ptrCast(@alignCast(ctx));
        const r = self.session.rows.items[row];
        return switch (col) {
            0 => .{ .text = names.fileName(r.source) },
            1 => .{ .text = r.info_text },
            2 => .{ .text = self.print("{f}", .{human.Bytes{ .n = r.bytes }}) },
            3 => .{ .text = if (r.state.status == .completed) self.newSize("", r.state.bytes, r.bytes) else if (r.estimate) |bytes| self.newSize("~", bytes, r.bytes) else "" },
            else => shared.statusCell(r.state, self.frame_arena.allocator().alloc(u8, 8) catch &.{}),
        };
    }

    /// Like "~1.2 GB (-60%)", where "~" is `about`.
    fn newSize(self: *Video, about: []const u8, bytes: u64, was: u64) []const u8 {
        const change = @as(i64, @intCast(bytes * 100 / @max(was, 1))) - 100;
        return self.print("{s}{f} ({s}{d}%)", .{ about, human.Bytes{ .n = bytes }, if (change > 0) "+" else "", change });
    }
};

/// Owns `items`.
fn estimateJob(self: *Video, gpa: std.mem.Allocator, ffmpeg: []const u8, items: []service.Item, cfg: Config) error{Canceled}!void {
    defer gpa.free(items);
    for (items, 0..) |item, i| {
        if (item.done) continue;
        const bytes = service.estimate(gpa, self.estimation.io, ffmpeg, self.env.temp_dir, cfg, item) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => null,
        };
        self.estimation.post(.{ .index = i, .bytes = bytes });
    }
    self.estimation.post(.{ .index = null });
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;
const MediaInfo = @import("../../media/probe.zig").MediaInfo;

const Harness = @import("testing.zig").Harness(Video);

const film: MediaInfo = .{ .codec = "h264", .width = 1920, .height = 1080, .duration_seconds = 100, .tracks = &.{
    .{ .index = 0, .kind = .video, .codec = "h264" },
    .{ .index = 1, .kind = .audio, .codec = "ac3", .language = "eng", .channels = 6 },
    .{ .index = 2, .kind = .subtitle, .codec = "hdmv_pgs_subtitle", .language = "eng" },
} };

fn open(h: *Harness) !void {
    const f: Fixture = try .init(&.{ "a.mkv", "b.mkv", "notes.txt" });
    h.init(f, undefined);
    h.p = .init(testing.allocator, .{ .io = testing.io, .trash = @import("testing.zig").trash, .ffmpeg = .{ .ffmpeg = "no-ffmpeg", .ffprobe = "no-ffprobe" } });
    try h.give(request.dropped, &.{ "a.mkv", "b.mkv", "notes.txt" });
    h.p.analysis.cancel();
    while (h.p.analysis.take()) |msg| msg.deinit(testing.allocator);
    for ([_][]const u8{ "a.mkv", "b.mkv" }) |name| try h.p.session.analyzed(h.f.path(name), .{ .info = film });
    try h.run();
}

fn pick(h: *Harness, list: *combo.Combo, item: []const u8) !void {
    for (list.items, 0..) |text, i| if (std.mem.eql(u8, text, item)) {
        list.selected = i;
        list.changed = true;
    };
    try h.run();
    try h.run();
}

test "the end of a batch: sizes, what was saved, and only good originals in the trash" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.p.trash_originals = true;
    for (h.p.session.rows.items) |*row| row.bytes = 1_000_000_000;
    batch.start(h.p.session.rows.items);
    h.p.work = .converting;
    h.p.session.rows.items[0].state.percent = 50;
    try testing.expectEqual(@as(?u64, 30), h.p.timeLeft(10));
    h.p.conversion.post(.{ .status = .{ .index = 0, .status = .completed, .why = &.{}, .bytes = 250_000_000 } });
    h.p.conversion.post(.{ .status = .{ .index = 1, .status = .failed, .why = try testing.allocator.dupe(u8, "Not smaller, original kept") } });
    h.p.conversion.post(.{ .finished = null });
    try h.p.poll(testing.allocator);
    try h.run();
    try testing.expect(h.drawn("250 MB (-75%)"));
    try testing.expect(h.drawn("Converted 1 of 2 videos. 1 failed: select it to see why. 750 MB saved."));
    try testing.expect(!fs.isFile(testing.io, h.f.path("a.mkv")) and fs.isFile(testing.io, h.f.path("b.mkv")));
    try h.click("Failed");
    try testing.expect(h.drawn("b.mkv: Not smaller, original kept"));
}
