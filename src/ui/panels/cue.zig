//! The Split Album panel. A load is a queue: the next CUE file loads only when no
//! audio picker is waiting.
const std = @import("std");
const Rect = @import("../canvas.zig").Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const table_zig = @import("../widgets/table.zig");
const message = @import("../widgets/message.zig");
const find_replace = @import("../widgets/find_replace.zig");
const pattern_dialog = @import("../widgets/pattern_dialog.zig");
const prompt = @import("../widgets/prompt.zig");
const Env = @import("env.zig").Env;
const shared = @import("shared.zig");
const request = @import("../../app/request.zig");
const cue = @import("../../domains/cue/root.zig");
const split = cue.split;
const session_zig = cue.session;
const user_patterns = cue.user_patterns;
const batch = @import("../../jobs/batch.zig");
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const fs = @import("../../fs/root.zig");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");

const add_tag = 1;
const audio_tag = 2;
const output_tag = 3;

const cue_filters = [_]request.Filter{.{ .name = "CUE Files", .pattern = "cue" }};
const audio_filters = [_]request.Filter{
    .{ .name = "Audio Files", .pattern = "wav;flac;ape;mp3;ogg;m4a;dsf;dff;aob;mlp;aiff;aif" },
    .{ .name = "All Files", .pattern = "*" },
};

const table_min_h = 160;
const name_col = 3;
const nouns = [2][]const u8{ "track", "tracks" };

const Action = enum { add, pattern, rename, clear, start, cancel, output, drop_zone };
const buttons = shared.Buttons(Action);

/// Pattern Save and Delete open over the pattern dialog.
const Modal = enum { confirm_clear, rename, pattern, pattern_save, pattern_delete };

/// A CUE file whose audio was not found, while the audio picker is open.
const Waiting = struct {
    cue: []u8,
    parsed: cue.parser.Parsed,
    why: []u8,
};

const Msg = union(enum) {
    /// `why` is owned.
    status: struct { index: usize, status: batch.Status, why: []u8 },
    finished: split.Outcome,

    pub fn deinit(self: Msg, gpa: std.mem.Allocator) void {
        switch (self) {
            .status => |s| gpa.free(s.why),
            .finished => |outcome| outcome.deinit(gpa),
        }
    }
};

