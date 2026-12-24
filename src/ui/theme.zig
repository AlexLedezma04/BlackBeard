//! Colours, sizes and spacing, in UI units.

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn hex(rgb: u24) Color {
        return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb) };
    }
};

pub const bg_primary: Color = .hex(0x1a1a1a);
pub const bg_secondary: Color = .hex(0x252525);
pub const bg_tertiary: Color = .hex(0x2d2d2d);
pub const bg_elevated: Color = .hex(0x323232);
pub const accent_primary: Color = .hex(0x6b6b6b);
/// The one main button of a page.
pub const action: Color = .hex(0x1976d2);
pub const action_hover: Color = .hex(0x1565c0);
pub const action_pressed: Color = .hex(0x0d47a1);
pub const focus: Color = .hex(0x64b5f6);
pub const text_primary: Color = .hex(0xe5e5e5);
pub const text_secondary: Color = .hex(0xa1a1a1);
pub const text_muted: Color = .hex(0x969696);
pub const text_disabled: Color = .hex(0x737373);
pub const border: Color = .hex(0x404040);
pub const border_subtle: Color = .hex(0x2d2d2d);
pub const white: Color = .hex(0xffffff);

pub const status_info: Color = .hex(0x2196f3);
pub const status_done: Color = .hex(0x4caf50);
pub const status_failed: Color = .hex(0xff6659);
pub const status_warning: Color = .hex(0xff9800);

pub const metrics = struct {
    pub const button_pad_x = 20;
    pub const button_pad_y = 10;
    pub const field_pad_x = 12;
    pub const field_min_h = 36;
    pub const border = 1;
    pub const focus_border = 2;
    pub const check_box = 16;
    pub const check_gap = 8;
    pub const sidebar_w = 200;
    pub const sidebar_logo = 44;
    pub const sidebar_logo_pad = 24;
    pub const nav_pad_x = 24;
    pub const nav_pad_y = 12;
    pub const nav_marker = 3;
    pub const page_pad_x = 32;
    pub const page_pad_y = 28;
    pub const footer_pad_y = 16;
};

pub const Size = enum {
    h1,
    h2,
    h3,
    section,
    nav,
    body,
    label,

    pub fn units(self: Size) f32 {
        return switch (self) {
            .h1 => 24,
            .h2 => 20,
            .h3 => 16,
            .section => 18,
            .nav => 15,
            .body => 14,
            .label => 13,
        };
    }
};
