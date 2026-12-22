//! Files embedded in the exe. `tools/icons/make_icons.py` makes the icons.

pub const icon = @embedFile("icons/icon-256.png");
pub const font_ui = @embedFile("fonts/Inter-Regular.ttf");
pub const mark = @embedFile("icons/mark.png");
