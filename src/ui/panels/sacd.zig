//! The SACD Extractor panel. The probe and the extraction run as jobs.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const Rect = canvas_zig.Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const label = @import("../widgets/label.zig");
const button = @import("../widgets/button.zig");
const checkbox = @import("../widgets/checkbox.zig");
const combo = @import("../widgets/combo.zig");
const Env = @import("env.zig").Env;
const shared = @import("shared.zig");
const FormatSettings = @import("format_settings.zig").FormatSettings;
const request = @import("../../app/request.zig");
const sacd = @import("../../domains/sacd/root.zig");
const convert = @import("../../domains/convert/root.zig");
const Jobs = @import("../../jobs/jobs.zig").Jobs;
const fs = @import("../../fs/root.zig");

const browse_tag = 1;
const output_tag = 2;

const iso_filters = [_]request.Filter{
    .{ .name = "SACD ISO Files", .pattern = "iso" },
    .{ .name = "All Files", .pattern = "*" },
};

const select_text = "Select an SACD ISO file to begin.";
const both_modes = [_][]const u8{ "STEREO", "MULTICHANNEL", "BOTH" };
const stereo_modes = [_][]const u8{"STEREO"};
const multichannel_modes = [_][]const u8{"MULTICHANNEL"};
const mode_max_w = 400;
const convert_text = "Convert extracted files";
/// Whole fractions of DSD's rate, in a format that holds every channel.
const default_config: convert.config.Config = .{ .format = .flac, .sample_rate = 88200, .bit_depth = 24 };

const Action = enum { select, browse_output, extract, cancel, clear };
const buttons = shared.Buttons(Action);

/// What to do with the extracted files.
const Conversion = struct { tools: convert.service.Tools, config: convert.config.Config };

const Msg = union(enum) {
    /// `gen` names the ISO it is for.
    probed: struct { gen: u32, result: sacd.probe.Result },
    /// Owned.
    status: []u8,
    extracted: struct { outcome: sacd.extract.Outcome, converted: ?sacd.convert.Outcome = null },

    pub fn deinit(self: Msg, gpa: std.mem.Allocator) void {
        switch (self) {
            .probed => |p| p.result.deinit(gpa),
            .status => |s| gpa.free(s),
            .extracted => |e| {
                e.outcome.deinit(gpa);
                if (e.converted) |o| o.deinit(gpa);
            },
        }
    }
};