pub const Cue = struct {
    env: Env,
    session: session_zig.Session,
    jobs: Jobs(Msg),
    frame_arena: std.heap.ArenaAllocator,
    output: fs.OutputDir = .{},
    trash_originals: bool = false,
    columns: [8]table_zig.Column = .{
        .{ .title = "#", .width = 36, .min_width = 32 },
        .{ .title = "Title", .width = 150, .min_width = 100 },
        .{ .title = "Artist", .width = 120, .min_width = 80 },
        .{ .title = "New name", .width = 190, .min_width = 130, .editable = true },
        .{ .title = "Audio file", .width = 110, .min_width = 80 },
        .{ .title = "Start", .width = 56, .min_width = 56 },
        .{ .title = "Length", .width = 84, .min_width = 84 },
        .{ .title = "Status", .width = 100, .min_width = 70 },
    },
    table: table_zig.Table = .{ .columns = &.{}, .fill = true },

    pending: std.ArrayList([]u8) = .empty,
    waiting: ?Waiting = null,

    notice: shared.Notice = .{},
    modal: ?Modal = null,
    find_replace: find_replace.FindReplace = .{},
    pattern: pattern_dialog.PatternDialog = .{},
    save_prompt: prompt.Prompt = .{},
    /// While the pattern dialog is open. With a `load_error`, Save and Delete are
    /// refused, so the file is never overwritten.
    user: ?user_patterns.UserPatterns = null,
    load_error: ?anyerror = null,
    presets: []cue.patterns.Pattern = &.{},
    preset_names: [][]const u8 = &.{},

    splitting: bool = false,
    location: shared.PickLocation = .{},
    request: ?request.Request = null,

    pub fn init(gpa: std.mem.Allocator, env: Env) Cue {
        return .{
            .env = env,
            .session = .init(gpa),
            .jobs = .init(gpa, env.io, env.wake),
            .frame_arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Cue, gpa: std.mem.Allocator) void {
        self.jobs.deinit();
        self.cancelLoad(gpa);
        self.closePattern(gpa);
        self.notice.deinit(gpa);
        self.output.deinit(gpa);
        self.pending.deinit(gpa);
        self.location.free(gpa);
        self.session.deinit();
        self.table.deinit(gpa);
        self.find_replace.deinit(gpa);
        self.pattern.deinit(gpa);
        self.save_prompt.deinit(gpa);
        self.frame_arena.deinit();
    }

    pub fn busy(self: *const Cue) bool {
        return self.splitting;
    }

    pub fn receive(self: *Cue, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        if (tag != request.dropped) self.location.free(gpa);
        switch (tag) {
            request.dropped, add_tag => try self.load(gpa, paths),
            audio_tag => {
                const w = self.waiting orelse return;
                self.waiting = null;
                defer freeWaiting(gpa, w);
                if (paths.len == 0) return self.notice.warn(gpa, "Skipped {s}: {s}", .{ names.fileName(w.cue), w.why });
                try self.added(gpa, w.cue, paths[0], w.parsed);
            },
            output_tag => if (paths.len > 0 and !self.splitting) {
                try self.output.pick(gpa, paths[0]);
                batch.restart(self.session.rows.items);
            },
            else => {},
        }
    }

    pub fn poll(self: *Cue, gpa: std.mem.Allocator) !void {
        while (self.jobs.take()) |msg| {
            defer msg.deinit(gpa);
            switch (msg) {
                .status => |s| try self.session.setStatus(s.index, s.status, s.why),
                .finished => |outcome| try self.finished(gpa, outcome),
            }
        }
    }

    /// Returns where it ends, which can be below `r`.
    pub fn body(self: *Cue, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !f32 {
        _ = self.frame_arena.reset(.retain_capacity);
        try self.advance(gpa);

        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const rows = self.session.rows.items.len;
        const idle = !self.splitting;
        var y = r.y;

        shared.heading(ui, r, &y, "Split Album (CUE)", "Cut an album in one audio file into its tracks, using its CUE file.");

        var bx = r.x;
        if (buttons.push(ui, self, .add, &bx, y, "Add CUE files\u{2026}", self.waiting == null)) self.pickCues();
        if (buttons.push(ui, self, .clear, &bx, y, "Clear list", idle and rows > 0)) self.modal = .confirm_clear;
        if (buttons.push(ui, self, .pattern, &bx, y, "File names\u{2026}", idle and rows > 0)) try self.openPattern(gpa);
        if (buttons.push(ui, self, .rename, &bx, y, "Find and replace\u{2026}", idle and rows > 0)) self.openRename(gpa);
        if (rows > 0) shared.rightLabel(ui, .{ .x = r.x, .y = y, .w = r.w, .h = ctl_h }, self.print("{d} {s}", .{ rows, shared.plural(rows, "track", "tracks") }));
        y += ctl_h + 12;

        const below = 16 + shared.Output.height(c, true);
        const table_r: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = @max(table_min_h, r.y + r.h - below - y) };
        if (rows == 0) {
            if (shared.dropZone(ui, buttons.id(self, .drop_zone), table_r, "Drop CUE files here, or click to add them") and self.waiting == null) self.pickCues();
        } else {
            self.table.columns = &self.columns;
            self.columns[name_col].editable = idle;
            if (try table_zig.table(ui, gpa, &self.table, table_r, .{ .ctx = self, .rows = rows, .cell = cell })) |edit| {
                if (idle) try self.session.setOutputName(edit.row, edit.text);
            }
        }
        y += table_r.h + 16;

        if (shared.Output.frame(ui, buttons.id(self, .output), r.x, &y, r.w, &self.output, &self.trash_originals, idle)) |action| switch (action) {
            .change => self.request = .{ .pick = .{ .tag = output_tag, .folder = true, .location = self.location.set(gpa, self.env.io, self.output.path) } },
            .open => self.request = .{ .open_folder = self.output.path },
        };
        return y;
    }

    pub fn footer(self: *Cue, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !void {
        const n = batch.count(self.session.rows.items, .all);
        var left = r;
        const text = shared.startText(try self.frame_arena.allocator().alloc(u8, 96), "Split", nouns, n, self.trash_originals);
        if (buttons.pullOne(ui, self, .start, &left, text, .primary, !self.splitting and n.left() > 0)) try self.start(gpa);
        if (self.splitting and buttons.pullOne(ui, self, .cancel, &left, "Cancel", .secondary, true)) try self.cancel(gpa);
        self.notice.frame(ui, left, self.shown());
    }

    fn shown(self: *Cue) shared.Notice.Shown {
        if (self.waiting) |w| return .{ .kind = .failed, .text = self.print("Choose the audio file for {s}. {s}", .{ names.fileName(w.cue), w.why }) };
        if (self.splitting) {
            const n = batch.count(self.session.rows.items, .in_batch);
            return .{ .text = self.print("Splitting\u{2026} {d} of {d} done", .{ n.completed + n.failed, n.total }) };
        }
        return shared.failureOr(&self.notice, &self.table, self.session.rows.items);
    }

    fn load(self: *Cue, gpa: std.mem.Allocator, paths: []const []const u8) !void {
        var skipped: std.ArrayList([]const u8) = .empty;
        defer skipped.deinit(gpa);
        for (paths) |p| {
            if (!isCue(p) or !fs.isFile(self.env.io, p) or self.isLoaded(p)) {
                try skipped.append(gpa, p);
                continue;
            }
            const copy = try gpa.dupe(u8, p);
            errdefer gpa.free(copy);
            try self.pending.append(gpa, copy);
        }
        try self.notice.skipped(gpa, skipped.items, "not a CUE file, or already in the list");
    }

    fn isLoaded(self: *const Cue, path: []const u8) bool {
        for (self.pending.items) |p| if (std.mem.eql(u8, p, path)) return true;
        for (self.session.sources.items) |source| if (std.mem.eql(u8, source.cue, path)) return true;
        return if (self.waiting) |w| std.mem.eql(u8, w.cue, path) else false;
    }

    fn advance(self: *Cue, gpa: std.mem.Allocator) !void {
        while (self.pending.items.len > 0 and self.waiting == null) {
            const path = self.pending.orderedRemove(0);
            defer gpa.free(path);
            try self.loadOne(gpa, path);
        }
    }

    fn loadOne(self: *Cue, gpa: std.mem.Allocator, path: []const u8) !void {
        const text = cue.read.read(gpa, self.env.io, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.notice.warn(gpa, "Could not read {s}: {s}", .{ names.fileName(path), @errorName(err) }),
        };
        defer gpa.free(text);
        var parsed = try cue.parser.parse(gpa, text);
        errdefer parsed.deinit();

        switch (try cue.resolver.resolve(gpa, self.env.io, path, text)) {
            .audio => |audio| {
                defer gpa.free(audio);
                try self.added(gpa, path, audio, parsed);
                parsed.deinit();
            },
            .missing => |why| {
                errdefer gpa.free(why);
                const copy = try gpa.dupe(u8, path);
                self.waiting = .{ .cue = copy, .parsed = parsed, .why = why };
                self.pickAudio(gpa, path);
            },
        }
    }

    fn added(self: *Cue, gpa: std.mem.Allocator, path: []const u8, audio: []const u8, parsed: cue.parser.Parsed) !void {
        if (self.session.sources.items.len == 0) try self.output.follow(gpa, path);
        try self.session.add(path, audio, parsed.tracks);
        for (parsed.warnings) |text| try self.notice.warn(gpa, "{s}: {s}", .{ names.fileName(path), text });
    }

    fn cancelLoad(self: *Cue, gpa: std.mem.Allocator) void {
        for (self.pending.items) |p| gpa.free(p);
        self.pending.clearRetainingCapacity();
        if (self.waiting) |w| freeWaiting(gpa, w);
        self.waiting = null;
    }

    fn pickAudio(self: *Cue, gpa: std.mem.Allocator, cue_path: []const u8) void {
        self.request = .{ .pick = .{ .tag = audio_tag, .filters = &audio_filters, .location = self.location.set(gpa, self.env.io, std.fs.path.dirname(cue_path) orelse "") } };
    }

    fn pickCues(self: *Cue) void {
        self.request = .{ .pick = .{ .tag = add_tag, .many = true, .filters = &cue_filters } };
    }

    fn start(self: *Cue, gpa: std.mem.Allocator) !void {
        const tools = self.env.ffmpeg orelse return self.notice.say(gpa, .failed, "{s}", .{self.env.ffmpeg_missing});
        const items = try self.session.splitItems(gpa);
        errdefer gpa.free(items);
        const out_dir = try gpa.dupe(u8, self.output.path);
        errdefer gpa.free(out_dir);
        try self.jobs.start(splitJob, .{ self, gpa, tools, out_dir, items });
        batch.start(self.session.rows.items);
        self.notice.clear();
        self.splitting = true;
    }

    fn cancel(self: *Cue, gpa: std.mem.Allocator) !void {
        self.jobs.cancel();
        try self.poll(gpa);
        // It may have ended just before.
        if (!self.splitting) return;
        batch.cancel(self.session.rows.items);
        try self.finished(gpa, .done);
    }

    /// Owns `out_dir` and `items`; the strings live in the session.
    fn splitJob(self: *Cue, gpa: std.mem.Allocator, tools: split.Tools, out_dir: []u8, items: []split.Item) error{Canceled}!void {
        defer {
            gpa.free(out_dir);
            gpa.free(items);
        }
        const sink: split.Sink = .{ .ctx = self, .send = post };
        const outcome = split.split(gpa, self.jobs.io, tools, out_dir, items, sink) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            // Out of memory, an empty message still ends the split.
            const why: []u8 = gpa.dupe(u8, @errorName(err)) catch &[_]u8{};
            self.jobs.post(.{ .finished = .{ .failed = why } });
            return;
        };
        self.jobs.post(.{ .finished = outcome });
    }

    fn post(ctx: *anyopaque, event: batch.Event) void {
        const self: *Cue = @ptrCast(@alignCast(ctx));
        const gpa = self.jobs.mailbox.allocator;
        switch (event) {
            // A track is too short to need it.
            .progress => {},
            .status => |s| self.jobs.post(.{ .status = .{ .index = s.index, .status = s.status, .why = gpa.dupe(u8, s.message) catch &[_]u8{} } }),
        }
    }

    fn finished(self: *Cue, gpa: std.mem.Allocator, outcome: split.Outcome) !void {
        self.splitting = false;
        const n = batch.count(self.session.rows.items, .in_batch);
        // With no failed track, it could not start.
        if (outcome == .failed and n.failed == 0) return self.notice.say(gpa, .failed, "{s}", .{outcome.failed});
        try self.notice.ended(gpa, "Split", nouns, n);
        if (!self.trash_originals) return;
        const sources = try self.session.finished(gpa);
        defer gpa.free(sources);
        try shared.moveToTrash(gpa, self.env.io, self.env.trash, sources, &self.notice);
    }

    pub fn dialogs(self: *Cue, ui: *Ui, gpa: std.mem.Allocator) !void {
        if (self.modal) |m| try self.showModal(ui, gpa, m);
        self.notice.dialog(ui, self.shown());
    }

    fn showModal(self: *Cue, ui: *Ui, gpa: std.mem.Allocator, m: Modal) !void {
        const id = Ui.id(&self.modal);
        switch (m) {
            .confirm_clear => {
                const yes = message.confirm(ui, id, "Clear the list?", "The files stay on disk.", "Clear list") orelse return;
                self.modal = null;
                if (yes) self.clearAll(gpa);
            },
            .rename => {
                const result = try find_replace.findReplace(ui, gpa, &self.find_replace) orelse return;
                self.modal = null;
                const edit = result orelse return;
                const n = try self.session.batchRename(edit);
                try self.notice.say(gpa, .info, "Changed {d} {s}.", .{ n, shared.plural(n, "name", "names") });
            },
            .pattern, .pattern_save, .pattern_delete => try self.showPattern(ui, gpa, m),
        }
    }

    fn openRename(self: *Cue, gpa: std.mem.Allocator) void {
        self.find_replace.reset(gpa);
        self.modal = .rename;
    }

    fn clearAll(self: *Cue, gpa: std.mem.Allocator) void {
        self.cancelLoad(gpa);
        self.session.clear();
        self.table.selected.unsetAll();
        self.notice.clear();
    }

    /// The patterns are read again each time.
    fn openPattern(self: *Cue, gpa: std.mem.Allocator) !void {
        self.closePattern(gpa);
        self.load_error = null;
        self.user = if (self.env.patterns_path.len == 0) blk: {
            self.load_error = error.NoConfigFolder;
            break :blk .init(gpa);
        } else user_patterns.UserPatterns.load(gpa, self.env.io, self.env.patterns_path) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            self.load_error = err;
            break :blk .init(gpa);
        };
        try self.reloadPresets(gpa, null);
        self.modal = .pattern;
    }

    fn closePattern(self: *Cue, gpa: std.mem.Allocator) void {
        gpa.free(self.presets);
        gpa.free(self.preset_names);
        self.presets = &.{};
        self.preset_names = &.{};
        if (self.user) |*u| u.deinit();
        self.user = null;
        if (self.modal) |m| switch (m) {
            .pattern, .pattern_save, .pattern_delete => self.modal = null,
            else => {},
        };
    }

    fn reloadPresets(self: *Cue, gpa: std.mem.Allocator, select: ?[]const u8) !void {
        gpa.free(self.presets);
        gpa.free(self.preset_names);
        self.presets = &.{};
        self.preset_names = &.{};
        self.presets = try self.user.?.all(gpa);
        self.preset_names = try gpa.alloc([]const u8, self.presets.len);
        var chosen: usize = 0;
        for (self.presets, self.preset_names, 0..) |p, *n, i| {
            n.* = p.name;
            if (select) |s| if (chosen == 0 and std.ascii.eqlIgnoreCase(p.name, s)) {
                chosen = i;
            };
        }
        self.pattern.preset.selected = chosen;
        try self.pattern.pattern.editor.set(gpa, self.presets[chosen].pattern);
    }

    fn selectedPreset(self: *const Cue) cue.patterns.Pattern {
        return self.presets[@min(self.pattern.preset.selected, self.presets.len - 1)];
    }

    fn showPattern(self: *Cue, ui: *Ui, gpa: std.mem.Allocator, m: Modal) !void {
        const preview = try self.session.preview(self.frame_arena.allocator(), self.pattern.pattern.editor.text.items);
        const can_delete = self.user.?.isUser(self.selectedPreset().name);
        const action = try pattern_dialog.patternDialog(ui, gpa, &self.pattern, self.preset_names, &cue.patterns.tokens, preview, can_delete);
        switch (m) {
            .pattern => if (action) |a| switch (a) {
                .preset_changed => try self.pattern.pattern.editor.set(gpa, self.selectedPreset().pattern),
                .apply => {
                    // After the dialog: this frame's typing may have moved the text.
                    try self.session.applyPattern(self.pattern.pattern.editor.text.items);
                    self.closePattern(gpa);
                },
                .cancel => self.closePattern(gpa),
                .save => self.modal = .pattern_save,
                .delete => self.modal = .pattern_delete,
            },
            .pattern_save => {
                const result = try prompt.prompt(ui, gpa, &self.save_prompt, "Save as preset", "Keeps this pattern for other albums.", "Name") orelse return;
                self.modal = .pattern;
                switch (result) {
                    .cancel => {},
                    .ok => |name| if (!strings.isBlank(name)) try self.savePattern(gpa, name),
                }
            },
            .pattern_delete => {
                const name = self.selectedPreset().name;
                const yes = message.confirm(ui, Ui.id(&self.preset_names), "Delete preset?", self.print("\"{s}\" will be gone for good.", .{name}), "Delete") orelse return;
                self.modal = .pattern;
                if (yes) try self.deletePattern(gpa, name);
            },
            else => unreachable,
        }
    }

    fn savePattern(self: *Cue, gpa: std.mem.Allocator, name: []const u8) !void {
        if (self.load_error) |err| return self.notice.alert(gpa, "Could not save pattern: {s}", .{@errorName(err)});
        const user = &self.user.?;
        user.put(name, self.pattern.pattern.editor.text.items) catch |err| switch (err) {
            error.Required => return self.notice.alert(gpa, "Could not save pattern: {s}", .{user_patterns.required_message}),
            else => return err,
        };
        user.save(self.env.io, self.env.patterns_path) catch |err| {
            return self.notice.alert(gpa, "Could not save pattern: {s}", .{@errorName(err)});
        };
        try self.reloadPresets(gpa, strings.trim(name));
    }

    fn deletePattern(self: *Cue, gpa: std.mem.Allocator, name: []const u8) !void {
        if (self.load_error) |err| return self.notice.alert(gpa, "Could not delete pattern: {s}", .{@errorName(err)});
        const user = &self.user.?;
        if (user.remove(name)) {
            user.save(self.env.io, self.env.patterns_path) catch |err| {
                return self.notice.alert(gpa, "Could not delete pattern: {s}", .{@errorName(err)});
            };
        }
        try self.reloadPresets(gpa, null);
    }

    fn print(self: *Cue, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.frame_arena.allocator(), fmt, args) catch "";
    }

    fn cell(ctx: *anyopaque, row: usize, col: usize) table_zig.Cell {
        const self: *Cue = @ptrCast(@alignCast(ctx));
        const r = self.session.rows.items[row];
        const buf = self.frame_arena.allocator().alloc(u8, 32) catch return .{ .text = "" };
        return switch (col) {
            0 => .{ .text = std.fmt.bufPrint(buf, "{d}", .{r.track.number}) catch "" },
            1 => .{ .text = r.track.title },
            2 => .{ .text = r.track.artist },
            3 => .{ .text = r.output_name },
            4 => .{ .text = names.fileName(r.source) },
            5 => .{ .text = session_zig.formatSeconds(buf, r.track.start) },
            6 => .{ .text = session_zig.durationText(buf, r.track) },
            else => shared.statusCell(r.state, buf),
        };
    }
};

