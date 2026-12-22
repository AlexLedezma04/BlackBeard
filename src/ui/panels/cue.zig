//! The CUE Splitter panel. A load is a queue: the next CUE file loads only when
//! no alert is open and no audio picker is waiting.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const Rect = canvas_zig.Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const button = @import("../widgets/button.zig");
const checkbox = @import("../widgets/checkbox.zig");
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
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const fs = @import("../../fs/root.zig");
const strings = @import("../../text/strings.zig");
const names = @import("../../text/names.zig");

const browse_tag = 1;
const audio_tag = 2;
const output_tag = 3;

const cue_filters = [_]request.Filter{.{ .name = "CUE Files", .pattern = "cue" }};
const audio_filters = [_]request.Filter{
    .{ .name = "Audio Files", .pattern = "wav;flac;ape;mp3;ogg;m4a;dsf;dff;aob;mlp;aiff;aif" },
    .{ .name = "All Files", .pattern = "*" },
};

const placeholder = "No CUE file loaded. Select a CUE file to see tracks.";
const mark = "\u{2713}";
const green: theme.Color = .hex(0x008000);
const table_min_h = 250;
const table_max_h = 400;
const start_w = 180;
const bottom_gap = 20;

const Action = enum { browse_cue, batch_rename, pattern, browse_output, clear, start };
const buttons = shared.Buttons(Action);

/// Pattern Save and Delete open over the pattern dialog.
const Modal = enum { confirm_clear, batch_rename, pattern, pattern_save, pattern_delete };

/// A CUE file whose audio was not found, while the audio picker is open.
const Waiting = struct {
    cue: []u8,
    parsed: cue.parser.Parsed,
    why: []u8,
};

const Msg = union(enum) {
    status: struct { index: usize, status: split.Status },
    finished: split.Outcome,

    pub fn deinit(self: Msg, gpa: std.mem.Allocator) void {
        if (self == .finished) self.finished.deinit(gpa);
    }
};