pub const Sacd = struct {
    env: Env,
    jobs: Jobs(Msg),
    alerts: shared.Alerts = .{},
    location: shared.PickLocation = .{},
    /// Owned.
    iso: ?[]u8 = null,
    /// Counts the ISOs selected: a probe's result for an earlier one is dropped.
    gen: u32 = 0,
    /// Set once the probe found SACD areas.
    areas: ?sacd.probe.Areas = null,
    mode: combo.Combo = .{},
    convert: bool = false,
    settings: FormatSettings = .{ .has_channels = false },
    config: convert.config.Config = default_config,
    output_dir: std.ArrayList(u8) = .empty,
    status: std.ArrayList(u8) = .empty,
    status_kind: label.Status = .info,
    extracting: bool = false,
    frame_arena: std.heap.ArenaAllocator,
    request: ?request.Request = null,

    pub fn init(gpa: std.mem.Allocator, env: Env) Sacd {
        var self: Sacd = .{ .env = env, .jobs = .init(gpa, env.io, env.wake), .frame_arena = .init(gpa) };
        self.settings.show(self.config);
        self.output_dir.appendSlice(gpa, env.home_dir) catch {};
        self.status.appendSlice(gpa, select_text) catch {};
        return self;
    }

    pub fn deinit(self: *Sacd, gpa: std.mem.Allocator) void {
        self.jobs.deinit();
        self.alerts.deinit(gpa);
        self.location.free(gpa);
        if (self.iso) |p| gpa.free(p);
        self.output_dir.deinit(gpa);
        self.status.deinit(gpa);
        self.frame_arena.deinit();
    }

    /// An ISO (the first of a drop), or the output folder.
    pub fn receive(self: *Sacd, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        if (tag != request.dropped) self.location.free(gpa);
        switch (tag) {
            request.dropped => {
                for (paths) |p| {
                    if (std.ascii.endsWithIgnoreCase(std.fs.path.basename(p), ".iso")) return self.select(gpa, p);
                }
                try self.alerts.say(gpa, "Invalid File", "Drop an SACD ISO file (.iso).", .{});
            },
            browse_tag => if (paths.len > 0) try self.select(gpa, paths[0]),
            output_tag => if (paths.len > 0) try setText(gpa, &self.output_dir, paths[0]),
            else => {},
        }
    }

    fn select(self: *Sacd, gpa: std.mem.Allocator, path: []const u8) !void {
        if (self.extracting) return;
        const copy = try gpa.dupe(u8, path);
        if (self.iso) |p| gpa.free(p);
        self.iso = copy;
        if (std.fs.path.dirname(copy)) |dir| {
            if (fs.isDir(self.env.io, dir)) try setText(gpa, &self.output_dir, dir);
        }
        self.areas = null;
        self.gen +%= 1;
        const exe = self.env.sacd_extract orelse return self.setStatus(gpa, .err, "{s}", .{self.env.sacd_missing});
        const iso = try gpa.dupe(u8, copy);
        errdefer gpa.free(iso);
        try self.jobs.start(probeJob, .{ self, gpa, self.gen, exe, iso });
    }

    fn probeJob(self: *Sacd, gpa: std.mem.Allocator, gen: u32, exe: []const u8, iso: []u8) error{Canceled}!void {
        defer gpa.free(iso);
        const result = sacd.probe.probe(gpa, self.jobs.io, exe, iso, self.env.temp_dir) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => sacd.probe.Result{ .failed = gpa.dupe(u8, @errorName(err)) catch &[_]u8{} },
        };
        self.jobs.post(.{ .probed = .{ .gen = gen, .result = result } });
    }

    fn extractJob(self: *Sacd, gpa: std.mem.Allocator, exe: []const u8, iso: []u8, out: []u8, mode: sacd.extract.ChannelMode, conversion: ?Conversion) error{Canceled}!void {
        defer {
            gpa.free(iso);
            gpa.free(out);
        }
        const sink: sacd.extract.Sink = .{ .ctx = self, .status = struct {
            fn status(ctx: *anyopaque, text: []const u8) void {
                const s: *Sacd = @ptrCast(@alignCast(ctx));
                s.jobs.post(.{ .status = s.jobs.mailbox.allocator.dupe(u8, text) catch return });
            }
        }.status };
        const outcome = sacd.extract.extract(gpa, self.jobs.io, exe, iso, out, mode, sink) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => sacd.extract.Outcome{ .failed = gpa.dupe(u8, @errorName(err)) catch &[_]u8{} },
        };
        const converted: ?sacd.convert.Outcome = if (conversion != null and outcome == .done)
            sacd.convert.convert(gpa, self.jobs.io, conversion.?.tools, conversion.?.config, outcome.done, sink) catch |err| {
                outcome.deinit(gpa);
                return err;
            }
        else
            null;
        self.jobs.post(.{ .extracted = .{ .outcome = outcome, .converted = converted } });
    }

    pub fn poll(self: *Sacd, gpa: std.mem.Allocator) !void {
        while (self.jobs.take()) |msg| {
            defer msg.deinit(gpa);
            switch (msg) {
                .probed => |p| if (p.gen == self.gen) try self.probed(gpa, p.result),
                .status => |s| try self.setStatus(gpa, .info, "{s}", .{s}),
                .extracted => |e| {
                    self.extracting = false;
                    switch (e.outcome) {
                        .done => |files| if (e.converted) |o| {
                            try self.setStatus(gpa, .info, "Extraction complete. {d} file(s), {d} converted.", .{ files.len, o.done });
                            if (o.failure) |why| try self.alerts.say(gpa, convert.service.conversion_error_title, "{s}", .{why});
                        } else try self.setStatus(gpa, .info, "Extraction complete. {d} file(s).", .{files.len}),
                        .failed => |why| {
                            try self.setStatus(gpa, .info, "Extraction failed: {s}", .{why});
                            try self.alerts.say(gpa, "Extraction Error", "{s}", .{why});
                        },
                    }
                },
            }
        }
    }

    fn probed(self: *Sacd, gpa: std.mem.Allocator, result: sacd.probe.Result) !void {
        switch (result) {
            .sacd => |areas| {
                self.areas = areas;
                self.mode = .{ .selected = modes(areas).len - 1 };
                try self.setStatus(gpa, .info, "SACD detected. Ready to extract.", .{});
            },
            .undetected => try self.setStatus(gpa, .err, "No SACD audio areas found in this image.", .{}),
            .failed => |why| {
                try self.setStatus(gpa, .info, "Probe failed: {s}", .{why});
                try self.alerts.say(gpa, "Probe Error", "Could not probe ISO: {s}", .{why});
            },
        }
    }

    fn extract(self: *Sacd, gpa: std.mem.Allocator) !void {
        const iso_path = self.iso orelse return self.alerts.say(gpa, "No ISO", "Select an SACD ISO file first.", .{});
        if (!fs.isDir(self.env.io, self.output_dir.items)) return self.alerts.say(gpa, "Invalid Output", "Select a valid output directory.", .{});
        const exe = self.env.sacd_extract orelse return;
        const conversion: ?Conversion = if (self.convert) .{
            .tools = self.env.ffmpeg orelse return self.alerts.say(gpa, "Error", "{s}", .{self.env.ffmpeg_missing}),
            .config = self.config,
        } else null;
        const mode = modeOf(modes(self.areas.?)[self.mode.selected]);
        const iso = try gpa.dupe(u8, iso_path);
        errdefer gpa.free(iso);
        const out = try gpa.dupe(u8, self.output_dir.items);
        errdefer gpa.free(out);
        try self.jobs.start(extractJob, .{ self, gpa, exe, iso, out, mode, conversion });
        self.extracting = true;
        try self.setStatus(gpa, .info, "Extracting SACD tracks...", .{});
    }

    /// Waits for the job, which deletes its temp folder.
    fn cancel(self: *Sacd, gpa: std.mem.Allocator) !void {
        self.jobs.cancel();
        while (self.jobs.take()) |msg| msg.deinit(gpa);
        self.extracting = false;
        try self.setStatus(gpa, .info, "Extraction cancelled.", .{});
    }

    fn clearAll(self: *Sacd, gpa: std.mem.Allocator) !void {
        if (self.extracting) return;
        if (self.iso) |p| gpa.free(p);
        self.iso = null;
        self.areas = null;
        self.gen +%= 1;
        try setText(gpa, &self.output_dir, self.env.home_dir);
        try self.setStatus(gpa, .info, select_text, .{});
    }

    fn setStatus(self: *Sacd, gpa: std.mem.Allocator, kind: label.Status, comptime fmt: []const u8, args: anytype) !void {
        self.status.clearRetainingCapacity();
        try self.status.print(gpa, fmt, args);
        self.status_kind = kind;
    }

    /// Returns the page's height, which can be more than `area` has.
    pub fn frame(self: *Sacd, ui: *Ui, gpa: std.mem.Allocator, area: Rect) !f32 {
        _ = self.frame_arena.reset(.retain_capacity);
        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const x = area.x + theme.metrics.page_pad_x;
        const w = @max(0, area.w - 2 * theme.metrics.page_pad_x);
        var y = area.y + theme.metrics.page_pad_y;

        shared.line(ui, x, &y, w, "SACD Extractor", .h2, theme.text_primary);
        y += 16;
        if (buttons.act(ui, self, .select, .{ .x = x, .y = y, .w = @max(120, button.size(c, "Select ISO")[0]), .h = ctl_h }, "Select ISO", .primary, true)) {
            self.request = .{ .pick = .{ .tag = browse_tag, .filters = &iso_filters } };
        }
        y += ctl_h + 16;

        if (self.areas) |areas| {
            y += 8;
            shared.line(ui, x, &y, w, "Selected:", .body, theme.text_primary);
            y += 8;
            self.row(ui, x, &y, w, "ISO:", std.fs.path.basename(self.iso.?));
            self.row(ui, x, &y, w, "Disc type:", "SACD");
            if (areas.stereo) self.row(ui, x, &y, w, "Stereo:", self.print("{d} tracks", .{areas.stereo_tracks}));
            if (areas.multichannel) self.row(ui, x, &y, w, "Multichannel:", self.print("{d} tracks", .{areas.multichannel_tracks}));
            separator(ui, x, &y, w);
            y += 16 - 8;
        }

        const status_h = c.lineHeight(.body);
        label.status(ui, .{ .x = x, .y = y, .w = w, .h = status_h }, self.status.items, self.status_kind);
        y += status_h + 16;

        const areas = self.areas orelse {
            self.alerts.show(ui, gpa);
            return y + theme.metrics.page_pad_y - area.y;
        };
        separator(ui, x, &y, w);
        y += 12 - 8;
        shared.line(ui, x, &y, w, "Extraction Settings", .h3, theme.text_primary);
        y += 12;
        separator(ui, x, &y, w);
        shared.line(ui, x, &y, w, "SACD Options", .body, theme.text_primary);
        y += 8;
        shared.line(ui, x, &y, w, "Channel Mode", .label, theme.text_primary);
        y += 8;
        _ = combo.combo(ui, &self.mode, .{ .x = x, .y = y, .w = @min(w, mode_max_w), .h = ctl_h }, modes(areas));
        y += ctl_h + 12;

        shared.line(ui, x, &y, w, "Output Directory", .label, theme.text_primary);
        y += 8;
        const browse_w = button.size(c, "Browse...")[0];
        shared.shownField(ui, .{ .x = x, .y = y, .w = @max(0, w - browse_w - 8), .h = ctl_h }, self.output_dir.items, "", theme.text_primary);
        if (buttons.act(ui, self, .browse_output, .{ .x = x + w - browse_w, .y = y, .w = browse_w, .h = ctl_h }, "Browse...", .primary, true)) {
            self.request = .{ .pick = .{ .tag = output_tag, .folder = true, .location = self.location.set(gpa, self.env.io, self.output_dir.items) } };
        }
        y += ctl_h + 12;

        const cs = checkbox.size(c, convert_text);
        _ = checkbox.checkbox(ui, Ui.id(&self.convert), .{ .x = x, .y = y, .w = cs[0], .h = cs[1] }, &self.convert, convert_text);
        y += cs[1] + 12;
        if (self.convert) {
            self.settings.frame(ui, x, &y, w, &self.config);
            y += 12;
        }

        var bx = x;
        if (buttons.act(ui, self, .extract, .{ .x = bx, .y = y, .w = 200, .h = ctl_h }, "Extract", .primary, !self.extracting)) try self.extract(gpa);
        bx += 200 + 12;
        if (self.extracting) {
            if (buttons.act(ui, self, .cancel, .{ .x = bx, .y = y, .w = 120, .h = ctl_h }, "Cancel", .secondary, true)) try self.cancel(gpa);
            bx += 120 + 12;
        }
        if (buttons.act(ui, self, .clear, .{ .x = bx, .y = y, .w = 120, .h = ctl_h }, "Clear All", .secondary, true)) try self.clearAll(gpa);

        self.alerts.show(ui, gpa);
        return y + ctl_h + theme.metrics.page_pad_y - area.y;
    }

    fn row(_: *Sacd, ui: *Ui, x: f32, y: *f32, w: f32, name: []const u8, value: []const u8) void {
        const c = ui.canvas;
        const h = c.lineHeight(.body);
        label.label(ui, .{ .x = x, .y = y.*, .w = w, .h = h }, name, .body, theme.text_primary);
        const vx = x + c.measure(name, .body) + 8;
        label.label(ui, .{ .x = vx, .y = y.*, .w = @max(0, x + w - vx), .h = h }, value, .body, theme.text_primary);
        y.* += h + 8;
    }

    fn print(self: *Sacd, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.frame_arena.allocator(), fmt, args) catch "";
    }
};