fn isCue(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(names.fileName(path), ".cue");
}

fn freeWaiting(gpa: std.mem.Allocator, w: Waiting) void {
    var parsed = w.parsed;
    parsed.deinit();
    gpa.free(w.cue);
    gpa.free(w.why);
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;

fn sheet(comptime audio: []const u8) []const u8 {
    return "PERFORMER \"Artist\"\nTITLE \"Album\"\nFILE \"" ++ audio ++ "\" WAVE\n" ++
        "  TRACK 01 AUDIO\n    TITLE \"One\"\n    INDEX 01 00:00:00\n" ++
        "  TRACK 02 AUDIO\n    TITLE \"Two\"\n    INDEX 01 03:20:00\n";
}

const Harness = @import("testing.zig").Harness(Cue);

fn open(h: *Harness) !void {
    const f: Fixture = try .init(&.{ "a.flac", "b.wav", "notes.txt" });
    h.init(f, undefined);
    h.p = .init(testing.allocator, .{ .io = testing.io, .trash = @import("testing.zig").trash, .patterns_path = h.f.path("config/filename-patterns.zon"), .ffmpeg_missing = "FFmpeg is missing." });
    try h.write("a.cue", sheet("a.flac"));
    try h.write("b_side.cue", sheet("b.wav"));
    try h.write("lost.cue", sheet("gone.flac"));
}

test "a dropped CUE file fills the table and the output folder" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.run();
    try testing.expect(h.drawn("Drop CUE files here, or click to add them"));
    try h.give(request.dropped, &.{ "a.cue", "notes.txt" });

    for ([_][]const u8{ "2 tracks", "a.flac", "01 - One.flac", "3:20", "Until end", "Waiting", "Split 2 tracks", h.f.root }) |s| try testing.expect(h.drawn(s));
    try testing.expect(h.drawn("Skipped 1 file (not a CUE file, or already in the list): notes.txt"));
}

