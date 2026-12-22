//! Plain app events, free of SDL. Pointer positions are in window pixels.
const KeyPress = @import("../ui/input.zig").KeyPress;

pub const Event = union(enum) {
    quit,
    redraw,
    drop_begin,
    /// Valid until the next event is read.
    drop_file: []const u8,
    drop_complete,
    /// A background thread posted to a mailbox.
    wake,
    /// Null when the pointer left the window.
    mouse_move: ?[2]f32,
    mouse_button: struct { pos: [2]f32, down: bool, clicks: u8, shift: bool, ctrl: bool },
    /// Lines, positive away from the user.
    wheel: f32,
    key: KeyPress,
    /// UTF-8. Valid until the next event is read.
    text: []const u8,
};
