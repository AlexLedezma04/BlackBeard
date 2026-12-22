//! Root of all SDL-free code; tests/ imports it as "blackbeard".

pub const app = @import("app/root.zig");
pub const domains = @import("domains/root.zig");
pub const font = @import("font/root.zig");
pub const fs = @import("fs/root.zig");
pub const jobs = @import("jobs/root.zig");
pub const media = @import("media/root.zig");
pub const platform = @import("platform/root.zig");
pub const proc = @import("proc/root.zig");
pub const text = @import("text/root.zig");
pub const tools = @import("tools/root.zig");
pub const ui = @import("ui/root.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