pub const Cue = struct {
    env: Env,
    session: session_zig.Session,
    jobs: Jobs(Msg),
    frame_arena: std.heap.ArenaAllocator,
    delete_originals: bool = true,
    columns: [8]table_zig.Column = .{
        .{ .title = "#", .width = 50, .min_width = 40 },
        .{ .title = "Title", .width = 260, .min_width = 100 },
        .{ .title = "Artist", .width = 180, .min_width = 80 },
        .{ .title = "Output Filename", .width = 260, .min_width = 130, .editable = true },
        .{ .title = "Source", .width = 80, .min_width = 64 },
        .{ .title = "Start", .width = 80, .min_width = 56 },
        .{ .title = "Duration", .width = 80, .min_width = 76 },
        .{ .title = "Status", .width = 100, .min_width = 70 },
    },
    table: table_zig.Table = .{ .columns = &.{}, .fill = true },

    pending: std.ArrayList([]u8) = .empty,
    first_cue: ?[]u8 = null,
    waiting: ?Waiting = null,

    alerts: shared.Alerts = .{},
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
    split_count: usize = 0,
    split_dir: []u8 = &.{},
    /// Delete originals takes only these, never a CUE file loaded during the split.
    split_sources: []split.Source = &.{},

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
        self.alerts.deinit(gpa);
        self.pending.deinit(gpa);
        gpa.free(self.split_dir);
        gpa.free(self.split_sources);
        self.location.free(gpa);
        self.session.deinit();
        self.table.deinit(gpa);
        self.find_replace.deinit(gpa);
        self.pattern.deinit(gpa);
        self.save_prompt.deinit(gpa);
        self.frame_arena.deinit();
    }

    pub fn receive(self: *Cue, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        if (tag != request.dropped) self.location.free(gpa);
        switch (tag) {
            request.dropped => {
                var cues: std.ArrayList([]const u8) = .empty;
                defer cues.deinit(gpa);
                for (paths) |p| if (isCue(p)) try cues.append(gpa, p);
                if (cues.items.len == 0) return self.alerts.say(gpa, "No CUE Files", "No .cue files found in dropped items", .{});
                try self.load(gpa, cues.items);
            },
            browse_tag => if (paths.len > 0) try self.load(gpa, paths),
            audio_tag => {
                const w = self.waiting orelse return;
                self.waiting = null;
                defer freeWaiting(gpa, w);
                if (paths.len == 0) return self.alerts.say(gpa, "No Audio File", "Skipped CUE file '{s}': {s}", .{ names.fileName(w.cue), w.why });
                try self.added(gpa, w.cue, paths[0], w.parsed);
            },
            output_tag => if (paths.len > 0) try self.session.setOutputDir(paths[0]),
            else => {},
        }
    }

    pub fn poll(self: *Cue, gpa: std.mem.Allocator) !void {
        while (self.jobs.take()) |msg| {
            defer msg.deinit(gpa);
            switch (msg) {
                .status => |s| if (s.index < self.session.rows.items.len) {
                    self.session.rows.items[s.index].status = s.status;
                },
                .finished => |outcome| try self.finished(gpa, outcome),
            }
        }
    }

    /// Returns the page's height, which can be more than `area` has.
    pub fn frame(self: *Cue, ui: *Ui, gpa: std.mem.Allocator, area: Rect) !f32 {
        _ = self.frame_arena.reset(.retain_capacity);
        try self.advance(gpa);

        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const lab_h = c.lineHeight(.label);
        const x = area.x + theme.metrics.page_pad_x;
        const w = @max(0, area.w - 2 * theme.metrics.page_pad_x);
        var y = area.y + theme.metrics.page_pad_y;
        const rows = self.session.rows.items.len;
        const idle = !self.splitting;

        shared.heading(ui, x, &y, w, "Cue Splitter", "Split audio files using CUE sheets. The audio file must be in the same directory as the CUE file.");

        formLabel(ui, x, &y, w, "CUE File");
        var bx = x;
        if (buttons.push(ui, self, .browse_cue, &bx, y, "Browse...", .primary, idle)) {
            self.request = .{ .pick = .{ .tag = browse_tag, .many = true, .filters = &cue_filters } };
        }
        y += ctl_h + 16;

        formLabel(ui, x, &y, w, "Audio File (auto-detected)");
        const summary = self.session.audioSummary(try self.frame_arena.allocator().alloc(u8, 64));
        const mark_w = c.measure(mark, .h2);
        shared.shownField(ui, .{ .x = x, .y = y, .w = @max(0, w - mark_w - 12), .h = ctl_h }, summary, "Will be auto-detected from CUE file", theme.text_secondary);
        if (summary.len > 0) {
            const mr: Rect = .{ .x = x + w - mark_w, .y = y, .w = mark_w, .h = ctl_h };
            c.text(mr.x, common.textY(c, mr, .h2), mark, .h2, green);
        }
        y += ctl_h + 16;

        const head: Rect = .{ .x = x, .y = y, .w = w, .h = ctl_h };
        c.text(x, common.textY(c, head, .section), "Tracks", .section, theme.text_primary);
        const count = self.print("{d} {s}", .{ rows, if (rows == 1) "track" else "tracks" });
        c.text(x + c.measure("Tracks", .section) + 8, common.textY(c, head, .body), count, .body, theme.text_count);
        const pattern_w = button.size(c, "Set Filename Pattern")[0];
        const rename_w = button.size(c, "Batch Rename...")[0];
        var rx = x + w - pattern_w - 8 - rename_w;
        if (buttons.push(ui, self, .batch_rename, &rx, y, "Batch Rename...", .secondary, true)) self.openBatchRename(gpa);
        if (buttons.push(ui, self, .pattern, &rx, y, "Set Filename Pattern", .secondary, rows > 0)) try self.openPattern(gpa);
        y += ctl_h + 12;

        const check_h = checkbox.size(c, "")[1];
        const below = 16 + lab_h + 8 + ctl_h + 28 + check_h + 28 + ctl_h + 28 + bottom_gap + theme.metrics.page_pad_y;
        const table_h = std.math.clamp(area.y + area.h - below - y, table_min_h, table_max_h);
        const table_r: Rect = .{ .x = x, .y = y, .w = w, .h = table_h };
        self.table.columns = &self.columns;
        if (try table_zig.table(ui, gpa, &self.table, table_r, .{ .ctx = self, .rows = rows, .cell = cell })) |edit| {
            if (edit.col == 3) try self.session.setOutputName(edit.row, edit.text);
        }
        if (rows == 0) shared.placeholder(ui, table_r, placeholder);
        y += table_h + 16;

        formLabel(ui, x, &y, w, "Output Directory");
        const browse_w = button.size(c, "Browse...")[0];
        shared.shownField(ui, .{ .x = x, .y = y, .w = @max(0, w - browse_w - 12), .h = ctl_h }, self.session.output_dir, "Select output folder", theme.text_primary);
        var ox = x + w - browse_w;
        if (buttons.push(ui, self, .browse_output, &ox, y, "Browse...", .primary, true)) self.pickOutput(gpa);
        y += ctl_h + 28;

        const check_text = "Delete original files after split";
        const cs = checkbox.size(c, check_text);
        _ = checkbox.checkbox(ui, Ui.id(&self.delete_originals), .{ .x = x, .y = y, .w = cs[0], .h = cs[1] }, &self.delete_originals, check_text);
        y += cs[1] + 28;

        const clear_w = button.size(c, "Clear All")[0];
        const run_w = @max(start_w, button.size(c, "Start Split")[0]);
        const ax = x + (w - (clear_w + 16 + run_w)) / 2;
        if (buttons.act(ui, self, .clear, .{ .x = ax, .y = y, .w = clear_w, .h = ctl_h }, "Clear All", .secondary, idle)) self.modal = .confirm_clear;
        if (buttons.act(ui, self, .start, .{ .x = ax + clear_w + 16, .y = y, .w = run_w, .h = ctl_h }, "Start Split", .primary, idle and self.session.isReady())) {
            try self.start(gpa);
        }

        try self.showDialogs(ui, gpa);
        return y + ctl_h + theme.metrics.page_pad_y - area.y;
    }

    fn load(self: *Cue, gpa: std.mem.Allocator, paths: []const []const u8) !void {
        var any = false;
        for (paths) |p| {
            if (!isCue(p) or fs.stat(self.env.io, p) == null) continue;
            const copy = try gpa.dupe(u8, p);
            errdefer gpa.free(copy);
            if (self.first_cue == null) {
                self.first_cue = try gpa.dupe(u8, p);
            }
            try self.pending.append(gpa, copy);
            any = true;
        }
        if (!any) try self.alerts.say(gpa, "Invalid CUE Files", "No valid .cue files found", .{});
    }

    fn advance(self: *Cue, gpa: std.mem.Allocator) !void {
        while (!self.alerts.open() and self.waiting == null) {
            if (self.pending.items.len == 0) {
                const first = self.first_cue orelse return;
                defer gpa.free(first);
                self.first_cue = null;
                return self.session.finishLoad(self.env.io, first);
            }
            const path = self.pending.orderedRemove(0);
            defer gpa.free(path);
            try self.loadOne(gpa, path);
        }
    }

    fn loadOne(self: *Cue, gpa: std.mem.Allocator, path: []const u8) !void {
        const name = names.fileName(path);
        const text = cue.read.read(gpa, self.env.io, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.alerts.say(gpa, self.print("Error Loading {s}", .{name}), "Failed to load: {s}", .{@errorName(err)}),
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
        try self.session.add(path, audio, parsed.tracks);
        if (parsed.warnings.len == 0) return;
        const text = try std.mem.join(gpa, "\n", parsed.warnings);
        defer gpa.free(text);
        try self.alerts.say(gpa, self.print("Parse Warnings \u{2014} {s}", .{names.fileName(path)}), "{s}", .{text});
    }

    fn cancelLoad(self: *Cue, gpa: std.mem.Allocator) void {
        for (self.pending.items) |p| gpa.free(p);
        self.pending.clearRetainingCapacity();
        if (self.first_cue) |f| gpa.free(f);
        self.first_cue = null;
        if (self.waiting) |w| freeWaiting(gpa, w);
        self.waiting = null;
    }

    fn pickAudio(self: *Cue, gpa: std.mem.Allocator, cue_path: []const u8) void {
        self.request = .{ .pick = .{ .tag = audio_tag, .filters = &audio_filters, .location = self.location.set(gpa, self.env.io, std.fs.path.dirname(cue_path) orelse "") } };
    }

    fn pickOutput(self: *Cue, gpa: std.mem.Allocator) void {
        const first = if (self.session.sources.items.len > 0) self.session.sources.items[0].cue else "";
        self.request = .{ .pick = .{ .tag = output_tag, .folder = true, .location = self.location.set(gpa, self.env.io, std.fs.path.dirname(first) orelse "") } };
    }

    fn start(self: *Cue, gpa: std.mem.Allocator) !void {
        const tools = self.env.ffmpeg orelse return self.alerts.say(gpa, "Error", "{s}", .{self.env.ffmpeg_missing});
        const items = try self.session.splitItems(gpa);
        var job_items = true;
        defer if (job_items) gpa.free(items);
        const out_dir = try gpa.dupe(u8, self.session.output_dir);
        defer if (job_items) gpa.free(out_dir);
        gpa.free(self.split_dir);
        self.split_dir = &.{};
        self.split_dir = try gpa.dupe(u8, self.session.output_dir);
        self.jobs.start(splitJob, .{ self, gpa, tools, out_dir, items }) catch |err| {
            return self.alerts.say(gpa, "Error", "An error occurred: {s}", .{@errorName(err)});
        };
        job_items = false;
        self.split_count = items.len;
        gpa.free(self.split_sources);
        self.split_sources = &.{};
        self.split_sources = try self.session.originals(gpa);
        self.splitting = true;
    }

    /// Owns `out_dir` and `items`; the strings live in the session.
    fn splitJob(self: *Cue, gpa: std.mem.Allocator, tools: split.Tools, out_dir: []u8, items: []split.Item) error{Canceled}!void {
        defer {
            gpa.free(out_dir);
            gpa.free(items);
        }
        const sink: split.Sink = .{ .ctx = self, .status = postStatus };
        const outcome = split.split(gpa, self.jobs.io, tools, out_dir, items, sink) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            // Out of memory, an empty message still ends the split.
            const why: []u8 = gpa.dupe(u8, @errorName(err)) catch &[_]u8{};
            self.jobs.post(.{ .finished = .{ .failed = why } });
            return;
        };
        self.jobs.post(.{ .finished = outcome });
    }

    fn postStatus(ctx: *anyopaque, index: usize, status: split.Status) void {
        const self: *Cue = @ptrCast(@alignCast(ctx));
        self.jobs.post(.{ .status = .{ .index = index, .status = status } });
    }

    fn finished(self: *Cue, gpa: std.mem.Allocator, outcome: split.Outcome) !void {
        self.splitting = false;
        switch (outcome) {
            .failed => |why| try self.alerts.say(gpa, "Error", "An error occurred: {s}", .{why}),
            .done => {
                if (self.delete_originals) {
                    const failed = try split.deleteOriginals(gpa, self.env.io, self.split_sources);
                    defer gpa.free(failed);
                    if (failed.len > 0) {
                        const list = try std.mem.join(gpa, "\n", failed);
                        defer gpa.free(list);
                        try self.alerts.say(gpa, "Cleanup", "Could not delete some files:\n{s}", .{list});
                    }
                }
                try self.alerts.say(gpa, "Success", "Successfully split {d} tracks!\n\nOutput: {s}", .{ self.split_count, self.split_dir });
            },
        }
    }

    fn showDialogs(self: *Cue, ui: *Ui, gpa: std.mem.Allocator) !void {
        if (self.modal) |m| try self.showModal(ui, gpa, m);
        self.alerts.show(ui, gpa);
    }

    fn showModal(self: *Cue, ui: *Ui, gpa: std.mem.Allocator, m: Modal) !void {
        const id = Ui.id(&self.modal);
        switch (m) {
            .confirm_clear => {
                const yes = message.confirm(ui, id, "Clear All", "Clear all loaded tracks, selected files, and output settings?") orelse return;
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
                        try self.alerts.say(gpa, "Batch Rename", "Updated {d} track name(s).", .{n});
                    },
                }
            },
            .pattern, .pattern_save, .pattern_delete => try self.showPattern(ui, gpa, m),
        }
    }

    fn openBatchRename(self: *Cue, gpa: std.mem.Allocator) void {
        if (self.session.rows.items.len == 0) {
            self.alerts.say(gpa, "No Tracks", "Load a CUE file first.", .{}) catch {};
            return;
        }
        self.find_replace.deinit(gpa);
        self.find_replace = .{};
        self.modal = .batch_rename;
    }

    fn clearAll(self: *Cue, gpa: std.mem.Allocator) void {
        self.cancelLoad(gpa);
        self.session.clear();
        self.table.selected.unsetAll();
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
        const action = try pattern_dialog.patternDialog(ui, gpa, &self.pattern, self.preset_names, preview, can_delete);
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
                const result = try prompt.prompt(ui, gpa, &self.save_prompt, "Save Pattern", "Save This Pattern As", "Preset name:") orelse return;
                self.modal = .pattern;
                switch (result) {
                    .cancel => {},
                    .ok => |name| if (!strings.isBlank(name)) try self.savePattern(gpa, name),
                }
            },
            .pattern_delete => {
                const name = self.selectedPreset().name;
                const question = self.print("Delete preset '{s}'?", .{name});
                const yes = message.confirm(ui, Ui.id(&self.preset_names), "Confirmation", question) orelse return;
                self.modal = .pattern;
                if (yes) try self.deletePattern(gpa, name);
            },
            else => unreachable,
        }
    }

    fn savePattern(self: *Cue, gpa: std.mem.Allocator, name: []const u8) !void {
        if (self.load_error) |err| return self.alerts.say(gpa, "Error", "Could not save pattern: {s}", .{@errorName(err)});
        const user = &self.user.?;
        user.put(name, self.pattern.pattern.editor.text.items) catch |err| switch (err) {
            error.Required => return self.alerts.say(gpa, "Error", "Could not save pattern: {s}", .{user_patterns.required_message}),
            else => return err,
        };
        user.save(self.env.io, self.env.patterns_path) catch |err| {
            return self.alerts.say(gpa, "Error", "Could not save pattern: {s}", .{@errorName(err)});
        };
        try self.reloadPresets(gpa, strings.trim(name));
    }

    fn deletePattern(self: *Cue, gpa: std.mem.Allocator, name: []const u8) !void {
        if (self.load_error) |err| return self.alerts.say(gpa, "Error", "Could not delete pattern: {s}", .{@errorName(err)});
        const user = &self.user.?;
        if (user.remove(name)) {
            user.save(self.env.io, self.env.patterns_path) catch |err| {
                return self.alerts.say(gpa, "Error", "Could not delete pattern: {s}", .{@errorName(err)});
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
            4 => .{ .text = r.label },
            5 => .{ .text = session_zig.formatSeconds(buf, r.track.start) },
            6 => .{ .text = session_zig.durationText(buf, r.track) },
            else => .{ .text = r.status.text(), .color = statusColor(r.status) },
        };
    }
};