test "a CUE file without its audio asks for it, and says so when skipped" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.give(request.dropped, &.{ "lost.cue", "a.cue" });
    try testing.expectEqual(audio_tag, h.p.request.?.pick.tag);
    try testing.expect(std.mem.startsWith(u8, h.p.shown().text, "Choose the audio file for lost.cue."));
    try h.give(audio_tag, &.{});
    try testing.expect(std.mem.startsWith(u8, h.p.shown().text, "Skipped lost.cue: "));
    try testing.expect(h.drawn("2 tracks"));
}

test "a broken patterns file is never overwritten" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.f.tmp.dir.createDirPath(testing.io, "config");
    try h.write("config/filename-patterns.zon", "not zon");
    try h.give(request.dropped, &.{"a.cue"});

    try h.click("File names\u{2026}");
    try h.click("Save as preset\u{2026}");
    try h.p.save_prompt.field.editor.set(testing.allocator, "Mine");
    try h.click("OK");
    try testing.expect(h.p.notice.details);
    try testing.expect(std.mem.startsWith(u8, h.p.notice.shown().text, "Could not save pattern: "));
    try testing.expectEqualStrings("not zon", try h.f.read("config/filename-patterns.zon"));
}

test "a token button adds its token to the pattern" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.give(request.dropped, &.{"a.cue"});
    try h.click("File names\u{2026}");
    try h.click("Artist");
    try h.click("Apply");
    try testing.expectEqualStrings("01 - OneArtist.flac", h.p.session.rows.items[0].output_name);
}

