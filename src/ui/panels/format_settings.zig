//! The output format controls of every panel that converts.
const std = @import("std");
const theme = @import("../theme.zig");
const Rect = @import("../canvas.zig").Rect;
const Ui = @import("../context.zig").Ui;
const common = @import("../widgets/common.zig");
const label = @import("../widgets/label.zig");
const combo = @import("../widgets/combo.zig");
const shared = @import("shared.zig");
const config = @import("../../domains/convert/config.zig");

const col_gap = 16;
const titles = [_][]const u8{ "Output Format", "Sample Rate (Hz)", "Bit Depth", "Channels" };

const format_labels = blk: {
    var out: [config.output_formats.len][]const u8 = undefined;
    for (config.output_formats, 0..) |f, i| out[i] = f.extension();
    break :blk out;
};
const rate_labels = numberLabels(&config.sample_rates);
const depth_labels = numberLabels(&config.bit_depths);
const channel_labels = blk: {
    var out: [config.channel_counts.len][]const u8 = undefined;
    for (config.channel_counts, 0..) |n, i| out[i] = std.fmt.comptimePrint("{f}", .{config.channelsLabel(n)});
    break :blk out;
};

pub const FormatSettings = struct {
    format: combo.Combo = .{},
    rate: combo.Combo = .{},
    depth: combo.Combo = .{},
    channels: combo.Combo = .{},
    /// Without the control, the source's channels are kept.
    has_channels: bool = true,

    pub fn show(self: *FormatSettings, cfg: config.Config) void {
        pick(&self.format, &config.output_formats, cfg.format);
        if (cfg.sample_rate) |r| pick(&self.rate, &config.sample_rates, r);
        if (cfg.bit_depth) |d| pick(&self.depth, &config.bit_depths, d);
        if (cfg.channels) |n| pick(&self.channels, &config.channel_counts, n);
        if (config.isLossySetting(cfg.format)) {
            self.rate.selected = 0;
            self.depth.selected = 0;
        }
    }

    /// Draws at `y.*` and moves it past; a change goes into `cfg`.
    pub fn frame(self: *FormatSettings, ui: *Ui, x: f32, y: *f32, w: f32, cfg: *config.Config) void {
        const lab_h = ui.canvas.lineHeight(.label);
        const ctl_h = common.controlHeight(ui.canvas);
        const shown = titles[0 .. titles.len - @intFromBool(!self.has_channels)];
        const n: f32 = @floatFromInt(shown.len);
        const cw = @max(0, (w - (n - 1) * col_gap) / n);
        for (shown, 0..) |t, i| label.label(ui, columnRect(x, cw, y.*, lab_h, i), t, .label, theme.text_primary);
        y.* += lab_h + 8;
        // Applied at once: the format decides how the next two are drawn.
        if (combo.combo(ui, &self.format, columnRect(x, cw, y.*, ctl_h, 0), &format_labels)) self.apply(cfg);
        var changed = false;
        if (config.isLossySetting(cfg.format)) {
            shared.shownField(ui, columnRect(x, cw, y.*, ctl_h, 1), rate_labels[self.rate.selected], "", theme.text_muted);
            shared.shownField(ui, columnRect(x, cw, y.*, ctl_h, 2), depth_labels[self.depth.selected], "", theme.text_muted);
        } else {
            changed = combo.combo(ui, &self.rate, columnRect(x, cw, y.*, ctl_h, 1), &rate_labels) or changed;
            changed = combo.combo(ui, &self.depth, columnRect(x, cw, y.*, ctl_h, 2), &depth_labels) or changed;
        }
        if (self.has_channels) changed = combo.combo(ui, &self.channels, columnRect(x, cw, y.*, ctl_h, 3), &channel_labels) or changed;
        if (changed) self.apply(cfg);
        y.* += ctl_h;
    }

    fn apply(self: *FormatSettings, cfg: *config.Config) void {
        cfg.* = config.fromSettings(
            config.output_formats[self.format.selected],
            config.sample_rates[self.rate.selected],
            config.bit_depths[self.depth.selected],
            config.channel_counts[self.channels.selected],
        );
        if (!self.has_channels) cfg.channels = null;
        self.show(cfg.*);
    }
};

fn numberLabels(comptime numbers: []const u32) [numbers.len][]const u8 {
    comptime {
        var out: [numbers.len][]const u8 = undefined;
        for (numbers, 0..) |n, i| out[i] = std.fmt.comptimePrint("{d}", .{n});
        return out;
    }
}

fn pick(state: *combo.Combo, list: anytype, value: anytype) void {
    for (list, 0..) |v, i| if (v == value) {
        state.selected = i;
        return;
    };
}

fn columnRect(x: f32, cw: f32, y: f32, h: f32, i: usize) Rect {
    return .{ .x = x + @as(f32, @floatFromInt(i)) * (cw + col_gap), .y = y, .w = cw, .h = h };
}