pub fn statusColor(status: split.Status) theme.Color {
    return switch (status) {
        .pending => theme.status_pending,
        .processing => theme.status_info,
        .done => theme.status_done,
        .failed => theme.status_failed,
    };
}

fn formLabel(ui: *Ui, x: f32, y: *f32, w: f32, text: []const u8) void {
    shared.line(ui, x, y, w, text, .label, theme.text_primary);
    y.* += 8;
}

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
    h.p = .init(testing.allocator, .{ .io = testing.io, .patterns_path = h.f.path("config/filename-patterns.zon"), .ffmpeg_missing = "FFmpeg is missing." });
    try h.write("a.cue", sheet("a.flac"));
    try h.write("b_side.cue", sheet("b.wav"));
    try h.write("lost.cue", sheet("gone.flac"));
}

test "a dropped CUE file fills the table, the audio field and the output folder" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.give(request.dropped, &.{ "a.cue", "notes.txt" });

    try testing.expect(h.drawn("2 tracks"));
    try testing.expect(h.drawn("a.flac"));
    try testing.expect(h.drawn(mark));
    try testing.expect(h.drawn("1 - One.flac"));
    try testing.expect(h.drawn("3:20"));
    try testing.expect(h.drawn("Until end"));
    try testing.expect(h.drawn("Pending"));
    try testing.expectEqualStrings(h.f.root, h.p.session.output_dir);
    try testing.expect(h.drawn(h.f.root));
    try testing.expect(h.p.session.isReady());
}

