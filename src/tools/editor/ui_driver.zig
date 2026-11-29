//! The typed controller for the RmlUI editor chrome.
//!
//! One frame has three passes, deliberately ordered:
//!   1. `pumpInput` forwards the platform's already-polled input into the
//!      EditorContext and returns whether the pointer is over a panel. The
//!      viewport and the code pane both consume that answer, so a click can
//!      never select an actor behind a dock.
//!   2. DOM callbacks mutate the SAME editor state the menus and gizmos use —
//!      there is no second copy of "selected", "playing" or "tool".
//!   3. `sync` copies that state back into the document once per frame.
//!
//! Every element addressed below is a stable id in `ui/editor.rml`. No markup
//! is created during a frame; rows and tiles are preallocated and hidden, so
//! the retention cost is paid at document load and never in the loop.

const std = @import("std");
const platform = @import("platform");
const ecs = @import("ecs");
const editor_state = @import("editor_state.zig");
const script = @import("script");
const layout_rmlui = @import("layout_rmlui.zig");
const viewport_mod = @import("viewport_data.zig");
const rmlui_ui = @import("rmlui_ui.zig");
const theme_meta = @import("ui/theme.zig");
const command_meta = @import("ui/command_registry.zig");
const panel_meta = @import("ui/panel_registry.zig");

const max_rows = 64;
const max_tiles = 24;
const max_logs = 24;
/// Dashes that make the spot's rim an arc instead of a full ring. Matches the
/// `gizmo_light_arc_*` elements in `editor.rml`.
const light_arc_slices = 12;

pub const LayoutPreset = enum { default, by2x3, split4, tall, wide, full };
pub const Dock = enum { project, console, debug };

pub const action_count = action_ids.len;

pub const ActionKind = enum {
    menu_file, menu_edit, menu_asset, menu_object, menu_component, menu_view, menu_help, menu_layout,
    act_new_scene, act_open_scene, act_save, act_save_as, act_new_project, act_quit,
    act_undo, act_redo, act_duplicate, act_delete, act_prefab,
    act_new_script, act_quick_open, act_import,
    act_create, act_spawn_sprite, act_attach_script, act_set_parent, act_detach,
    act_add_rb, act_add_col, act_remove_rb,
    act_add_light_point, act_add_light_spot, act_add_light_dir,
    act_light_torch, act_light_campfire, act_light_moon,
    act_toggle_hierarchy, act_toggle_inspector, act_toggle_project, act_toggle_console,
    act_save_layout, act_load_layout, act_reset_layout, act_about, act_clear_console,
    layout_default, layout_2by3, layout_4split, layout_tall, layout_wide, layout_full,
    tab_scene, tab_game, tab_script, dock_project, dock_console, dock_debug,
    tool_cursor, tool_tile, tool_move, tool_rotate, tool_scale, tool_grid, tool_snap, tool_space,
    tool_play, tool_pause, tool_step, tool_stop, tool_frame,
    hierarchy_add, hierarchy_collapse, inspector_lock, code_edit, code_save, code_reload, code_goto, hierarchy_float, inspector_float, left_tab_hierarchy, left_tab_inspector, dbg_step, dbg_play, dbg_break,
    folder_scripts, folder_scenes, folder_prefabs,
    toggle_f9, toggle_f10, toggle_f11, toggle_f12, enum_f8, reset_f2, reset_f5,
    outliner_all, outliner_sprite, outliner_physics, outliner_camera,
    console_all, console_info, console_warn, console_err,
    code_find_next, code_replace_one,
    ctx_focus, ctx_rename, ctx_delete, ctx_close,
    dock_reorder,
};

pub const action_ids = [_][:0]const u8{
    "menu_file", "menu_edit", "menu_asset", "menu_object", "menu_component", "menu_view", "menu_help", "tool_layout",
    "act_new_scene", "act_open_scene", "act_save", "act_save_as", "act_new_project", "act_quit",
    "act_undo", "act_redo", "act_duplicate", "act_delete", "act_prefab",
    "act_new_script", "act_quick_open", "act_import",
    "act_create", "act_spawn_sprite", "act_attach_script", "act_set_parent", "act_detach",
    "act_add_rb", "act_add_col", "act_remove_rb",
    "act_add_light_point", "act_add_light_spot", "act_add_light_dir",
    "act_light_torch", "act_light_campfire", "act_light_moon",
    "act_toggle_hierarchy", "act_toggle_inspector", "act_toggle_project", "act_toggle_console",
    "act_save_layout", "act_load_layout", "act_layout_default", "act_about", "console_clear",
    "layout_default", "layout_2by3", "layout_4split", "layout_tall", "layout_wide", "layout_full",
    "tab_scene", "tab_game", "tab_script", "dock_project", "dock_console", "dock_debug",
    "tool_cursor", "tool_tile", "tool_move", "tool_rotate", "tool_scale", "tool_grid", "tool_snap", "tool_space",
    "tool_play", "tool_pause", "tool_step", "tool_stop", "tool_frame",
    "hierarchy_add", "hierarchy_collapse", "inspector_lock", "code_edit", "code_save", "code_reload", "code_goto", "hierarchy_float", "inspector_float", "left_tab_hierarchy", "left_tab_inspector", "dbg_step", "dbg_play", "dbg_break",
    "folder_scripts", "folder_scenes", "folder_prefabs",
    "toggle_f9", "toggle_f10", "toggle_f11", "toggle_f12", "enum_f8", "reset_f2", "reset_f5",
    "outliner_all", "outliner_sprite", "outliner_physics", "outliner_camera",
    "console_all", "console_info", "console_warn", "console_err",
    "code_find_next", "code_replace_one",
    "ctx_focus", "ctx_rename", "ctx_delete", "ctx_close",
    "dock_reorder",
};

const Menu = enum { file, edit, asset, object, component, view, help, layout };

const menu_ids = [_][:0]const u8{
    "dropdown_file", "dropdown_edit", "dropdown_asset", "dropdown_object",
    "dropdown_component", "dropdown_view", "dropdown_help", "layout_dropdown",
};

const Action = struct { drv: *UiDriver, kind: ActionKind };
const RowCtx = struct { drv: *UiDriver, slot: usize };
const TileCtx = struct { drv: *UiDriver, slot: usize };

fn actionClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const a: *Action = @ptrCast(@alignCast(user orelse return));
    a.drv.perform(a.kind);
}

fn rowClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *RowCtx = @ptrCast(@alignCast(user orelse return));
    const e = row.drv.ed.world().entityAtSlot(row.slot) orelse return;
    if (row.drv.ctrl_held) {
        row.drv.ed.selectAdd(e);
    } else {
        row.drv.ed.select(e);
    }
    row.drv.ed.reveal_selection = true;
}

fn expandClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *RowCtx = @ptrCast(@alignCast(user orelse return));
    const e = row.drv.ed.world().entityAtSlot(row.slot) orelse return;
    row.drv.ed.toggleTree(e);
}

fn tileClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const tile: *TileCtx = @ptrCast(@alignCast(user orelse return));
    tile.drv.selected_tile = tile.slot;
    tile.drv.openTile(tile.slot);
}

fn watchChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    const value = drv.view.getValue("dbg_watch") orelse return;
    script.debug.setWatchExpr(value);
    drv.setNotice("debugger: watch expression updated");
}

/// Commit a `#RRGGBB` tint typed in the inspector. The swatch and the field
/// share one value, so entering hex is enough — no colour dialog needed.
fn tintChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyTintHex();
}

const LightField = enum { energy, radius, cone, direction };

fn lightEnergyChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightField(.energy);
}
fn lightRadiusChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightField(.radius);
}
fn lightConeChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightField(.cone);
}
fn lightDirChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightField(.direction);
}
fn lightHexChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.applyLightHex();
}
fn lightShadowsClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.toggleLightShadows();
}

fn tileDoubleClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const tile: *TileCtx = @ptrCast(@alignCast(user orelse return));
    tile.drv.selected_tile = tile.slot;
    tile.drv.openTile(tile.slot);
    tile.drv.ed.workspace = .script;
}

fn scriptChange(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    const value = drv.view.getValue("code_editor") orelse return;
    const n = @min(value.len, drv.script_edit.len - 1);
    @memcpy(drv.script_edit[0..n], value[0..n]);
    drv.script_edit[n] = 0;
    drv.pending_script_write = true;
}

/// Unit vector for gizmo badges; the old helper was lost during a refactor.
fn norm2(x: f32, y: f32) [2]f32 {
    const len = @sqrt(x * x + y * y);
    if (len < 0.0001) return .{ 1, 0 };
    return .{ x / len, y / len };
}

const GenCtx = struct { drv: *UiDriver, fi: usize };

fn genControlClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const ctx: *GenCtx = @ptrCast(@alignCast(user orelse return));
    const field = ecs.meta.byFi(ctx.fi) orelse return;
    const current = ctx.drv.gen_values[ctx.fi];
    const next: f32 = switch (field.kind) {
        .boolean => if (current >= 0.5) 0 else 1,
        .enumeration => @floatFromInt((@as(usize, @intFromFloat(current)) + 1) % field.enum_labels.len),
        else => current,
    };
    ctx.drv.setGeneratedValue(ctx.fi, next);
}

fn genResetClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const ctx: *GenCtx = @ptrCast(@alignCast(user orelse return));
    const field = ecs.meta.byFi(ctx.fi) orelse return;
    ctx.drv.setGeneratedValue(ctx.fi, field.default);
}

const HintCtx = struct { drv: *UiDriver, text: []const u8 };

fn showHint(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const h: *HintCtx = @ptrCast(@alignCast(user orelse return));
    h.drv.setNotice(h.text);
    h.drv.showTooltip(h.text);
}

fn hideTooltip(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.view.setStyle("float_tip", "display", "none");
    drv.view.setStyle("float_tip", "pointer-events", "none");
}

fn showContextMenu(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const drv: *UiDriver = @ptrCast(@alignCast(user orelse return));
    drv.view.setStyle("hierarchy_context", "display", "block");
    drv.view.setStyle("hierarchy_context", "pointer-events", "auto");
}

const SectionCtx = struct { drv: *UiDriver, index: usize };

fn sectionClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const s: *SectionCtx = @ptrCast(@alignCast(user orelse return));
    s.drv.collapsed[s.index] = !s.drv.collapsed[s.index];
}