fn modes(areas: sacd.probe.Areas) []const []const u8 {
    if (areas.stereo and areas.multichannel) return &both_modes;
    if (areas.stereo) return &stereo_modes;
    return &multichannel_modes;
}

fn modeOf(s: []const u8) sacd.extract.ChannelMode {
    inline for (comptime std.enums.values(sacd.extract.ChannelMode)) |m| {
        if (std.ascii.eqlIgnoreCase(s, @tagName(m))) return m;
    }
    return .stereo;
}

fn separator(ui: *Ui, x: f32, y: *f32, w: f32) void {
    ui.canvas.fillRect(.{ .x = x, .y = y.*, .w = w, .h = 1 }, theme.border);
    y.* += 1 + 8;
}

fn setText(gpa: std.mem.Allocator, list: *std.ArrayList(u8), s: []const u8) !void {
    list.clearRetainingCapacity();
    try list.appendSlice(gpa, s);
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;

const Harness = @import("testing.zig").Harness(Sacd);

fn open(h: *Harness) !void {
    const f: Fixture = try .init(&.{ "disc.iso", "notes.txt", "home/x" });
    h.init(f, undefined);
    h.p = .init(testing.allocator, .{ .io = testing.io, .home_dir = h.f.path("home"), .temp_dir = h.f.root, .sacd_missing = "sacd_extract is missing." });
}

fn postProbe(h: *Harness, result: sacd.probe.Result) !void {
    try h.p.receive(testing.allocator, request.dropped, &.{h.f.path("disc.iso")});
    h.p.jobs.post(.{ .probed = .{ .gen = h.p.gen, .result = result } });
    try h.p.poll(testing.allocator);
    try h.run();
}

const both: sacd.probe.Areas = .{ .stereo = true, .multichannel = true, .stereo_tracks = 4, .multichannel_tracks = 6 };

test "a detected disc shows its areas and the options; BOTH is chosen" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try postProbe(&h, .{ .sacd = both });
    try testing.expect(h.drawn("SACD detected. Ready to extract."));
    for ([_][]const u8{ "Selected:", "ISO:", "disc.iso", "Disc type:", "SACD", "Stereo:", "4 tracks", "Multichannel:", "6 tracks", "Extraction Settings", "SACD Options", "Channel Mode", "BOTH", "Output Directory", "Extract", "Clear All" }) |s| {
        try testing.expect(h.drawn(s));
    }
    try testing.expect(!h.drawn("Cancel"));

    try postProbe(&h, .{ .sacd = .{ .stereo = true, .stereo_tracks = 3 } });
    try testing.expect(h.drawn("STEREO"));
    try testing.expect(!h.drawn("Multichannel:"));
    try testing.expectEqual(sacd.extract.ChannelMode.stereo, modeOf(modes(h.p.areas.?)[h.p.mode.selected]));
}

