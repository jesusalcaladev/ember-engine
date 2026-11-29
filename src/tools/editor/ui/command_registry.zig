//! One command, one handler, one menu/toolbar/shortcut entry. The editor's
//! menus are generated from this table instead of hand-written RML rows.

pub const Command = struct {
    id: []const u8,
    label: []const u8,
    icon: []const u8 = "",
    shortcut: []const u8 = "",
    menu: []const u8,
    order: u16,
};

pub const commands = [_]Command{
    .{ .id = "act_new_scene", .label = "New Scene", .icon = "plus.png", .shortcut = "Ctrl+N", .menu = "File", .order = 10 },
    .{ .id = "act_open_scene", .label = "Open Scene", .icon = "folder-open.png", .shortcut = "Ctrl+O", .menu = "File", .order = 20 },
    .{ .id = "act_save", .label = "Save", .icon = "device-floppy.png", .shortcut = "Ctrl+S", .menu = "File", .order = 30 },
    .{ .id = "act_save_as", .label = "Save As...", .icon = "device-floppy.png", .menu = "File", .order = 40 },
    .{ .id = "act_undo", .label = "Undo", .icon = "undo.png", .shortcut = "Ctrl+Z", .menu = "Edit", .order = 10 },
    .{ .id = "act_redo", .label = "Redo", .icon = "redo.png", .shortcut = "Ctrl+Y", .menu = "Edit", .order = 20 },
    .{ .id = "act_duplicate", .label = "Duplicate", .icon = "copy.png", .shortcut = "Ctrl+D", .menu = "Edit", .order = 30 },
    .{ .id = "act_delete", .label = "Delete", .icon = "trash.png", .shortcut = "Del", .menu = "Edit", .order = 40 },
    .{ .id = "act_new_script", .label = "New Script", .icon = "file-code.png", .menu = "Assets", .order = 10 },
    .{ .id = "act_import", .label = "Import Asset", .icon = "folder-open.png", .menu = "Assets", .order = 20 },
    .{ .id = "act_add_rb", .label = "Add RigidBody2D", .icon = "layers.png", .menu = "Component", .order = 10 },
    .{ .id = "act_add_col", .label = "Add Collider2D", .icon = "circle-dot.png", .menu = "Component", .order = 20 },
    .{ .id = "act_toggle_hierarchy", .label = "Outliner", .icon = "hierarchy.png", .menu = "View", .order = 10 },
    .{ .id = "act_toggle_inspector", .label = "Details", .icon = "cube.png", .menu = "View", .order = 20 },
    .{ .id = "act_toggle_console", .label = "Output Log", .icon = "panel-console.png", .menu = "View", .order = 30 },
    .{ .id = "act_about", .label = "About Ember", .icon = "info-circle.png", .menu = "Help", .order = 10 },
};

pub fn byMenu(menu_name: []const u8) []const Command {
    var first: ?usize = null;
    var last: usize = 0;
    for (commands, 0..) |c, i| {
        if (!std.mem.eql(u8, c.menu, menu_name)) continue;
        if (first == null) first = i;
        last = i + 1;
    }
    const start = first orelse return &.{};
    return commands[start..last];
}

const std = @import("std");

test "command registry has unique ids and valid icons" {
    for (commands, 0..) |a, i| {
        for (commands[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.id, b.id));
        try std.testing.expect(a.icon.len != 0);
    }
    try std.testing.expect(byMenu("File").len >= 4);
}