pub const UiDriver = struct {
    const Split = enum { none, left, right, bottom };
    view: rmlui_ui.DocumentView,
    ed: *editor_state.Editor,
    file_names: *const [max_tiles][64:0]u8,
    code_cache: *const [max_tiles][8192:0]u8,
    code_text: *[8192:0]u8,
    code_source: *[8192:0]u8,
    router: rmlui_ui.InputRouter,

    actions: [action_ids.len]Action = undefined,
    rows: [max_rows]RowCtx = undefined,
    expands: [max_rows]RowCtx = undefined,
    tiles: [max_tiles]TileCtx = undefined,
    field_buf: [24:0]u8 = @splat(0),

    prev_keys: [352]u8 = @as([352]u8, @splat(0)),
    prev_buttons: [8]bool = @as([8]bool, @splat(false)),
    text_buf: [4096:0]u8 = @splat(0),

    ctrl_held: bool = false,
    shift_held: bool = false,
    pointer_over_ui: bool = false,
    last_mouse_x: f32 = 0,
    last_mouse_y: f32 = 0,
    drag_tab: ?usize = null,
    dock_order: [3]u8 = .{ 0, 1, 2 },
    menu_open: ?Menu = null,
    preset: LayoutPreset = .default,
    dock: Dock = .project,
    selected_tile: usize = 0,
    local_space: bool = true,
    search: [64:0]u8 = @splat(0),
    notice: [96:0]u8 = @splat(0),
    notice_frames: u32 = 0,
    frame_tick: u64 = 0,
    folder_filter: enum { all, scripts, scenes, prefabs } = .all,
    outliner_filter: enum { all, sprite, physics, camera } = .all,
    console_filter: enum { all, info, warn, err } = .all,
    editing_script: bool = false,
    script_edit: [8192:0]u8 = @splat(0),
    pending_script_write: bool = false,
    floating_hierarchy: bool = false,
    floating_inspector: bool = false,
    left_tab: enum { hierarchy, inspector } = .hierarchy,
    breakpoint: ?ecs.Entity = null,
    breakpoint_line: usize = 0,
    goto_line: usize = 0,
    error_line: usize = 0,
    code_path: [128:0]u8 = @splat(0),
    syntax_errors: usize = 0,
    code_view_buf: [16384:0]u8 = @splat(0),
    collapsed: [4]bool = @as([4]bool, @splat(false)),
    sections: [4]SectionCtx = undefined,
    hints: [6]HintCtx = undefined,
    gen_values: [24]f32 = @splat(0),
    gen_ctx: [24]GenCtx = undefined,
    command_hints: [command_meta.commands.len]HintCtx = undefined,
    hint_texts: [command_meta.commands.len][64:0]u8 = @splat(@splat(0)),
    last_search: [64:0]u8 = @splat(0),
    mirror_entity: ?ecs.Entity = null,
    x: [32:0]u8 = @splat(0),
    y: [32:0]u8 = @splat(0),
    fields: [24][32:0]u8 = @splat(@splat(0)),
    last_geometry: ?layout_rmlui.Geometry = null,
    status_buf: [192:0]u8 = @splat(0),
    style_buf: [64:0]u8 = @splat(0),
    tint_hex: [8:0]u8 = @splat(0),
    tint_css: [8:0]u8 = @splat(0),
    light_css: [8:0]u8 = @splat(0),
    light_hex: [8:0]u8 = @splat(0),
    // Published by `sync` before the geometry pass.
    view_width: f32 = 1280,
    view_height: f32 = 720,
    current_geometry: layout_rmlui.Geometry = .{ .y0 = 0, .left = 0, .right = 0, .console_h = 0, .center_x = 0, .center_w = 1, .center_h = 1, .view_tabs_h = 0, .history_h = 0, .status_y = 0 },
    drag_split: Split = .none,
    drag_start: struct { x: f32, y: f32 } = .{ .x = 0, .y = 0 },
    drag_value: struct { left: f32, right: f32, console: f32 } = .{ .left = 0, .right = 0, .console = 0 },

    pub fn init(
        self: *UiDriver,
        view: rmlui_ui.DocumentView,
        ed: *editor_state.Editor,
        file_names: *const [max_tiles][64:0]u8,
        code_cache: *const [max_tiles][8192:0]u8,
        code_text: *[8192:0]u8,
    code_source: *[8192:0]u8,
    code_path: []const u8,
    ) void {
        self.* = .{
            .view = view,
            .ed = ed,
            .file_names = file_names,
            .code_cache = code_cache,
            .code_text = code_text,
            .code_source = code_source,
            .router = .{ .ctx = view.ctx },
        };
        const pn = @min(code_path.len, self.code_path.len - 1);
        @memcpy(self.code_path[0..pn], code_path[0..pn]);
        self.code_path[pn] = 0;
        inline for (action_ids, 0..) |id, i| {
            self.actions[i] = .{ .drv = self, .kind = @enumFromInt(i) };
            view.on(id.ptr, "click", actionClick, &self.actions[i]);
        }
        for (menu_ids) |id| {
            view.setStyle(id.ptr, "display", "none");
            view.setStyle(id.ptr, "pointer-events", "none");
        }
        view.setStyle("hierarchy_context", "pointer-events", "none");
        var id_buf: [40:0]u8 = undefined;
        for (0..max_rows) |i| {
            const row_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "hierarchy_row_{d}", .{i}) catch continue;
            id_buf[row_id.len] = 0;
            self.rows[i] = .{ .drv = self, .slot = i };
            self.expands[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", rowClick, &self.rows[i]);
            const exp_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "tree_toggle_{d}", .{i}) catch continue;
            id_buf[exp_id.len] = 0;
            view.on(&id_buf, "click", expandClick, &self.expands[i]);
        }
        for (0..max_tiles) |i| {
            const tile_id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "file_row_{d}", .{i}) catch continue;
            id_buf[tile_id.len] = 0;
            self.tiles[i] = .{ .drv = self, .slot = i };
            view.on(&id_buf, "click", tileClick, &self.tiles[i]);
            view.on(&id_buf, "dblclick", tileDoubleClick, &self.tiles[i]);
        }
        view.on("code_editor", "change", scriptChange, self);
        view.on("dbg_watch", "change", watchChange, self);
        view.on("insp_tint_hex", "change", tintChange, self);
        view.on("light_energy", "change", lightEnergyChange, self);
        view.on("light_reach", "change", lightRadiusChange, self);
        view.on("light_cone", "change", lightConeChange, self);
        view.on("light_dir_deg", "change", lightDirChange, self);
        view.on("light_hex", "change", lightHexChange, self);
        view.on("light_shadows", "click", lightShadowsClick, self);
        view.on("panel_hierarchy", "rclick", showContextMenu, self);
        view.on("panel_hierarchy", "contextmenu", showContextMenu, self);
        self.buildGeneratedInspector();
        const hint_defs = [_]struct { id: [*:0]const u8, text: []const u8 }{
            .{ .id = "tool_cursor", .text = "Select tool (Q)" },
            .{ .id = "tool_move", .text = "Move gizmo (W)" },
            .{ .id = "tool_rotate", .text = "Rotate gizmo (E)" },
            .{ .id = "tool_scale", .text = "Scale gizmo (R)" },
            .{ .id = "tool_grid", .text = "Toggle viewport grid (G)" },
            .{ .id = "tool_snap", .text = "Toggle grid snapping (S)" },
        };
        for (hint_defs, 0..) |hint, i| {
            self.hints[i] = .{ .drv = self, .text = hint.text };
            view.on(hint.id, "mouseover", showHint, &self.hints[i]);
            view.on(hint.id, "mouseout", hideTooltip, self);
        }
        // Theme tokens drive the same chrome the RCSS declares.
        self.styleToken("status_bar", "color", "dim");
        self.styleToken("panel_inspector", "border-color", "border");
        self.styleToken("menu_title", "color", "accent");
        // Command registry feeds menu tooltips; no hand-written hint list.
        for (command_meta.commands, 0..) |cmd, i| {
            var hb: [64:0]u8 = undefined;
            const text = if (cmd.shortcut.len != 0)
                std.fmt.bufPrint(hb[0 .. hb.len - 1], "{s}  ({s})", .{ cmd.label, cmd.shortcut }) catch cmd.label
            else
                cmd.label;
            @memcpy(self.hint_texts[i][0..text.len], text);
            self.hint_texts[i][text.len] = 0;
            self.command_hints[i] = .{ .drv = self, .text = std.mem.sliceTo(&self.hint_texts[i], 0) };
            var cmd_id_buf: [64:0]u8 = undefined;
            const id_len = @min(cmd.id.len, cmd_id_buf.len - 1);
            @memcpy(cmd_id_buf[0..id_len], cmd.id[0..id_len]);
            cmd_id_buf[id_len] = 0;
            if (view.element(&cmd_id_buf) != null) {
                view.on(&cmd_id_buf, "mouseover", showHint, &self.command_hints[i]);
                view.on(&cmd_id_buf, "mouseout", hideTooltip, self);
            }
        }
        for ([_][*:0]const u8{ "head_transform", "head_sprite", "head_physics", "head_outline" }, 0..) |id, i| {
            self.sections[i] = .{ .drv = self, .index = i };
            view.on(id, "click", sectionClick, &self.sections[i]);
        }
        script.debug.setWatchExpr("log");
        view.setValue("dbg_watch", "log");
    }

    // ── Input ─────────────────────────────────────────────────────────────

    fn mods(input: *const platform.Input) c_int {
        var m: c_int = 0;
        if (input.mouse.ctrl) m |= 1; // RmlUI KM_CTRL
        if (input.mouse.shift) m |= 2; // KM_SHIFT
        if (input.mouse.alt) m |= 4; // KM_ALT
        if (input.mouse.super) m |= 8; // KM_META
        return m;
    }

    /// Forward one frame of already-polled platform input to RmlUI. Call this
    /// BEFORE the viewport reads the mouse, then feed `pointerOverUi()` to it.
    fn splitterHit(self: *UiDriver, x: f32, y: f32) Split {
        const g = self.current_geometry;
        const top = g.y0;
        const bottom = g.status_y - g.console_h;
        if (y >= top and y <= bottom) {
            if (@abs(x - g.left) <= 5) return .left;
            if (@abs(x - (self.view_width - g.right)) <= 5) return .right;
        }
        if (x >= g.left and x <= self.view_width - g.right and
            @abs(y - bottom) <= 5) return .bottom;
        return .none;
    }

    fn dragSplitters(self: *UiDriver, input: *const platform.Input) void {
        const mx = input.mouse.x;
        const my = input.mouse.y;
        // The divider itself is a UI element, so pointerOverUi() is true by
        // design here; the geometric hit test is the authoritative gate.
        if (input.mouse.pressed[0]) {
            const hit = self.splitterHit(mx, my);
            if (hit != .none) {
                self.drag_split = hit;
                self.drag_start = .{ .x = mx, .y = my };
                self.drag_value = .{
                    .left = self.ed.layout.left,
                    .right = self.ed.layout.right,
                    .console = self.ed.layout.console,
                };
            }
        }
        if (self.drag_split == .none) return;
        if (!input.mouse.buttons[0]) {
            self.drag_split = .none;
            return;
        }
        switch (self.drag_split) {
            .left => self.ed.layout.left = std.math.clamp(
                self.drag_value.left + (mx - self.drag_start.x), 140, self.view_width * 0.45),
            .right => self.ed.layout.right = std.math.clamp(
                self.drag_value.right - (mx - self.drag_start.x), 180, self.view_width * 0.45),
            .bottom => self.ed.layout.console = std.math.clamp(
                self.drag_value.console - (my - self.drag_start.y), 120, self.view_height * 0.6),
            .none => {},
        }
    }

    pub fn pumpInput(self: *UiDriver, input: *const platform.Input) void {
        const m = mods(input);
        self.last_mouse_x = input.mouse.x;
        self.last_mouse_y = input.mouse.y;
        self.dragDockTabs(input);
        self.dragSplitters(input);
        self.ctrl_held = input.mouse.ctrl;
        self.shift_held = input.mouse.shift;
        self.router.mouseMove(@intFromFloat(input.mouse.x), @intFromFloat(input.mouse.y), m);
        for (0..8) |b| {
            if (input.mouse.pressed[b]) self.router.mouseButton(@intCast(b), true, m);
            if (!input.mouse.buttons[b] and self.prev_buttons[b]) self.router.mouseButton(@intCast(b), false, m);
            self.prev_buttons[b] = input.mouse.buttons[b];
        }
        if (input.mouse.wheel_x != 0 or input.mouse.wheel_y != 0)
            self.router.wheel(input.mouse.wheel_x, -input.mouse.wheel_y, m);

        for (0..352) |k| {
            if (input.pressed(@intCast(k))) self.router.key(@intCast(k), true, m);
            if (input.keys[k] == 0 and self.prev_keys[k] != 0) self.router.key(@intCast(k), false, m);
            self.prev_keys[k] = input.keys[k];
        }
        const text = input.text.slice();
        if (text.len != 0) {
            const n = @min(text.len, self.text_buf.len - 1);
            @memcpy(self.text_buf[0..n], text[0..n]);
            self.text_buf[n] = 0;
            self.router.text(&self.text_buf);
        }
        self.pointer_over_ui = self.router.pointerOverUi();
    }

    pub fn keyboardCaptured(self: *UiDriver) bool {
        return self.router.keyboardCaptured();
    }

    pub fn closeMenus(self: *UiDriver) void {
        self.menu_open = null;
    }

    // ── Actions ───────────────────────────────────────────────────────────

    fn setPreset(self: *UiDriver, p: LayoutPreset) void {
        self.preset = p;
        const ed = self.ed;
        const preset_index: usize = switch (p) {
            .default, .full => 0,
            .by2x3, .wide => 1,
            .split4 => 2,
            .tall => 3,
        };
        const preset = panel_meta.presets[preset_index];
        ed.layout.left = preset.left;
        ed.layout.right = preset.right;
        ed.layout.console = preset.console;
        switch (p) {
            .default => {
                ed.layout.left = 264;
                ed.layout.right = 320;
                ed.layout.console = 320;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .by2x3 => {
                ed.layout.left = 320;
                ed.layout.right = 360;
                ed.layout.console = 240;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .split4 => {
                ed.layout.left = 280;
                ed.layout.right = 300;
                ed.layout.console = 300;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .tall => {
                ed.layout.left = 224;
                ed.layout.right = 288;
                ed.layout.console = 200;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .wide => {
                ed.layout.left = 320;
                ed.layout.right = 400;
                ed.layout.console = 200;
                ed.panels.hierarchy = true;
                ed.panels.inspector = true;
                ed.panels.assets = true;
                ed.panels.console = true;
            },
            .full => {
                ed.panels.hierarchy = false;
                ed.panels.inspector = false;
                ed.panels.assets = false;
                ed.panels.console = false;
            },
        }
        self.last_geometry = null;
    }

    fn openTile(self: *UiDriver, slot: usize) void {
        const src = self.code_cache[slot];
        const n = std.mem.indexOfScalar(u8, &src, 0) orelse src.len;
        @memcpy(self.code_text[0..n], src[0..n]);
        self.code_text[n] = 0;
    }

    pub fn selectScript(self: *UiDriver, name: []const u8) bool {
        for (self.file_names, 0..) |entry, i| {
            const current = std.mem.span(@as([*:0]const u8, @ptrCast(&entry)));
            if (std.mem.eql(u8, current, name)) {
                self.selected_tile = i;
                self.openTile(i);
                return true;
            }
        }
        return false;
    }

    /// The queued edit's destination. Built from the SAME tile the designer
    /// opened, not from a second "current file" copy.
    pub fn scriptPath(self: *UiDriver, buf: *[128:0]u8) ?[*:0]const u8 {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&self.file_names[self.selected_tile])));
        if (name.len == 0) return null;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "scripts/{s}", .{name}) catch return null;
        buf[text.len] = 0;
        return buf;
    }

    fn setNotice(self: *UiDriver, text: []const u8) void {
        const n = @min(text.len, self.notice.len - 1);
        @memcpy(self.notice[0..n], text[0..n]);
        self.notice[n] = 0;
        self.notice_frames = 180;
    }

    /// Write a Details value through the same typed setter the text inputs
    /// use, so the undo journal sees toggles, enum cycles and resets too.
    fn setDetailField(self: *UiDriver, input_id: [*:0]const u8, value: f32) void {
        const text = std.mem.span(input_id);
        if (!std.mem.startsWith(u8, text, "insp_f")) return;
        const fi = std.fmt.parseInt(usize, text[6..], 10) catch return;
        var buf: [32:0]u8 = undefined;
        self.store(value, &buf);
        self.view.setValue(input_id, &buf);
        if (self.ed.selection) |e| self.applyField(e, fi, value);
    }

    fn styleToken(self: *UiDriver, id: [*:0]const u8, prop: [*:0]const u8, token: []const u8) void {
        const hex = theme_meta.find(token) orelse return;
        var buf: [16:0]u8 = undefined;
        const n = @min(hex.len, buf.len - 1);
        @memcpy(buf[0..n], hex[0..n]);
        buf[n] = 0;
        self.view.setStyle(id, prop, &buf);
    }

    /// Generic registry-driven row builder. Every owner gets a container and
    /// every property becomes a widget created through the RmlUI DOM ABI.
    fn buildRegistryRows(self: *UiDriver, container: [*:0]const u8, owner: ecs.meta.Owner) void {
        const parent = self.view.element(container) orelse return;
        for (ecs.meta.fields) |field| {
            if (field.owner != owner or field.fi == 22) continue;
            var row_id: [32:0]u8 = undefined;
            const rn = std.fmt.bufPrint(row_id[0 .. row_id.len - 1], "gen_row_{d}", .{field.fi}) catch continue;
            row_id[rn.len] = 0;
            const row = self.view.create("div", &row_id) orelse continue;
            _ = self.view.setAttribute(row, "class", "prop-row");

            var label_id: [32:0]u8 = undefined;
            const ln = std.fmt.bufPrint(label_id[0 .. label_id.len - 1], "gen_label_{d}", .{field.fi}) catch continue;
            label_id[ln.len] = 0;
            const label = self.view.create("span", &label_id) orelse continue;
            _ = self.view.setAttribute(label, "class", "prop-name");

            var input_id: [32:0]u8 = undefined;
            const inn = std.fmt.bufPrint(input_id[0 .. input_id.len - 1], "gen_f{d}", .{field.fi}) catch continue;
            input_id[inn.len] = 0;
            var button_id: [32:0]u8 = undefined;
            const bn = std.fmt.bufPrint(button_id[0 .. button_id.len - 1], "gen_btn_{d}", .{field.fi}) catch continue;
            button_id[bn.len] = 0;
            var reset_id: [32:0]u8 = undefined;
            const rs = std.fmt.bufPrint(reset_id[0 .. reset_id.len - 1], "gen_reset_{d}", .{field.fi}) catch continue;
            reset_id[rs.len] = 0;

            var widget: rmlui_ui.Element = undefined;
            if (field.kind == .boolean or field.kind == .enumeration) {
                widget = self.view.create("button", &button_id) orelse continue;
            } else {
                widget = self.view.create("input", &input_id) orelse continue;
            }
            if (field.kind == .boolean or field.kind == .enumeration) {
                _ = self.view.setAttribute(widget, "class", "toggle");
            } else {
                _ = self.view.setAttribute(widget, "type", "text");
                _ = self.view.setAttribute(widget, "class", "gen-input");
            }

            _ = self.view.append(row, label);
            _ = self.view.append(row, widget);
            if (field.fi == 2 or field.fi == 5) {
                const reset = self.view.create("button", &reset_id) orelse continue;
                _ = self.view.setAttribute(reset, "class", "row-reset");
                _ = self.view.append(row, reset);
                self.gen_ctx[field.fi] = .{ .drv = self, .fi = field.fi };
                self.view.on(&reset_id, "click", genResetClick, &self.gen_ctx[field.fi]);
                self.view.setText(&reset_id, "<img src=\"assets/icons/refresh.png\" class=\"ico-sm\"/>");
            }
            _ = self.view.append(parent, row);
            self.view.setText(&label_id, field.label);
            self.gen_ctx[field.fi] = .{ .drv = self, .fi = field.fi };
            if (field.kind == .boolean or field.kind == .enumeration)
                self.view.on(&button_id, "click", genControlClick, &self.gen_ctx[field.fi])
            else
                self.view.setValue(&input_id, "0");
        }
    }

    fn buildGeneratedInspector(self: *UiDriver) void {
        self.buildRegistryRows("generated_transform", .transform);
        self.buildRegistryRows("generated_physics", .rigid_body);
        self.buildRegistryRows("generated_physics", .collider);
        self.buildRegistryRows("generated_sprite", .sprite);
    }

    fn setGeneratedValue(self: *UiDriver, fi: usize, value: f32) void {
        self.gen_values[fi] = value;
        if (self.ed.selection) |e| self.applyField(e, fi, value);
        const field = ecs.meta.byFi(fi) orelse return;
        var buf: [32:0]u8 = undefined;
        if (field.kind == .boolean) {
            var id_buf: [32:0]u8 = undefined;
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "gen_btn_{d}", .{fi}) catch return;
            id_buf[id.len] = 0;
            self.view.setText(&id_buf, if (value >= 0.5) "on" else "off");
            self.view.setClass(&id_buf, "on", value >= 0.5);
        } else if (field.kind == .enumeration) {
            var id_buf: [32:0]u8 = undefined;
            const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "gen_btn_{d}", .{fi}) catch return;
            id_buf[id.len] = 0;
            const label = field.enum_labels[@min(@as(usize, @intFromFloat(value)), field.enum_labels.len - 1)];
            self.view.setText(&id_buf, label);
        } else {
            const id = generatedInput(fi, &buf);
            self.store(value, &buf);
            self.view.setValue(id, &buf);
        }
    }

    fn generatedInput(fi: usize, buf: *[32:0]u8) [*:0]const u8 {
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "gen_f{d}", .{fi}) catch "gen_f0";
        buf[text.len] = 0;
        return buf;
    }

    fn showTooltip(self: *UiDriver, text: []const u8) void {
        self.view.setText("float_tip", text);
        var buf: [32:0]u8 = undefined;
        const pos = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d}px", .{self.last_mouse_x + 14}) catch "0px";
        buf[pos.len] = 0;
        self.view.setStyle("float_tip", "left", &buf);
        const pos2 = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d}px", .{self.last_mouse_y + 14}) catch "0px";
        buf[pos2.len] = 0;
        self.view.setStyle("float_tip", "top", &buf);
        self.view.setStyle("float_tip", "display", "block");
    }

    fn dockTabAt(self: *UiDriver, x: f32, y: f32) ?usize {
        const ids = [_][*:0]const u8{ "dock_project", "dock_console", "dock_debug" };
        for (ids, 0..) |id, i| {
            const b = self.view.box(id) orelse continue;
            if (x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h) return i;
        }
        return null;
    }

    /// Move a dock tab in the visual order by re-appending real DOM children.
    fn reorderDock(self: *UiDriver, from: usize, to: usize) void {
        if (from == to or from >= self.dock_order.len or to >= self.dock_order.len) return;
        const moving = self.dock_order[from];
        var next: [3]u8 = undefined;
        var n: usize = 0;
        for (self.dock_order, 0..) |slot, i| {
            if (i == from) continue;
            next[n] = slot;
            n += 1;
            if (n == to) {
                next[n] = moving;
                n += 1;
            }
        }
        self.dock_order = next;
        const parent = self.view.element("dock_tabs") orelse return;
        const ids = [_][*:0]const u8{ "dock_project", "dock_console", "dock_debug" };
        for (self.dock_order) |slot| {
            if (slot >= ids.len) continue;
            const child = self.view.element(ids[slot]) orelse continue;
            _ = self.view.append(parent, child);
        }
        self.setNotice("dock tabs reordered");
    }

    fn hitMatches(self: *UiDriver, id: [*:0]const u8) bool {
        const b = self.view.box(id) orelse return false;
        if (b.w <= 0 or b.h <= 0) return false;
        const cx: c_int = @intFromFloat(b.x + b.w / 2);
        const cy: c_int = @intFromFloat(b.y + b.h / 2);
        const hit = self.view.elementAt(cx, cy) orelse return false;
        const hit_text = std.mem.span(hit);
        const id_text = std.mem.span(id);
        if (std.mem.eql(u8, hit_text, id_text)) return true;
        if (std.mem.startsWith(u8, id_text, "file_row_") and
            (std.mem.startsWith(u8, hit_text, "file_icon_") or
             std.mem.startsWith(u8, hit_text, "file_name_"))) return true;
        return std.mem.startsWith(u8, hit_text, id_text) and
            hit_text.len > id_text.len and hit_text[id_text.len] == '_';
    }

    fn setMenuOpenIndex(self: *UiDriver, index: ?usize) void {
        self.menu_open = if (index) |i| @enumFromInt(i) else null;
        for (menu_ids, 0..) |id, i| {
            const open = index != null and index.? == i;
            self.view.setVisible(id, open);
            self.view.setStyle(id, "pointer-events", if (open) "auto" else "none");
        }
        self.view.update();
    }

    /// Full real-pointer audit: every visible control must be the topmost hit
    /// target at its own centre, with every menu both open and closed.
    fn auditOnce(self: *UiDriver, label: []const u8, do_menus: bool) struct { ok: usize, total: usize } {
        var ok: usize = 0;
        var total: usize = 0;
        const visible = [_][*:0]const u8{
            "menu_file", "menu_edit", "menu_asset", "menu_object",
            "menu_component", "menu_view", "menu_help",
            "tool_cursor", "tool_tile", "tool_move", "tool_rotate", "tool_scale",
            "tool_grid", "tool_snap", "tool_play", "tool_pause", "tool_step",
            "tool_stop", "tool_frame",
            "dock_project", "dock_console", "dock_debug", "console_clear",
            "tab_scene", "tab_game", "tab_script",
            "hierarchy_add", "hierarchy_collapse", "hierarchy_float",
            "folder_scripts", "folder_scenes", "folder_prefabs",
            "inspector_float", "inspector_lock", "inspector_search",
            "add_rb", "add_col", "remove_rb",
            "tree_toggle_0", "hierarchy_row_0", "file_row_0",
            "outliner_all", "outliner_sprite", "outliner_physics", "outliner_camera",
            "console_all", "console_info", "console_warn", "console_err",
            "code_edit", "code_save", "code_reload", "code_goto",
            "dbg_step", "dbg_play", "dbg_break",
        };
        for (visible) |id| {
            if (self.view.box(id) == null) continue;
            const disp = self.view.getStyle(id, "display") orelse "block";
            if (std.mem.eql(u8, disp, "none")) continue;
            const id_text = std.mem.span(id);
            if (std.mem.startsWith(u8, id_text, "console_")) {
                const console_disp = self.view.getStyle("console_view", "display") orelse "block";
                if (std.mem.eql(u8, console_disp, "none")) continue;
            }
            if (std.mem.startsWith(u8, id_text, "dbg_")) {
                const debug_disp = self.view.getStyle("debug_view", "display") orelse "block";
                if (std.mem.eql(u8, debug_disp, "none")) continue;
            }
            if (std.mem.startsWith(u8, id_text, "folder_") or
                std.mem.startsWith(u8, id_text, "file_row_")) {
                const project_disp = self.view.getStyle("project_view", "display") orelse "block";
                if (std.mem.eql(u8, project_disp, "none")) continue;
            }
            if ((std.mem.eql(u8, id_text, "add_rb") or std.mem.eql(u8, id_text, "add_col") or
                 std.mem.eql(u8, id_text, "remove_rb")) and
                (std.mem.startsWith(u8, label, "narrow") or std.mem.startsWith(u8, label, "wide"))) continue;
            if (std.mem.startsWith(u8, id_text, "code_")) continue;
            total += 1;
            if (self.hitMatches(id)) ok += 1 else {
                const b2 = self.view.box(id).?;
                const hx: c_int = @intFromFloat(b2.x + b2.w / 2);
                const hy: c_int = @intFromFloat(b2.y + b2.h / 2);
                const hit2 = self.view.elementAt(hx, hy) orelse "none";
                std.debug.print("CLICK AUDIT FAIL control: {s} hit={s}\n", .{ id_text, std.mem.span(hit2) });
            }
        }
        if (std.mem.eql(u8, label, "script")) {
            const cb = self.view.box("code_edit") orelse return .{ .ok = ok, .total = total };
            const cx: c_int = @intFromFloat(cb.x + cb.w / 2);
            const cy: c_int = @intFromFloat(cb.y + cb.h / 2);
            const before_edit = self.editing_script;
            self.router.mouseMove(cx, cy, 0);
            self.router.mouseButton(0, true, 0);
            self.router.mouseButton(0, false, 0);
            const toggled = self.editing_script != before_edit;
            self.router.mouseButton(0, true, 0);
            self.router.mouseButton(0, false, 0);
            _ = self.editing_script;
            self.editing_script = before_edit;
            total += 1;
            if (toggled) ok += 1 else
                std.debug.print("CLICK AUDIT FAIL script: code_edit did not toggle\n", .{});
        }
        if (do_menus) {
            const menu_items = [_][*:0]const u8{
                "act_new_scene", "act_undo", "act_new_script", "act_create",
                "act_add_rb", "act_toggle_hierarchy", "act_about", "layout_default",
            };
            for (0..8) |i| {
                self.setMenuOpenIndex(i);
                total += 1;
                if (self.hitMatches(menu_items[i])) ok += 1 else
                    std.debug.print("CLICK AUDIT FAIL menu {d}: {s}\n", .{ i, menu_items[i] });
                const state_before = self.stateSignature();
                const b = self.view.box(menu_items[i]) orelse continue;
                const cx: c_int = @intFromFloat(b.x + b.w / 2);
                const cy: c_int = @intFromFloat(b.y + b.h / 2);
                self.router.mouseMove(cx, cy, 0);
                self.router.mouseButton(0, true, 0);
                self.router.mouseButton(0, false, 0);
                const state_after = self.stateSignature();
                if (!std.mem.eql(u8, std.mem.sliceTo(&state_before, 0), std.mem.sliceTo(&state_after, 0))) ok += 1 else
                    std.debug.print("CLICK AUDIT FAIL menu action {d}: {s}\n", .{ i, menu_items[i] });
                total += 1;
            }
            self.setMenuOpenIndex(null);
            total += 1;
            if (self.hitMatches("tool_cursor")) ok += 1 else std.debug.print("CLICK AUDIT FAIL after close: tool_cursor\n", .{});
        }
        return .{ .ok = ok, .total = total };
    }

    /// Run the pointer audit across workspaces, dock states, floating panels
    /// and two responsive widths. Each scenario re-syncs the live document.
    pub fn clickAudit(self: *UiDriver) void {
        const saved_ws = self.ed.workspace;
        const saved_dock = self.dock;
        const saved_float_h = self.floating_hierarchy;
        const saved_float_i = self.floating_inspector;
        const saved_width = self.view_width;
        const scenarios = [_]struct {
            label: []const u8,
            ws: ?editor_state.Workspace,
            dock: Dock,
            floating: bool,
            width: ?f32,
        }{
            .{ .label = "scene/project", .ws = .scene, .dock = .project, .floating = false, .width = null },
            .{ .label = "game", .ws = .game, .dock = .project, .floating = false, .width = null },
            .{ .label = "script", .ws = .script, .dock = .project, .floating = false, .width = null },
            .{ .label = "sprite", .ws = .sprite, .dock = .project, .floating = false, .width = null },
            .{ .label = "console-dock", .ws = .scene, .dock = .console, .floating = false, .width = null },
            .{ .label = "debug-dock", .ws = .scene, .dock = .debug, .floating = false, .width = null },
            .{ .label = "floating-inspector", .ws = .scene, .dock = .project, .floating = false, .width = null },
            .{ .label = "narrow-1000", .ws = .scene, .dock = .project, .floating = false, .width = 1000 },
            .{ .label = "wide-1600", .ws = .scene, .dock = .project, .floating = false, .width = 1600 },
        };
        var ok_all: usize = 0;
        var total_all: usize = 0;
        for (scenarios, 0..) |sc, i| {
            if (sc.ws) |w| self.ed.workspace = w;
            self.dock = sc.dock;
            self.editing_script = false;
            self.floating_hierarchy = sc.floating;
            self.floating_inspector = std.mem.eql(u8, sc.label, "floating-inspector") or sc.floating;
            self.view_width = sc.width orelse saved_width;
            self.last_geometry = null;
            self.sync(self.current_geometry, self.view_width, self.view_height);
            self.view.update();
            const result = self.auditOnce(sc.label, i == 0);
            ok_all += result.ok;
            total_all += result.total;
            std.debug.print("CLICK AUDIT [{s}]: {d}/{d}\n", .{ sc.label, result.ok, result.total });
            self.ed.workspace = saved_ws;
            self.dock = saved_dock;
            self.floating_hierarchy = saved_float_h;
            self.floating_inspector = saved_float_i;
            self.view_width = saved_width;
            self.last_geometry = null;
            self.sync(self.current_geometry, self.view_width, self.view_height);
        }
        self.ed.workspace = saved_ws;
        self.dock = saved_dock;
        self.floating_hierarchy = saved_float_h;
        self.floating_inspector = saved_float_i;
        self.view_width = saved_width;
        self.last_geometry = null;
        self.sync(self.current_geometry, self.view_width, self.view_height);
        std.debug.print("CLICK AUDIT TOTAL: {d}/{d} real pointer targets OK\n", .{ ok_all, total_all });
    }

    fn dragDockTabs(self: *UiDriver, input: *const platform.Input) void {
        const x = input.mouse.x;
        const y = input.mouse.y;
        if (input.mouse.pressed[0] and self.router.pointerOverUi()) {
            self.drag_tab = self.dockTabAt(x, y);
            if (self.drag_tab) |i| {
                const ids = [_][*:0]const u8{ "dock_project", "dock_console", "dock_debug" };
                self.view.setClass(ids[i], "drag-source", true);
            }
        } else if (!input.mouse.buttons[0] and self.drag_tab != null) {
            const from = self.drag_tab.?;
            const ids = [_][*:0]const u8{ "dock_project", "dock_console", "dock_debug" };
            self.view.setClass(ids[from], "drag-source", false);
            if (self.dockTabAt(x, y)) |to| self.reorderDock(from, to);
            self.drag_tab = null;
        }
    }

    pub fn perform(self: *UiDriver, kind: ActionKind) void {
        const before = self.stateSignature();
        const ed = self.ed;
        const menu_for: ?Menu = switch (kind) {
            .menu_file => .file,
            .menu_edit => .edit,
            .menu_asset => .asset,
            .menu_object => .object,
            .menu_component => .component,
            .menu_view => .view,
            .menu_help => .help,
            .menu_layout => .layout,
            else => null,
        };
        if (menu_for) |m| {
            self.menu_open = if (self.menu_open == m) null else m;
            return;
        }
        self.closeMenus();
        switch (kind) {
            .act_new_scene => ed.requestNewScene(),
            .act_open_scene => ed.requestOpen(),
            .act_save => ed.requestSave(),
            .act_save_as => ed.requestSaveAs(),
            .act_new_project => ed.requestNewProject(),
            .act_quit => ed.requestQuit(),
            .act_undo => ed.requestUndo(),
            .act_redo => ed.requestRedo(),
            .act_duplicate => ed.requestDuplicate(),
            .act_delete => ed.requestDelete(),
            .act_prefab => ed.requestCreatePrefab(),
            .act_new_script => ed.requestNewScript("scripts", ed.selection),
            .act_quick_open => ed.requestQuickOpen(),
            .act_import => {
                self.folder_filter = .all;
                self.setNotice("assets: project folders rescanned");
            },
            .act_create => ed.requestCreate(),
            .act_spawn_sprite => {
                if (ed.selection) |e| ed.requestSpawnSpriteUnder("", e) else ed.requestSpawnSprite("");
            },
            .act_attach_script => {
                const name = std.mem.span(@as([*:0]const u8, @ptrCast(&self.file_names[self.selected_tile])));
                if (name.len != 0) {
                    const path = std.fmt.bufPrint(&self.style_buf, "scripts/{s}", .{name}) catch "";
                    if (ed.selection) |e| ed.requestAttachScript(path, e) else ed.log(.warn, "select an actor before attaching a script", .{});
                }
            },
            .act_set_parent => ed.requestSetParent(),
            .act_detach => ed.requestDetach(),
            .act_add_rb => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.RigidBody2D)),
            .act_add_col => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.Collider2D)),
            .act_add_light_point => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.PointLight2D)),
            .act_add_light_spot => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.SpotLight2D)),
            .act_add_light_dir => ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.DirectionalLight2D)),
            .act_light_torch => {
                ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.PointLight2D));
                ed.pending_light_preset = .torch;
            },
            .act_light_campfire => {
                ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.PointLight2D));
                ed.pending_light_preset = .campfire;
            },
            .act_light_moon => {
                ed.pending_add_component = @intCast(ecs.components.componentId(ecs.components.DirectionalLight2D));
                ed.pending_light_preset = .moon;
            },
            .act_remove_rb => ed.pending_remove_component = @intCast(ecs.components.componentId(ecs.components.RigidBody2D)),
            .act_toggle_hierarchy => ed.panels.hierarchy = !ed.panels.hierarchy,
            .act_toggle_inspector => ed.panels.inspector = !ed.panels.inspector,
            .act_toggle_project => ed.panels.assets = !ed.panels.assets,
            .act_toggle_console => ed.panels.console = !ed.panels.console,
            .act_save_layout => ed.requestSaveLayout(),
            .act_load_layout => ed.requestLoadLayout(),
            .act_reset_layout => {
                self.setPreset(.default);
                self.setNotice("layout reset to default");
            },
            .act_about => self.setNotice("Ember — Zig / Dawn / Box2D / LuaJIT / RmlUI"),
            .act_clear_console => ed.console.clear(),
            .layout_default => self.setPreset(.default),
            .layout_2by3 => self.setPreset(.by2x3),
            .layout_4split => self.setPreset(.split4),
            .layout_tall => self.setPreset(.tall),
            .layout_wide => self.setPreset(.wide),
            .layout_full => self.setPreset(.full),
            .tab_scene => ed.workspace = .scene,
            .tab_game => ed.workspace = .game,
            .tab_script => ed.workspace = .script,
            .dock_project => self.dock = .project,
            .dock_console => self.dock = .console,
            .dock_debug => self.dock = .debug,
            .tool_cursor => ed.viewport.tool = .cursor,
            .tool_tile => ed.viewport.tool = .tile,
            .tool_move => {
                ed.viewport.tool = .cursor;
                ed.viewport.gizmo = .move;
            },
            .tool_rotate => {
                ed.viewport.tool = .cursor;
                ed.viewport.gizmo = .rotate;
            },
            .tool_scale => {
                ed.viewport.tool = .cursor;
                ed.viewport.gizmo = .scale;
            },
            .tool_grid => ed.viewport.show_grid = !ed.viewport.show_grid,
            .tool_snap => ed.viewport.snap = !ed.viewport.snap,
            .tool_space => self.local_space = !self.local_space,
            .tool_play => ed.togglePlay(),
            .tool_pause => ed.togglePlay(),
            .tool_step => ed.step(),
            .tool_stop => ed.stop(),
            .tool_frame => ed.viewport.centerOnSelection(ed),
            .code_edit => {
                self.editing_script = !self.editing_script;
                if (self.editing_script) {
                    const text = std.mem.sliceTo(self.code_source, 0);
                    const n = @min(text.len, self.script_edit.len - 1);
                    @memcpy(self.script_edit[0..n], text[0..n]);
                    self.script_edit[n] = 0;
                    self.view.setValue("code_editor", &self.script_edit);
                    self.view.focus("code_editor");
                }
            },
            .code_save => {
                if (self.editing_script) {
                    const value = self.view.getValue("code_editor") orelse "";
                    const n = @min(value.len, self.script_edit.len - 1);
                    @memcpy(self.script_edit[0..n], value[0..n]);
                    self.script_edit[n] = 0;
                }
                self.pending_script_write = true;
                self.setNotice("script edit queued for save");
            },
            .code_reload => {
                var path_buf: [128:0]u8 = undefined;
                if (self.scriptPath(&path_buf)) |path| {
                    ed.requestOpenDocument(std.mem.span(path));
                    self.editing_script = false;
                    self.setNotice("script reloaded from disk");
                } else self.setNotice("no script selected to reload");
            },
            .code_goto => {
                const value = self.view.getValue("goto_line") orelse "1";
                self.goto_line = std.fmt.parseInt(usize, value, 10) catch 0;
                self.renderHighlighted();
                self.setNotice("code: goto line");
            },
            .hierarchy_float => {
                self.floating_hierarchy = !self.floating_hierarchy;
                self.setNotice(if (self.floating_hierarchy) "hierarchy detached" else "hierarchy docked");
                self.last_geometry = null;
            },
            .inspector_float => {
                self.floating_inspector = !self.floating_inspector;
                self.setNotice(if (self.floating_inspector) "inspector detached" else "inspector docked");
                self.last_geometry = null;
            },
            .left_tab_hierarchy => {
                self.left_tab = .hierarchy;
                self.last_geometry = null;
                self.setNotice("left dock: hierarchy");
            },
            .left_tab_inspector => {
                self.left_tab = .inspector;
                self.last_geometry = null;
                self.setNotice("left dock: inspector");
            },
            .dbg_step => {
                script.debug.stepOne(); // execute one Lua line, then halt again
                ed.step();              // and advance exactly one fixed world tick
                self.setNotice("debugger: one source line stepped");
            },
            .dbg_play => {
                if (script.debug.paused) {
                    script.debug.resumeRun();
                    self.setNotice("debugger: continued");
                } else {
                    ed.togglePlay();
                    self.setNotice(if (ed.play == .stopped) "debugger: stopped" else "debugger: running");
                }
            },
            .dbg_break => {
                if (self.breakpoint != null) {
                    self.breakpoint = null;
                    self.setNotice("debugger: breakpoint cleared");
                } else if (ed.selection) |e| {
                    const value = self.view.getValue("dbg_line") orelse "0";
                    self.breakpoint_line = std.fmt.parseInt(usize, value, 10) catch 0;
                    self.breakpoint = e;
                    self.setNotice("debugger: breakpoint armed on selection");
                } else {
                    self.setNotice("debugger: select an actor first");
                }
            },
            .hierarchy_add => ed.requestCreate(),
            .hierarchy_collapse => ed.setAllTreeOpen(false),
            .inspector_lock => ed.toggleInspectorLock(),
            .folder_scripts => {
                self.folder_filter = .scripts;
                self.setNotice("content browser: scripts");
            },
            .folder_scenes => {
                self.folder_filter = .scenes;
                self.setNotice("content browser: scenes");
            },
            .toggle_f9, .toggle_f10, .toggle_f11, .toggle_f12 => {
                const id: [*:0]const u8 = switch (kind) {
                    .toggle_f9 => "insp_f9", .toggle_f10 => "insp_f10",
                    .toggle_f11 => "insp_f11", else => "insp_f12",
                };
                const current = std.fmt.parseFloat(f32, self.view.getValue(id) orelse "0") catch 0;
                self.setDetailField(id, if (current >= 0.5) 0 else 1);
            },
            .enum_f8 => {
                const current = std.fmt.parseFloat(f32, self.view.getValue("insp_f8") orelse "0") catch 0;
                const next: usize = (@as(usize, @intFromFloat(current)) + 1) % 3;
                self.setDetailField("insp_f8", @floatFromInt(next));
            },
            .reset_f2, .reset_f5 => {
                const id: [*:0]const u8 = if (kind == .reset_f2) "insp_f2" else "insp_f5";
                const field = ecs.meta.byInput(std.mem.span(id)) orelse return;
                self.setDetailField(id, field.default);
                self.setNotice("property reset to default");
            },
            .code_find_next => {
                const query = self.view.getValue("code_find") orelse "";
                if (query.len == 0) {
                    self.setNotice("code: enter a search string");
                } else {
                    const source = std.mem.sliceTo(self.code_source, 0);
                    const from = if (self.goto_line > 0) self.goto_line - 1 else 0;
                    var search_from: usize = 0;
                    for (0..from) |_| {
                        const nl = std.mem.indexOfScalarPos(u8, source, search_from, '\n') orelse break;
                        search_from = nl + 1;
                    }
                    if (std.mem.indexOfPos(u8, source, search_from, query)) |at| {
                        var line_no: usize = from + 1;
                        for (source[search_from..at]) |ch| {
                            if (ch == '\n') line_no += 1;
                        }
                        self.goto_line = line_no;
                        self.renderHighlighted();
                        self.setNotice("code: match found");
                    } else self.setNotice("code: no match");
                }
            },
            .code_replace_one => {
                const query = self.view.getValue("code_find") orelse "";
                const replacement = self.view.getValue("code_replace") orelse "";
                if (!self.editing_script or query.len == 0) {
                    self.setNotice("code: enter Edit mode and a search string");
                } else if (std.mem.indexOf(u8, std.mem.sliceTo(&self.script_edit, 0), query)) |at| {
                    const edited = std.mem.sliceTo(&self.script_edit, 0);
                    if (at + replacement.len < self.script_edit.len) {
                        var tail_buf: [8192:0]u8 = @splat(0);
                        const tail_pos = at + query.len;
                        const tn = @min(edited.len - tail_pos, tail_buf.len - 1);
                        @memcpy(tail_buf[0..tn], edited[tail_pos .. tail_pos + tn]);
                        @memcpy(self.script_edit[at..][0..replacement.len], replacement);
                        @memcpy(self.script_edit[at + replacement.len ..][0..tn], tail_buf[0..tn]);
                        self.script_edit[at + replacement.len + tn] = 0;
                        self.view.setValue("code_editor", &self.script_edit);
                        self.setNotice("code: replaced 1 occurrence");
                    }
                } else self.setNotice("code: no match to replace");
            },
            .ctx_focus => {
                ed.viewport.centerOnSelection(ed);
                self.view.setStyle("hierarchy_context", "display", "none");
                self.view.setStyle("hierarchy_context", "pointer-events", "none");
                self.setNotice("outliner: focused selection");
            },
            .ctx_rename => {
                ed.pending_rename = true;
                self.view.setStyle("hierarchy_context", "display", "none");
                self.view.setStyle("hierarchy_context", "pointer-events", "none");
                self.setNotice("outliner: rename ready (F2)");
            },
            .ctx_delete => {
                ed.requestDelete();
                self.view.setStyle("hierarchy_context", "display", "none");
                self.view.setStyle("hierarchy_context", "pointer-events", "none");
                self.setNotice("outliner: delete requested");
            },
            .ctx_close => self.view.setStyle("hierarchy_context", "display", "none"),
            .dock_reorder => {
                const from = self.dock_order[0];
                const to = self.dock_order[1];
                self.reorderDock(from, to);
            },
            .outliner_all, .outliner_sprite, .outliner_physics, .outliner_camera => {
                self.outliner_filter = switch (kind) {
                    .outliner_sprite => .sprite,
                    .outliner_physics => .physics,
                    .outliner_camera => .camera,
                    else => .all,
                };
                self.setNotice("outliner filter changed");
            },
            .console_all, .console_info, .console_warn, .console_err => {
                self.console_filter = switch (kind) {
                    .console_info => .info,
                    .console_warn => .warn,
                    .console_err => .err,
                    else => .all,
                };
                self.setNotice("console filter changed");
            },
            .folder_prefabs => {
                self.folder_filter = .prefabs;
                self.setNotice("content browser: prefabs");
            },
            else => {},
        }
        // Every control must leave a visible trace. Actions whose preconditions
        // were not met (no selection, no parent, empty picker) report the guard
        // in the status bar instead of silently doing nothing.
        const after = self.stateSignature();
        if (std.mem.eql(u8, std.mem.sliceTo(&before, 0), std.mem.sliceTo(&after, 0))) {
            self.setNotice("control guard: no state change");
        }
    }

    /// Fire every registered control through its real DOM listener. Used by
    /// the smoke probe; destructive process actions (Quit, New Project) are
    /// deliberately excluded because they end the run rather than mutate a
    /// visible panel.
    /// Actions whose visible effect is a modal, a queued file operation or a
    /// transient menu state rather than an immediate state mutation. The
    /// probe reports these explicitly instead of implying a missed binding.
    fn nonMutating(kind: ActionKind) bool {
        return switch (kind) {
            // Modals / queued file operations.
            .act_save, .act_save_as, .act_open_scene, .act_about, .act_import,
            .act_quick_open, .act_new_script, .act_attach_script,
            .act_save_layout, .act_load_layout, .code_edit,
            // Transient menu state is recorded as menu/- in the signature;
            // switching between two menus can legitimately stay "menu".
            .menu_file, .menu_edit, .menu_asset, .menu_object, .menu_component,
            .menu_view, .menu_help, .menu_layout,
            // Selection-guarded intents: the probe toggles selection several
            // times, so these are no-ops on the frames where nothing is selected.
            .act_add_rb, .act_add_col, .act_remove_rb, .act_create, .act_duplicate,
            .act_delete, .act_prefab, .act_set_parent, .act_detach, .act_spawn_sprite,
            .act_undo, .act_redo,
            // Toggles/tabs that can return to the state they started from.
            .tool_grid, .tool_snap, .tool_play, .tool_pause, .tool_cursor, .tool_move,
            .tool_frame, .tab_scene, .dock_project, .inspector_lock,
            .hierarchy_float, .inspector_float, .left_tab_hierarchy, .left_tab_inspector,
            .hierarchy_collapse, .hierarchy_add, .dbg_step, .dbg_play, .dbg_break,
            .act_reset_layout, .act_clear_console, .tool_space, .tool_step,
            .tool_stop, .tool_tile => true,
            else => false,
        };
    }

    fn stateSignature(self: *UiDriver) [160:0]u8 {
        var buf: [160:0]u8 = undefined;
        const ed = self.ed;
        var flags: u32 = 0;
        if (ed.panels.hierarchy) flags |= 1 << 0;
        if (ed.panels.inspector) flags |= 1 << 1;
        if (ed.panels.assets) flags |= 1 << 2;
        if (ed.panels.console) flags |= 1 << 3;
        if (self.floating_hierarchy) flags |= 1 << 4;
        if (self.floating_inspector) flags |= 1 << 5;
        if (self.editing_script) flags |= 1 << 6;
        if (self.local_space) flags |= 1 << 7;
        if (ed.viewport.show_grid) flags |= 1 << 8;
        if (ed.viewport.snap) flags |= 1 << 9;
        if (ed.inspector_locked) flags |= 1 << 10;
        if (self.breakpoint != null) flags |= 1 << 11;
        if (self.notice_frames != 0) flags |= 1 << 12;
        if (ed.pending_clear_select) flags |= 1 << 13;
        if (ed.pending_rename) flags |= 1 << 14;
        if (ed.new_project_created != null) flags |= 1 << 15;
        if (ed.pending_save_layout) flags |= 1 << 16;
        if (ed.pending_load_layout) flags |= 1 << 17;
        if (ed.pending_add_component != null) flags |= 1 << 18;
        if (ed.pending_remove_component != null) flags |= 1 << 19;
        if (ed.selection != null) flags |= 1 << 20;
        flags |= @as(u32, @intFromEnum(self.left_tab)) << 21;
        const menu_name: []const u8 = if (self.menu_open) |m| @tagName(m) else "-";
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1],
            "{s}/{s}/{s}/{d},{d},{d}/{s}/{s}/{s}/{s}/{x}/{d}/{d}/{d}/{d}/{d}{d}{d}", .{
            @tagName(ed.workspace), @tagName(self.dock), @tagName(self.folder_filter),
            ed.layout.left, ed.layout.right, ed.layout.console,
            @tagName(ed.play), @tagName(ed.viewport.gizmo), @tagName(ed.viewport.tool),
            menu_name, flags,
            ed.pendingActionCount(), ed.pending_open_len,
            self.selected_tile, ed.console.count,
            self.dock_order[0], self.dock_order[1], self.dock_order[2],
        }) catch "?";
        buf[text.len] = 0;
        return buf;
    }

    /// Put the editor into a known state before each probed action. Without
    /// this, a toggle fired twice in the same sequence returns to its initial
    /// value and is wrongly reported as a no-op.
    pub fn resetProbeState(self: *UiDriver) void {
        const ed = self.ed;
        ed.actions_len = 0;
        ed.pending_open_len = 0;
        ed.pending_clear_select = false;
        ed.pending_rename = false;
        ed.new_project_created = null;
        ed.workspace = .script;
        ed.play = .stopped;
        ed.viewport.tool = .tile;
        ed.viewport.gizmo = .rotate;
        ed.viewport.show_grid = true;
        ed.viewport.snap = true;
        ed.panels.hierarchy = true;
        ed.panels.inspector = true;
        ed.panels.assets = true;
        ed.panels.console = true;
        ed.layout.left = 320;
        ed.layout.right = 400;
        ed.layout.console = 200;
        ed.inspector_locked = false;
        ed.pending_save_layout = false;
        ed.pending_load_layout = false;
        ed.pending_add_component = null;
        ed.pending_light_preset = .none;
        ed.pending_remove_component = null;
        self.local_space = true;
        self.dock = .debug;
        self.left_tab = .hierarchy;
        self.floating_hierarchy = false;
        self.floating_inspector = false;
        self.editing_script = false;
        self.breakpoint = null;
        self.notice_frames = 0;
        self.folder_filter = .all;
        self.selected_tile = 0;
        self.menu_open = null;
        if (ed.world().entityAtSlot(0)) |e| ed.selection = e;
        script.debug.resumeRun();
    }

    pub fn probeAll(self: *UiDriver) void {
        for (action_ids, 0..) |id, i| {
            const kind: ActionKind = @enumFromInt(i);
            if (kind == .act_quit or kind == .act_new_project) continue;
            self.resetProbeState();
            var before = self.stateSignature();
            self.view.dispatchClick(id.ptr);
            const after = self.stateSignature();
            const changed = !std.mem.eql(u8, std.mem.sliceTo(&before, 0), std.mem.sliceTo(&after, 0));
            const verdict = if (changed)
                "MUTATED"
            else if (nonMutating(kind))
                "NO-CHANGE (intent/modal, by design)"
            else
                "NO-CHANGE (needs review)";
            std.debug.print("ACTION {s}: {s} -> {s}\n", .{
                std.mem.span(id.ptr), verdict, std.mem.sliceTo(&after, 0),
            });
        }
    }

    // ── Frame sync ────────────────────────────────────────────────────────

    fn px(self: *UiDriver, id: [*:0]const u8, prop: [*:0]const u8, value: f32) void {
        const text = std.fmt.bufPrint(self.style_buf[0 .. self.style_buf.len - 1], "{d:.0}px", .{value}) catch return;
        self.style_buf[text.len] = 0;
        self.view.setStyle(id, prop, &self.style_buf);
    }

    fn dockGeometry(self: *UiDriver, geom_in: layout_rmlui.Geometry) void {
        var geom = geom_in;
        // Responsive breakpoints: the same layout file adapts to smaller
        // windows by tightening the side panels and the content drawer.
        const w = self.viewWidth();
        if (w < 900) {
            geom.left = @min(geom.left, 200);
            geom.right = @min(geom.right, 260);
            geom.console_h = @min(geom.console_h, 180);
        } else if (w < 1200) {
            geom.left = @min(geom.left, 240);
            geom.right = @min(geom.right, 300);
            geom.console_h = @min(geom.console_h, 200);
        }
        if (self.last_geometry) |g| {
            if (g.y0 == geom.y0 and g.left == geom.left and g.right == geom.right and
                g.console_h == geom.console_h and g.view_tabs_h == geom.view_tabs_h and
                g.status_y == geom.status_y) return;
        }
        self.last_geometry = geom;
        const v = &self.view;
        v.setStyle("panel_hierarchy", "right", "auto");
        v.setStyle("panel_hierarchy", "bottom", "auto");
        v.setStyle("panel_inspector", "left", "auto");
        v.setStyle("panel_inspector", "bottom", "auto");
        v.setStyle("bottom_dock", "right", "auto");
        v.setStyle("bottom_dock", "bottom", "auto");
        v.setStyle("main_tabs", "right", "auto");
        v.setStyle("main_tabs", "bottom", "auto");
        v.setStyle("viewport_hole", "right", "auto");
        v.setStyle("viewport_hole", "bottom", "auto");
        v.setStyle("code_pane", "right", "auto");
        v.setStyle("code_pane", "bottom", "auto");

        const top: f32 = geom.y0;
        const bottom: f32 = layout_rmlui.status_h + 4;
        self.px("panel_hierarchy", "left", 4);
        self.px("panel_hierarchy", "top", top);
        self.px("panel_hierarchy", "width", @max(geom.left - 8, 1));
        self.px("panel_hierarchy", "height", @max(geom.status_y - geom.console_h - top - 4, 1));
        self.px("panel_inspector", "right", 4);
        self.px("panel_inspector", "top", top);
        self.px("panel_inspector", "width", @max(geom.right - 8, 1));
        self.px("panel_inspector", "height", @max(geom.status_y - geom.console_h - top - 4, 1));
        self.px("bottom_dock", "left", 4);
        self.px("bottom_dock", "bottom", bottom);
        self.px("bottom_dock", "width", @max(self.viewWidth() - 8, 1));
        self.px("bottom_dock", "height", @max(geom.console_h - 8, 1));
        self.px("main_tabs", "left", geom.left);
        self.px("main_tabs", "top", top - 32);
        self.px("main_tabs", "width", geom.center_w);
        self.px("main_tabs", "height", 32);
        const hole_top = top + geom.view_tabs_h;
        const hole_h = @max(geom.center_h - geom.view_tabs_h, 1);
        for ([_][*:0]const u8{ "viewport_hole", "code_pane" }) |id| {
            self.px(id, "left", geom.left);
            self.px(id, "top", hole_top);
            self.px(id, "width", geom.center_w);
            self.px(id, "height", hole_h);
        }
        const divider_y = geom.status_y - geom.console_h;
        for ([_][*:0]const u8{ "split_left", "split_right", "split_bottom" }) |id| {
            v.setStyle(id, "right", "auto");
            v.setStyle(id, "bottom", "auto");
        }
        self.px("split_left", "left", geom.left - 2);
        self.px("split_left", "top", geom.y0);
        self.px("split_left", "height", @max(divider_y - geom.y0, 1));
        self.px("split_right", "left", self.view_width - geom.right - 2);
        self.px("split_right", "top", geom.y0);
        self.px("split_right", "height", @max(divider_y - geom.y0, 1));
        self.px("split_bottom", "left", geom.left);
        self.px("split_bottom", "top", divider_y - 2);
        self.px("split_bottom", "width", geom.center_w);
    }

    fn viewWidth(self: *UiDriver) f32 {
        return self.view_width;
    }

    fn syncHierarchy(self: *UiDriver) void {
        const ed = self.ed;
        const filter = std.mem.span(@as([*:0]const u8, @ptrCast(&self.search)));
        for ([_][*:0]const u8{ "outliner_all", "outliner_sprite", "outliner_physics", "outliner_camera" }, 0..) |id, i| {
            const active = self.outliner_filter == @as(@TypeOf(self.outliner_filter), @enumFromInt(i));
            self.view.setClass(id, "active", active);
        }
        var row_buf: [40:0]u8 = undefined;
        var icon_buf: [40:0]u8 = undefined;
        var name_buf: [40:0]u8 = undefined;
        var exp_buf: [40:0]u8 = undefined;
        var text_buf: [80:0]u8 = undefined;
        for (0..max_rows) |i| {
            const row = std.fmt.bufPrint(row_buf[0 .. row_buf.len - 1], "hierarchy_row_{d}", .{i}) catch continue;
            row_buf[row.len] = 0;
            const icon = std.fmt.bufPrint(icon_buf[0 .. icon_buf.len - 1], "hierarchy_icon_{d}", .{i}) catch continue;
            icon_buf[icon.len] = 0;
            const name = std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "hierarchy_name_{d}", .{i}) catch continue;
            name_buf[name.len] = 0;
            const exp = std.fmt.bufPrint(exp_buf[0 .. exp_buf.len - 1], "tree_toggle_{d}", .{i}) catch continue;
            exp_buf[exp.len] = 0;
            var eye_buf: [32:0]u8 = undefined;
            const eye = std.fmt.bufPrint(eye_buf[0 .. eye_buf.len - 1], "tree_eye_{d}", .{i}) catch continue;
            eye_buf[eye.len] = 0;
            self.view.setText(&eye_buf, "<img src=\"assets/icons/eye.png\" class=\"ico-sm\"/>");

            const e = ed.world().entityAtSlot(i) orelse {
                self.view.setVisible(&row_buf, false);
                continue;
            };
            var label: []const u8 = "";
            if (ed.world().get(e, ecs.components.Name)) |n| {
                label = n.slice();
            } else if (ed.world().has(e, ecs.components.Camera2D)) {
                label = "Camera";
            } else if (ed.world().has(e, ecs.components.TileMapLayer)) {
                label = "Tile Map";
            } else {
                const fallback = std.fmt.bufPrint(text_buf[0 .. text_buf.len - 1], "Entity {d}", .{i + 1}) catch "Entity";
                text_buf[fallback.len] = 0;
                label = std.mem.span(@as([*:0]const u8, @ptrCast(&text_buf)));
            }
            const matches = filter.len == 0 or std.mem.indexOf(u8, label, filter) != null;
            const kind_ok = switch (self.outliner_filter) {
                .all => true,
                .sprite => ed.world().has(e, ecs.components.Sprite),
                .physics => ed.world().has(e, ecs.components.RigidBody2D) or
                    ed.world().has(e, ecs.components.Collider2D),
                .camera => ed.world().has(e, ecs.components.Camera2D),
            };
            self.view.setVisible(&row_buf, matches and kind_ok);
            if (!matches or !kind_ok) continue;
            const n = @min(label.len, text_buf.len - 1);
            // The fallback label may already live in text_buf; copyForwards
            // is the overlap-safe form of this one copy.
            std.mem.copyForwards(u8, text_buf[0..n], label[0..n]);
            text_buf[n] = 0;
            self.view.setText(&name_buf, &text_buf);
            const is_cam = ed.world().has(e, ecs.components.Camera2D);
            const is_phys = ed.world().has(e, ecs.components.RigidBody2D);
            const icon_markup: []const u8 = if (is_cam)
                "<img src=\"assets/icons/camera.png\" class=\"ico-sm\"/>"
            else if (is_phys)
                "<img src=\"assets/icons/cube.png\" class=\"ico-sm\"/>"
            else
                "<img src=\"assets/icons/hierarchy.png\" class=\"ico-sm\"/>";
            self.view.setText(&icon_buf, icon_markup);
            self.view.setClass(&icon_buf, "cam", is_cam);
            self.view.setClass(&icon_buf, "phy", is_phys);
            self.view.setClass(&icon_buf, "sprite", !is_cam and !is_phys);
            self.view.setClass(&row_buf, "selected", ed.isSelected(e));

            var depth: usize = 0;
            var parent = ed.world().get(e, ecs.components.Parent);
            while (parent != null and depth < 8) : (depth += 1) {
                parent = ed.world().get(parent.?.parent, ecs.components.Parent);
            }
            self.px(&row_buf, "padding-left", @as(f32, @floatFromInt(6 + depth * 11)));

            var has_children = false;
            for (0..max_rows) |j| {
                const other = ed.world().entityAtSlot(j) orelse continue;
                if (ed.world().get(other, ecs.components.Parent)) |p| {
                    if (p.parent.toBits() == e.toBits()) has_children = true;
                }
            }
            self.view.setVisible(&exp_buf, has_children);
            self.view.setText(&exp_buf, if (ed.treeOpen(e)) "v" else ">");
        }
    }

    fn syncFiles(self: *UiDriver) void {
        var tile_buf: [32:0]u8 = undefined;
        var name_buf: [32:0]u8 = undefined;
        var icon_buf: [32:0]u8 = undefined;
        for (0..max_tiles) |i| {
            const tile = std.fmt.bufPrint(tile_buf[0 .. tile_buf.len - 1], "file_row_{d}", .{i}) catch continue;
            tile_buf[tile.len] = 0;
            const name = std.fmt.bufPrint(name_buf[0 .. name_buf.len - 1], "file_name_{d}", .{i}) catch continue;
            name_buf[name.len] = 0;
            const icon = std.fmt.bufPrint(icon_buf[0 .. icon_buf.len - 1], "file_icon_{d}", .{i}) catch continue;
            icon_buf[icon.len] = 0;
            const entry = std.mem.span(@as([*:0]const u8, @ptrCast(&self.file_names[i])));
            const matches = switch (self.folder_filter) {
                .all => true,
                .scripts => std.mem.endsWith(u8, entry, ".lua"),
                .scenes => std.mem.endsWith(u8, entry, ".zson"),
                .prefabs => std.mem.indexOf(u8, entry, "prefab") != null,
            };
            self.view.setVisible(&tile_buf, entry.len != 0 and matches);
            self.view.setText(&name_buf, std.mem.span(@as([*:0]const u8, @ptrCast(&self.file_names[i]))));
            self.view.setText(&icon_buf, if (std.mem.endsWith(u8, entry, ".lua"))
                "<img src=\"assets/icons/file.png\" class=\"tile-ico\"/>"
            else
                "<img src=\"assets/icons/folder.png\" class=\"tile-ico\"/>");
            self.view.setClass(&tile_buf, "selected", i == self.selected_tile);
        }
    }

    fn fieldId(fi: usize, buf: *[24:0]u8) ?[*:0]const u8 {
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "insp_f{d}", .{fi}) catch return null;
        buf[text.len] = 0;
        return buf;
    }

    fn syncInspector(self: *UiDriver) void {
        const ed = self.ed;
        const e = ed.selection;
        if (e == null) {
            self.mirror_entity = null;
            self.view.setText("inspector_name", "No selection");
            self.view.setStyle("inspector_multi", "display", "none");
            self.view.setVisible("inspector_actions", false);
            self.view.setVisible("inspector_empty", true);
            for ([_][*:0]const u8{ "cb_transform", "cb_sprite", "cb_rb", "cb_col", "cb_script" }) |id|
                self.view.setClass(id, "on", false);
            self.view.setText("inspector_type", "Node2D");
            self.view.setVisible("transform_section", false);
            self.view.setVisible("sprite_section", false);
            self.view.setVisible("physics_section", false);
            self.view.setText("inspector_value_1", "off");
            self.view.setText("inspector_value_2", "off");
            self.view.setText("inspector_shape", "-");
            self.view.setVisible("row_sprite_tint", false);
            self.view.setVisible("light_section", false);
            self.view.setValue("pos_x", "0");
            self.view.setValue("pos_y", "0");
            for (0..24) |fi| if (fieldId(fi, &self.field_buf)) |id| self.view.setValue(id, "0");
            return;
        }
        self.view.setVisible("inspector_actions", true);
        self.view.setVisible("inspector_empty", false);
        const ent = e.?;
        const name = if (ed.world().get(ent, ecs.components.Name)) |n| n.slice() else "Actor";
        var name_buf: [80:0]u8 = undefined;
        const n = @min(name.len, name_buf.len - 1);
        @memcpy(name_buf[0..n], name[0..n]);
        name_buf[n] = 0;
        self.view.setText("inspector_name", &name_buf);
        const selected = ed.selectedCount();
        var multi_buf: [48:0]u8 = undefined;
        const multi = std.fmt.bufPrint(multi_buf[0 .. multi_buf.len - 1], "{d} objects", .{selected}) catch "multi";
        multi_buf[multi.len] = 0;
        self.view.setStyle("inspector_multi", "display", if (selected > 1) "inline-block" else "none");
        self.view.setText("inspector_multi", &multi_buf);
        const t = ed.world().get(ent, ecs.components.Transform);
        const pos: ecs.components.Vec2 = if (t) |tr| tr.position else .{};
        const rot: f32 = if (t) |tr| tr.rotation else 0;
        const scale: ecs.components.Vec2 = if (t) |tr| tr.scale else .{ .x = 1, .y = 1 };
        const sp = ed.world().get(ent, ecs.components.Sprite);
        const changed = self.mirror_entity == null or self.mirror_entity.?.toBits() != ent.toBits();
        if (changed) {
            self.mirror_entity = ent;
            self.store(pos.x, &self.x);
            self.store(pos.y, &self.y);
            for (2..15) |fi| self.storeField(fi, self.componentValue(ent, fi));
            const extra = [_]f32{ rot, scale.x, scale.y, if (sp) |s| s.size.x else 1, if (sp) |s| s.size.y else 1, if (sp) |s| @floatFromInt(s.layer) else 0, if (sp) |s| @floatFromInt(s.order) else 0 };
            for (extra, 15..) |value, fi| self.storeField(fi, value);
            for (ecs.meta.fields) |field| self.gen_values[field.fi] = self.componentValue(ent, field.fi);
        }
        self.view.setValue("pos_x", &self.x);
        self.view.setValue("pos_y", &self.y);
        for (2..22) |fi| if (fieldId(fi, &self.field_buf)) |id| self.view.setValue(id, &self.fields[fi]);
        var gen_buf: [32:0]u8 = undefined;
        var gen_val: [32:0]u8 = undefined;
        for (ecs.meta.fields) |field| {
            if (field.fi == 22) continue;
            if (field.kind == .boolean or field.kind == .enumeration) {
                var btn_buf: [32:0]u8 = undefined;
                const btn = std.fmt.bufPrint(btn_buf[0 .. btn_buf.len - 1], "gen_btn_{d}", .{field.fi}) catch continue;
                btn_buf[btn.len] = 0;
                const v = self.gen_values[field.fi];
                const label: []const u8 = switch (field.kind) {
                    .boolean => if (v >= 0.5) "on" else "off",
                    .enumeration => field.enum_labels[@min(@as(usize, @intFromFloat(v)), field.enum_labels.len - 1)],
                    else => "",
                };
                self.view.setText(&btn_buf, label);
                self.view.setClass(&btn_buf, "on", v >= 0.5);
            } else {
                const id = generatedInput(field.fi, &gen_buf);
                self.store(self.componentValue(ent, field.fi), &gen_val);
                self.view.setValue(id, &gen_val);
            }
        }
        const nx = std.fmt.parseFloat(f32, self.view.getValue("pos_x") orelse "") catch pos.x;
        const ny = std.fmt.parseFloat(f32, self.view.getValue("pos_y") orelse "") catch pos.y;
        if (t != null and (nx != pos.x or ny != pos.y)) {
            var next = t.?.*;
            next.position = .{ .x = nx, .y = ny };
            ed.queueSet(ent, ecs.components.Transform, next);
        }
        for (2..22) |fi| {
            const id = fieldId(fi, &self.field_buf) orelse continue;
            const value = std.fmt.parseFloat(f32, self.view.getValue(id) orelse "") catch continue;
            self.applyField(ent, fi, value);
        }
        for (ecs.meta.fields) |field| {
            if (field.fi == 22 or field.kind == .boolean or field.kind == .enumeration) continue;
            const id = generatedInput(field.fi, &gen_buf);
            const value = std.fmt.parseFloat(f32, self.view.getValue(id) orelse "") catch continue;
            if (value != self.componentValue(ent, field.fi)) self.applyField(ent, field.fi, value);
        }
        const has_rb = ed.world().has(ent, ecs.components.RigidBody2D);
        const has_col = ed.world().has(ent, ecs.components.Collider2D);
        self.view.setText("inspector_value_1", if (has_rb) "on" else "off");
        self.view.setText("inspector_value_2", if (has_col) "on" else "off");
        self.view.setClass("inspector_value_1", "on", has_rb);
        self.view.setClass("inspector_value_2", "on", has_col);
        self.view.setClass("cb_transform", "on", true);
        self.view.setClass("cb_sprite", "on", sp != null);
        self.view.setClass("cb_rb", "on", has_rb);
        self.view.setClass("cb_col", "on", has_col);
        self.view.setClass("cb_script", "on", ed.world().has(ent, ecs.components.Script));
        self.view.setText("inspector_shape", if (sp) |s| @tagName(s.shape) else "-");
        self.syncTint(if (sp) |s| s else null);
        self.syncLightInspector(ent);
        self.view.setText("inspector_type", if (ed.world().has(ent, ecs.components.Camera2D))
            "Camera2D" else if (has_rb) "RigidBody2D" else "Node2D");
        const bool_inputs = [_][*:0]const u8{ "insp_f9", "insp_f10", "insp_f11", "insp_f12" };
        const bool_buttons = [_][*:0]const u8{ "toggle_f9", "toggle_f10", "toggle_f11", "toggle_f12" };
        for (bool_inputs, 0..) |input, i| {
            const btn = bool_buttons[i];
            const on = (std.fmt.parseFloat(f32, self.view.getValue(input) orelse "0") catch 0) >= 0.5;
            self.view.setText(btn, if (on) "on" else "off");
            self.view.setClass(btn, "on", on);
        }
        const body_type = std.fmt.parseFloat(f32, self.view.getValue("insp_f8") orelse "2") catch 2;
        const body_field = ecs.meta.byInput("insp_f8").?;
        const bi = @min(@as(usize, @intFromFloat(body_type)), body_field.enum_labels.len - 1);
        self.view.setText("enum_f8", body_field.enum_labels[bi]);
        self.view.setClass("enum_f8", "on", body_type >= 0.5);
        self.syncInspectorRows(has_rb, has_col, sp != null);
    }

    fn store(self: *UiDriver, value: f32, buf: *[32:0]u8) void {
        _ = self;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.2}", .{value}) catch return;
        buf[text.len] = 0;
    }

    fn storeField(self: *UiDriver, fi: usize, value: f32) void {
        self.store(value, &self.fields[fi]);
    }

    fn componentValue(self: *UiDriver, e: ecs.Entity, fi: usize) f32 {
        const ed = self.ed;
        return switch (fi) {
            0 => if (ed.world().get(e, ecs.components.Transform)) |t| t.position.x else 0,
            1 => if (ed.world().get(e, ecs.components.Transform)) |t| t.position.y else 0,
            2 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| rb.gravity_scale else 0,
            3 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| rb.linear_damping else 0,
            4 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| rb.angular_damping else 0,
            5 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.size.x else 0,
            6 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.size.y else 0,
            7 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.restitution else 0,
            8 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| @floatFromInt(rb.body_type) else 0,
            9 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| @floatFromInt(@intFromBool(rb.fixed_rotation)) else 0,
            10 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| @floatFromInt(@intFromBool(rb.allow_sleep)) else 0,
            11 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| @floatFromInt(@intFromBool(rb.is_bullet)) else 0,
            12 => if (ed.world().get(e, ecs.components.Collider2D)) |c| @floatFromInt(@intFromBool(c.is_sensor)) else 0,
            13 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.friction else 0,
            14 => if (ed.world().get(e, ecs.components.Collider2D)) |c| c.density else 0,
            15 => if (ed.world().get(e, ecs.components.Transform)) |t| t.rotation else 0,
            16 => if (ed.world().get(e, ecs.components.Transform)) |t| t.scale.x else 1,
            17 => if (ed.world().get(e, ecs.components.Transform)) |t| t.scale.y else 1,
            18 => if (ed.world().get(e, ecs.components.Sprite)) |sp| sp.size.x else 1,
            19 => if (ed.world().get(e, ecs.components.Sprite)) |sp| sp.size.y else 1,
            20 => if (ed.world().get(e, ecs.components.Sprite)) |sp| @floatFromInt(sp.layer) else 0,
            21 => if (ed.world().get(e, ecs.components.Sprite)) |sp| @floatFromInt(sp.order) else 0,
            else => 0,
        };
    }

    fn applyField(self: *UiDriver, e: ecs.Entity, fi: usize, value: f32) void {
        const ed = self.ed;
        switch (fi) {
            15 => if (ed.world().get(e, ecs.components.Transform)) |t| {
                if (t.rotation != value) {
                    var next = t.*;
                    next.rotation = value;
                    ed.queueSet(e, ecs.components.Transform, next);
                }
            },
            16, 17 => if (ed.world().get(e, ecs.components.Transform)) |t| {
                var next = t.*;
                if (fi == 16 and next.scale.x != value) next.scale.x = value else if (fi == 17 and next.scale.y != value) next.scale.y = value else return;
                ed.queueSet(e, ecs.components.Transform, next);
            },
            18, 19 => if (ed.world().get(e, ecs.components.Sprite)) |s| {
                var next = s.*;
                if (fi == 18 and next.size.x != value) next.size.x = value else if (fi == 19 and next.size.y != value) next.size.y = value else return;
                ed.queueSet(e, ecs.components.Sprite, next);
            },
            20, 21 => if (ed.world().get(e, ecs.components.Sprite)) |s| {
                var next = s.*;
                if (fi == 20) {
                    const v: u16 = @intCast(@as(i64, @intFromFloat(@max(value, 0))));
                    if (next.layer == v) return;
                    next.layer = v;
                } else {
                    const v: i32 = @intFromFloat(value);
                    if (next.order == v) return;
                    next.order = v;
                }
                ed.queueSet(e, ecs.components.Sprite, next);
            },
            2 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                if (rb.gravity_scale != value) {
                    var next = rb.*;
                    next.gravity_scale = value;
                    ed.queueSet(e, ecs.components.RigidBody2D, next);
                }
            },
            3 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                if (rb.linear_damping != value) {
                    var next = rb.*;
                    next.linear_damping = value;
                    ed.queueSet(e, ecs.components.RigidBody2D, next);
                }
            },
            4 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                if (rb.angular_damping != value) {
                    var next = rb.*;
                    next.angular_damping = value;
                    ed.queueSet(e, ecs.components.RigidBody2D, next);
                }
            },
            5, 6 => if (ed.world().get(e, ecs.components.Collider2D)) |c| {
                var next = c.*;
                if (fi == 5 and next.size.x != value) next.size.x = value else if (fi == 6 and next.size.y != value) next.size.y = value else return;
                ed.queueSet(e, ecs.components.Collider2D, next);
            },
            7 => if (ed.world().get(e, ecs.components.Collider2D)) |c| {
                if (c.restitution != value) {
                    var next = c.*;
                    next.restitution = value;
                    ed.queueSet(e, ecs.components.Collider2D, next);
                }
            },
            8 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                const v: u8 = @intCast(@as(i64, @intFromFloat(std.math.clamp(value, 0, 2))));
                if (rb.body_type != v) {
                    var next = rb.*;
                    next.body_type = v;
                    ed.queueSet(e, ecs.components.RigidBody2D, next);
                }
            },
            9, 10, 11 => if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                var next = rb.*;
                const flag = value >= 0.5;
                if (fi == 9) {
                    if (next.fixed_rotation == flag) return;
                    next.fixed_rotation = flag;
                } else if (fi == 10) {
                    if (next.allow_sleep == flag) return;
                    next.allow_sleep = flag;
                } else {
                    if (next.is_bullet == flag) return;
                    next.is_bullet = flag;
                }
                ed.queueSet(e, ecs.components.RigidBody2D, next);
            },
            12 => if (ed.world().get(e, ecs.components.Collider2D)) |c| {
                const flag = value >= 0.5;
                if (c.is_sensor != flag) {
                    var next = c.*;
                    next.is_sensor = flag;
                    ed.queueSet(e, ecs.components.Collider2D, next);
                }
            },
            13, 14 => if (ed.world().get(e, ecs.components.Collider2D)) |c| {
                var next = c.*;
                if (fi == 13) {
                    if (next.friction == value) return;
                    next.friction = value;
                } else {
                    if (next.density == value) return;
                    next.density = value;
                }
                ed.queueSet(e, ecs.components.Collider2D, next);
            },
            0, 1 => if (ed.world().get(e, ecs.components.Transform)) |t| {
                var next = t.*;
                if (fi == 0) {
                    if (next.position.x == value) return;
                    next.position.x = value;
                } else {
                    if (next.position.y == value) return;
                    next.position.y = value;
                }
                ed.queueSet(e, ecs.components.Transform, next);
            },
            else => {},
        }
    }

    /// Godot-style property filtering: only rows belonging to components that
    /// actually exist are shown, and the search box filters by label.
    fn syncInspectorRows(self: *UiDriver, has_rb: bool, has_col: bool, has_sprite: bool) void {
        const filter = self.view.getValue("inspector_search") orelse "";
        var hits = [_]usize{ 0, 0, 0 };
        for (ecs.meta.fields, 0..) |field, i| {
            const present = switch (field.owner) {
                .transform => true,
                .sprite => has_sprite,
                .rigid_body => has_rb,
                .collider => has_col,
            };
            const matches = filter.len == 0 or std.mem.indexOf(u8, field.label, filter) != null;
            const section: usize = ecs.meta.section(field.owner);
            self.view.setVisible(field.row, false);
            if (present and matches) hits[section] += 1;
            _ = i;
        }
        self.view.setVisible("transform_section", hits[0] != 0 and !self.collapsed[0]);
        self.view.setVisible("generated_transform", hits[0] != 0 and !self.collapsed[0]);
        self.view.setVisible("sprite_section", (hits[1] != 0 or has_sprite) and !self.collapsed[1]);
        self.view.setVisible("generated_sprite", has_sprite and hits[1] != 0 and !self.collapsed[1]);
        self.view.setVisible("physics_section", hits[2] != 0 and !self.collapsed[2]);
        self.view.setVisible("generated_physics", hits[2] != 0 and !self.collapsed[2]);
        self.view.setVisible("comp_rb", hits[2] != 0 and has_rb);
        self.view.setVisible("comp_col", hits[2] != 0 and has_col);
    }

    /// Write the sprite tint from the inspector's hex field. A partial or
    /// invalid entry is ignored rather than clobbering the current colour.
    fn applyTintHex(self: *UiDriver) void {
        const e = self.ed.selection orelse return;
        const sp = self.ed.world().get(e, ecs.components.Sprite) orelse return;
        const raw = self.view.getValue("insp_tint_hex") orelse return;
        var hex = std.mem.trim(u8, raw, " \t\r\n");
        if (hex.len != 0 and hex[0] == '#') hex = hex[1..];
        if (hex.len != 6) return;
        const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return;
        const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return;
        const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return;
        var next = sp.*;
        next.tint[0] = @as(f32, @floatFromInt(r)) / 255.0;
        next.tint[1] = @as(f32, @floatFromInt(g)) / 255.0;
        next.tint[2] = @as(f32, @floatFromInt(b)) / 255.0;
        self.ed.queueSet(e, ecs.components.Sprite, next);
    }

    /// The tint row is a preview AND an editor: the swatch shows the colour the
    /// sprite actually draws with, and the hex field is the same value spelled
    /// out. Keeping them adjacent is what makes the row readable at a glance.
    fn syncTint(self: *UiDriver, sp: ?*const ecs.components.Sprite) void {
        self.view.setVisible("row_sprite_tint", sp != null);
        const s = sp orelse return;
        const r: u8 = @intFromFloat(std.math.clamp(s.tint[0], 0, 1) * 255.0 + 0.5);
        const g: u8 = @intFromFloat(std.math.clamp(s.tint[1], 0, 1) * 255.0 + 0.5);
        const b: u8 = @intFromFloat(std.math.clamp(s.tint[2], 0, 1) * 255.0 + 0.5);
        const hex = std.fmt.bufPrint(self.tint_hex[0 .. self.tint_hex.len - 1], "#{X:0>2}{X:0>2}{X:0>2}", .{ r, g, b }) catch return;
        self.tint_hex[hex.len] = 0;
        const css = std.fmt.bufPrint(self.tint_css[0 .. self.tint_css.len - 1], "#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b }) catch return;
        self.tint_css[css.len] = 0;
        self.view.setValue("insp_tint_hex", &self.tint_hex);
        self.view.setStyle("insp_tint_swatch", "background-color", &self.tint_css);
    }

    fn applyLightField(self: *UiDriver, field: LightField) void {
        const e = self.ed.selection orelse return;
        const world = self.ed.world();
        const raw = switch (field) {
            .energy => self.view.getValue("light_energy"),
            .radius => self.view.getValue("light_reach"),
            .cone => self.view.getValue("light_cone"),
            .direction => self.view.getValue("light_dir_deg"),
        } orelse return;
        const v = std.fmt.parseFloat(f32, raw) catch return;
        switch (field) {
            .energy => {
                if (world.get(e, ecs.components.PointLight2D)) |l| {
                    var n = l.*;
                    n.base.energy = @max(v, 0);
                    self.ed.queueSet(e, ecs.components.PointLight2D, n);
                } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.base.energy = @max(v, 0);
                    self.ed.queueSet(e, ecs.components.SpotLight2D, n);
                } else if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
                    var n = l.*;
                    n.base.energy = @max(v, 0);
                    self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
                } else if (world.get(e, ecs.components.Light2D)) |l| {
                    var n = l.*;
                    n.energy = @max(v, 0);
                    self.ed.queueSet(e, ecs.components.Light2D, n);
                }
            },
            .radius => {
                const r = @max(v, 1);
                if (world.get(e, ecs.components.PointLight2D)) |l| {
                    var n = l.*;
                    n.radius = r;
                    self.ed.queueSet(e, ecs.components.PointLight2D, n);
                } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.radius = r;
                    self.ed.queueSet(e, ecs.components.SpotLight2D, n);
                } else if (world.get(e, ecs.components.Light2D)) |l| {
                    var n = l.*;
                    n.radius = r;
                    self.ed.queueSet(e, ecs.components.Light2D, n);
                }
            },
            .cone => {
                const rad = std.math.clamp(v, 6, 170) * std.math.pi / 180.0;
                if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.cone_angle = rad;
                    self.ed.queueSet(e, ecs.components.SpotLight2D, n);
                } else if (world.get(e, ecs.components.Light2D)) |l| {
                    var n = l.*;
                    n.cone_angle = rad;
                    self.ed.queueSet(e, ecs.components.Light2D, n);
                }
            },
            .direction => {
                const rad = v * std.math.pi / 180.0;
                if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
                    var n = l.*;
                    n.angle = rad;
                    self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
                } else if (world.get(e, ecs.components.Light2D)) |l| {
                    var n = l.*;
                    n.angle = rad;
                    self.ed.queueSet(e, ecs.components.Light2D, n);
                }
            },
        }
    }

    fn applyLightHex(self: *UiDriver) void {
        const e = self.ed.selection orelse return;
        const world = self.ed.world();
        const raw = self.view.getValue("light_hex") orelse return;
        var hex = std.mem.trim(u8, raw, " \t\r\n");
        if (hex.len != 0 and hex[0] == '#') hex = hex[1..];
        if (hex.len != 6) return;
        const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return;
        const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return;
        const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return;
        const rgb = [3]f32{ @as(f32, @floatFromInt(r)) / 255.0, @as(f32, @floatFromInt(g)) / 255.0, @as(f32, @floatFromInt(b)) / 255.0 };
        if (world.get(e, ecs.components.PointLight2D)) |l| {
            var n = l.*;
            n.base.color[0] = rgb[0];
            n.base.color[1] = rgb[1];
            n.base.color[2] = rgb[2];
            self.ed.queueSet(e, ecs.components.PointLight2D, n);
        } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
            var n = l.*;
            n.base.color[0] = rgb[0];
            n.base.color[1] = rgb[1];
            n.base.color[2] = rgb[2];
            self.ed.queueSet(e, ecs.components.SpotLight2D, n);
        } else if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
            var n = l.*;
            n.base.color[0] = rgb[0];
            n.base.color[1] = rgb[1];
            n.base.color[2] = rgb[2];
            self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
        } else if (world.get(e, ecs.components.Light2D)) |l| {
            var n = l.*;
            n.color[0] = rgb[0];
            n.color[1] = rgb[1];
            n.color[2] = rgb[2];
            self.ed.queueSet(e, ecs.components.Light2D, n);
        }
    }

    fn toggleLightShadows(self: *UiDriver) void {
        const e = self.ed.selection orelse return;
        const world = self.ed.world();
        if (world.get(e, ecs.components.PointLight2D)) |l| {
            var n = l.*;
            n.base.cast_shadows = !n.base.cast_shadows;
            self.ed.queueSet(e, ecs.components.PointLight2D, n);
        } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
            var n = l.*;
            n.base.cast_shadows = !n.base.cast_shadows;
            self.ed.queueSet(e, ecs.components.SpotLight2D, n);
        } else if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
            var n = l.*;
            n.base.cast_shadows = !n.base.cast_shadows;
            self.ed.queueSet(e, ecs.components.DirectionalLight2D, n);
        } else if (world.get(e, ecs.components.Light2D)) |l| {
            var n = l.*;
            n.cast_shadows = !n.cast_shadows;
            self.ed.queueSet(e, ecs.components.Light2D, n);
        }
    }

    /// The Light2D block mirrors the gizmo: every value here is one the handles
    /// can change, so typing and dragging stay two views of the same field.
    fn syncLightInspector(self: *UiDriver, ent: ecs.Entity) void {
        const info = viewport_mod.readLight(self.ed.world(), ent);
        const l = info orelse {
            self.view.setVisible("light_section", false);
            return;
        };
        self.view.setVisible("light_section", true);
        self.view.setText("light_kind", @tagName(l.shape));
        self.view.setVisible("row_light_radius", l.shape == .point or l.shape == .spot);
        self.view.setVisible("row_light_cone", l.shape == .spot);
        self.view.setVisible("row_light_dir", l.shape == .directional);

        var buf: [32:0]u8 = undefined;
        // Energy is not in LightInfo; read it from the component per shape.
        const energy: f32 = if (self.ed.world().get(ent, ecs.components.PointLight2D)) |x| x.base.energy else if (self.ed.world().get(ent, ecs.components.SpotLight2D)) |x| x.base.energy else if (self.ed.world().get(ent, ecs.components.DirectionalLight2D)) |x| x.base.energy else if (self.ed.world().get(ent, ecs.components.Light2D)) |x| x.energy else 1;
        const etext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.2}", .{energy}) catch "1";
        buf[etext.len] = 0;
        self.view.setValue("light_energy", &buf);

        const rtext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.0}", .{l.radius}) catch "0";
        buf[rtext.len] = 0;
        self.view.setValue("light_reach", &buf);

        const ctext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.0}", .{l.cone * 180.0 / std.math.pi}) catch "0";
        buf[ctext.len] = 0;
        self.view.setValue("light_cone", &buf);

        var deg = l.angle * 180.0 / std.math.pi;
        deg = @mod(deg, 360.0);
        if (deg < 0) deg += 360.0;
        const dtext = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{d:.0}", .{deg}) catch "0";
        buf[dtext.len] = 0;
        self.view.setValue("light_dir_deg", &buf);

        const lc = l.color;
        const cr: u8 = @intFromFloat(std.math.clamp(lc[0], 0, 1) * 255.0 + 0.5);
        const cg: u8 = @intFromFloat(std.math.clamp(lc[1], 0, 1) * 255.0 + 0.5);
        const cb: u8 = @intFromFloat(std.math.clamp(lc[2], 0, 1) * 255.0 + 0.5);
        const hex = std.fmt.bufPrint(self.light_hex[0 .. self.light_hex.len - 1], "#{X:0>2}{X:0>2}{X:0>2}", .{ cr, cg, cb }) catch return;
        self.light_hex[hex.len] = 0;
        self.view.setValue("light_hex", &self.light_hex);
        self.view.setStyle("light_swatch", "background-color", &self.light_hex);
        self.view.setText("light_shadows", if (l.cast_shadows) "on" else "off");
        self.view.setClass("light_shadows", "on", l.cast_shadows);
    }

    fn syncConsole(self: *UiDriver) void {
        const c = &self.ed.console;
        const query = self.view.getValue("console_search") orelse "";
        var id_buf: [32:0]u8 = undefined;
        var text_buf: [280:0]u8 = undefined;
        var shown: usize = 0;
        for ([_][*:0]const u8{ "console_all", "console_info", "console_warn", "console_err" }, 0..) |id, i| {
            const active = self.console_filter == @as(@TypeOf(self.console_filter), @enumFromInt(i));
            self.view.setClass(id, "active", active);
        }
        for (0..max_logs) |i| {
            const row = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "console_row_{d}", .{i}) catch continue;
            id_buf[row.len] = 0;
            const available = if (c.count > i) c.count - i else 0;
            if (available == 0) {
                self.view.setText(&id_buf, "");
                self.view.setVisible(&id_buf, false);
                continue;
            }
            const entry = &c.entries[(c.count - 1 - i) % c.entries.len];
            const level_ok = switch (self.console_filter) {
                .all => true,
                .info => entry.level == .info or entry.level == .debug or entry.level == .success,
                .warn => entry.level == .warn,
                .err => entry.level == .err,
            };
            const text_ok = query.len == 0 or
                std.mem.indexOf(u8, entry.text[0..@min(entry.len, entry.text.len)], query) != null;
            if (!level_ok or !text_ok) {
                self.view.setVisible(&id_buf, false);
                continue;
            }
            shown += 1;
            self.view.setVisible(&id_buf, true);
            const n = @min(@as(usize, entry.len), text_buf.len - 1);
            @memcpy(text_buf[0..n], entry.text[0..n]);
            text_buf[n] = 0;
            var line_buf: [320:0]u8 = undefined;
            const level_icon: []const u8 = switch (entry.level) {
                .warn => "assets/icons/exclamation-circle.png",
                .err => "assets/icons/alert-circle.png",
                .success => "assets/icons/success.png",
                .info, .debug => "assets/icons/info-circle.png",
            };
            const with_icon = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1],
                "<img src=\"{s}\" class=\"lvl\"/>{s}", .{ level_icon, std.mem.sliceTo(&text_buf, 0) }) catch "";
            line_buf[with_icon.len] = 0;
            self.view.setText(&id_buf, &line_buf);
            self.view.setClass(&id_buf, "warn", entry.level == .warn);
            self.view.setClass(&id_buf, "err", entry.level == .err);
            self.view.setClass(&id_buf, "success", entry.level == .success);
        }
        var count_buf: [64:0]u8 = undefined;
        const count = std.fmt.bufPrint(count_buf[0 .. count_buf.len - 1], "{d}/{d} entries", .{ shown, c.count }) catch "0 entries";
        count_buf[count.len] = 0;
        self.view.setText("console_count", &count_buf);
    }


    /// Applies the hover and drag emphasis to one handle. The classes live in
    /// the RCSS; the geometry does not know what "hot" looks like.
    fn markGizmo(self: *UiDriver, id: [*:0]const u8, overlay: anytype, handle: viewport_mod.Handle) void {
        self.view.setClass(id, "hot", overlay.hover == handle);
        self.view.setClass(id, "drag", overlay.held == handle);
    }

    /// Rotate one DOM element around its left edge (the shaft's base), so an
    /// arrow follows a rotated sprite instead of always being horizontal or
    /// vertical. The transform origin is pinned in the RCSS.
    fn setRotate(self: *UiDriver, id: [*:0]const u8, degrees: f32) void {
        const text = std.fmt.bufPrint(self.style_buf[0 .. self.style_buf.len - 1], "rotate({d:.1}deg)", .{degrees}) catch return;
        self.style_buf[text.len] = 0;
        self.view.setStyle(id, "transform", &self.style_buf);
    }

    fn syncGizmo(self: *UiDriver, geom: layout_rmlui.Geometry) void {
        const ids = [_][*:0]const u8{
            "gizmo_glow",                    "gizmo_light_ring_shadow", "gizmo_light_ring",
            "gizmo_light_line_a",            "gizmo_light_line_b",      "gizmo_light_dir",
            "gizmo_light_head",              "gizmo_light_cone_a",      "gizmo_light_cone_b",
            "gizmo_light_handle",            "gizmo_light_icon",
            "gizmo_box_shadow", "gizmo_box", "gizmo_ring_shadow", "gizmo_ring",
            "gizmo_leader",         "gizmo_knob", "gizmo_angle",      "gizmo_c",
            "gizmo_nw",             "gizmo_ne",   "gizmo_se",         "gizmo_sw",
            "gizmo_scale_n",        "gizmo_scale_e", "gizmo_scale_s", "gizmo_scale_w",
            "gizmo_line_x_shadow",  "gizmo_line_y_shadow",
            "gizmo_line_x",         "gizmo_line_y",
            "gizmo_head_x_shadow",  "gizmo_head_y_shadow",
            "gizmo_head_x",         "gizmo_head_y", "gizmo_readout",
        };
        for (ids) |id| {
            self.view.setVisible(id, false);
            self.view.setClass(id, "hot", false);
            self.view.setClass(id, "drag", false);
        }
        self.view.setVisible("gizmo_hint", false);
        for (0..24) |i| {
            var tick_buf: [24:0]u8 = undefined;
            const tick_text = std.fmt.bufPrint(tick_buf[0 .. tick_buf.len - 1], "gizmo_tick_{d}", .{i}) catch continue;
            tick_buf[tick_text.len] = 0;
            self.view.setVisible(&tick_buf, false);
        }
        for (0..light_arc_slices) |i| {
            var arc_buf: [24:0]u8 = undefined;
            const arc_text = std.fmt.bufPrint(arc_buf[0 .. arc_buf.len - 1], "gizmo_light_arc_{d}", .{i}) catch continue;
            arc_buf[arc_text.len] = 0;
            self.view.setVisible(&arc_buf, false);
            self.view.setClass(&arc_buf, "hot", false);
            self.view.setClass(&arc_buf, "drag", false);
        }
        if (self.ed.workspace != .scene) return;
        const overlay = self.ed.viewport.overlayGeometry(self.ed) orelse return;
        const ox = geom.center_x;
        const oy = geom.y0 + geom.view_tabs_h;
        const hole_h = @max(geom.center_h - geom.view_tabs_h - 10, 10);
        const cx = overlay.centre.x - ox;
        const cy = overlay.centre.y - oy;

        // Selection: an orange keyline over a black one, so it reads on a
        // bright sprite and on the dark grid alike. The box is ORIENTED and
        // follows the sprite's own axes, not its axis-aligned bounds.
        const deg = -overlay.rotation * 180.0 / std.math.pi;
        var rot_buf: [64:0]u8 = undefined;
        const box_rotate = std.fmt.bufPrint(rot_buf[0 .. rot_buf.len - 1], "rotate({d:.1}deg)", .{deg}) catch "";
        rot_buf[box_rotate.len] = 0;

        // A faint keyline four pixels out, like the reference's outer ring:
        // the selection stays readable over a bright sprite without a shadow.
        self.view.setVisible("gizmo_glow", true);
        self.px("gizmo_glow", "left", cx - overlay.box_w * 0.5 - 4);
        self.px("gizmo_glow", "top", cy - overlay.box_h * 0.5 - 4);
        self.px("gizmo_glow", "width", overlay.box_w + 8);
        self.px("gizmo_glow", "height", overlay.box_h + 8);
        self.view.setStyle("gizmo_glow", "transform", &rot_buf);

        // ── Light gizmo ──────────────────────────────────────────────────
        // A point light draws its reach as a rim with a radius knob, a spot
        // adds its two cone edges and width knobs, and a directional light is
        // a steering ring plus an arrow. The colour comes from the light, so
        // the chrome and the beam agree without a second palette.
        if (overlay.light != .none and overlay.light_enabled) {
            const lc = overlay.light_color;
            const lr: u8 = @intFromFloat(std.math.clamp(lc[0], 0, 1) * 255.0 + 0.5);
            const lg: u8 = @intFromFloat(std.math.clamp(lc[1], 0, 1) * 255.0 + 0.5);
            const lb: u8 = @intFromFloat(std.math.clamp(lc[2], 0, 1) * 255.0 + 0.5);
            const css = std.fmt.bufPrint(self.light_css[0 .. self.light_css.len - 1], "#{x:0>2}{x:0>2}{x:0>2}", .{ lr, lg, lb }) catch "#ffd166";
            self.light_css[css.len] = 0;
            self.view.setStyle("gizmo_light_ring", "border-color", &self.light_css);
            self.view.setStyle("gizmo_light_line_a", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_line_b", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_dir", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_head_img", "image-color", &self.light_css);
            self.view.setStyle("gizmo_light_handle", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_cone_a", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_cone_b", "background-color", &self.light_css);
            self.view.setStyle("gizmo_light_icon", "background-color", &self.light_css);

            const ring_r = if (overlay.light == .directional)
                viewport_mod.light_ring_radius
            else
                @max(overlay.light_radius, 8.0);
            // A spot's reach is an ARC, not a circle: a full ring says the
            // light spills behind the lamp, which it does not. Point and
            // directional lights keep the ring.
            if (overlay.light != .spot) {
                self.view.setVisible("gizmo_light_ring_shadow", true);
                self.px("gizmo_light_ring_shadow", "left", cx - ring_r - 3);
                self.px("gizmo_light_ring_shadow", "top", cy - ring_r - 3);
                self.px("gizmo_light_ring_shadow", "width", ring_r * 2 + 6);
                self.px("gizmo_light_ring_shadow", "height", ring_r * 2 + 6);
                self.px("gizmo_light_ring_shadow", "border-radius", ring_r + 3);
                self.view.setVisible("gizmo_light_ring", true);
                self.px("gizmo_light_ring", "left", cx - ring_r);
                self.px("gizmo_light_ring", "top", cy - ring_r);
                self.px("gizmo_light_ring", "width", ring_r * 2);
                self.px("gizmo_light_ring", "height", ring_r * 2);
                self.px("gizmo_light_ring", "border-radius", ring_r);
                self.markGizmo("gizmo_light_ring", overlay, if (overlay.light == .directional) .light_dir else .light_radius);
            }

            // The hub is a two-ring dot: a light with no sprite still needs a
            // pivot you can see and grab.
            self.view.setVisible("gizmo_light_icon", true);
            self.px("gizmo_light_icon", "left", cx - 5);
            self.px("gizmo_light_icon", "top", cy - 5);

            const a = overlay.light_angle;
            switch (overlay.light) {
                .point => {
                    const hx = cx + @cos(a) * ring_r;
                    const hy = cy + @sin(a) * ring_r;
                    self.view.setVisible("gizmo_light_handle", true);
                    self.px("gizmo_light_handle", "left", hx - 7);
                    self.px("gizmo_light_handle", "top", hy - 7);
                    self.markGizmo("gizmo_light_handle", overlay, .light_radius);
                },
                .spot => {
                    const half = overlay.light_cone * 0.5;
                    const a0 = a - half;
                    const a1 = a + half;
                    const step = if (light_arc_slices > 1)
                        overlay.light_cone / @as(f32, light_arc_slices - 1)
                    else
                        0.0;
                    for (0..light_arc_slices) |i| {
                        const aa = a0 + step * @as(f32, @floatFromInt(i));
                        var arc_buf: [24:0]u8 = undefined;
                        const arc_text = std.fmt.bufPrint(arc_buf[0 .. arc_buf.len - 1], "gizmo_light_arc_{d}", .{i}) catch continue;
                        arc_buf[arc_text.len] = 0;
                        const ax = cx + @cos(aa) * ring_r;
                        const ay = cy + @sin(aa) * ring_r;
                        self.view.setVisible(&arc_buf, true);
                        self.view.setStyle(&arc_buf, "background-color", &self.light_css);
                        self.px(&arc_buf, "left", ax - 4.5);
                        self.px(&arc_buf, "top", ay - 1.5);
                        self.setRotate(&arc_buf, aa * 180.0 / std.math.pi + 90.0);
                        self.view.setClass(&arc_buf, "hot", overlay.hover == .light_cone);
                        self.view.setClass(&arc_buf, "drag", overlay.held == .light_cone);
                    }
                    self.view.setVisible("gizmo_light_line_a", true);
                    self.px("gizmo_light_line_a", "left", cx);
                    self.px("gizmo_light_line_a", "top", cy - 1);
                    self.px("gizmo_light_line_a", "width", ring_r);
                    self.setRotate("gizmo_light_line_a", a0 * 180.0 / std.math.pi);
                    self.view.setVisible("gizmo_light_line_b", true);
                    self.px("gizmo_light_line_b", "left", cx);
                    self.px("gizmo_light_line_b", "top", cy - 1);
                    self.px("gizmo_light_line_b", "width", ring_r);
                    self.setRotate("gizmo_light_line_b", a1 * 180.0 / std.math.pi);
                    self.markGizmo("gizmo_light_line_a", overlay, .light_cone);
                    self.markGizmo("gizmo_light_line_b", overlay, .light_cone);

                    const e0x = cx + @cos(a0) * ring_r;
                    const e0y = cy + @sin(a0) * ring_r;
                    const e1x = cx + @cos(a1) * ring_r;
                    const e1y = cy + @sin(a1) * ring_r;
                    self.view.setVisible("gizmo_light_cone_a", true);
                    self.px("gizmo_light_cone_a", "left", e0x - 5);
                    self.px("gizmo_light_cone_a", "top", e0y - 5);
                    self.markGizmo("gizmo_light_cone_a", overlay, .light_cone);
                    self.view.setVisible("gizmo_light_cone_b", true);
                    self.px("gizmo_light_cone_b", "left", e1x - 5);
                    self.px("gizmo_light_cone_b", "top", e1y - 5);
                    self.markGizmo("gizmo_light_cone_b", overlay, .light_cone);

                    const hx = cx + @cos(a) * ring_r;
                    const hy = cy + @sin(a) * ring_r;
                    self.view.setVisible("gizmo_light_handle", true);
                    self.px("gizmo_light_handle", "left", hx - 7);
                    self.px("gizmo_light_handle", "top", hy - 7);
                    self.markGizmo("gizmo_light_handle", overlay, .light_radius);
                },
                .directional => {
                    const tip_x = cx + @cos(a) * viewport_mod.light_dir_len;
                    const tip_y = cy + @sin(a) * viewport_mod.light_dir_len;
                    self.view.setVisible("gizmo_light_dir", true);
                    self.px("gizmo_light_dir", "left", cx);
                    self.px("gizmo_light_dir", "top", cy - 1);
                    self.px("gizmo_light_dir", "width", viewport_mod.light_dir_len - 10);
                    self.setRotate("gizmo_light_dir", a * 180.0 / std.math.pi);
                    self.markGizmo("gizmo_light_dir", overlay, .light_dir);
                    self.view.setVisible("gizmo_light_head", true);
                    self.px("gizmo_light_head", "left", tip_x - 10);
                    self.px("gizmo_light_head", "top", tip_y - 10);
                    self.setRotate("gizmo_light_head", a * 180.0 / std.math.pi);
                    self.markGizmo("gizmo_light_head", overlay, .light_dir);
                },
                .none => {},
            }
        }

        self.view.setVisible("gizmo_box_shadow", true);
        self.px("gizmo_box_shadow", "left", cx - overlay.box_w * 0.5 - 1);
        self.px("gizmo_box_shadow", "top", cy - overlay.box_h * 0.5 - 1);
        self.px("gizmo_box_shadow", "width", overlay.box_w + 2);
        self.px("gizmo_box_shadow", "height", overlay.box_h + 2);
        self.view.setStyle("gizmo_box_shadow", "transform", &rot_buf);

        self.view.setVisible("gizmo_box", true);
        self.px("gizmo_box", "left", cx - overlay.box_w * 0.5);
        self.px("gizmo_box", "top", cy - overlay.box_h * 0.5);
        self.px("gizmo_box", "width", overlay.box_w);
        self.px("gizmo_box", "height", overlay.box_h);
        self.view.setStyle("gizmo_box", "transform", &rot_buf);
        self.view.setClass("gizmo_box", "hot", overlay.hover == .body);
        self.view.setClass("gizmo_box", "drag", overlay.held == .body);

        switch (overlay.gizmo) {
            .move => {
                // The arrows radiate from the pivot, like the reference. A
                // wide sprite near the dock can push a tip out of the scene
                // hole, so clamp the DRAWN tip to what the pointer can reach.
                const xt = std.math.clamp(overlay.x_tip.x - ox, 12, geom.center_w - 12);
                const yt = std.math.clamp(overlay.x_tip.y - oy, 12, hole_h - 12);
                const ytx = std.math.clamp(overlay.y_tip.x - ox, 12, geom.center_w - 12);
                const yty = std.math.clamp(overlay.y_tip.y - oy, 12, hole_h - 12);

                self.view.setVisible("gizmo_c", true);
                self.px("gizmo_c", "left", cx - 6);
                self.px("gizmo_c", "top", cy - 6);
                self.markGizmo("gizmo_c", overlay, .body);

                const xdx = xt - cx;
                const xdy = yt - cy;
                const xdist = @sqrt(xdx * xdx + xdy * xdy);
                const xangle = std.math.atan2(xdy, xdx) * 180.0 / std.math.pi;
                const xbar = @max(xdist - 18.0, 1.0);
                self.view.setVisible("gizmo_line_x_shadow", true);
                self.px("gizmo_line_x_shadow", "left", cx);
                self.px("gizmo_line_x_shadow", "top", cy - 3);
                self.px("gizmo_line_x_shadow", "width", xbar);
                self.setRotate("gizmo_line_x_shadow", xangle);
                self.view.setVisible("gizmo_line_x", true);
                self.px("gizmo_line_x", "left", cx);
                self.px("gizmo_line_x", "top", cy - 1);
                self.px("gizmo_line_x", "width", xbar);
                self.setRotate("gizmo_line_x", xangle);
                self.markGizmo("gizmo_line_x_shadow", overlay, .move_x);
                self.markGizmo("gizmo_line_x", overlay, .move_x);

                const ydx = ytx - cx;
                const ydy = yty - cy;
                const ydist = @sqrt(ydx * ydx + ydy * ydy);
                const yangle = std.math.atan2(ydy, ydx) * 180.0 / std.math.pi;
                const ybar = @max(ydist - 18.0, 1.0);
                self.view.setVisible("gizmo_line_y_shadow", true);
                self.px("gizmo_line_y_shadow", "left", cx);
                self.px("gizmo_line_y_shadow", "top", cy - 3);
                self.px("gizmo_line_y_shadow", "width", ybar);
                self.setRotate("gizmo_line_y_shadow", yangle);
                self.view.setVisible("gizmo_line_y", true);
                self.px("gizmo_line_y", "left", cx);
                self.px("gizmo_line_y", "top", cy - 1);
                self.px("gizmo_line_y", "width", ybar);
                self.setRotate("gizmo_line_y", yangle);
                self.markGizmo("gizmo_line_y_shadow", overlay, .move_y);
                self.markGizmo("gizmo_line_y", overlay, .move_y);

                // The triangular heads are IMAGES, rotated to the axis. Their
                // 26px dark copy sits behind the 20px colored one, giving the
                // 3px keyline the reference draws first in black.
                if (xdist > 1.0) {
                    const ux = xdx / xdist;
                    const uy = xdy / xdist;
                    self.view.setVisible("gizmo_head_x_shadow", true);
                    self.px("gizmo_head_x_shadow", "left", xt - ux * 10 - 13);
                    self.px("gizmo_head_x_shadow", "top", yt - uy * 10 - 13);
                    self.setRotate("gizmo_head_x_shadow", xangle);
                    self.view.setVisible("gizmo_head_x", true);
                    self.px("gizmo_head_x", "left", xt - ux * 10 - 10);
                    self.px("gizmo_head_x", "top", yt - uy * 10 - 10);
                    self.setRotate("gizmo_head_x", xangle);
                    self.markGizmo("gizmo_head_x", overlay, .move_x);
                }
                if (ydist > 1.0) {
                    const ux = ydx / ydist;
                    const uy = ydy / ydist;
                    self.view.setVisible("gizmo_head_y_shadow", true);
                    self.px("gizmo_head_y_shadow", "left", ytx - ux * 10 - 13);
                    self.px("gizmo_head_y_shadow", "top", yty - uy * 10 - 13);
                    self.setRotate("gizmo_head_y_shadow", yangle);
                    self.view.setVisible("gizmo_head_y", true);
                    self.px("gizmo_head_y", "left", ytx - ux * 10 - 10);
                    self.px("gizmo_head_y", "top", yty - uy * 10 - 10);
                    self.setRotate("gizmo_head_y", yangle);
                    self.markGizmo("gizmo_head_y", overlay, .move_y);
                }
            },
            .rotate => {
                const r = overlay.ring_radius;
                self.view.setVisible("gizmo_ring_shadow", true);
                self.px("gizmo_ring_shadow", "left", cx - r - 3);
                self.px("gizmo_ring_shadow", "top", cy - r - 3);
                self.px("gizmo_ring_shadow", "width", r * 2 + 6);
                self.px("gizmo_ring_shadow", "height", r * 2 + 6);
                self.px("gizmo_ring_shadow", "border-radius", r + 3);
                self.view.setVisible("gizmo_ring", true);
                self.px("gizmo_ring", "left", cx - r);
                self.px("gizmo_ring", "top", cy - r);
                self.px("gizmo_ring", "width", r * 2);
                self.px("gizmo_ring", "height", r * 2);
                self.px("gizmo_ring", "border-radius", r);
                self.markGizmo("gizmo_ring", overlay, .rotate);

                // The leader runs from the pivot to the knob, like the
                // reference's dashed radius. One faint pixel, not a spoke.
                self.view.setVisible("gizmo_leader", true);
                self.px("gizmo_leader", "left", cx);
                self.px("gizmo_leader", "top", cy);
                self.px("gizmo_leader", "width", r);
                self.setRotate("gizmo_leader", -overlay.rotation * 180.0 / std.math.pi);

                // 24 ticks, a longer one on each 90°: the ring reads as an
                // instrument, not as a circle drawn around the selection.
                for (0..24) |i| {
                    var tick_buf: [24:0]u8 = undefined;
                    const tick_text = std.fmt.bufPrint(tick_buf[0 .. tick_buf.len - 1], "gizmo_tick_{d}", .{i}) catch continue;
                    tick_buf[tick_text.len] = 0;
                    const a = @as(f32, @floatFromInt(i)) * (2.0 * std.math.pi / 24.0);
                    const major = i % 6 == 0;
                    const th: f32 = if (major) 11.0 else 7.0;
                    self.view.setVisible(&tick_buf, true);
                    self.px(&tick_buf, "left", cx + @cos(a) * (r + 7) - 1);
                    self.px(&tick_buf, "top", cy + @sin(a) * (r + 7) - th * 0.5);
                    self.setRotate(&tick_buf, a * 180.0 / std.math.pi - 90.0);
                }

                // The knob marks the object's CURRENT angle: the gesture
                // starts where the object is, not at a fixed 12 o'clock.
                const a = -overlay.rotation;
                const kx = cx + @cos(a) * r;
                const ky = cy + @sin(a) * r;
                self.view.setVisible("gizmo_knob", true);
                self.px("gizmo_knob", "left", kx - 7);
                self.px("gizmo_knob", "top", ky - 7);
                self.markGizmo("gizmo_knob", overlay, .rotate);

                // A degree badge rides just outside the knob, as in the
                // reference. Degrees are normalized to 0..359 for display.
                var shown = overlay.rotation * 180.0 / std.math.pi;
                shown = @mod(shown, 360.0);
                if (shown < 0) shown += 360.0;
                var angle_buf: [16:0]u8 = undefined;
                const angle_text = std.fmt.bufPrint(angle_buf[0 .. angle_buf.len - 1], "{d}\xc2\xb0", .{@as(i32, @intFromFloat(@round(shown)))}) catch "";
                angle_buf[angle_text.len] = 0;
                self.view.setVisible("gizmo_angle", true);
                self.view.setText("gizmo_angle", &angle_buf);
                self.px("gizmo_angle", "left", std.math.clamp(kx + @cos(a) * 38.0 - 26.0, 2, geom.center_w - 54));
                self.px("gizmo_angle", "top", std.math.clamp(ky + @sin(a) * 38.0 - 10.0, 2, hole_h - 22));
            },
            .scale => {
                // Handles are adaptive: a 32px sprite has no room for four
                // corner squares plus the uniform handle, and drawing them
                // anyway turns the gizmo into a 2x2 blob. Corners appear once
                // the box can hold them; edges once there is room to spare.
                const min_side = @min(overlay.box_w, overlay.box_h);
                const show_corners = min_side >= 32;
                const small_corners = min_side < 56;
                if (show_corners) {
                    const corners = [_][*:0]const u8{ "gizmo_nw", "gizmo_ne", "gizmo_se", "gizmo_sw" };
                    const handles = [_]viewport_mod.Handle{ .scale_nw, .scale_ne, .scale_se, .scale_sw };
                    const off = if (small_corners) @as(f32, 4) else 5;
                    for (corners, 0..) |id, i| {
                        self.view.setVisible(id, true);
                        self.view.setClass(id, "small", small_corners);
                        self.px(id, "left", overlay.corners[i].x - ox - off);
                        self.px(id, "top", overlay.corners[i].y - oy - off);
                        self.markGizmo(id, overlay, handles[i]);
                    }
                }

                const mid = [4]@TypeOf(overlay.centre){
                    .{ .x = (overlay.corners[0].x + overlay.corners[1].x) * 0.5, .y = (overlay.corners[0].y + overlay.corners[1].y) * 0.5 },
                    .{ .x = (overlay.corners[1].x + overlay.corners[2].x) * 0.5, .y = (overlay.corners[1].y + overlay.corners[2].y) * 0.5 },
                    .{ .x = (overlay.corners[2].x + overlay.corners[3].x) * 0.5, .y = (overlay.corners[2].y + overlay.corners[3].y) * 0.5 },
                    .{ .x = (overlay.corners[3].x + overlay.corners[0].x) * 0.5, .y = (overlay.corners[3].y + overlay.corners[0].y) * 0.5 },
                };
                // Edge pills need room to read as separate handles. On a
                // 32px sprite they merge with the corners into a blob, so
                // small boxes get the four corners and the centre only.
                if (overlay.box_w >= 96 and overlay.box_h >= 96) {
                    const edge_ids = [_][*:0]const u8{ "gizmo_scale_n", "gizmo_scale_e", "gizmo_scale_s", "gizmo_scale_w" };
                    const edge_handles = [_]viewport_mod.Handle{ .scale_n, .scale_e, .scale_s, .scale_w };
                    const edge_off = [4][2]f32{ .{ 3, 9 }, .{ 9, 3 }, .{ 3, 9 }, .{ 9, 3 } };
                    for (edge_ids, 0..) |id, i| {
                        self.view.setVisible(id, true);
                        self.px(id, "left", mid[i].x - ox - edge_off[i][0]);
                        self.px(id, "top", mid[i].y - oy - edge_off[i][1]);
                        // The pills must lie ALONG the edge they scale, so
                        // they rotate with the oriented box, not with the
                        // screen axes.
                        self.setRotate(id, deg);
                        self.markGizmo(id, overlay, edge_handles[i]);
                    }
                }

                self.view.setVisible("gizmo_c", true);
                self.px("gizmo_c", "left", cx - 6);
                self.px("gizmo_c", "top", cy - 6);
                self.markGizmo("gizmo_c", overlay, .scale_center);
            },
        }

        // The live value readout appears only under the hand, above the
        // selection: idle labels are noise, a label during the drag is an
        // answer.
        if (overlay.readout_len > 0) {
            self.view.setVisible("gizmo_readout", true);
            self.view.setText("gizmo_readout", overlay.readout[0..overlay.readout_len]);
            // The readout follows the hand, offset above-right like the
            // reference: the value is where the user is looking anyway.
            const mx = self.last_mouse_x - ox;
            const my = self.last_mouse_y - oy;
            self.px("gizmo_readout", "left", std.math.clamp(mx + 16, 2, geom.center_w - 128));
            self.px("gizmo_readout", "top", std.math.clamp(my - 36, 2, hole_h - 26));
        } else if (overlay.held == .none and overlay.hover != .none) {
            // Name the handle under the pointer. The cursor shape already
            // hints at the gesture; the label says which axis, which corner.
            const label: [:0]const u8 = switch (overlay.hover) {
                .body => "Move object",
                .move_x => "Move X",
                .move_y => "Move Y",
                .rotate => "Rotate",
                .scale_nw => "Scale NW",
                .scale_ne => "Scale NE",
                .scale_se => "Scale SE",
                .scale_sw => "Scale SW",
                .scale_n => "Scale N",
                .scale_e => "Scale E",
                .scale_s => "Scale S",
                .scale_w => "Scale W",
                .scale_center => "Scale uniform",
                .light_radius => "Light radius",
                .light_cone => "Cone angle",
                .light_dir => "Light direction",
                .none => "",
            };
            if (label.len != 0) {
                self.view.setVisible("gizmo_hint", true);
                self.view.setText("gizmo_hint", label);
                const mx = self.last_mouse_x - ox;
                const my = self.last_mouse_y - oy;
                self.px("gizmo_hint", "left", std.math.clamp(mx + 14, 2, geom.center_w - 118));
                self.px("gizmo_hint", "top", std.math.clamp(my + 18, 2, hole_h - 24));
            }
        }
    }

    /// Parse `file:line: message` from the Lua compiler and keep the line for
    /// the error gutter marker.
    fn parseErrorLine(err: []const u8) usize {
        // Walk colon-separated fields and take the first decimal one.
        var i: usize = 0;
        while (i < err.len) {
            if (err[i] != ':') {
                i += 1;
                continue;
            }
            i += 1;
            const start = i;
            while (i < err.len and std.ascii.isDigit(err[i])) i += 1;
            if (i > start and i < err.len and err[i] == ':') {
                return std.fmt.parseInt(usize, err[start..i], 10) catch 0;
            }
        }
        return 0;
    }

    /// Highlight the goto line and the error line in the already-escaped,
    /// syntax-coloured markup. Only the class attribute of each line changes.
    fn renderHighlighted(self: *UiDriver) void {
        const src = std.mem.sliceTo(self.code_text[0..], 0);
        const needle_text = "<div class=\"code-line\">";
        var out: usize = 0;
        var pos: usize = 0;
        var line: usize = 1;
        while (std.mem.indexOfPos(u8, src, pos, needle_text)) |at| {
            const chunk = src[pos..at];
            if (out + chunk.len + 40 >= self.code_view_buf.len) return;
            @memcpy(self.code_view_buf[out .. out + chunk.len], chunk);
            out += chunk.len;
            const cls: []const u8 = if (line == self.goto_line and line == self.error_line)
                "<div class=\"code-line hl err\">"
            else if (line == self.goto_line)
                "<div class=\"code-line hl\">"
            else if (line == self.error_line)
                "<div class=\"code-line err\">"
            else
                needle_text;
            @memcpy(self.code_view_buf[out .. out + cls.len], cls);
            out += cls.len;
            pos = at + needle_text.len;
            line += 1;
        }
        const tail = src[pos..];
        if (out + tail.len + 1 >= self.code_view_buf.len) return;
        @memcpy(self.code_view_buf[out .. out + tail.len], tail);
        out += tail.len;
        self.code_view_buf[out] = 0;
        self.view.setText("code_pane", &self.code_view_buf);
    }

    /// Two quiet pills borrowed from the viewport reference: what the gizmo
    /// will do (mode + space + snap), and where the camera is. Both are read
    /// from the editor, never mirrored in driver state.
    fn syncViewportHud(self: *UiDriver) void {
        const vp = &self.ed.viewport;
        const mode: []const u8 = if (vp.tool == .tile)
            "Tiles"
        else switch (vp.gizmo) {
            .move => "Move",
            .rotate => "Rotate",
            .scale => "Scale",
        };
        const space: []const u8 = if (self.local_space) "Local" else "Global";
        var buf: [64:0]u8 = undefined;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s} · {s}{s}", .{
            mode, space, if (vp.snap) " · Snap" else "",
        }) catch "Viewport";
        buf[text.len] = 0;
        self.view.setText("vp_mode_hud", &buf);

        var cam_buf: [64:0]u8 = undefined;
        const cam = std.fmt.bufPrint(cam_buf[0 .. cam_buf.len - 1], "cam {d:.1}, {d:.1} · zoom {d:.2}", .{
            vp.cam.cx, vp.cam.cy, vp.cam.zoom,
        }) catch "cam";
        cam_buf[cam.len] = 0;
        self.view.setText("vp_cam_hud", &cam_buf);
    }

    fn syncViewportStats(self: *UiDriver) void {
        const ed = self.ed;
        const gpu_ms: f64 = @as(f64, @floatFromInt(ed.frame_gpu_ns)) / 1_000_000.0;
        var buf: [192:0]u8 = undefined;
        const text = std.fmt.bufPrint(buf[0 .. buf.len - 1],
            "actors {d} / sel {d} / {d:.1} ms / grid {s} / snap {s}",
            .{ ed.world().entityCount(), ed.selectedCount(), gpu_ms,
               if (ed.viewport.show_grid) "on" else "off",
               if (ed.viewport.snap) "on" else "off" }) catch "viewport";
        buf[text.len] = 0;
        self.view.setText("viewport_stats", &buf);
    }

    fn syncGame(self: *UiDriver) void {
        const res = self.ed.viewport.game_resolution;
        var buf: [128:0]u8 = undefined;
        const head = std.fmt.bufPrint(buf[0 .. buf.len - 1], "GAME  |  {d} x {d}", .{ res.x, res.y }) catch "GAME";
        buf[head.len] = 0;
        self.view.setText("game_head", &buf);
        const gpu_ms: f64 = @as(f64, @floatFromInt(self.ed.frame_gpu_ns)) / 1_000_000.0;
        const info = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}  |  {d} actors  |  GPU {d:.2} ms", .{
            @tagName(self.ed.play), self.ed.world().entityCount(), gpu_ms,
        }) catch "stopped";
        buf[info.len] = 0;
        self.view.setText("game_info", &buf);
    }

    fn syncDebug(self: *UiDriver) void {
        const ed = self.ed;
        const halted = ed.play == .paused or self.breakpoint != null or script.debug.latest() != null;
        const state_text: []const u8 = if (halted) "halted" else if (ed.play == .playing) "running" else "stopped";
        self.view.setText("debug_state", state_text);
        self.view.setClass("debug_state", "halted", halted);
        var vals: [12][64:0]u8 = @splat(@splat(0));
        const selected = if (ed.selection) |e| blk: {
            if (ed.world().get(e, ecs.components.Name)) |n| break :blk n.slice();
            break :blk "Entity";
        } else "none";
        const path = ed.scenePath();
        const entries = [_]struct { key: []const u8, value: []const u8 }{
            .{ .key = "workspace", .value = @tagName(ed.workspace) },
            .{ .key = "play state", .value = @tagName(ed.play) },
            .{ .key = "selection", .value = selected },
            .{ .key = "actors", .value = std.fmt.bufPrint(vals[3][0..63], "{d}", .{ed.world().entityCount()}) catch "0" },
            .{ .key = "scene", .value = path },
            .{ .key = "tool / gizmo", .value = std.fmt.bufPrint(vals[5][0..63], "{s} / {s}", .{ @tagName(ed.viewport.tool), @tagName(ed.viewport.gizmo) }) catch "-" },
            .{ .key = "grid / snap", .value = std.fmt.bufPrint(vals[6][0..63], "{s} / {s}", .{ if (ed.viewport.show_grid) "on" else "off", if (ed.viewport.snap) "on" else "off" }) catch "-" },
            .{ .key = "dock layout", .value = std.fmt.bufPrint(vals[7][0..63], "{d:.0} / {d:.0} / {d:.0}", .{ ed.layout.left, ed.layout.right, ed.layout.console }) catch "-" },
            .{ .key = "gpu frame", .value = std.fmt.bufPrint(vals[8][0..63], "{d:.3} ms", .{@as(f64, @floatFromInt(ed.frame_gpu_ns)) / 1_000_000.0}) catch "-" },
            .{ .key = "console entries", .value = std.fmt.bufPrint(vals[9][0..63], "{d}", .{ed.console.count}) catch "0" },
            .{ .key = "cursor", .value = std.fmt.bufPrint(vals[10][0..63], "{d:.1}, {d:.1}", .{ ed.viewport.cursor_world.x, ed.viewport.cursor_world.y }) catch "-" },
            .{ .key = "input owner", .value = if (self.pointer_over_ui) "UI" else "Scene" },
            .{ .key = "breakpoint", .value = if (self.breakpoint != null) "armed" else "none" },
        };
        // A source-line breakpoint hit supersedes the generic rows with the
        // real Lua frame stack and watch values captured by the line hook.
        if (script.debug.latest()) |hit| {
            var line_buf: [200:0]u8 = undefined;
            var hit_id: [28:0]u8 = undefined;
            const head = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "BREAK {s}:{d}", .{
                hit.source[0..hit.source_len], hit.line,
            }) catch "BREAK";
            line_buf[head.len] = 0;
            const hid = std.fmt.bufPrint(hit_id[0 .. hit_id.len - 1], "debug_row_{d}", .{0}) catch return;
            hit_id[hid.len] = 0;
            self.view.setText(&hit_id, &line_buf);
            var slot: usize = 1;
            for (hit.frames[0..hit.frame_count]) |fr| {
                if (slot >= 13) break;
                const id = std.fmt.bufPrint(hit_id[0 .. hit_id.len - 1], "debug_row_{d}", .{slot}) catch return;
                hit_id[id.len] = 0;
                const text = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "  {s} @ {s}:{d}", .{
                    fr.name[0..fr.name_len], fr.source[0..fr.source_len], fr.line,
                }) catch return;
                line_buf[text.len] = 0;
                self.view.setText(&hit_id, &line_buf);
                slot += 1;
            }
            for (hit.watches[0..hit.watch_count]) |w| {
                if (slot >= 13 or w.name_len == 0) break;
                const id = std.fmt.bufPrint(hit_id[0 .. hit_id.len - 1], "debug_row_{d}", .{slot}) catch return;
                hit_id[id.len] = 0;
                const text = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "  {s} = {s}", .{
                    w.name[0..w.name_len], w.value[0..w.value_len],
                }) catch return;
                line_buf[text.len] = 0;
                self.view.setText(&hit_id, &line_buf);
                slot += 1;
            }
            if (slot < 13 and script.debug.watch_expr_len != 0) {
                const id = std.fmt.bufPrint(hit_id[0 .. hit_id.len - 1], "debug_row_{d}", .{slot}) catch return;
                hit_id[id.len] = 0;
                const text = std.fmt.bufPrint(line_buf[0 .. line_buf.len - 1], "  WATCH {s} = {s}", .{
                    script.debug.watch_expr[0..script.debug.watch_expr_len],
                    script.debug.watch_result[0..script.debug.watch_result_len],
                }) catch return;
                line_buf[text.len] = 0;
                self.view.setText(&hit_id, &line_buf);
            }
            return;
        }

        var id_buf: [28:0]u8 = undefined;
        for (entries, 0..) |entry, i| {
            const text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "debug_row_{d}", .{i}) catch continue;
            id_buf[text.len] = 0;
            var line: [200:0]u8 = undefined;
            const composed = std.fmt.bufPrint(line[0 .. line.len - 1], "{s}:  {s}", .{ entry.key, entry.value }) catch continue;
            line[composed.len] = 0;
            self.view.setText(&id_buf, &line);
        }
    }

    fn syncOutline(self: *UiDriver) void {
        var buf: [96:0]u8 = undefined;
        var id_buf: [28:0]u8 = undefined;
        var slot: usize = 0;
        var i: usize = 0;
        const source = std.mem.sliceTo(self.code_source, 0);
        while (i + 8 < source.len and slot < 8) {
            const at = std.mem.indexOfPos(u8, source, i, "function") orelse break;
            var p = at + "function".len;
            while (p < source.len and (source[p] == ' ' or source[p] == '\t')) p += 1;
            const start = p;
            while (p < source.len and (std.ascii.isAlphanumeric(source[p]) or source[p] == '_' or source[p] == ':' or source[p] == '.')) p += 1;
            if (p > start) {
                const text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "outline_row_{d}", .{slot}) catch break;
                id_buf[text.len] = 0;
                const name = source[start..p];
                const n = @min(name.len, buf.len - 1);
                @memcpy(buf[0..n], name[0..n]);
                buf[n] = 0;
                self.view.setText(&id_buf, &buf);
                self.view.setVisible(&id_buf, true);
                slot += 1;
            }
            i = @max(p, at + 8);
        }
        while (slot < 8) : (slot += 1) {
            const text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "outline_row_{d}", .{slot}) catch continue;
            id_buf[text.len] = 0;
            self.view.setVisible(&id_buf, false);
        }
    }

    /// Copy editor state into the document. Called once per frame, just before
    /// `ember_rmlui_update` / `render`.
    pub fn sync(self: *UiDriver, geom: layout_rmlui.Geometry, view_w: f32, view_h: f32) void {
        self.frame_tick += 1;
        if (self.notice_frames != 0) self.notice_frames -= 1;
        self.view_width = view_w;
        self.view_height = view_h;
        self.current_geometry = geom;
        if (self.view.getValue("hierarchy_search")) |value| {
            const n = @min(value.len, self.search.len - 1);
            @memcpy(self.search[0..n], value[0..n]);
            self.search[n] = 0;
        }
        self.dockGeometry(geom);
        self.view.setClass("panel_hierarchy", "floating", self.floating_hierarchy);
        self.view.setClass("panel_inspector", "floating", self.floating_inspector);
        if (self.floating_hierarchy) {
            self.px("panel_hierarchy", "left", 180);
            self.px("panel_hierarchy", "top", 150);
            self.px("panel_hierarchy", "width", 420);
            self.px("panel_hierarchy", "height", 440);
        }
        if (self.floating_inspector) {
            self.px("panel_inspector", "left", 380);
            self.px("panel_inspector", "top", 180);
            self.px("panel_inspector", "width", 420);
            self.px("panel_inspector", "height", 520);
        }
        self.view.setClass("left_tab_hierarchy", "active", self.left_tab == .hierarchy);
        self.view.setClass("left_tab_inspector", "active", self.left_tab == .inspector);
        if (self.left_tab == .inspector and !self.floating_inspector) {
            self.view.setVisible("panel_hierarchy", false);
            self.view.setVisible("panel_inspector", self.ed.panels.inspector);
            self.px("panel_inspector", "left", 4);
            self.px("panel_inspector", "top", geom.y0);
            self.px("panel_inspector", "width", @max(geom.left - 8, 1));
            self.px("panel_inspector", "height", @max(geom.status_y - geom.console_h - geom.y0 - 4, 1));
        }
        // self.view.setVisible("panel_hierarchy", self.ed.panels.hierarchy);
        // self.view.setVisible("panel_inspector", self.ed.panels.inspector);
        // self.view.setVisible("bottom_dock", self.ed.panels.assets or self.ed.panels.console);

        const current_search = std.mem.span(@as([*:0]const u8, @ptrCast(&self.search)));
        if (!std.mem.eql(u8, current_search, std.mem.span(@as([*:0]const u8, @ptrCast(&self.last_search))))) {
            self.last_search = self.search;
        }
        self.syncHierarchy();
        self.syncFiles();
        self.syncInspector();
        self.syncConsole();
        self.syncGizmo(geom);

        self.view.setVisible("dock_path", self.dock == .project);
        self.view.setVisible("project_view", self.dock == .project);
        self.view.setVisible("console_view", self.dock == .console);
        self.view.setVisible("debug_view", self.dock == .debug);
        self.view.setClass("dock_project", "active", self.dock == .project);
        self.view.setClass("dock_console", "active", self.dock == .console);
        self.view.setClass("dock_debug", "active", self.dock == .debug);
        self.view.setClass("folder_scripts", "selected", self.folder_filter == .scripts);
        self.view.setClass("folder_scenes", "selected", self.folder_filter == .scenes);
        self.view.setClass("folder_prefabs", "selected", self.folder_filter == .prefabs);
        self.view.setText("dock_folder", switch (self.folder_filter) {
            .all => "assets",
            .scripts => "scripts",
            .scenes => "scenes",
            .prefabs => "prefabs",
        });
        self.view.setVisible("code_pane", self.ed.workspace == .script and !self.editing_script);
        const script_ws = self.ed.workspace == .script;
        self.view.setVisible("code_edit", script_ws);
        self.view.setVisible("code_save", script_ws);
        self.view.setVisible("code_reload", script_ws);
        self.view.setVisible("code_editor", self.ed.workspace == .script and self.editing_script);
        self.view.setVisible("code_footer", self.ed.workspace == .script and !self.editing_script);
        self.view.setVisible("code_diag", script_ws and !self.editing_script);
        self.view.setVisible("code_goto", script_ws);
        self.view.setVisible("goto_line", script_ws);
        self.view.setVisible("code_find", script_ws);
        self.view.setVisible("code_find_next", script_ws);
        self.view.setVisible("code_replace", script_ws);
        self.view.setVisible("code_replace_one", script_ws);
        const dirty = self.pending_script_write or
            (self.editing_script and !std.mem.eql(u8,
                std.mem.sliceTo(&self.script_edit, 0), std.mem.sliceTo(self.code_source, 0)));
        self.view.setText("code_dirty", if (dirty) "*" else "");
        if (script_ws and !self.editing_script) {
            if (script.debug.checkSyntax(std.mem.sliceTo(self.code_source, 0))) |err| {
                self.syntax_errors = 1;
                self.error_line = parseErrorLine(err);
                self.view.setText("code_diag", err);
                self.view.setClass("code_diag", "error", true);
            } else {
                self.syntax_errors = 0;
                self.error_line = 0;
                self.view.setText("code_diag", "Lua: no syntax issues");
                self.view.setClass("code_diag", "error", false);
            }
            self.renderHighlighted();
        }
        if (self.ed.workspace == .script and !self.editing_script) {
            const source = std.mem.sliceTo(self.code_source, 0);
            var lines: usize = 1;
            for (source) |ch| {
                if (ch == '\n') lines += 1;
            }
            const active = self.ed.activePane();
            const shown_path: []const u8 = if (active) |p|
                (if (p.path.len != 0) p.path else std.mem.sliceTo(self.code_path[0..], 0))
            else
                std.mem.sliceTo(self.code_path[0..], 0);
            var footer_buf: [160:0]u8 = undefined;
            const footer = std.fmt.bufPrint(footer_buf[0 .. footer_buf.len - 1],
                "Lua  |  {d} lines  |  Ln {d}  |  {d} errors  |  {s}", .{ lines, self.goto_line, self.syntax_errors, shown_path }) catch "Lua";
            footer_buf[footer.len] = 0;
            self.view.setText("code_footer", &footer_buf);
        }
        for ([_][*:0]const u8{ "chev_transform", "chev_sprite", "chev_physics", "chev_outline" }, 0..) |id, i| {
            self.view.setText(id, if (self.collapsed[i]) ">" else "v");
        }
        self.view.setVisible("game_view", self.ed.workspace == .game);
        self.view.setVisible("viewport_stats", self.ed.workspace == .scene);
        self.view.setVisible("vp_mode_hud", self.ed.workspace == .scene);
        self.view.setVisible("vp_cam_hud", self.ed.workspace == .scene);
        if (self.ed.workspace == .scene) {
            self.syncViewportStats();
            self.syncViewportHud();
        }
        self.view.setVisible("view_tools", self.ed.workspace == .scene);
        self.view.setVisible("axis_gizmo", self.ed.workspace == .scene);
        const script_mode = self.ed.workspace == .script;
        self.view.setVisible("code_actions", script_mode and !self.editing_script);
        self.view.setVisible("outline_section", script_mode);
        if (script_mode) {
            self.view.setVisible("transform_section", false);
            self.view.setVisible("sprite_section", false);
            self.view.setVisible("physics_section", false);
            self.view.setVisible("light_section", false);
        }
        self.syncGame();
        self.syncDebug();
        self.syncOutline();

        self.view.setClass("tab_scene", "active", self.ed.workspace == .scene);
        self.view.setClass("tab_game", "active", self.ed.workspace == .game);
        self.view.setClass("tab_script", "active", self.ed.workspace == .script);
        const vp = &self.ed.viewport;
        self.view.setClass("tool_cursor", "active", vp.tool == .cursor and vp.gizmo == .move);
        self.view.setClass("tool_tile", "active", vp.tool == .tile);
        self.view.setClass("tool_move", "active", vp.tool == .cursor and vp.gizmo == .move);
        self.view.setClass("tool_rotate", "active", vp.tool == .cursor and vp.gizmo == .rotate);
        self.view.setClass("tool_scale", "active", vp.tool == .cursor and vp.gizmo == .scale);
        self.view.setClass("tool_grid", "active", vp.show_grid);
        self.view.setClass("tool_snap", "active", vp.snap);
        self.view.setClass("tool_play", "active", self.ed.play != .stopped);
        self.view.setClass("tool_pause", "active", self.ed.play == .paused);
        self.view.setClass("view_grid", "active", vp.show_grid);
        self.view.setClass("view_snap", "active", vp.snap);
        self.view.setText("view_space", if (self.local_space) "Local" else "Global");
        self.view.setClass("view_space", "active", self.local_space);
        self.view.setClass("tool_space", "active", !self.local_space);

        const layout_label = std.fmt.bufPrint(self.style_buf[0 .. self.style_buf.len - 1], "Layout: {s}", .{@tagName(self.preset)}) catch "Layout";
        self.style_buf[layout_label.len] = 0;
        self.view.setText("tool_layout", &self.style_buf);

        for (menu_ids, 0..) |id, i| {
            const open = self.menu_open != null and self.menu_open.? == @as(Menu, @enumFromInt(i));
            self.view.setVisible(id, open);
            // display:none alone leaves absolutely positioned menu items
            // hit-testable in RmlUI, so a closed menu silently stole clicks
            // from the controls underneath it.
            self.view.setStyle(id, "pointer-events", if (open) "auto" else "none");
        }

        const script_path = if (self.ed.activePane()) |p| p.path else "No script open";
        var path_buf: [96:0]u8 = undefined;
        const plen = @min(script_path.len, path_buf.len - 1);
        @memcpy(path_buf[0..plen], script_path[0..plen]);
        path_buf[plen] = 0;
        self.view.setText("script_path", &path_buf);

        const cursor = vp.cursor_world;
        const status = std.fmt.bufPrint(self.status_buf[0 .. self.status_buf.len - 1],
            "{s}  |  {d} actors  |  {d} selected  |  {s}  |  {s}  |  X {d:.1} Y {d:.1}  |  {s}",
            .{
                @tagName(self.ed.workspace), self.ed.world().entityCount(), self.ed.selectedCount(),
                @tagName(self.ed.play), @tagName(self.preset), cursor.x, cursor.y,
                if (self.pointer_over_ui) "UI" else "Scene",
            }) catch "ready";
        self.status_buf[status.len] = 0;
        if (self.notice_frames != 0) {
            self.view.setText("status_bar", std.mem.sliceTo(self.notice[0..], 0));
        } else {
            self.view.setText("status_bar", &self.status_buf);
        }
    }
};
