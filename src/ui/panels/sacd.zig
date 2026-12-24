//! The Extract SACD panel. The probe and the extraction run as jobs.
const std = @import("std");
const theme = @import("../theme.zig");
const Rect = @import("../canvas.zig").Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const label = @import("../widgets/label.zig");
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

const both_modes = [_][]const u8{ "Stereo", "Multichannel", "Stereo + Multichannel" };
const mode_w = 280;
const drop_h = 220;
const convert_text = "Convert the extracted DSF files to another format";
/// Whole fractions of DSD's rate, in a format that holds every channel.
const default_config: convert.config.Config = .{ .format = .flac, .sample_rate = 88200, .bit_depth = 24 };

const Action = enum { choose, output, extract, cancel, drop_zone };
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
    notice: shared.Notice = .{},
    location: shared.PickLocation = .{},
    /// Owned.
    iso: ?[]u8 = null,
    /// Counts the ISOs selected: a probe's result for an earlier one is dropped.
    gen: u32 = 0,
    /// Set once the probe found SACD areas.
    areas: ?sacd.probe.Areas = null,
    mode: combo.Combo = .{},
    convert: bool = false,
    settings: FormatSettings = .init(default_config, false),
    config: convert.config.Config = default_config,
    output: fs.OutputDir = .{},
    extracting: bool = false,
    frame_arena: std.heap.ArenaAllocator,
    request: ?request.Request = null,

    pub fn init(gpa: std.mem.Allocator, env: Env) Sacd {
        var self: Sacd = .{ .env = env, .jobs = .init(gpa, env.io, env.wake), .frame_arena = .init(gpa) };
        self.settings.advanced = true;
        return self;
    }

    pub fn deinit(self: *Sacd, gpa: std.mem.Allocator) void {
        self.jobs.deinit();
        self.notice.deinit(gpa);
        self.location.free(gpa);
        if (self.iso) |p| gpa.free(p);
        self.output.deinit(gpa);
        self.frame_arena.deinit();
    }

    pub fn busy(self: *const Sacd) bool {
        return self.extracting;
    }

    /// An ISO (the first of a drop), or the output folder.
    pub fn receive(self: *Sacd, gpa: std.mem.Allocator, tag: u32, paths: []const []const u8) !void {
        if (tag != request.dropped) self.location.free(gpa);
        switch (tag) {
            request.dropped => {
                for (paths) |p| {
                    if (std.ascii.endsWithIgnoreCase(std.fs.path.basename(p), ".iso")) return self.select(gpa, p);
                }
                if (!self.extracting) try self.notice.say(gpa, .failed, "That is not an SACD ISO file (.iso).", .{});
            },
            browse_tag => if (paths.len > 0) try self.select(gpa, paths[0]),
            output_tag => if (paths.len > 0 and !self.extracting) try self.output.pick(gpa, paths[0]),
            else => {},
        }
    }

    fn select(self: *Sacd, gpa: std.mem.Allocator, path: []const u8) !void {
        if (self.extracting) return;
        const copy = try gpa.dupe(u8, path);
        if (self.iso) |p| gpa.free(p);
        self.iso = copy;
        try self.output.follow(gpa, copy);
        self.areas = null;
        self.gen +%= 1;
        const exe = self.env.sacd_extract orelse return self.notice.say(gpa, .failed, "{s}", .{self.env.sacd_missing});
        try self.notice.say(gpa, .info, "Reading {s}\u{2026}", .{std.fs.path.basename(copy)});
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
                .status => |s| try self.notice.say(gpa, .info, "{s}", .{s}),
                .extracted => |e| {
                    self.extracting = false;
                    switch (e.outcome) {
                        .done => |files| {
                            const n = files.len;
                            try self.notice.say(gpa, .done, "Extracted {d} {s}", .{ n, shared.plural(n, "track", "tracks") });
                            if (e.converted) |o| try self.notice.text.print(gpa, ", converted {d}", .{o.done});
                            try self.notice.text.append(gpa, '.');
                            if (e.converted) |o| if (o.failure) |why| try self.notice.warn(gpa, "{s}", .{why});
                        },
                        .failed => |why| try self.notice.say(gpa, .failed, "{s}", .{why}),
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
                self.notice.clear();
            },
            .undetected => try self.notice.say(gpa, .failed, "{s} is not an SACD image.", .{std.fs.path.basename(self.iso.?)}),
            .failed => |why| try self.notice.say(gpa, .failed, "Could not read the ISO: {s}", .{why}),
        }
    }

    fn extract(self: *Sacd, gpa: std.mem.Allocator) !void {
        const exe = self.env.sacd_extract orelse return;
        if (!fs.isDir(self.env.io, self.output.path)) return self.notice.say(gpa, .failed, "The output folder does not exist.", .{});
        const conversion: ?Conversion = if (self.convert) .{
            .tools = self.env.ffmpeg orelse return self.notice.say(gpa, .failed, "{s}", .{self.env.ffmpeg_missing}),
            .config = self.config,
        } else null;
        const mode = self.channelMode();
        const iso = try gpa.dupe(u8, self.iso.?);
        errdefer gpa.free(iso);
        const out = try gpa.dupe(u8, self.output.path);
        errdefer gpa.free(out);
        try self.jobs.start(extractJob, .{ self, gpa, exe, iso, out, mode, conversion });
        self.extracting = true;
        try self.notice.say(gpa, .info, "Extracting\u{2026}", .{});
    }

    /// Waits for the job, which deletes its temp folder.
    fn cancel(self: *Sacd, gpa: std.mem.Allocator) !void {
        self.jobs.cancel();
        while (self.jobs.take()) |msg| msg.deinit(gpa);
        self.extracting = false;
        try self.notice.say(gpa, .info, "Extraction cancelled.", .{});
    }

    /// Returns where it ends, which can be below `r`.
    pub fn body(self: *Sacd, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !f32 {
        _ = self.frame_arena.reset(.retain_capacity);
        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const idle = !self.extracting;
        var y = r.y;

        shared.heading(ui, r, &y, "Extract SACD", "Save the tracks of an SACD image (ISO) as DSF files.");

        var bx = r.x;
        if (buttons.push(ui, self, .choose, &bx, y, "Choose ISO\u{2026}", idle)) self.pickIso();
        const areas = self.areas orelse {
            y += ctl_h + 12;
            const zone: Rect = .{ .x = r.x, .y = y, .w = r.w, .h = @max(drop_h, r.y + r.h - y) };
            if (shared.dropZone(ui, buttons.id(self, .drop_zone), zone, "Drop an SACD ISO here, or click to choose one")) self.pickIso();
            return y + zone.h;
        };
        label.label(ui, .{ .x = bx + 8, .y = y, .w = @max(0, r.x + r.w - bx - 8), .h = ctl_h }, std.fs.path.basename(self.iso.?), .body, theme.text_primary);
        y += ctl_h + 20;

        shared.line(ui, r.x, &y, r.w, "Channels", .label, theme.text_primary);
        y += 8;
        const mode_r: Rect = .{ .x = r.x, .y = y, .w = @min(r.w, mode_w), .h = ctl_h };
        if (idle) {
            _ = combo.combo(ui, &self.mode, mode_r, modes(areas));
        } else shared.shownField(ui, mode_r, modes(areas)[self.mode.selected], "");
        const tracks = if (self.channelMode() == .both)
            self.print("{d} stereo and {d} multichannel tracks", .{ areas.stereo_tracks, areas.multichannel_tracks })
        else
            self.print("{d} tracks", .{if (self.channelMode() == .stereo) areas.stereo_tracks else areas.multichannel_tracks});
        const tx = mode_r.x + mode_r.w + 16;
        label.label(ui, .{ .x = tx, .y = y, .w = @max(0, r.x + r.w - tx), .h = ctl_h }, tracks, .body, theme.text_secondary);
        y += ctl_h + 20;

        const cs = checkbox.size(c, convert_text);
        // The running job has its own copy of these.
        _ = checkbox.checkbox(ui, Ui.id(&self.convert), .{ .x = r.x, .y = y, .w = cs[0], .h = cs[1] }, &self.convert, convert_text);
        y += cs[1] + 12;
        if (self.convert) {
            if (self.settings.frame(ui, r.x, &y, r.w, idle)) |cfg| self.config = cfg;
            y += 12;
        }
        y += 8;

        if (shared.Output.frame(ui, buttons.id(self, .output), r.x, &y, r.w, &self.output, null, idle)) |action| switch (action) {
            .change => self.request = .{ .pick = .{ .tag = output_tag, .folder = true, .location = self.location.set(gpa, self.env.io, self.output.path) } },
            .open => self.request = .{ .open_folder = self.output.path },
        };
        return y;
    }

    pub fn footer(self: *Sacd, ui: *Ui, gpa: std.mem.Allocator, r: Rect) !void {
        var left = r;
        const text = if (self.convert) "Extract and convert" else "Extract";
        if (buttons.pullOne(ui, self, .extract, &left, text, .primary, self.areas != null and !self.extracting)) try self.extract(gpa);
        if (self.extracting and buttons.pullOne(ui, self, .cancel, &left, "Cancel", .secondary, true)) try self.cancel(gpa);
        self.notice.frame(ui, left, self.notice.shown());
    }

    pub fn dialogs(self: *Sacd, ui: *Ui, _: std.mem.Allocator) !void {
        self.notice.dialog(ui, self.notice.shown());
    }

    fn pickIso(self: *Sacd) void {
        self.request = .{ .pick = .{ .tag = browse_tag, .filters = &iso_filters } };
    }

    fn channelMode(self: *const Sacd) sacd.extract.ChannelMode {
        const areas = self.areas.?;
        if (!areas.stereo) return .multichannel;
        return @fromBackingInt(@intCast(self.mode.selected));
    }

    fn print(self: *Sacd, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.frame_arena.allocator(), fmt, args) catch "";
    }
};

