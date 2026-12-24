//! What the app asks of the platform. Answers come back later as events.

/// Laid out as SDL_DialogFileFilter. Must be static: the picker reads it later.
pub const Filter = extern struct {
    name: [*:0]const u8,
    pattern: [*:0]const u8,
};

/// The tag of files dropped on the window.
pub const dropped: u32 = 0;

pub const Pick = struct {
    /// Below 2^16: the workbench keeps the asking panel in the bits above.
    tag: u32,
    folder: bool = false,
    many: bool = false,
    filters: []const Filter = &.{},
    /// Must stay valid until the answer comes.
    location: ?[*:0]const u8 = null,
};

pub const Request = union(enum) {
    pick: Pick,
    /// Shows a folder in the file manager.
    open_folder: []const u8,
};
