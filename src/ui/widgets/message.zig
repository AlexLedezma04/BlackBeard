const theme = @import("../theme.zig");
const dialog = @import("dialog.zig");
const label = @import("label.zig");
const Ui = @import("../context.zig").Ui;
const Id = @import("../context.zig").Id;

const width = 420;

fn show(ui: *Ui, id: Id, title: []const u8, text: []const u8, buttons: []const dialog.Button) ?usize {
    const body_w = width - 2 * dialog.pad;
    const content_h = label.paragraphHeight(ui.canvas, text, .body, body_w);
    const f = dialog.begin(ui, id, title, width, content_h);
    label.paragraph(ui, f.content, text, .body, theme.text_primary);
    const picked = dialog.buttons(ui, f, buttons);
    dialog.end(ui);
    return picked;
}

/// True when it is closed.
pub fn alert(ui: *Ui, id: Id, title: []const u8, text: []const u8) bool {
    return show(ui, id, title, text, &.{.{ .text = "OK" }}) != null;
}

/// `yes` names what happens. False = Cancel or Escape; null while it is open.
pub fn confirm(ui: *Ui, id: Id, title: []const u8, text: []const u8, yes: []const u8) ?bool {
    const picked = show(ui, id, title, text, &.{ .{ .text = "Cancel" }, .{ .text = yes } }) orelse return null;
    return picked == 1;
}
