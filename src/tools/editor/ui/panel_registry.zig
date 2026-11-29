//! Panel metadata and layout presets. Dock geometry is derived from these
//! records so adding a panel does not require editing the frame loop.

pub const Area = enum { left, right, bottom, center, floating };

pub const Panel = struct {
    id: []const u8,
    title: []const u8,
    icon: []const u8,
    area: Area,
    min_w: u16,
    min_h: u16,
};

pub const panels = [_]Panel{
    .{ .id = "panel_hierarchy", .title = "Outliner", .icon = "hierarchy.png", .area = .left, .min_w = 220, .min_h = 160 },
    .{ .id = "panel_inspector", .title = "Details", .icon = "cube.png", .area = .right, .min_w = 320, .min_h = 200 },
    .{ .id = "bottom_dock", .title = "Content Browser", .icon = "folder.png", .area = .bottom, .min_w = 400, .min_h = 180 },
    .{ .id = "viewport_hole", .title = "Level Viewport", .icon = "grid.png", .area = .center, .min_w = 400, .min_h = 300 },
};

pub const Preset = struct {
    name: []const u8,
    left: f32,
    right: f32,
    console: f32,
};

pub const presets = [_]Preset{
    .{ .name = "Ember", .left = 264, .right = 320, .console = 200 },
    .{ .name = "Unreal", .left = 280, .right = 360, .console = 240 },
    .{ .name = "Unity", .left = 256, .right = 316, .console = 200 },
    .{ .name = "Godot", .left = 240, .right = 300, .console = 180 },
};

pub fn byId(id: []const u8) ?Panel {
    for (panels) |p| if (std.mem.eql(u8, p.id, id)) return p;
    return null;
}

const std = @import("std");

test "panel registry has unique ids and sane presets" {
    for (panels, 0..) |a, i| {
        for (panels[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.id, b.id));
    }
    for (presets) |p| {
        try std.testing.expect(p.left >= 200 and p.right >= 200 and p.console >= 150);
    }
    try std.testing.expect(byId("panel_inspector") != null);
}
