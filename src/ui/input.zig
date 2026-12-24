//! What the user did since the last frame, in UI units.
const std = @import("std");

pub const Key = enum {
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    backspace,
    delete,
    enter,
    escape,
    tab,
    space,
    select_all,
    copy,
    cut,
    /// The clipboard text is in `Input.paste`.
    paste,
};

pub const KeyPress = struct {
    key: Key,
    shift: bool = false,
    /// Cmd on macOS.
    ctrl: bool = false,
};

pub const Input = struct {
    mouse: [2]f32 = .{ -1e9, -1e9 },
    down: bool = false,
    /// Both can be true after a fast click.
    pressed: bool = false,
    released: bool = false,
    /// 2 for a double click, 3 or more when it goes on.
    clicks: u8 = 0,
    /// Held at the last click.
    shift: bool = false,
    ctrl: bool = false,
    /// Lines, positive away from the user.
    wheel: f32 = 0,

    keys: [16]KeyPress = undefined,
    key_count: u8 = 0,
    text_buf: [128]u8 = undefined,
    text_len: u8 = 0,
    /// Owned by the caller for one frame.
    paste: ?[]const u8 = null,

    pub fn pressedKeys(self: *const Input) []const KeyPress {
        return self.keys[0..self.key_count];
    }

    /// Removes the first press of `key`, so nothing else acts on it.
    pub fn takeKey(self: *Input, key: Key) bool {
        for (self.pressedKeys(), 0..) |k, i| if (k.key == key) {
            std.mem.copyForwards(KeyPress, self.keys[i .. self.key_count - 1], self.keys[i + 1 .. self.key_count]);
            self.key_count -= 1;
            return true;
        };
        return false;
    }

    pub fn text(self: *const Input) []const u8 {
        return self.text_buf[0..self.text_len];
    }

    pub fn addKey(self: *Input, k: KeyPress) void {
        if (self.key_count < self.keys.len) {
            self.keys[self.key_count] = k;
            self.key_count += 1;
        }
    }

    /// Text that does not fit is dropped.
    pub fn addText(self: *Input, s: []const u8) void {
        if (self.text_len + s.len > self.text_buf.len) return;
        @memcpy(self.text_buf[self.text_len..][0..s.len], s);
        self.text_len += @intCast(s.len);
    }

    pub fn next(self: *Input) void {
        self.* = .{ .mouse = self.mouse, .down = self.down };
    }
};