/// In the order of `ChannelMode`.
fn modes(areas: sacd.probe.Areas) []const []const u8 {
    if (areas.stereo and areas.multichannel) return &both_modes;
    return if (areas.stereo) both_modes[0..1] else both_modes[1..2];
}

const testing = std.testing;
const Fixture = fs.testing.Fixture;

const Harness = @import("testing.zig").Harness(Sacd);

fn open(h: *Harness) !void {
    const f: Fixture = try .init(&.{ "disc.iso", "notes.txt" });
    h.init(f, undefined);
    h.p = .init(testing.allocator, .{ .io = testing.io, .temp_dir = h.f.root, .sacd_missing = "sacd_extract is missing." });
}

fn postProbe(h: *Harness, result: sacd.probe.Result) !void {
    try h.p.receive(testing.allocator, request.dropped, &.{h.f.path("disc.iso")});
    h.p.jobs.post(.{ .probed = .{ .gen = h.p.gen, .result = result } });
    try h.p.poll(testing.allocator);
    try h.run();
}

const both: sacd.probe.Areas = .{ .stereo = true, .multichannel = true, .stereo_tracks = 4, .multichannel_tracks = 6 };

test "a detected disc shows its tracks and the options; both areas are chosen" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    try h.run();
    try testing.expect(h.drawn("Drop an SACD ISO here, or click to choose one"));
    try postProbe(&h, .{ .sacd = both });
    for ([_][]const u8{ "disc.iso", "Stereo + Multichannel", "4 stereo and 6 multichannel tracks", "Output folder", h.f.root, "Extract" }) |s| try testing.expect(h.drawn(s));
    try testing.expect(!h.drawn("Cancel"));
    try testing.expectEqual(sacd.extract.ChannelMode.both, h.p.channelMode());

    try postProbe(&h, .{ .sacd = .{ .stereo = true, .stereo_tracks = 3 } });
    try testing.expect(h.drawn("3 tracks"));
    try testing.expectEqual(sacd.extract.ChannelMode.stereo, h.p.channelMode());
    try postProbe(&h, .{ .sacd = .{ .multichannel = true, .multichannel_tracks = 5 } });
    try testing.expect(h.drawn("5 tracks"));
    try testing.expectEqual(sacd.extract.ChannelMode.multichannel, h.p.channelMode());
}