/// The first CUE file's tracks end as `statuses` say.
fn endSplit(h: *Harness, statuses: [2]batch.Status, outcome: split.Outcome) !void {
    batch.start(h.p.session.rows.items);
    h.p.splitting = true;
    for (statuses, 0..) |status, i| {
        h.p.jobs.post(.{ .status = .{ .index = i, .status = status, .why = try testing.allocator.dupe(u8, if (status == .failed) "boom" else "") } });
    }
    h.p.jobs.post(.{ .finished = outcome });
    try h.p.poll(testing.allocator);
    try h.run();
}

test "originals stay unless asked, and a CUE file added meanwhile always does" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.give(request.dropped, &.{"a.cue"});
    try endSplit(&h, .{ .completed, .completed }, .done);
    try testing.expect(h.drawn("Split 2 tracks."));
    try testing.expect(fs.isFile(testing.io, h.f.path("a.cue")));

    batch.restart(h.p.session.rows.items);
    h.p.trash_originals = true;
    batch.start(h.p.session.rows.items);
    try h.give(request.dropped, &.{"b_side.cue"});
    h.p.splitting = true;
    for (0..2) |i| h.p.jobs.post(.{ .status = .{ .index = i, .status = .completed, .why = &.{} } });
    h.p.jobs.post(.{ .finished = .done });
    try h.p.poll(testing.allocator);
    for ([_][]const u8{ "a.cue", "a.flac" }) |name| try testing.expect(!fs.isFile(testing.io, h.f.path(name)));
    for ([_][]const u8{ "b_side.cue", "b.wav" }) |name| try testing.expect(fs.isFile(testing.io, h.f.path(name)));
}

test "a failed track says why, and keeps the originals" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.p.trash_originals = true;
    try h.give(request.dropped, &.{"a.cue"});
    try endSplit(&h, .{ .completed, .failed }, .{ .failed = try testing.allocator.dupe(u8, "boom") });
    try testing.expect(h.drawn("Split 1 of 2 tracks. 1 failed: select it to see why."));
    try h.click("Failed");
    try testing.expect(h.drawn("Track 2: boom"));
    try testing.expect(fs.isFile(testing.io, h.f.path("a.flac")));
}