test "a broken patterns file is never overwritten" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.f.tmp.dir.createDirPath(testing.io, "config");
    try h.write("config/filename-patterns.zon", "not zon");
    try h.give(request.dropped, &.{"a.cue"});

    try h.click("Set Filename Pattern");
    try h.click("Save This Pattern As...");
    try h.p.save_prompt.field.editor.set(testing.allocator, "Mine");
    try h.click("OK");
    try testing.expect(h.p.alerts.items.items.len == 1);
    try testing.expect(std.mem.startsWith(u8, h.p.alerts.items.items[0].text, "Could not save pattern: "));
    try testing.expectEqualStrings("not zon", try h.f.read("config/filename-patterns.zon"));
}

test "a split's messages: statuses, then cleanup and the summary" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.give(request.dropped, &.{"a.cue"});
    h.p.splitting = true;
    h.p.split_count = 2;
    h.p.split_dir = try testing.allocator.dupe(u8, "/out");
    h.p.split_sources = try h.p.session.originals(testing.allocator);
    try h.give(request.dropped, &.{"b_side.cue"});

    h.p.jobs.post(.{ .status = .{ .index = 0, .status = .done } });
    h.p.jobs.post(.{ .status = .{ .index = 1, .status = .failed } });
    h.p.jobs.post(.{ .finished = .done });
    try h.p.poll(testing.allocator);
    try h.run();

    try testing.expect(!h.p.splitting);
    try testing.expectEqual(split.Status.done, h.p.session.rows.items[0].status);
    try testing.expectEqual(split.Status.failed, h.p.session.rows.items[1].status);
    try testing.expect(fs.stat(testing.io, h.f.path("a.cue")) == null);
    try testing.expect(fs.stat(testing.io, h.f.path("a.flac")) == null);
    try testing.expect(fs.isFile(testing.io, h.f.path("b_side.cue")));
    try testing.expect(fs.isFile(testing.io, h.f.path("b.wav")));
    try testing.expectEqual(@as(usize, 1), h.p.alerts.items.items.len);
    try testing.expectEqualStrings("Success", h.p.alerts.items.items[0].title);
    try testing.expectEqualStrings("Successfully split 2 tracks!\n\nOutput: /out", h.p.alerts.items.items[0].text);
}

test "a failed split shows its error" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.p.splitting = true;
    h.p.jobs.post(.{ .finished = .{ .failed = try testing.allocator.dupe(u8, "Failed to split track 1 from a.flac: boom") } });
    try h.p.poll(testing.allocator);
    try h.run();
    try testing.expect(!h.p.splitting);
    try testing.expectEqualStrings("An error occurred: Failed to split track 1 from a.flac: boom", h.p.alerts.items.items[0].text);
}