test "converting shows the format settings and needs ffmpeg" {
    var h: Harness = undefined;
    try open(&h);
    defer h.deinit();
    h.p.env.sacd_extract = "sacd_extract";
    h.p.env.ffmpeg_missing = "FFmpeg is missing.";
    try postProbe(&h, .{ .sacd = both });
    try testing.expect(!h.drawn("Convert to"));
    try h.click(convert_text);
    for ([_][]const u8{ "Convert to", "FLAC", "88200 Hz", "24-bit" }) |s| try testing.expect(h.drawn(s));
    try h.click("Extract and convert");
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
    h.p.mode.selected = 2;
    h.p.iso = try testing.allocator.dupe(u8, h.f.path("notes.txt"));
    try h.p.output.pick(testing.allocator, h.f.path("nowhere"));
    try h.run();
    try h.click("Extract");
    try testing.expect(h.drawn("The output folder does not exist."));

    try h.p.output.pick(testing.allocator, h.f.root);
    try h.click("Extract");
    try testing.expect(h.p.busy());
    try testing.expect(h.drawn("Extracting\u{2026}"));
    try testing.expect(h.drawn("Cancel"));
    try h.p.jobs.group.await(testing.io);
    try h.p.poll(testing.allocator);
    try h.run();
    try testing.expect(!h.p.busy());
    try testing.expectEqualStrings("IOException: " ++ sacd.image.not_sacd_message, h.p.notice.shown().text);
    try h.f.expectNames(&.{ "disc.iso", "notes.txt" });
}
