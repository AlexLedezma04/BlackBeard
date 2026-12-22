const std = @import("std");
const c = @import("sdl.zig").c;
const Window = @import("window.zig").Window;
const Mailbox = @import("mailbox.zig").Mailbox;
const Pick = @import("../app/request.zig").Pick;

/// `paths` is empty when the user cancelled.
pub const Picked = struct {
    tag: u32,
    paths: []const []const u8,

    pub fn deinit(self: Picked, gpa: std.mem.Allocator) void {
        for (self.paths) |p| gpa.free(p);
        gpa.free(self.paths);
    }
};

const Pending = struct {
    tag: u32,
    gpa: std.mem.Allocator,
    mailbox: *Mailbox(Picked),
};

pub fn show(window: *const Window, pick: Pick, gpa: std.mem.Allocator, mailbox: *Mailbox(Picked)) void {
    const pending = gpa.create(Pending) catch return;
    pending.* = .{ .tag = pick.tag, .gpa = gpa, .mailbox = mailbox };
    if (pick.folder) {
        c.SDL_ShowOpenFolderDialog(answered, pending, window.handle, pick.location, pick.many);
    } else {
        const filters: ?[*]const c.SDL_DialogFileFilter = if (pick.filters.len > 0) @ptrCast(pick.filters.ptr) else null;
        c.SDL_ShowOpenFileDialog(answered, pending, window.handle, filters, @intCast(pick.filters.len), pick.location, pick.many);
    }
}

/// May run on any thread. `list` is null on error, empty on cancel.
fn answered(userdata: ?*anyopaque, list: [*c]const [*c]const u8, _: c_int) callconv(.c) void {
    const pending: *Pending = @ptrCast(@alignCast(userdata.?));
    const gpa = pending.gpa;
    defer gpa.destroy(pending);
    if (list == null) std.debug.print("file dialog failed: {s}\n", .{c.SDL_GetError()});
    const paths = copy(gpa, list) catch return;
    const picked: Picked = .{ .tag = pending.tag, .paths = paths };
    pending.mailbox.post(picked) catch picked.deinit(gpa);
}

fn copy(gpa: std.mem.Allocator, list: [*c]const [*c]const u8) ![]const []const u8 {
    var n: usize = 0;
    if (list != null) {
        while (list[n] != null) n += 1;
    }
    const paths = try gpa.alloc([]const u8, n);
    var done: usize = 0;
    errdefer {
        for (paths[0..done]) |p| gpa.free(p);
        gpa.free(paths);
    }
    while (done < n) : (done += 1) paths[done] = try gpa.dupe(u8, std.mem.span(list[done]));
    return paths;
}
