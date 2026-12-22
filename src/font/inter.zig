//! The built-in UI font: a subset of Inter Regular.
const Face = @import("truetype.zig").Face;

var loaded: ?Face = null;

pub fn face() *const Face {
    if (loaded == null) loaded = .init(@import("assets").font_ui);
    return &loaded.?;
}