test "Convert extracted files shows the format settings and needs ffmpeg" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.p.env.sacd_extract = "sacd_extract";
    h.p.env.ffmpeg_missing = "FFmpeg is missing.";
    try postProbe(&h, .{ .sacd = both });
    try testing.expect(!h.drawn("Output Format"));
    try h.click(convert_text);
    for ([_][]const u8{ "Output Format", "flac", "88200", "24" }) |s| try testing.expect(h.drawn(s));
    try testing.expect(!h.drawn("Channels"));
    try h.click("Extract");
    try testing.expect(!h.p.extracting);
    try testing.expect(h.drawn("FFmpeg is missing."));
}

test "Extract needs a real output folder, then runs and reports" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    // The image is not SACD, so the job fails before running it.
    h.p.env.sacd_extract = "sacd_extract";
    h.p.areas = both;
    h.p.iso = try testing.allocator.dupe(u8, h.f.path("notes.txt"));
    try setText(testing.allocator, &h.p.output_dir, h.f.path("nowhere"));
    try h.run();
    try h.click("Extract");
    try testing.expect(h.drawn("Select a valid output directory."));
    try h.click("OK");

    try setText(testing.allocator, &h.p.output_dir, h.f.root);
    try h.click("Extract");
    try testing.expect(h.p.extracting);
    try testing.expect(h.drawn("Extracting SACD tracks..."));
    try testing.expect(h.drawn("Cancel"));
    try h.p.jobs.group.await(testing.io);
    try h.p.poll(testing.allocator);
    try h.run();
    try testing.expect(!h.p.extracting);
    try testing.expect(h.drawn("Extraction Error"));
    try testing.expectEqualStrings("Extraction failed: IOException: " ++ sacd.image.not_sacd_message, h.p.status.items);
    try h.f.expectNames(&.{ "disc.iso", "home", "notes.txt" });
}
