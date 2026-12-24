//! The output format controls of every panel that converts.
const std = @import("std");
const theme = @import("../theme.zig");
const canvas_zig = @import("../canvas.zig");
const Rect = canvas_zig.Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const label = @import("../widgets/label.zig");
const checkbox = @import("../widgets/checkbox.zig");
const combo = @import("../widgets/combo.zig");
const shared = @import("shared.zig");
const config = @import("../../domains/convert/config.zig");

const gap = 16;
const row_gap = 12;
const format_w = 200;
const advanced_text = "Advanced";
const keep = "Same as source";

const format_labels = blk: {
    var out: [config.output_formats.len][]const u8 = undefined;
    for (config.output_formats, 0..) |f, i| out[i] = switch (f) {
        .wv => "WavPack (WV)",
        .alac => "ALAC (M4A)",
        else => upper(@tagName(f)),
    };
    break :blk out;
};
const rate_labels = numberLabels(&config.sample_rates, " Hz");
const depth_labels = numberLabels(&config.bit_depths, "-bit");
const channel_labels = blk: {
    var out: [config.channel_counts.len][]const u8 = undefined;
    for (config.channel_counts, 0..) |n, i| out[i] = if (n == null) keep else std.fmt.comptimePrint("{f}", .{config.channelsLabel(n)});
    break :blk out;
};

pub const FormatSettings = struct {
    format: combo.Combo = .{},
    rate: combo.Combo = .{},
    depth: combo.Combo = .{},
    channels: combo.Combo = .{},
    /// Without the control, the source's channels are kept.
    has_channels: bool = true,
    advanced: bool = false,

    pub fn init(cfg: config.Config, has_channels: bool) FormatSettings {
        return .{
            .format = .{ .selected = indexOf(&config.output_formats, cfg.format) },
            .rate = .{ .selected = indexOf(&config.sample_rates, cfg.sample_rate) },
            .depth = .{ .selected = indexOf(&config.bit_depths, cfg.bit_depth) },
            .channels = .{ .selected = indexOf(&config.channel_counts, cfg.channels) },
            .has_channels = has_channels,
        };
    }

    pub fn height(self: *const FormatSettings, c: canvas_zig.Canvas) f32 {
        const row = c.lineHeight(.label) + 8 + common.controlHeight(c);
        return if (self.advanced) 2 * row + row_gap else row;
    }

    /// Draws at `y.*` and moves it past. Returns the new config when it changed.
    pub fn frame(self: *FormatSettings, ui: *Ui, x: f32, y: *f32, w: f32, enabled: bool) ?config.Config {
        const c = ui.canvas;
        const ctl_h = common.controlHeight(c);
        const box_y = y.* + c.lineHeight(.label) + 8;
        var changed = control(ui, &self.format, "Convert to", .{ .x = x, .y = box_y, .w = @min(w, format_w), .h = ctl_h }, &format_labels, enabled);
        const cs = checkbox.size(c, advanced_text);
        _ = checkbox.checkbox(ui, Ui.id(&self.advanced), .{ .x = x + format_w + gap, .y = box_y + (ctl_h - cs[1]) / 2, .w = cs[0], .h = cs[1] }, &self.advanced, advanced_text);
        y.* = box_y + ctl_h;
        if (self.advanced) {
            y.* += row_gap + c.lineHeight(.label) + 8;
            var r: Rect = .{ .x = x, .y = y.*, .w = @max(0, (w - 2 * gap) / 3), .h = ctl_h };
            // A lossy format has one rate and no bit depth.
            if (!config.isLossySetting(self.selectedFormat())) {
                changed = control(ui, &self.rate, "Sample rate", r, &rate_labels, enabled) or changed;
                r.x += r.w + gap;
                changed = control(ui, &self.depth, "Bit depth", r, &depth_labels, enabled) or changed;
                r.x += r.w + gap;
            }
            if (self.has_channels) changed = control(ui, &self.channels, "Channels", r, &channel_labels, enabled) or changed;
            y.* += ctl_h;
        }
        return if (changed) self.selected() else null;
    }

    fn selectedFormat(self: *const FormatSettings) @TypeOf(config.output_formats[0]) {
        return config.output_formats[self.format.selected];
    }

    fn selected(self: *const FormatSettings) config.Config {
        return config.fromSettings(
            self.selectedFormat(),
            config.sample_rates[self.rate.selected],
            config.bit_depths[self.depth.selected],
            config.channel_counts[self.channels.selected],
        );
    }
};

/// A list with its name above `r`.
fn control(ui: *Ui, state: *combo.Combo, name: []const u8, r: Rect, items: []const []const u8, enabled: bool) bool {
    const h = ui.canvas.lineHeight(.label);
    label.label(ui, .{ .x = r.x, .y = r.y - h - 8, .w = r.w, .h = h }, name, .label, theme.text_primary);
    if (enabled) return combo.combo(ui, state, r, items);
    shared.shownField(ui, r, "", items[state.selected]);
    return false;
}

fn numberLabels(comptime numbers: []const ?u32, comptime unit: []const u8) [numbers.len][]const u8 {
    comptime {
        var out: [numbers.len][]const u8 = undefined;
        for (numbers, 0..) |n, i| out[i] = if (n) |v| std.fmt.comptimePrint("{d}{s}", .{ v, unit }) else keep;
        return out;
    }
}

fn upper(comptime s: []const u8) []const u8 {
    comptime {
        var out: [s.len]u8 = undefined;
        _ = std.ascii.upperString(&out, s);
        const final = out;
        return &final;
    }
}

fn indexOf(list: anytype, value: anytype) usize {
    for (list, 0..) |v, i| if (v == value) return i;
    return 0;
}
