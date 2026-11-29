//! RmlUI editor geometry. Copy of the pure layout maths from the old ImGui
//! shell, with no UI toolkit dependency: the scene target and the RmlUI
//! `EditorContext` must agree on the centre rectangle.

const std = @import("std");
const editor_state = @import("editor_state.zig");

pub const top_h: f32 = 28;
pub const toolbar_h: f32 = 34;
pub const tabs_h: f32 = 30;
pub const bottom_tabs_h: f32 = 28;
pub const status_h: f32 = 22;
pub const min_center: f32 = 260;

pub const Geometry = struct {
    y0: f32,
    left: f32,
    right: f32,
    console_h: f32,
    center_x: f32,
    center_w: f32,
    center_h: f32,
    view_tabs_h: f32,
    history_h: f32,
    status_y: f32,
};

pub fn layout(ed: *const editor_state.Editor, w: f32, h: f32) Geometry {
    var g: Geometry = .{
        .y0 = top_h + 34 + 34,
        .left = 0,
        .right = 0,
        .console_h = 0,
        .center_x = 0,
        .center_w = 1,
        .center_h = 1,
        .view_tabs_h = 0,
        .history_h = 0,
        .status_y = h - status_h,
    };
    var lw: f32 = if (ed.panels.hierarchy) ed.layout.left else 0;
    var rw: f32 = if (ed.panels.inspector) ed.layout.right else 0;
    const room = @max(w - min_center, 100);
    if (lw + rw > room) {
        const scale = room / @max(lw + rw, 1);
        lw *= scale;
        rw *= scale;
    }
    g.left = @max(lw, 0);
    g.right = @max(rw, 0);
    g.center_x = g.left;
    g.center_w = @max(w - g.left - g.right, 1);

    const columns_room = @max(g.status_y - g.y0, 1);
    const console_min: f32 = bottom_tabs_h + 80;
    const console_max: f32 = @max(columns_room * 0.6, console_min);
    g.console_h = if (ed.panels.assets or ed.panels.console)
        @min(@max(ed.layout.console, console_min), console_max)
    else
        0;
    g.center_h = @max(columns_room - g.console_h, 1);
    g.view_tabs_h = @min(tabs_h, g.center_h * 0.2);
    g.history_h = if (ed.show_history)
        @min(ed.layout.history, g.center_h * 0.45)
    else
        0;
    return g;
}
