//! The ember editor.
//!
//! One process, three halves that share a frame:
//!
//!   * the world — ECS, physics, animation, particles — stepped on a fixed
//!     timestep exactly like `src/runtime/main.zig`, because an editor that
//!     simulates differently from the game it edits is a lie;
//!   * the viewport — a 2D scene plus the lighting pass, drawn by the same
//!     renderer the runtime uses;
//!   * the editor overlay — Dear ImGui, with a real Lua code pane beside it.
//!
//! ## Why the editor is not a second runtime
//!
//! Everything below `world` is borrowed, never owned. The one exception is the
//! world itself, which the session model owns from the moment it is created
//! (see `main`), and that asymmetry is deliberate: it is the only arrangement
//! in which no two subsystems believe they are responsible for freeing the same
//! archetypes.

const std = @import("std");

const engine = @import("engine");
const core = engine.core;
const platform = engine.platform;
const render = engine.render;
const render2d = engine.render2d;
const lighting_driver = engine.lighting_driver;
const particles_sys = engine.particles;
const fade = engine.fade;
const ecs = engine.ecs;
const script = engine.script;
const project = engine.project;
const assets = engine.assets;
const physics = @import("physics");
const session = @import("session");
const code_pane = @import("code_pane_data.zig");
const tilemap_panel = @import("tilemap_data.zig");
const layout_rmlui = @import("layout_rmlui.zig");
const editor_state = @import("editor_state.zig");
const script_contexts = @import("script_contexts.zig");
const rmlui_ui = @import("rmlui_ui.zig");
const ui_driver = @import("ui_driver.zig");
const weave_layout = @import("weave_layout.zig");
const asset_scan = @import("asset_scan.zig");
const asset_actions = @import("asset_actions.zig");

const Model = session.model.Model;
const log = core.log.scoped("editor");
// RmlUI inspector input state. The document owns the text; this mirrors it so
// a selection change writes fresh values without fighting the user's typing.
var inspector_inputs = struct {
    last: ?ecs.Entity = null,
    x: [32:0]u8 = @splat(0),
    y: [32:0]u8 = @splat(0),
    fields: [16][32:0]u8 = @splat(@splat(0)),
}{};

// M14R Phase 4: editor chrome in RmlUI. C ABI only; no Rml::* in Zig.
const RmlContext = opaque {};
extern fn ember_rmlui_lua_attach(state: *anyopaque) void;
extern fn ember_rmlui_shutdown() void;
extern fn ember_rmlui_context_create(kind: c_int, width: u32, height: u32) ?*RmlContext;
extern fn ember_rmlui_context_destroy(ctx: ?*RmlContext) void;
extern fn ember_rmlui_context_resize(ctx: ?*RmlContext, width: u32, height: u32) void;
extern fn ember_rmlui_context_size(ctx: ?*RmlContext, width: *i32, height: *i32) void;
extern fn ember_rmlui_load_document(ctx: ?*RmlContext, path: [*:0]const u8) u64;
extern fn ember_rmlui_prewarm(ctx: ?*RmlContext) void;
extern fn ember_rmlui_update(ctx: ?*RmlContext, dt: f32) void;
extern fn ember_rmlui_render(ctx: ?*RmlContext) void;
extern fn ember_rmlui_texture_count() u32;
extern fn ember_rmlui_texture_pixels(id: u32, width: *i32, height: *i32) ?[*]const u8;
extern fn ember_rmlui_draw_count(ctx: ?*RmlContext) u32;
extern fn ember_rmlui_draw_data(ctx: ?*RmlContext) ?*const anyopaque;
extern fn ember_rmlui_vertex_count(ctx: ?*RmlContext) u32;
extern fn ember_rmlui_vertex_data(ctx: ?*RmlContext) ?*const anyopaque;
extern fn ember_rmlui_input_mouse_move(ctx: ?*RmlContext, x: c_int, y: c_int, mods: c_int) void;
extern fn ember_rmlui_input_mouse_button(ctx: ?*RmlContext, b: c_int, down: c_int, mods: c_int) void;
extern fn ember_rmlui_input_wheel(ctx: ?*RmlContext, dx: f32, dy: f32, mods: c_int) void;
extern fn ember_rmlui_input_key(ctx: ?*RmlContext, k: c_int, down: c_int, mods: c_int) void;
extern fn ember_rmlui_input_text(ctx: ?*RmlContext, utf8: [*:0]const u8) void;
extern fn ember_rmlui_element(ctx: ?*RmlContext, doc: u64, id: [*:0]const u8) u64;
extern fn ember_rmlui_text_by_id(ctx: ?*RmlContext, doc: u64, id: [*:0]const u8, text: [*:0]const u8) c_int;
extern fn ember_rmlui_class_by_id(ctx: ?*RmlContext, doc: u64, id: [*:0]const u8, cls: [*:0]const u8, on: c_int) c_int;

const RMLUI_EDITOR_CONTEXT: c_int = 0;
const RMLUI_DETACHED_CONTEXT: c_int = 2;

fn rmluiCtx(opaque_ctx: ?*anyopaque) *RmlContext {
    return @ptrCast(@alignCast(opaque_ctx.?));
}
fn rmluiCommandCount(opaque_ctx: ?*anyopaque) u32 {
    return ember_rmlui_draw_count(rmluiCtx(opaque_ctx));
}
fn rmluiCommandData(opaque_ctx: ?*anyopaque) ?*const anyopaque {
    return ember_rmlui_draw_data(rmluiCtx(opaque_ctx));
}
fn rmluiVertexCount(opaque_ctx: ?*anyopaque) u32 {
    return ember_rmlui_vertex_count(rmluiCtx(opaque_ctx));
}
fn rmluiVertexData(opaque_ctx: ?*anyopaque) ?*const anyopaque {
    return ember_rmlui_vertex_data(rmluiCtx(opaque_ctx));
}
fn editorRmluiVmHook(_: ?*anyopaque, vm: *script.Vm) void {
    ember_rmlui_lua_attach(@ptrCast(vm.state().?));
    script.debug.install(@ptrCast(vm.state().?));
}

const MenuActionKind = enum { new_scene, save, play };
const MenuAction = struct { ed: *editor_state.Editor, kind: MenuActionKind };

fn menuClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const action: *MenuAction = @ptrCast(@alignCast(user orelse return));
    switch (action.kind) {
        .new_scene => action.ed.requestNewScene(),
        .save => action.ed.requestSave(),
        .play => action.ed.togglePlay(),
    }
}

const FileRow = struct { slot: usize, code_text: *[16384:0]u8, cache: *const [8][16384:0]u8 };
fn fileRowClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *FileRow = @ptrCast(@alignCast(user orelse return));
    row.code_text.* = row.cache[row.slot];
}

const ComponentAdd = struct { ed: *editor_state.Editor, id: u16, remove: bool = false };
fn addComponentClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const add: *ComponentAdd = @ptrCast(@alignCast(user orelse return));
    if (add.remove) {
        add.ed.pending_remove_component = add.id;
    } else {
        add.ed.pending_add_component = add.id;
    }
}

const WorkspaceAction = struct { ed: *editor_state.Editor, workspace: editor_state.Workspace };
fn workspaceClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const action: *WorkspaceAction = @ptrCast(@alignCast(user orelse return));
    action.ed.workspace = action.workspace;
}

const ToolAction = struct {
    ed: *editor_state.Editor,
    kind: enum { cursor, move, rotate, scale, grid, snap, play },
};
fn toolClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const action: *ToolAction = @ptrCast(@alignCast(user orelse return));
    switch (action.kind) {
        .cursor => action.ed.viewport.tool = .cursor,
        .move => {
            action.ed.viewport.tool = .cursor;
            action.ed.viewport.gizmo = .move;
        },
        .rotate => {
            action.ed.viewport.tool = .cursor;
            action.ed.viewport.gizmo = .rotate;
        },
        .scale => {
            action.ed.viewport.tool = .cursor;
            action.ed.viewport.gizmo = .scale;
        },
        .grid => action.ed.viewport.show_grid = !action.ed.viewport.show_grid,
        .snap => action.ed.viewport.snap = !action.ed.viewport.snap,
        .play => action.ed.togglePlay(),
    }
}

const HierarchyRow = struct { ed: *editor_state.Editor, slot: usize };

/// RmlUI click handler: selects the entity shown in this hierarchy row.
fn hierarchyRowClick(user: ?*anyopaque, _: u64, _: u64, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    const row: *HierarchyRow = @ptrCast(@alignCast(user orelse return));
    if (row.ed.world().entityAtSlot(row.slot)) |e| row.ed.select(e);
}

/// Typed controller: copies LIVE editor state into the .rml panels each frame.
/// This replaces per-widget ImGui calls with document-level data binding.
fn bindEditorUi(view: rmlui_ui.DocumentView, ed: *editor_state.Editor, file_names: *const [asset_scan.max_entries][asset_scan.max_name:0]u8, code_text: *const [16384:0]u8, camera: ?ecs.camera.View, draw_calls: u32) void {
    var buf: [96:0]u8 = undefined;

    const selected = if (ed.selection) |e|
        ed.world().get(e, ecs.components.Name)
    else
        null;
    const label: []const u8 = if (selected) |n| n.slice() else "No selection";
    const label_len = @min(label.len, buf.len - 1);
    @memcpy(buf[0..label_len], label[0..label_len]);
    buf[label_len] = 0;
    view.setText("inspector_name", &buf);

    const count = ed.world().entityCount();
    const hlabel = std.fmt.bufPrint(buf[0 .. buf.len - 1], "Hierarchy  ({d} actors)", .{count}) catch "Hierarchy";
    // bufPrint returns a slice into buf; terminate it explicitly for the C ABI.
    buf[hlabel.len] = 0;
    view.setText("hierarchy_name", &buf);

    const path = ed.scenePath();
    const plen = @min(path.len, buf.len - 1);
    @memcpy(buf[0..plen], path[0..plen]);
    buf[plen] = 0;
    view.setText("files_path", &buf);

    const pane = ed.activePane();
    const script_path = if (pane) |p| p.path else "No script open";
    const slen = @min(script_path.len, buf.len - 1);
    @memcpy(buf[0..slen], script_path[0..slen]);
    buf[slen] = 0;
    view.setText("script_path", &buf);

    var file_id: [24:0]u8 = undefined;
    var file_index: usize = 0;
    while (file_index < 8) : (file_index += 1) {
        const id_text = std.fmt.bufPrint(file_id[0 .. file_id.len - 1], "file_row_{d}", .{file_index}) catch continue;
        file_id[id_text.len] = 0;
        var name_id: [24:0]u8 = undefined;
        const name_text = std.fmt.bufPrint(name_id[0 .. name_id.len - 1], "file_name_{d}", .{file_index}) catch continue;
        name_id[name_text.len] = 0;
        view.setText(&name_id, &file_names[file_index]);
        view.setClass(&file_id, "selected", file_index == 0);
        var swatch_id: [24:0]u8 = undefined;
        const swatch_text = std.fmt.bufPrint(swatch_id[0 .. swatch_id.len - 1], "file_swatch_{d}", .{file_index}) catch continue;
        swatch_id[swatch_text.len] = 0;
        const entry_name = std.mem.span(@as([*:0]const u8, @ptrCast(&file_names[file_index])));
        const swatch_color: []const u8 = if (std.mem.endsWith(u8, entry_name, ".lua"))
            "#7aa2f7"
        else if (std.mem.endsWith(u8, entry_name, ".zson"))
            "#9ece6a"
        else
            "#e0af68";
        var swatch_buf: [16:0]u8 = undefined;
        const scn = @min(swatch_color.len, swatch_buf.len - 1);
        @memcpy(swatch_buf[0..scn], swatch_color[0..scn]);
        swatch_buf[scn] = 0;
        view.setStyle(&swatch_id, "background-color", &swatch_buf);
    }

    // Live hierarchy rows: slot N in the ECS becomes row N in the document.
    var row_id: [32:0]u8 = undefined;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const id_text = std.fmt.bufPrint(row_id[0 .. row_id.len - 1], "hierarchy_row_{d}", .{i}) catch continue;
        row_id[id_text.len] = 0;
        const entity = ed.world().entityAtSlot(i);
        var fallback: [40:0]u8 = @splat(0);
        const text: []const u8 = if (entity) |e| blk: {
            if (ed.world().get(e, ecs.components.Name)) |n| break :blk n.slice();
            if (ed.world().has(e, ecs.components.TileMapLayer)) break :blk "Tile Map";
            if (ed.world().has(e, ecs.components.Sprite) and ed.world().has(e, ecs.components.RigidBody2D)) {
                const actor_label = std.fmt.bufPrint(fallback[0 .. fallback.len - 1], "Actor {d}", .{i + 1}) catch "Actor";
                break :blk actor_label;
            }
            const entity_label = std.fmt.bufPrint(fallback[0 .. fallback.len - 1], "Entity {d}", .{i + 1}) catch "Entity";
            break :blk entity_label;
        } else "—";
        var row_buf: [40:0]u8 = undefined;
        const len = @min(text.len, row_buf.len - 1);
        @memcpy(row_buf[0..len], text[0..len]);
        row_buf[len] = 0;
        var hier_label_id: [32:0]u8 = undefined;
        const hier_label_text = std.fmt.bufPrint(hier_label_id[0 .. hier_label_id.len - 1], "hier_label_{d}", .{i}) catch continue;
        hier_label_id[hier_label_text.len] = 0;
        view.setText(&hier_label_id, &row_buf);
        var icon_id: [32:0]u8 = undefined;
        const icon_text = std.fmt.bufPrint(icon_id[0 .. icon_id.len - 1], "hier_icon_{d}", .{i}) catch continue;
        icon_id[icon_text.len] = 0;
        view.setStyle(&icon_id, "background-color", if (entity != null and ed.world().has(entity.?, ecs.components.TileMapLayer)) "#7aa2f7" else "#e0af68");
        if (entity) |slot_entity| {
            const row_selected = if (ed.selection) |sel| sel.toBits() == slot_entity.toBits() else false;
            view.setClass(&row_id, "selected", row_selected);
        } else {
            view.setClass(&row_id, "selected", false);
        }
    }

    // Inspector values follow the live selection (typed component reads).
    if (ed.selection) |e| {
        const t = ed.world().get(e, ecs.components.Transform);
        const pos: ecs.components.Vec2 = if (t) |tr| tr.position else .{ .x = 0, .y = 0 };
        const pos_text = std.fmt.bufPrint(buf[0 .. buf.len - 1], "position  {d:.1}, {d:.1}", .{ pos.x, pos.y }) catch "Transform";
        buf[pos_text.len] = 0;
        view.setText("inspector_value_0", &buf);

        const selection_changed = inspector_inputs.last == null or inspector_inputs.last.?.toBits() != e.toBits();
        if (selection_changed) {
            inspector_inputs.last = e;
            const x_text = std.fmt.bufPrint(inspector_inputs.x[0 .. inspector_inputs.x.len - 1], "{d:.1}", .{pos.x}) catch "0";
            inspector_inputs.x[x_text.len] = 0;
            const y_text = std.fmt.bufPrint(inspector_inputs.y[0 .. inspector_inputs.y.len - 1], "{d:.1}", .{pos.y}) catch "0";
            inspector_inputs.y[y_text.len] = 0;
            view.setValue("pos_x", &inspector_inputs.x);
            view.setValue("pos_y", &inspector_inputs.y);

            for (2..15) |fi| {
                var id_buf: [16:0]u8 = undefined;
                const text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "insp_f{d}", .{fi}) catch continue;
                id_buf[text.len] = 0;
                const value: f32 = blk: {
                    if (fi == 2) {
                        if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| break :blk rb.gravity_scale;
                    } else if (fi == 3) {
                        if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| break :blk rb.linear_damping;
                    } else if (fi == 4) {
                        if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| break :blk rb.angular_damping;
                    } else if (fi == 5) {
                        if (ed.world().get(e, ecs.components.Collider2D)) |col| break :blk col.size.x;
                    } else if (fi == 6) {
                        if (ed.world().get(e, ecs.components.Collider2D)) |col| break :blk col.size.y;
                    } else if (fi == 7) {
                        if (ed.world().get(e, ecs.components.Collider2D)) |col| break :blk col.restitution;
                    } else if (fi == 8) {
                        if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| break :blk @floatFromInt(rb.body_type);
                    } else if (fi == 9) {
                        if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| break :blk @floatFromInt(@intFromBool(rb.fixed_rotation));
                    } else if (fi == 10) {
                        if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| break :blk @floatFromInt(@intFromBool(rb.allow_sleep));
                    } else if (fi == 11) {
                        if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| break :blk @floatFromInt(@intFromBool(rb.is_bullet));
                    } else if (fi == 12) {
                        if (ed.world().get(e, ecs.components.Collider2D)) |col| break :blk @floatFromInt(@intFromBool(col.is_sensor));
                    } else if (fi == 13) {
                        if (ed.world().get(e, ecs.components.Collider2D)) |col| break :blk col.friction;
                    } else if (fi == 14) {
                        if (ed.world().get(e, ecs.components.Collider2D)) |col| break :blk col.density;
                    }
                    break :blk 0;
                };
                const formatted = std.fmt.bufPrint(inspector_inputs.fields[fi][0 .. inspector_inputs.fields[fi].len - 1], "{d:.2}", .{value}) catch "0";
                inspector_inputs.fields[fi][formatted.len] = 0;
                view.setValue(&id_buf, &inspector_inputs.fields[fi]);
            }
        } else {
            // Live edit: if the user typed a valid number, write it back through
            // the editor's typed setter (undo journal included).
            const x_value = view.getValue("pos_x") orelse "";
            const y_value = view.getValue("pos_y") orelse "";
            const nx = std.fmt.parseFloat(f32, x_value) catch pos.x;
            const ny = std.fmt.parseFloat(f32, y_value) catch pos.y;
            if (nx != pos.x or ny != pos.y) {
                var changed = t.?.*;
                changed.position = .{ .x = nx, .y = ny };
                ed.queueSet(e, ecs.components.Transform, changed);
            }

            // Numeric component fields, all routed through the typed setter so
            // the edit lands in the undo journal like any inspector edit.
            for (2..15) |fi| {
                var id_buf: [16:0]u8 = undefined;
                const text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "insp_f{d}", .{fi}) catch continue;
                id_buf[text.len] = 0;
                const current = view.getValue(&id_buf) orelse continue;
                const value = std.fmt.parseFloat(f32, current) catch continue;
                if (fi == 2) {
                    if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                        if (rb.gravity_scale != value) {
                            var next = rb.*;
                            next.gravity_scale = value;
                            ed.queueSet(e, ecs.components.RigidBody2D, next);
                        }
                    }
                } else if (fi == 3) {
                    if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                        if (rb.linear_damping != value) {
                            var next = rb.*;
                            next.linear_damping = value;
                            ed.queueSet(e, ecs.components.RigidBody2D, next);
                        }
                    }
                } else if (fi == 4) {
                    if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                        if (rb.angular_damping != value) {
                            var next = rb.*;
                            next.angular_damping = value;
                            ed.queueSet(e, ecs.components.RigidBody2D, next);
                        }
                    }
                } else if (fi == 5 or fi == 6) {
                    if (ed.world().get(e, ecs.components.Collider2D)) |col| {
                        var next = col.*;
                        if (fi == 5 and next.size.x != value) next.size.x = value else if (fi == 6 and next.size.y != value) next.size.y = value else continue;
                        ed.queueSet(e, ecs.components.Collider2D, next);
                    }
                } else if (fi == 7) {
                    if (ed.world().get(e, ecs.components.Collider2D)) |col| {
                        if (col.restitution != value) {
                            var next = col.*;
                            next.restitution = value;
                            ed.queueSet(e, ecs.components.Collider2D, next);
                        }
                    }
                } else if (fi == 8) {
                    if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                        const byte: u8 = @intFromFloat(std.math.clamp(value, 0, 2));
                        if (rb.body_type != byte) {
                            var next = rb.*;
                            next.body_type = byte;
                            ed.queueSet(e, ecs.components.RigidBody2D, next);
                        }
                    }
                } else if (fi == 9 or fi == 10 or fi == 11) {
                    if (ed.world().get(e, ecs.components.RigidBody2D)) |rb| {
                        var next = rb.*;
                        const flag = value >= 0.5;
                        if (fi == 9) {
                            if (next.fixed_rotation == flag) continue;
                            next.fixed_rotation = flag;
                        } else if (fi == 10) {
                            if (next.allow_sleep == flag) continue;
                            next.allow_sleep = flag;
                        } else {
                            if (next.is_bullet == flag) continue;
                            next.is_bullet = flag;
                        }
                        ed.queueSet(e, ecs.components.RigidBody2D, next);
                    }
                } else if (fi == 12) {
                    if (ed.world().get(e, ecs.components.Collider2D)) |col| {
                        const flag = value >= 0.5;
                        if (col.is_sensor != flag) {
                            var next = col.*;
                            next.is_sensor = flag;
                            ed.queueSet(e, ecs.components.Collider2D, next);
                        }
                    }
                } else if (fi == 13 or fi == 14) {
                    if (ed.world().get(e, ecs.components.Collider2D)) |col| {
                        var next = col.*;
                        if (fi == 13) {
                            if (next.friction == value) continue;
                            next.friction = value;
                        } else {
                            if (next.density == value) continue;
                            next.density = value;
                        }
                        ed.queueSet(e, ecs.components.Collider2D, next);
                    }
                }
            }
        }
        const has_rb = ed.world().has(e, ecs.components.RigidBody2D);
        view.setText("inspector_value_1", if (has_rb) "RigidBody2D  on" else "RigidBody2D  off");
        const has_col = ed.world().has(e, ecs.components.Collider2D);
        view.setText("inspector_value_2", if (has_col) "Collider2D  on" else "Collider2D  off");
    } else {
        inspector_inputs.last = null;
        view.setText("inspector_value_0", "Transform  —");
        view.setText("inspector_value_1", "RigidBody2D  —");
        view.setText("inspector_value_2", "Collider2D  —");
    }

    // The code pane is a real RmlUI document region; content is read once at
    // boot, never in the frame.
    view.setVisible("code_pane", ed.workspace == .script);
    view.setText("code_pane", code_text);

    // The status bar reads like a tool, not like a debug dump: what the editor
    // is showing, how much of it there is, and where. `RmlUI` used to lead the
    // line and told the user nothing about their scene.
    var status_buf: [128:0]u8 = undefined;
    const status = std.fmt.bufPrint(status_buf[0 .. status_buf.len - 1], "{s}  ·  {d} actors  ·  {d} selected  ·  {d} draws  ·  {s}", .{
        @tagName(ed.workspace), ed.world().entityCount(), ed.selectedCount(), draw_calls, path,
    }) catch "ready";
    status_buf[status.len] = 0;
    view.setText("status_bar", &status_buf);

    const vp = &ed.viewport;
    view.setClass("tool_cursor", "active", vp.tool == .cursor);
    view.setClass("tool_move", "active", vp.tool == .cursor and vp.gizmo == .move);
    view.setClass("tool_rotate", "active", vp.tool == .cursor and vp.gizmo == .rotate);
    view.setClass("tool_scale", "active", vp.tool == .cursor and vp.gizmo == .scale);
    view.setClass("tool_grid", "active", vp.show_grid);
    view.setClass("tool_snap", "active", vp.snap);

    // Gizmo overlay: project the selected entity into the target and move a
    // transparent RmlUI overlay to that window position.
    var left_buf: [32:0]u8 = undefined;
    var top_buf: [32:0]u8 = undefined;
    if (ed.selection) |e| {
        if (camera) |cam| {
            if (ed.world().get(e, ecs.components.Transform)) |t| {
                const target = cam.worldToTarget(t.position);
                const left = ed.viewport.region.x + target.x - 36;
                const top = ed.viewport.region.y + target.y - 36;
                const l = std.fmt.bufPrint(left_buf[0 .. left_buf.len - 1], "{d}px", .{left}) catch "0px";
                left_buf[l.len] = 0;
                const tt = std.fmt.bufPrint(top_buf[0 .. top_buf.len - 1], "{d}px", .{top}) catch "0px";
                top_buf[tt.len] = 0;
                view.setStyle("gizmo", "left", &left_buf);
                view.setStyle("gizmo", "top", &top_buf);
                view.setVisible("gizmo", true);
            } else view.setVisible("gizmo", false);
        } else view.setVisible("gizmo", false);
    } else view.setVisible("gizmo", false);
}

/// Re-prewarm after the first live bind (names, labels, tile text) and upload
/// any font atlas pages RmlUi generated from those glyphs. Without this, new
/// text creates a texture id with no GPU bind group and renders as blocks.
fn refreshEditorUiTextures(ctx: ?*RmlContext, renderer: render.Renderer) void {
    const c = ctx orelse return;
    ember_rmlui_prewarm(c);
    const count = ember_rmlui_texture_count();
    var id: u32 = 1;
    while (id <= count) : (id += 1) {
        var w: i32 = 0;
        var h: i32 = 0;
        const pixels = ember_rmlui_texture_pixels(id, &w, &h) orelse continue;
        if (w <= 0 or h <= 0) continue;
        const bytes: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
        renderer.createUiTexture(id, @intCast(w), @intCast(h), pixels[0..bytes]);
    }
}

/// Editor chrome update + render, before the swapchain overlay pass.
fn pumpEditorUi(ctx: ?*RmlContext, dt: f32) void {
    if (ctx) |c| {
        ember_rmlui_update(c, dt);
        ember_rmlui_render(c);
    }
}

/// The fixed timestep. Same value the runtime steps on, so a scene edited here
/// behaves identically when it is run.
const fixed_dt: f32 = 1.0 / 60.0;

/// Atlas slot the collision overlay renders from.
///
/// Deliberately 255: the sprite emitter looks a slot up in the atlas array and
/// falls back to a 1x1 white bind group when the index is out of range, so this
/// "slot" names no page and samples pure white. The debug quad's colour is
/// therefore exactly its tint, with no atlas content to leak through — and a
/// project that later creates 256 atlas pages cannot steal the overlay's slot,
/// because doing so would mean re-pointing this one constant on purpose.
const debug_slot: u8 = 255;

/// Render layer the overlay draws on. Last, so it is never hidden by a sprite.
const debug_layer: u8 = 255;

/// Instance budget for the 2D batcher. Sized once at boot so the frame loop
/// drops instances rather than growing a buffer. The headroom over a gameplay
/// scene's needs is the collision overlay's share.
const sprite_budget: usize = 16384;

/// Instances the physics debug renderer may hold. Also reserved once, at boot:
/// its buffer grows with the body count, which is not something a frame may do.
const debug_quad_budget: usize = 4096;

/// Assets the editor pre-registers slots and a byte budget for.
const asset_slots: usize = 1024;
const asset_budget_bytes: usize = 64 * 1024 * 1024;

var frame_count: u64 = 0;

/// The last frame's ImGui geometry: [draw lists, vertices, indices]. Written
/// inside the overlay callback (the only moment ImGui's draw data is valid) and
/// read by the `--frames` summary.
var ui_stats: [3]i32 = .{ 0, 0, 0 };

// ─── Arguments ───────────────────────────────────────────────────────────────

const Args = struct {
    project_path: []const u8 = ".",
    /// A scene document to open at boot. Empty means "keep the built-in demo
    /// scene", which is what an editor with no arguments opens onto.
    scene_path: []const u8 = "",
    headless: bool = false,
    /// M14R migration switch: skip ALL ImGui drawing; editor chrome comes only
    /// from the RmlUI EditorContext.
    rmlui_only: bool = true,
    /// Optional PPM frame capture for visual verification.
    capture: []const u8 = "",
    /// Debug: select an entity slot for visual interaction proof.
    select: ?usize = null,
    /// Debug: open the File menu at boot, for screenshot/documentation runs.
    demo_menu: bool = false,
    /// Debug: drive the RmlUI controls through their real event listeners and
    /// print the resulting editor state. Proves the chrome is connected.
    ui_probe: bool = false,
    /// Debug state switches for captured documentation frames.
    demo_game: bool = false,
    demo_script: bool = false,
    demo_debug: bool = false,
    ui_drag: bool = false,
    ui_probe_script: bool = false,
    demo_float: bool = false,
    ui_probe_all: bool = false,
    demo_left_tab: bool = false,
    demo_search: bool = false,
    demo_rotate: bool = false,
    demo_scale: bool = false,
    demo_console: bool = false,
    demo_outliner_physics: bool = false,
    demo_console_warn: bool = false,
    demo_code_error: bool = false,
    demo_click_audit: bool = false,
    demo_platform_pointer: bool = false,
    demo_collapse: bool = false,
    demo_goto: bool = false,
    /// Debug: open a real second GLFW window + RmlUI context with the
    /// Hierarchy panel detached into it.
    detach_window: bool = false,
    capture_detached: []const u8 = "",
    vsync: bool = true,
    gpu_smoke: bool = false,
    /// Collision overlay. ON by default: an editor that hides colliders by
    /// default is an editor whose first bug report is "physics is broken".
    physics_debug: bool = true,
    /// Stop after N frames. 0 = run forever. Exists so the editor can be
    /// smoke-tested in CI without a human closing the window.
    frames: u64 = 0,
    /// Skip the built-in scene. Useful for measuring an empty editor's own
    /// cost, which is the number the frame budget is written against.
    empty_scene: bool = false,
    /// SMAA in the viewport. OFF by default in the editor: the scene being
    /// edited is flat 2D art, and SMAA is three full-screen passes — the most
    /// expensive thing in the frame on a weak GPU, spent on edges the editor
    /// does not draw. The GAME keeps it.
    smaa: bool = false,
};

// The engine's log sends every line here, so the editor's Console panel shows
// what the engine actually said instead of a separate hand-written stream.
// stderr still gets the line (see core/log.zig): a console must not be the only
// copy of an error.
var log_console: ?*editor_state.Console = null;

/// The game-resolution guide is a FACT about the loaded project, never a
/// hardcoded 1280x720. A guide that prints the wrong number is worse than no
/// guide: the designer trusts it and ships at the wrong aspect ratio.
fn applyDisplayConfig(ed: *editor_state.Editor, cfg: ?*project.config.Config) void {
    const d = if (cfg) |c| c.display else project.config.Display{};
    ed.viewport.game_resolution = .{
        .x = @floatFromInt(@max(d.width, 1)),
        .y = @floatFromInt(@max(d.height, 1)),
    };
}

/// The editor previews the SAME physics the runtime will run. Without this a
/// project that changes gravity or names layers behaves differently in the
/// viewport than in the game — the editor would be editing a different world.
/// Called at boot, on config reload, and when a config first appears.
fn applyPhysicsConfig(sys: *physics.System, cfg: ?*project.config.Config) void {
    const p = if (cfg) |c| c.physics else project.config.Physics{};
    const world = sys.getWorld();
    world.setGravity(.{ .y = @floatCast(std.math.clamp(p.gravity, -1000.0, 1000.0)) });
    world.setSolverIterations(@intCast(std.math.clamp(p.solver_iterations, 1, 16)));

    var registry = ecs.Layers.empty();
    if (cfg) |c| {
        registry = ecs.Layers.fromNames(c.layers.names);
        registry.default_name = c.layers.default_mask;
    }
    sys.setLayers(registry);
}

/// A script edit was committed through the DOM textarea. File I/O belongs
/// BEFORE the frame guard; the watcher then reloads the behavior on its own
/// schedule, exactly as if an external editor had saved the file.
fn flushScriptEdit(
    ui: *ui_driver.UiDriver,
    source: *[16384:0]u8,
    markup: *[16384:0]u8,
    cache: *[asset_scan.max_entries][16384:0]u8,
    sources: *[asset_scan.max_entries][16384:0]u8,
) void {
    if (!ui.pending_script_write) return;
    ui.pending_script_write = false;
    var path_buf: [asset_scan.max_name:0]u8 = undefined;
    const path = ui.scriptPath(&path_buf) orelse return;
    const text = std.mem.sliceTo(ui.script_edit[0..], 0);
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = std.mem.span(path), .data = text }) catch |err| {
        log.warn("script save failed: {s}", .{@errorName(err)});
        return;
    };
    const n = @min(text.len, source.len - 1);
    @memcpy(source[0..n], text[0..n]);
    source[n] = 0;
    code_pane.buildCodeMarkup(text, markup);
    cache[ui.selected_tile] = markup.*;
    sources[ui.selected_tile] = source.*;
    log.info("script saved from editor: {s} ({d} bytes)", .{ std.mem.span(path), n });
}

/// Read every Lua asset once into the per-tile code caches, so clicking a
/// file never does I/O in a frame. `source_alloc` owns the temporary file
/// Loads + compiles the Blueprint workspace graph (F9). Runs at boot and
/// from the preFrame drain (the Recompile button queues it there): file
/// reads and the compiler allocate, so neither may happen in-frame.
/// Fills the driver's fixed pools; the driver only draws them.
/// Loads + compiles the Shader workspace graph (F9): same boot/drain
/// discipline as `loadWeave`. The readout shows the generated
/// `ember_fragment` source; assembly (prelude + accessors + wrapper) is
/// validated here too so a graph that cannot assemble says so at load.
fn loadShaderGraph(ui: *ui_driver.UiDriver, allocator: std.mem.Allocator) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    ui.sh_node_count = 0;
    ui.sh_link_count = 0;
    ui.sh_code_buf = @splat(0);
    const wanted = std.mem.sliceTo(&ui.sh_path_buf, 0);
    const path: []const u8 = if (wanted.len > 0) wanted else "samples/shader-blueprint-demo/shaders/graph.ember";
    var buf: [256]u8 = undefined;
    const loaded = blk: {
        if (readFileAllocLocal(io, allocator, path)) |bytes| {
            break :blk LoadedBytes{ .bytes = bytes, .path = path };
        }
        const root = asset_scan.projectRoot();
        if (root.len > 0) {
            const joined = std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, path }) catch break :blk LoadedBytes{ .bytes = null, .path = path };
            if (readFileAllocLocal(io, allocator, joined)) |bytes| {
                break :blk LoadedBytes{ .bytes = bytes, .path = joined };
            }
        }
        break :blk LoadedBytes{ .bytes = null, .path = path };
    };
    const status = &ui.sh_status_buf;
    copySentinelMain(&ui.sh_path_buf, loaded.path);
    const bytes = loaded.bytes orelse {
        copySentinelMain(status, "no shader graph found");
        return;
    };
    defer allocator.free(bytes);
    var diag: assets.resource.Diag = .{};
    var res = assets.resource.parse(allocator, bytes, &diag) catch {
        var sbuf: [256:0]u8 = @splat(0);
        const text = std.fmt.bufPrint(&sbuf, "parse error line {d}: {s}", .{ diag.line, diag.message() }) catch "parse error";
        sbuf[text.len] = 0;
        copySentinelMain(status, &sbuf);
        return;
    };
    defer res.deinit(allocator);
    if (!std.mem.eql(u8, res.type_name, "Shader")) {
        copySentinelMain(status, "not a Shader resource");
        return;
    }
    var nodes_in: [32]weave_layout.NodeIn = @splat(.{ .id = 0, .kind = "" });
    var node_count: usize = 0;
    if (res.field("nodes")) |nodes_v| {
        if (nodes_v.* == .array) {
            for (nodes_v.array) |*item| {
                if (node_count >= nodes_in.len) break;
                const table = item.asTable() orelse continue;
                var node = weave_layout.NodeIn{ .id = 0, .kind = "" };
                var node_label: []const u8 = "";
                for (table.fields) |*tf| {
                    if (std.mem.eql(u8, tf.name, "id") and tf.value == .integer) {
                        node.id = @intCast(tf.value.integer);
                    } else if (std.mem.eql(u8, tf.name, "kind") and tf.value == .string) {
                        node.kind = tf.value.string;
                    } else if (std.mem.eql(u8, tf.name, "label") and tf.value == .string) {
                        node_label = tf.value.string;
                    } else if (std.mem.eql(u8, tf.name, "x") and (tf.value == .float or tf.value == .integer)) {
                        node.x = if (tf.value == .float) @floatCast(tf.value.float) else @floatFromInt(tf.value.integer);
                        node.has_xy = true;
                    } else if (std.mem.eql(u8, tf.name, "y") and (tf.value == .float or tf.value == .integer)) {
                        node.y = if (tf.value == .float) @floatCast(tf.value.float) else @floatFromInt(tf.value.integer);
                    }
                }
                if (node.id == 0) continue;
                nodes_in[node_count] = node;
                ui.sh_node_ids[node_count] = node.id;
                copySentinelMain(&ui.sh_node_kind[node_count], node.kind);
                if (node_label.len > 0) copySentinelMain(&ui.sh_node_label[node_count], node_label);
                node_count += 1;
            }
        }
    }
    var links_in: [32]weave_layout.LinkIn = @splat(.{ .from_node = 0, .to_node = 0 });
    var link_count: usize = 0;
    if (res.field("links")) |links_v| {
        if (links_v.* == .array) {
            for (links_v.array) |*item| {
                if (link_count >= links_in.len) break;
                const table = item.asTable() orelse continue;
                var from_node: u32 = 0;
                var to_node: u32 = 0;
                for (table.fields) |*tf| {
                    if (std.mem.eql(u8, tf.name, "from_node") and tf.value == .integer) from_node = @intCast(tf.value.integer);
                    if (std.mem.eql(u8, tf.name, "to_node") and tf.value == .integer) to_node = @intCast(tf.value.integer);
                }
                if (from_node == 0 or to_node == 0) continue;
                links_in[link_count] = .{ .from_node = from_node, .to_node = to_node };
                ui.sh_link_from[link_count] = from_node;
                ui.sh_link_to[link_count] = to_node;
                link_count += 1;
            }
        }
    }
    ui.sh_link_count = link_count;
    ui.sh_node_count = weave_layout.layout(nodes_in[0..node_count], links_in[0..link_count], &ui.sh_placed);

    var gdiag: engine.render.shader_graph.Diag = .{};
    const fragment = engine.render.shader_graph.compileGraph(allocator, &res, &gdiag) catch {
        var sbuf: [256:0]u8 = @splat(0);
        const text = std.fmt.bufPrint(&sbuf, "Graph error at node {d}: {s}", .{ gdiag.node_id, gdiag.message() }) catch "Graph error";
        sbuf[text.len] = 0;
        copySentinelMain(status, &sbuf);
        return;
    };
    defer allocator.free(fragment);
    const cn = @min(fragment.len, ui.sh_code_buf.len - 1);
    @memcpy(ui.sh_code_buf[0..cn], fragment[0..cn]);
    ui.sh_code_buf[cn] = 0;

    var schema = engine.render.shader_registry.parseSchema(allocator, &res) catch |err| {
        copySentinelMain(status, @errorName(err));
        return;
    };
    defer schema.deinit(allocator);
    const assembled = engine.render.shader_registry.assemble(allocator, fragment, &schema) catch |err| {
        copySentinelMain(status, @errorName(err));
        return;
    };
    defer allocator.free(assembled);
    var sbuf: [256:0]u8 = @splat(0);
    const text = std.fmt.bufPrint(&sbuf, "Graph OK - {d} nodes, {d} links - assembled {d} bytes", .{ ui.sh_node_count, ui.sh_link_count, assembled.len }) catch "Graph OK";
    sbuf[text.len] = 0;
    copySentinelMain(status, &sbuf);
}

/// Writes one dragged node's position back into its `.ember` (F9).
/// Runs in preFrame beside the reload drains: parse, mutate, encode, write.
fn findNodeKind(res: *const assets.resource.Resource, node_id: u32) ?[]const u8 {
    const nodes = res.field("nodes") orelse return null;
    if (nodes.* != .array) return null;
    for (nodes.array) |*item| {
        const table = item.asTable() orelse continue;
        var is_id = false;
        var kind: ?[]const u8 = null;
        for (table.fields) |*tf| {
            if (std.mem.eql(u8, tf.name, "id") and tf.value == .integer and tf.value.integer == node_id) is_id = true;
            if (std.mem.eql(u8, tf.name, "kind") and tf.value == .string) kind = tf.value.string;
        }
        if (is_id) return kind;
    }
    return null;
}

/// Applies one queued graph edit (F9) to its `.ember` and reloads the
/// workspace pools from the written file, so the canvas always shows the
/// file's truth after a structural change.
fn applyGraphOp(ui: *ui_driver.UiDriver, is_blueprint: bool, allocator: std.mem.Allocator) void {
    const op = if (is_blueprint) ui.bp_op else ui.sh_op;
    const path_buf = if (is_blueprint) &ui.bp_path_buf else &ui.sh_path_buf;
    const path = std.mem.sliceTo(path_buf, 0);
    if (path.len == 0) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = readFileAllocLocal(io, allocator, path) orelse {
        log.warn("graph op: {s} unreadable", .{path});
        return;
    };
    defer allocator.free(bytes);
    var diag: assets.resource.Diag = .{};
    var res = assets.resource.parse(allocator, bytes, &diag) catch {
        log.warn("graph op {s}: line {d}: {s}", .{ path, diag.line, diag.message() });
        return;
    };
    defer res.deinit(allocator);
    switch (op.kind) {
        .add => {
            const kind = std.mem.sliceTo(&op.node_kind, 0);
            _ = assets.resource.addNode(allocator, &res, kind, op.x, op.y) catch {
                log.warn("graph op: addNode failed ({s})", .{path});
                return;
            };
            log.info("graph node {s} added to {s}", .{ kind, path });
        },
        .delete_node => {
            const ok = assets.resource.deleteNode(allocator, &res, op.node_id) catch false;
            if (!ok) log.warn("graph op: node {d} not found in {s}", .{ op.node_id, path });
        },
        .set_label => {
            const label = std.mem.sliceTo(&op.label, 0);
            const ok = assets.resource.setNodeLabel(allocator, &res, op.node_id, label) catch false;
            if (!ok) log.warn("graph op: node {d} not found in {s}", .{ op.node_id, path });
        },
        .rewire => {
            if (is_blueprint) {
                assets.resource.addLink(allocator, &res, op.node_id, if (op.from_else) "else" else "then", op.to_id, "exec") catch {
                    log.warn("graph op: rewire failed ({s})", .{path});
                    return;
                };
            } else {
                const target_kind = findNodeKind(&res, op.to_id) orelse {
                    log.warn("graph op: target node {d} has no kind", .{op.to_id});
                    return;
                };
                const port = assets.resource.firstFreeInputPort(&res, target_kind, op.to_id) orelse {
                    log.warn("graph op: node {d} ({s}) has no free input", .{ op.to_id, target_kind });
                    return;
                };
                assets.resource.addLink(allocator, &res, op.node_id, null, op.to_id, port) catch {
                    log.warn("graph op: rewire failed ({s})", .{path});
                    return;
                };
            }
            log.info("graph rewired in {s}: {d} -> {d}", .{ path, op.node_id, op.to_id });
        },
    }
    const encoded = assets.resource.encode(allocator, &res) catch return;
    defer allocator.free(encoded);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = encoded }) catch |err| {
        log.warn("graph op {s}: {s}", .{ path, @errorName(err) });
        return;
    };
    if (is_blueprint) {
        loadWeave(ui, allocator);
    } else {
        loadShaderGraph(ui, allocator);
    }
}

fn persistGraphNode(ui: *ui_driver.UiDriver, is_blueprint: bool, allocator: std.mem.Allocator) void {
    const drag = if (is_blueprint) &ui.bp_drag else &ui.sh_drag;
    const path_buf = if (is_blueprint) &ui.bp_path_buf else &ui.sh_path_buf;
    const path = std.mem.sliceTo(path_buf, 0);
    if (path.len == 0) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = readFileAllocLocal(io, allocator, path) orelse {
        log.warn("graph persist: {s} unreadable", .{path});
        return;
    };
    defer allocator.free(bytes);
    var diag: assets.resource.Diag = .{};
    var res = assets.resource.parse(allocator, bytes, &diag) catch {
        log.warn("graph persist {s}: line {d}: {s}", .{ path, diag.line, diag.message() });
        return;
    };
    defer res.deinit(allocator);
    const ok = assets.resource.setNodePosition(allocator, &res, drag.persist_id, drag.persist_x, drag.persist_y) catch false;
    if (!ok) {
        log.warn("graph persist: node {d} not found in {s}", .{ drag.persist_id, path });
        return;
    }
    const encoded = assets.resource.encode(allocator, &res) catch return;
    defer allocator.free(encoded);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = encoded }) catch |err| {
        log.warn("graph persist {s}: {s}", .{ path, @errorName(err) });
        return;
    };
    log.info("graph node {d} moved in {s} ({d:.0}, {d:.0})", .{ drag.persist_id, path, drag.persist_x, drag.persist_y });
}

fn loadWeave(ui: *ui_driver.UiDriver, allocator: std.mem.Allocator) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    ui.bp_node_count = 0;
    ui.bp_link_count = 0;
    ui.bp_code_buf = @splat(0);
    const wanted = std.mem.sliceTo(&ui.bp_path_buf, 0);
    const path: []const u8 = if (wanted.len > 0) wanted else "samples/shader-blueprint-demo/blueprints/patrol.ember";
    var buf: [256]u8 = undefined;
    const full_path = blk: {
        if (readFileAllocLocal(io, allocator, path)) |bytes| {
            break :blk LoadedBytes{ .bytes = bytes, .path = path };
        }
        const root = asset_scan.projectRoot();
        if (root.len > 0) {
            const joined = std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, path }) catch break :blk LoadedBytes{ .bytes = null, .path = path };
            if (readFileAllocLocal(io, allocator, joined)) |bytes| {
                break :blk LoadedBytes{ .bytes = bytes, .path = joined };
            }
        }
        break :blk LoadedBytes{ .bytes = null, .path = path };
    };
    const status = &ui.bp_status_buf;
    const title = &ui.bp_path_buf;
    copySentinelMain(title, full_path.path);
    const bytes = full_path.bytes orelse {
        copySentinelMain(status, "no blueprint file found (open the Blueprint tab in a project with blueprints/)");
        return;
    };
    defer allocator.free(bytes);
    var diag: assets.resource.Diag = .{};
    var res = assets.resource.parse(allocator, bytes, &diag) catch {
        var sbuf: [256:0]u8 = @splat(0);
        const text = std.fmt.bufPrint(&sbuf, "parse error line {d}: {s}", .{ diag.line, diag.message() }) catch "parse error";
        sbuf[text.len] = 0;
        copySentinelMain(status, &sbuf);
        return;
    };
    defer res.deinit(allocator);
    if (!std.mem.eql(u8, res.type_name, "Blueprint") and !std.mem.eql(u8, res.type_name, "Weave")) {
        copySentinelMain(status, "not a Blueprint resource");
        return;
    }
    var nodes_in: [32]weave_layout.NodeIn = @splat(.{ .id = 0, .kind = "" });
    var node_count: usize = 0;
    if (res.field("nodes")) |nodes_v| {
        if (nodes_v.* == .array) {
            for (nodes_v.array) |*item| {
                if (node_count >= nodes_in.len) break;
                const table = item.asTable() orelse continue;
                var node = weave_layout.NodeIn{ .id = 0, .kind = "" };
                var node_label: []const u8 = "";
                for (table.fields) |*tf| {
                    if (std.mem.eql(u8, tf.name, "id") and tf.value == .integer) {
                        node.id = @intCast(tf.value.integer);
                    } else if (std.mem.eql(u8, tf.name, "label") and tf.value == .string) {
                        node_label = tf.value.string;
                    } else if (std.mem.eql(u8, tf.name, "kind") and tf.value == .string) {
                        node.kind = tf.value.string;
                    } else if (std.mem.eql(u8, tf.name, "x") and (tf.value == .float or tf.value == .integer)) {
                        node.x = if (tf.value == .float) @floatCast(tf.value.float) else @floatFromInt(tf.value.integer);
                        node.has_xy = true;
                    } else if (std.mem.eql(u8, tf.name, "y") and (tf.value == .float or tf.value == .integer)) {
                        node.y = if (tf.value == .float) @floatCast(tf.value.float) else @floatFromInt(tf.value.integer);
                    }
                }
                if (node.id == 0) continue;
                nodes_in[node_count] = node;
                ui.bp_node_ids[node_count] = node.id;
                copySentinelMain(&ui.bp_node_kind[node_count], node.kind);
                if (node_label.len > 0) copySentinelMain(&ui.bp_node_label[node_count], node_label);
                node_count += 1;
            }
        }
    }
    var links_in: [32]weave_layout.LinkIn = @splat(.{ .from_node = 0, .to_node = 0 });
    var link_count: usize = 0;
    if (res.field("links")) |links_v| {
        if (links_v.* == .array) {
            for (links_v.array) |*item| {
                if (link_count >= links_in.len) break;
                const table = item.asTable() orelse continue;
                var from_node: u32 = 0;
                var to_node: u32 = 0;
                for (table.fields) |*tf| {
                    if (std.mem.eql(u8, tf.name, "from_node") and tf.value == .integer) from_node = @intCast(tf.value.integer);
                    if (std.mem.eql(u8, tf.name, "to_node") and tf.value == .integer) to_node = @intCast(tf.value.integer);
                }
                if (from_node == 0 or to_node == 0) continue;
                links_in[link_count] = .{ .from_node = from_node, .to_node = to_node };
                ui.bp_link_from[link_count] = from_node;
                ui.bp_link_to[link_count] = to_node;
                link_count += 1;
            }
        }
    }
    ui.bp_link_count = link_count;
    ui.bp_node_count = weave_layout.layout(nodes_in[0..node_count], links_in[0..link_count], &ui.bp_placed);

    var cdiag: script.weave.Diag = .{};
    if (script.weave.compile(allocator, &res, &cdiag)) |generated| {
        defer allocator.free(generated);
        const n = @min(generated.len, ui.bp_code_buf.len - 1);
        @memcpy(ui.bp_code_buf[0..n], generated[0..n]);
        ui.bp_code_buf[n] = 0;
        var sbuf: [256:0]u8 = @splat(0);
        const text = std.fmt.bufPrint(&sbuf, "Compiled OK - {d} nodes, {d} links", .{ ui.bp_node_count, ui.bp_link_count }) catch "Compiled OK";
        sbuf[text.len] = 0;
        copySentinelMain(status, &sbuf);
    } else |_| {
        var sbuf: [256:0]u8 = @splat(0);
        const text = std.fmt.bufPrint(&sbuf, "Compile error at node {d}: {s}", .{ cdiag.node_id, cdiag.message() }) catch "Compile error";
        sbuf[text.len] = 0;
        copySentinelMain(status, &sbuf);
    }
}

const LoadedBytes = struct { bytes: ?[]u8, path: []const u8 };

fn readFileAllocLocal(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 << 20)) catch null;
}

fn copySentinelMain(dst: []u8, src: []const u8) void {
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
}

/// reads (they are freed immediately); the caches are the editor's.
fn seedCodeCaches(
    io: std.Io,
    file_names: *const asset_scan.Names,
    source_alloc: std.mem.Allocator,
    code_cache: *[asset_scan.max_entries][16384:0]u8,
    code_sources: *[asset_scan.max_entries][16384:0]u8,
) void {
    for (file_names, 0..) |entry, slot| {
        code_cache[slot] = @splat(0);
        code_sources[slot] = @splat(0);
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry)));
        if (!std.mem.endsWith(u8, name, ".lua") and !std.mem.endsWith(u8, name, ".ember")) continue;
        const source = std.Io.Dir.cwd().readFileAlloc(io, name, source_alloc, .limited(8192)) catch continue;
        defer source_alloc.free(source);
        const n = @min(source.len, code_sources[slot].len - 1);
        @memcpy(code_sources[slot][0..n], source[0..n]);
        code_sources[slot][n] = 0;
        code_pane.buildCodeMarkup(source, &code_cache[slot]);
    }
}

fn hasFreeTile(file_names: *asset_scan.Names) bool {
    for (file_names) |entry| {
        if (std.mem.sliceTo(&entry, 0).len == 0) return true;
    }
    return false;
}

/// Put an asset path into the first free tile and cache its Lua source, so
/// opening it later never touches the disk. Null means the browser is full.
fn installAsset(
    io: std.Io,
    file_names: *asset_scan.Names,
    file_metas: *asset_scan.Metas,
    code_cache: *[asset_scan.max_entries][16384:0]u8,
    code_sources: *[asset_scan.max_entries][16384:0]u8,
    dest: []const u8,
) ?usize {
    var free_slot: ?usize = null;
    for (file_names, 0..) |entry, slot| {
        if (std.mem.sliceTo(&entry, 0).len == 0) {
            free_slot = slot;
            break;
        }
    }
    const slot = free_slot orelse return null;
    const n = @min(dest.len, file_names[slot].len - 1);
    @memcpy(file_names[slot][0..n], dest[0..n]);
    file_names[slot][n] = 0;
    file_metas[slot] = if (std.Io.Dir.cwd().statFile(io, dest, .{})) |st|
        .{ .size = st.size, .mtime_ns = st.mtime.nanoseconds }
    else |_|
        .{};
    code_cache[slot] = @splat(0);
    code_sources[slot] = @splat(0);
    if (std.mem.endsWith(u8, dest, ".lua") or std.mem.endsWith(u8, dest, ".ember")) {
        if (std.Io.Dir.cwd().readFileAlloc(io, dest, std.heap.page_allocator, .limited(8192)) catch null) |source| {
            defer std.heap.page_allocator.free(source);
            const cn = @min(source.len, code_sources[slot].len - 1);
            @memcpy(code_sources[slot][0..cn], source[0..cn]);
            code_sources[slot][cn] = 0;
            code_pane.buildCodeMarkup(source, &code_cache[slot]);
        }
    }
    return slot;
}

/// Content-browser file actions: rename, duplicate, delete, import and new
/// folder. The click only fills fixed buffers; the syscall and the code-cache
/// refresh happen here, like `flushScriptEdit`, on the safe side of the
/// allocation guard.
/// What a desktop file picker produced.
const Picked = union(enum) {
    picked: []const u8,
    cancelled,
    unavailable,
};

/// Ask the desktop for a file to import. `zenity` and `kdialog` are the two
/// portable dialogs on Linux; when neither is installed the caller falls back
/// to the typed path, so importing never becomes impossible. `buf` receives
/// the chosen path and the result borrows it.
fn pickFile(io: std.Io, allocator: std.mem.Allocator, buf: []u8) Picked {
    const dialogs = [_][]const []const u8{
        &.{ "zenity", "--file-selection", "--title=Import asset" },
        &.{ "kdialog", "--getopenfilename", "." },
    };
    for (dialogs) |argv| {
        const result = std.process.run(allocator, io, .{
            .argv = argv,
            .stdout_limit = .limited(buf.len),
        }) catch continue; // not installed (or not usable): try the next one
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (!result.term.success()) return .cancelled;
        const text = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (text.len == 0 or text.len >= buf.len) return .cancelled;
        @memcpy(buf[0..text.len], text);
        buf[text.len] = 0;
        return .{ .picked = buf[0..text.len] };
    }
    return .unavailable;
}

/// Put `text` on the clipboard with the first tool the desktop has. The text
/// is passed as `$1`, never spliced into the script, so a path cannot inject.
fn copyToClipboard(io: std.Io, allocator: std.mem.Allocator, text: []const u8) bool {
    const scripts = [_][]const u8{
        "printf '%s' \"$1\" | wl-copy",
        "printf '%s' \"$1\" | xclip -selection clipboard",
        "printf '%s' \"$1\" | xsel --clipboard --input",
    };
    for (scripts) |cmd| {
        const result = std.process.run(allocator, io, .{
            .argv = &.{ "sh", "-c", cmd, "sh", text },
            .stdout_limit = .limited(1024),
            .stderr_limit = .limited(1024),
        }) catch continue;
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (result.term.success()) return true;
    }
    return false;
}

fn flushFileOps(
    ui: *ui_driver.UiDriver,
    allocator: std.mem.Allocator,
    file_names: *asset_scan.Names,
    file_count: *usize,
    file_metas: *asset_scan.Metas,
    folders: *asset_scan.Folders,
    folder_count: *usize,
    code_cache: *[asset_scan.max_entries][16384:0]u8,
    code_sources: *[asset_scan.max_entries][16384:0]u8,
) void {
    const op = ui.pending_file_op orelse return;
    ui.pending_file_op = null;
    // Any drained op may have changed which files exist: the grid re-derives
    // its display order on the next sync.
    ui.markBrowserDirty();
    const io = std.Io.Threaded.global_single_threaded.io();
    var notice: [96:0]u8 = undefined;
    switch (op) {
        .rename => |r| {
            const from = std.mem.sliceTo(&r.from, 0);
            const to = std.mem.sliceTo(&r.to, 0);
            asset_actions.rename(io, from, to) catch |err| {
                const text = if (err == asset_actions.Error.DestinationExists)
                    "rename: a file with that name already exists"
                else
                    std.fmt.bufPrint(notice[0 .. notice.len - 1], "rename failed: {s}", .{@errorName(err)}) catch "rename failed";
                ui.reportFile(text);
                log.warn("asset rename {s} -> {s}: {s}", .{ from, to, @errorName(err) });
                return;
            };
            for (file_names, 0..) |*entry, slot| {
                if (!std.mem.eql(u8, std.mem.sliceTo(entry, 0), from)) continue;
                // Same slot, new name: tabs, the code pane and the save path
                // all keep pointing at the same file.
                const n = @min(to.len, entry.len - 1);
                @memcpy(entry[0..n], to[0..n]);
                entry[n] = 0;
                file_metas[slot] = if (std.Io.Dir.cwd().statFile(io, to, .{})) |st|
                    .{ .size = st.size, .mtime_ns = st.mtime.nanoseconds }
                else |_|
                    .{};
                break;
            }
            const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "renamed to {s}", .{to}) catch "renamed";
            notice[text.len] = 0;
            ui.reportFile(text);
            log.info("asset renamed: {s} -> {s}", .{ from, to });
        },
        .delete => |d| {
            // One file or a Ctrl+Click selection: delete each, drop its tile
            // and let the tab strip react, then report the count.
            var removed: usize = 0;
            for (d.paths[0..d.count]) |*path_buf| {
                const path = std.mem.sliceTo(path_buf, 0);
                if (path.len == 0) continue;
                asset_actions.remove(io, path) catch |err| {
                    const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "delete failed: {s}", .{@errorName(err)}) catch "delete failed";
                    notice[text.len] = 0;
                    ui.reportFile(text);
                    log.warn("asset delete {s}: {s}", .{ path, @errorName(err) });
                    continue;
                };
                removed += 1;
                for (file_names, 0..) |*entry, slot| {
                    if (!std.mem.eql(u8, std.mem.sliceTo(entry, 0), path)) continue;
                    entry.* = @splat(0);
                    file_metas[slot] = .{};
                    code_cache[slot] = @splat(0);
                    code_sources[slot] = @splat(0);
                    ui.fileDeleted(slot);
                    break;
                }
                log.info("asset deleted: {s}", .{path});
            }
            ui.clearMulti();
            if (removed > 1) {
                const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "deleted {d} files", .{removed}) catch "deleted";
                notice[text.len] = 0;
                ui.reportFile(text);
            }
        },
        .duplicate => |d| {
            const from = std.mem.sliceTo(&d, 0);
            if (!hasFreeTile(file_names)) {
                ui.reportFile("duplicate: the browser is full");
                return;
            }
            var name_buf: [asset_scan.max_name]u8 = undefined;
            const dest = asset_actions.copyName(io, from, &name_buf) orelse {
                ui.reportFile("duplicate: no free name beside the file");
                return;
            };
            asset_actions.import(io, from, dest) catch |err| {
                const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "duplicate failed: {s}", .{@errorName(err)}) catch "duplicate failed";
                notice[text.len] = 0;
                ui.reportFile(text);
                log.warn("asset duplicate {s} -> {s}: {s}", .{ from, dest, @errorName(err) });
                return;
            };
            _ = installAsset(io, file_names, file_metas, code_cache, code_sources, dest);
            const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "duplicated as {s}", .{std.fs.path.basename(dest)}) catch "duplicated";
            notice[text.len] = 0;
            ui.reportFile(text);
            log.info("asset duplicated: {s} -> {s}", .{ from, dest });
        },
        .import => |im| {
            const src = std.mem.sliceTo(&im.source, 0);
            const dest = std.mem.sliceTo(&im.dest, 0);
            // Check the tile budget BEFORE copying, so a full browser cannot
            // leave an orphan file on disk.
            if (!hasFreeTile(file_names)) {
                ui.reportFile("import: the browser is full");
                return;
            }
            asset_actions.import(io, src, dest) catch |err| {
                const text = if (err == asset_actions.Error.DestinationExists)
                    "import: that file already exists"
                else
                    std.fmt.bufPrint(notice[0 .. notice.len - 1], "import failed: {s}", .{@errorName(err)}) catch "import failed";
                ui.reportFile(text);
                log.warn("asset import {s} -> {s}: {s}", .{ src, dest, @errorName(err) });
                return;
            };
            _ = installAsset(io, file_names, file_metas, code_cache, code_sources, dest);
            const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "imported {s}", .{std.fs.path.basename(dest)}) catch "imported";
            notice[text.len] = 0;
            ui.reportFile(text);
            log.info("asset imported: {s} -> {s}", .{ src, dest });
        },
        .rename_folder => |r| {
            const from = std.mem.sliceTo(&r.from, 0);
            const to = std.mem.sliceTo(&r.to, 0);
            asset_actions.renameFolder(io, from, to) catch |err| {
                const text = if (err == asset_actions.Error.DestinationExists)
                    "folder: a folder with that name already exists"
                else
                    std.fmt.bufPrint(notice[0 .. notice.len - 1], "folder rename failed: {s}", .{@errorName(err)}) catch "folder rename failed";
                ui.reportFile(text);
                log.warn("folder rename {s} -> {s}: {s}", .{ from, to, @errorName(err) });
                return;
            };
            // The rows and the tiles hold paths, so every one under the old
            // name follows the directory; the UI rewrites the folder it is
            // showing and the save path before the next frame draws.
            var remapped: [asset_scan.max_name]u8 = undefined;
            for (folders[0..folder_count.*]) |*folder| {
                const path = std.mem.sliceTo(folder, 0);
                const next = asset_actions.remapPrefix(path, from, to, &remapped) orelse continue;
                const n = @min(next.len, folder.len - 1);
                @memcpy(folder[0..n], next[0..n]);
                folder[n] = 0;
            }
            asset_scan.sortFolders(folders, folder_count);
            for (file_names) |*entry| {
                const path = std.mem.sliceTo(entry, 0);
                const next = asset_actions.remapPrefix(path, from, to, &remapped) orelse continue;
                const n = @min(next.len, entry.len - 1);
                @memcpy(entry[0..n], next[0..n]);
                entry[n] = 0;
            }
            ui.folderRenamed(from, to);
            asset_actions.rememberFolders(io, asset_scan.projectRoot(), folders[0..folder_count.*]) catch |err| {
                log.warn("folder {s} renamed but not remembered: {s}", .{ from, @errorName(err) });
            };
            const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "folder renamed to {s}", .{std.fs.path.basename(to)}) catch "folder renamed";
            notice[text.len] = 0;
            ui.reportFile(text);
            log.info("folder renamed: {s} -> {s}", .{ from, to });
        },
        .refresh => {
            // The disk may have changed outside the editor; the scan is the
            // same one boot runs, so the browser, the tree and the details
            // footer all see the new state in one go.
            file_count.* = 0;
            folder_count.* = 0;
            asset_scan.scan(file_names, file_count, file_metas, folders, folder_count);
            seedCodeCaches(io, file_names, allocator, code_cache, code_sources);
            ui.browserRefreshed(folder_count.*);
            const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "refreshed: {d} assets, {d} folders", .{ file_count.*, folder_count.* }) catch "assets refreshed";
            notice[text.len] = 0;
            ui.reportFile(text);
            log.info("file explorer refreshed: {d} assets in {d} folders", .{ file_count.*, folder_count.* });
        },
        .delete_folder => |d| {
            // One folder or a Ctrl+Click selection: each tree goes, with
            // every row and tile below it.
            var removed: usize = 0;
            for (d.paths[0..d.count]) |*path_buf| {
                const path = std.mem.sliceTo(path_buf, 0);
                if (path.len == 0) continue;
                asset_actions.removeFolder(io, path) catch |err| {
                    const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "folder delete failed: {s}", .{@errorName(err)}) catch "folder delete failed";
                    notice[text.len] = 0;
                    ui.reportFile(text);
                    log.warn("folder delete {s}: {s}", .{ path, @errorName(err) });
                    continue;
                };
                removed += 1;
                // Drop the tree rows inside it (the folder itself and
                // everything below), compacting in place.
                var kept: usize = 0;
                for (folders[0..folder_count.*]) |row| {
                    const f = std.mem.sliceTo(&row, 0);
                    const inside = std.mem.eql(u8, f, path) or
                        (f.len > path.len and f[path.len] == '/' and std.mem.startsWith(u8, f, path));
                    if (inside) continue;
                    folders[kept] = row;
                    kept += 1;
                }
                folder_count.* = kept;
                // Every tile below it goes with it.
                for (file_names, 0..) |*entry, slot| {
                    const f = std.mem.sliceTo(entry, 0);
                    if (!(f.len > path.len and f[path.len] == '/' and std.mem.startsWith(u8, f, path))) continue;
                    entry.* = @splat(0);
                    file_metas[slot] = .{};
                    code_cache[slot] = @splat(0);
                    code_sources[slot] = @splat(0);
                    ui.fileDeleted(slot);
                }
                log.info("folder deleted: {s}", .{path});
            }
            // Re-validate the open folder and the selection against what is
            // left (a deleted folder may be the one on screen).
            ui.browserRefreshed(folder_count.*);
            asset_actions.rememberFolders(io, asset_scan.projectRoot(), folders[0..folder_count.*]) catch |err| {
                log.warn("deleted folders not forgotten: {s}", .{@errorName(err)});
            };
            const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "deleted {d} folder(s)", .{removed}) catch "folders deleted";
            notice[text.len] = 0;
            ui.reportFile(text);
        },
        .open_external => |p| {
            const path = std.mem.sliceTo(&p, 0);
            const result = std.process.run(allocator, io, .{
                .argv = &.{ "xdg-open", path },
                .stdout_limit = .limited(4096),
                .stderr_limit = .limited(4096),
            }) catch |err| {
                ui.reportFile(if (err == error.FileNotFound) "open: xdg-open not found" else "open: failed");
                return;
            };
            defer allocator.free(result.stdout);
            defer allocator.free(result.stderr);
            if (!result.term.success()) {
                ui.reportFile("open: the desktop refused it");
                return;
            }
            ui.reportFile("opened externally");
        },
        .copy_path => |p| {
            const path = std.mem.sliceTo(&p, 0);
            if (!copyToClipboard(io, allocator, path)) {
                ui.reportFile("copy: no clipboard tool (wl-copy/xclip/xsel)");
                return;
            }
            ui.reportFile("path copied");
        },
        .picker_list => |pl| {
            const path = std.mem.sliceTo(&pl, 0);
            // A directory lists into the picker; a file is what the user typed,
            // so it goes straight to the import queue; anything else reports.
            var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch {
                if (std.Io.Dir.cwd().openFile(io, path, .{})) |file| {
                    file.close(io);
                    ui.queueImportFile(path);
                } else |_| {
                    ui.pickerStatus("cannot open that path");
                }
                return;
            };
            defer dir.close(io);
            ui.pickerBegin(path);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (!asset_scan.isListableName(entry.name)) continue;
                ui.pickerAdd(entry.name, entry.kind == .directory);
            }
            ui.pickerEnd();
        },
        .import_pick => {
            const folder = ui.currentFolder();
            var picked_buf: [std.fs.max_path_bytes]u8 = undefined;
            switch (pickFile(io, allocator, &picked_buf)) {
                // No desktop dialog here: the in-editor picker is still open
                // behind this attempt, so just say why nothing happened.
                .unavailable => ui.pickerStatus("no desktop file dialog on this system"),
                .cancelled => ui.pickerStatus("import cancelled"),
                .picked => |source| {
                    ui.closeImportPicker();
                    const base = std.fs.path.basename(source);
                    var dest_buf: [asset_scan.max_name:0]u8 = @splat(0);
                    const dest = if (folder.len == 0)
                        std.fmt.bufPrint(dest_buf[0 .. dest_buf.len - 1], "{s}", .{base}) catch {
                            ui.reportFile("import: the destination path is too long");
                            return;
                        }
                    else
                        std.fmt.bufPrint(dest_buf[0 .. dest_buf.len - 1], "{s}/{s}", .{ folder, base }) catch {
                            ui.reportFile("import: the destination path is too long");
                            return;
                        };
                    dest_buf[dest.len] = 0;
                    if (!hasFreeTile(file_names)) {
                        ui.reportFile("import: the browser is full");
                        return;
                    }
                    asset_actions.import(io, source, dest) catch |err| {
                        const text = if (err == asset_actions.Error.DestinationExists)
                            "import: that file already exists"
                        else
                            std.fmt.bufPrint(notice[0 .. notice.len - 1], "import failed: {s}", .{@errorName(err)}) catch "import failed";
                        ui.reportFile(text);
                        log.warn("asset import {s} -> {s}: {s}", .{ source, dest, @errorName(err) });
                        return;
                    };
                    _ = installAsset(io, file_names, file_metas, code_cache, code_sources, dest);
                    const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "imported {s}", .{base}) catch "imported";
                    notice[text.len] = 0;
                    ui.reportFile(text);
                    log.info("asset imported: {s} -> {s}", .{ source, dest });
                },
            }
        },
        .new_folder => |p| {
            const path = std.mem.sliceTo(&p, 0);
            asset_actions.createFolder(io, path) catch |err| {
                const text = if (err == asset_actions.Error.DestinationExists)
                    "folder: it already exists"
                else
                    std.fmt.bufPrint(notice[0 .. notice.len - 1], "folder: create failed: {s}", .{@errorName(err)}) catch "folder: create failed";
                ui.reportFile(text);
                log.warn("folder create {s}: {s}", .{ path, @errorName(err) });
                return;
            };
            if (!asset_scan.addFolderSorted(folders, folder_count, path)) {
                ui.reportFile("folder created, but the tree is full (12)");
                log.warn("folder {s} created outside the 12-row tree budget", .{path});
                return;
            }
            // The boot walk only descends `scripts/` and `prefabs/`, so the
            // rows are recorded for the next start. A write failure still
            // leaves the tree usable now.
            asset_actions.rememberFolders(io, asset_scan.projectRoot(), folders[0..folder_count.*]) catch |err| {
                log.warn("folder {s} created but not remembered: {s}", .{ path, @errorName(err) });
            };
            ui.folder_count = folder_count.*;
            ui.focusFolder(path);
            const text = std.fmt.bufPrint(notice[0 .. notice.len - 1], "folder created: {s}", .{path}) catch "folder created";
            notice[text.len] = 0;
            ui.reportFile(text);
            log.info("folder created: {s}", .{path});
        },
    }
}

var det_prev_keys: [352]u8 = @as([352]u8, @splat(0));
var det_prev_buttons: [8]bool = @as([8]bool, @splat(false));
var det_text: [1024:0]u8 = @splat(0);

fn pumpDetachedInput(ctx: ?*RmlContext, input: *const platform.Input) void {
    const c = ctx orelse return;
    var m: c_int = 0;
    if (input.mouse.ctrl) m |= 1;
    if (input.mouse.shift) m |= 2;
    if (input.mouse.alt) m |= 4;
    ember_rmlui_input_mouse_move(c, @intFromFloat(input.mouse.x), @intFromFloat(input.mouse.y), m);
    for (0..8) |b| {
        if (input.mouse.pressed[b]) ember_rmlui_input_mouse_button(c, @intCast(b), 1, m);
        if (!input.mouse.buttons[b] and det_prev_buttons[b]) ember_rmlui_input_mouse_button(c, @intCast(b), 0, m);
        det_prev_buttons[b] = input.mouse.buttons[b];
    }
    if (input.mouse.wheel_x != 0 or input.mouse.wheel_y != 0)
        ember_rmlui_input_wheel(c, input.mouse.wheel_x, -input.mouse.wheel_y, m);
    for (0..352) |k| {
        if (input.pressed(@intCast(k))) ember_rmlui_input_key(c, @intCast(k), 1, m);
        if (input.keys[k] == 0 and det_prev_keys[k] != 0) ember_rmlui_input_key(c, @intCast(k), 0, m);
        det_prev_keys[k] = input.keys[k];
    }
    const text = input.text.slice();
    if (text.len != 0) {
        const n = @min(text.len, det_text.len - 1);
        @memcpy(det_text[0..n], text[0..n]);
        det_text[n] = 0;
        ember_rmlui_input_text(c, &det_text);
    }
}

fn syncDetached(ctx: ?*RmlContext, doc: u64, ed: *editor_state.Editor) void {
    const c = ctx orelse return;
    var id_buf: [28:0]u8 = undefined;
    var text_buf: [64:0]u8 = undefined;
    for (0..16) |i| {
        const id_text = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "det_row_{d}", .{i}) catch continue;
        id_buf[id_text.len] = 0;
        var label: []const u8 = "";
        if (ed.world().entityAtSlot(i)) |e| {
            if (ed.world().get(e, ecs.components.Name)) |n| label = n.slice() else {
                const t = std.fmt.bufPrint(text_buf[0 .. text_buf.len - 1], "Entity {d}", .{i + 1}) catch "Entity";
                text_buf[t.len] = 0;
                label = std.mem.span(@as([*:0]const u8, @ptrCast(&text_buf)));
            }
        }
        const n = @min(label.len, text_buf.len - 1);
        if (std.mem.indexOfScalar(u8, label, 0) == null) {
            std.mem.copyForwards(u8, text_buf[0..n], label[0..n]);
            text_buf[n] = 0;
            _ = ember_rmlui_text_by_id(c, doc, &id_buf, &text_buf);
        }
        const selected = if (ed.world().entityAtSlot(i)) |e| ed.isSelected(e) else false;
        _ = ember_rmlui_class_by_id(c, doc, &id_buf, "selected", @intFromBool(selected));
    }
}

/// Drive the document's own listeners the way a designer's clicks would and
/// print the editor state they produced. This is a debug probe, not a mock:
/// the callbacks are the same ones real mouse input reaches.
/// Simulate a designer dragging the left dock divider. The same `pumpInput`
/// entry point the frame loop uses receives press, move and release edges;
/// the editor's layout numbers are the observable result.
fn uiDragProbe(ed: *editor_state.Editor, ui: *ui_driver.UiDriver, geom: layout_rmlui.Geometry) void {
    const before = ed.layout.left;
    var fake: platform.Input = .{};
    fake.mouse.x = geom.left;
    fake.mouse.y = geom.y0 + 40;
    fake.mouse.pressed[0] = true;
    fake.mouse.buttons[0] = true;
    ui.pumpInput(&fake);
    fake.mouse.pressed[0] = false;
    fake.mouse.x += 90;
    ui.pumpInput(&fake);
    fake.mouse.buttons[0] = false;
    ui.pumpInput(&fake);
    log.info("ui drag probe: left dock {d:.0} -> {d:.0}", .{ before, ed.layout.left });
}

fn uiProbe(ed: *editor_state.Editor, view: rmlui_ui.DocumentView, ui: *ui_driver.UiDriver) void {
    view.dispatchClick("hierarchy_row_0");
    log.info("ui probe: hierarchy click selected={}", .{ed.selection != null});
    view.dispatchClick("tool_rotate");
    log.info("ui probe: rotate tool -> {s}", .{@tagName(ed.viewport.gizmo)});
    view.dispatchClick("tool_grid");
    log.info("ui probe: grid toggle -> {}", .{ed.viewport.show_grid});
    view.dispatchClick("layout_wide");
    log.info("ui probe: layout preset -> {s}", .{@tagName(ui.preset)});
    view.dispatchClick("dock_console");
    log.info("ui probe: bottom dock -> {s}", .{@tagName(ui.dock)});
    view.dispatchClick("dock_debug");
    log.info("ui probe: debug dock -> {s}", .{@tagName(ui.dock)});
    view.dispatchClick("tab_script");
    log.info("ui probe: workspace -> {s}", .{@tagName(ed.workspace)});
    view.dispatchClick("tab_game");
    log.info("ui probe: game workspace -> {s}", .{@tagName(ed.workspace)});
    view.dispatchClick("tab_scene");
    view.dispatchClick("folder_row_0");
    log.info("ui probe: content folder -> '{s}'", .{std.mem.sliceTo(&ui.current_folder, 0)});
    view.dispatchClick("act_about");
    log.info("ui probe: notice -> {s}", .{std.mem.sliceTo(ui.notice[0..], 0)});
    view.dispatchClick("hierarchy_float");
    log.info("ui probe: hierarchy detached={}", .{ui.floating_hierarchy});
    view.dispatchClick("hierarchy_float");
    view.dispatchClick("dbg_play");
    log.info("ui probe: debugger play -> {s}", .{@tagName(ed.play)});
    view.dispatchClick("dbg_step");
    log.info("ui probe: debugger step -> play {s}", .{@tagName(ed.play)});
    view.dispatchClick("dbg_play");
    view.dispatchClick("dbg_break");
    log.info("ui probe: breakpoint armed={}", .{ui.breakpoint != null});
    view.dispatchClick("dbg_break");
    // Persistence: the queued write lands in preFrame on the next frame.
    ed.requestSaveLayout();
}

/// Index just past the matching `]]`/`]=]` for `level`, or null when the token
/// runs past this line (the caller keeps the state for the following lines).
fn applyScriptShortcuts(ed: *editor_state.Editor, input: *const platform.Input, ui: *ui_driver.UiDriver) void {
    const g = platform.glfw;
    // The import picker is modal: no editor shortcut fires behind it.
    if (ui.pickerIsOpen()) return;
    // Quick Open works from any workspace and owns the keyboard while it is on
    // screen: arrows move the highlight, Enter opens, Escape dismisses, and no
    // editor shortcut (Save, Find) fires behind it.
    if (ui.paletteOpen()) {
        if (input.pressed(g.KEY_ESCAPE)) {
            ui.closePalette();
        } else if (input.pressed(g.KEY_UP)) {
            ui.movePalette(-1);
        } else if (input.pressed(g.KEY_DOWN)) {
            ui.movePalette(1);
        } else if (input.pressed(g.KEY_ENTER) or input.pressed(g.KEY_KP_ENTER)) {
            ui.acceptPalette();
        }
        return;
    }
    if (input.mouse.ctrl and input.pressed(g.KEY_P)) {
        ui.openPalette();
        return;
    }
    if (ed.workspace != .script) return;
    // Enter belongs to the field that owns the keyboard: the find box searches,
    // the line box jumps. Everywhere else Enter keeps whatever meaning it had.
    if (input.pressed(g.KEY_ENTER) or input.pressed(g.KEY_KP_ENTER)) {
        var id_buf: [32:0]u8 = undefined;
        const focus = ui.view.focusId(&id_buf);
        if (std.mem.eql(u8, focus, "code_find"))
            ui.perform(.code_find_next)
        else if (std.mem.eql(u8, focus, "goto_line"))
            ui.perform(.code_goto)
        else if (std.mem.eql(u8, focus, "code_replace"))
            ui.perform(.code_replace_one);
    }
    if (!input.mouse.ctrl) return;
    if (input.pressed(g.KEY_S)) ui.perform(.code_save);
    if (input.pressed(g.KEY_F)) ui.view.focus("code_find");
    if (input.pressed(g.KEY_G)) ui.view.focus("goto_line");
    // Tab strip: Ctrl+W closes the file on screen, Ctrl+Tab walks the rest.
    if (input.pressed(g.KEY_W)) ui.closeActiveTab();
    if (input.pressed(g.KEY_TAB)) ui.cycleTab(if (input.mouse.shift) -1 else 1);
    if (input.pressed(g.KEY_T) and input.mouse.shift) ui.reopenTab();
}

fn applyEditorShortcuts(ed: *editor_state.Editor, input: *const platform.Input, ui: *ui_driver.UiDriver) void {
    const g = platform.glfw;
    const ctrl = input.mouse.ctrl;
    // Content-browser shortcuts, while the Project dock owns the view. They
    // are checked before the workspace guards because the browser is usable
    // from the Scene workspace too. A focused search box keeps the keys that
    // belong to text (Enter/Backspace) to itself.
    if (ui.dock == .project) {
        var focus_buf: [32:0]u8 = undefined;
        const focus = ui.view.focusId(&focus_buf);
        const typing = std.mem.eql(u8, focus, "browser_search") or
            std.mem.eql(u8, focus, "file_prompt_input") or
            std.mem.eql(u8, focus, "code_editor");
        if (ctrl and input.pressed(g.KEY_F)) {
            ui.browserFocusSearch();
            return;
        }
        if (!typing) {
            if (input.pressed(g.KEY_BACKSPACE)) ui.browserUp();
            if (input.pressed(g.KEY_F2)) ui.browserRename();
            if (input.pressed(g.KEY_DELETE)) ui.browserDelete();
            if (input.pressed(g.KEY_SPACE)) ui.browserPreview();
            if (input.pressed(g.KEY_LEFT)) ui.browserMove(-1, 0);
            if (input.pressed(g.KEY_RIGHT)) ui.browserMove(1, 0);
            // Home/End jump the folder tree; Up/Down drive whichever pane the
            // pointer is over (the tree or the grid), the way focus would.
            if (input.pressed(g.KEY_HOME)) ui.folderJump(false);
            if (input.pressed(g.KEY_END)) ui.folderJump(true);
            if (input.pressed(g.KEY_UP) or input.pressed(g.KEY_DOWN)) {
                const delta: isize = if (input.pressed(g.KEY_UP)) -1 else 1;
                if (ui.pointerOverFolderTree()) ui.folderMove(delta) else ui.browserMove(0, delta);
            }
            // Enter opens the tree's cursor row when there is one; otherwise
            // it falls through to the selected tile.
            if (input.pressed(g.KEY_ENTER) or input.pressed(g.KEY_KP_ENTER)) {
                if (!ui.folderOpenCursor()) ui.browserOpen();
            }
        }
    }
    if (input.pressed(g.KEY_ESCAPE)) {
        ui.closeMenus();
        // Escape during a drag rolls the object back to its grab snapshot and
        // eats the key: a gesture is the innermost thing on screen.
        if (ed.viewport.cancelGesture(ed)) return;
    }
    // The import picker is modal: while it is open it owns the keyboard.
    if (ui.pickerIsOpen()) {
        var focus_buf: [32:0]u8 = undefined;
        const focus = ui.view.focusId(&focus_buf);
        if (std.mem.eql(u8, focus, "import_path")) {
            if (input.pressed(g.KEY_ENTER) or input.pressed(g.KEY_KP_ENTER)) ui.pickerGo();
        } else {
            if (input.pressed(g.KEY_UP)) ui.pickerMove(-1);
            if (input.pressed(g.KEY_DOWN)) ui.pickerMove(1);
            if (input.pressed(g.KEY_ENTER) or input.pressed(g.KEY_KP_ENTER)) ui.pickerActivate();
        }
        return;
    }
    if (ed.workspace != .scene or ed.play != .stopped) return;
    if (ctrl) {
        if (input.pressed(g.KEY_S)) ed.requestSave();
        if (input.pressed(g.KEY_N)) ed.requestNewScene();
        if (input.pressed(g.KEY_O)) ed.requestOpen();
        if (input.pressed(g.KEY_Z)) {
            if (input.mouse.shift) ed.requestRedo() else ed.requestUndo();
        }
        if (input.pressed(g.KEY_D)) ed.requestDuplicate();
        return;
    }
    if (input.pressed(g.KEY_Q)) {
        ed.viewport.tool = .cursor;
        ed.viewport.gizmo = .move;
    }
    if (input.pressed(g.KEY_W)) {
        ed.viewport.tool = .cursor;
        ed.viewport.gizmo = .move;
    }
    if (input.pressed(g.KEY_E)) {
        ed.viewport.tool = .cursor;
        ed.viewport.gizmo = .rotate;
    }
    if (input.pressed(g.KEY_R)) {
        ed.viewport.tool = .cursor;
        ed.viewport.gizmo = .scale;
    }
    if (input.pressed(g.KEY_T)) ed.viewport.tool = .tile;
    if (input.pressed(g.KEY_X)) {
        ed.transform_space = if (ed.transform_space == .local) .global else .local;
    }
    if (input.pressed(g.KEY_F)) ed.viewport.centerOnSelection(ed);
    if (input.pressed(g.KEY_DELETE)) ed.requestDelete();
}

fn editorKeyIsDown(key: i32, ctx: *anyopaque) bool {
    const input: *platform.Input = @ptrCast(@alignCast(ctx));
    return input.down(key);
}

fn editorKeyWasPressed(key: i32, ctx: *anyopaque) bool {
    const input: *platform.Input = @ptrCast(@alignCast(ctx));
    return input.pressed(key);
}

fn editorJoyIsDown(button: u8, ctx: *anyopaque) bool {
    const input: *platform.Input = @ptrCast(@alignCast(ctx));
    return input.joyDown(button);
}

fn editorJoyWasPressed(button: u8, ctx: *anyopaque) bool {
    const input: *platform.Input = @ptrCast(@alignCast(ctx));
    return input.joyPressed(button);
}

/// The config sections the editor previously ignored: the lighting dials and
/// the action map. Physics (and display resolution) were already applied by
/// their own helpers; these two close the remaining gap so Play previews the
/// same game the runtime will ship.
fn applyGameplayConfig(
    lighting: *lighting_driver.Driver,
    input_state: *script.Input,
    bindings: *project.runtime.RuntimeConfig,
    cfg: ?*project.config.Config,
) void {
    if (cfg) |c| {
        lighting.applyLightingConfig(c.lighting) catch |err| {
            log.warn("lighting config not applied in editor ({s}); keeping previous settings", .{@errorName(err)});
        };
        for (c.input_map) |action| input_state.define(action.name);
        bindings.deinit();
        bindings.* = if (c.input_map.len != 0)
            project.runtime.resolve(std.heap.c_allocator, c) catch .{}
        else
            .{ .bindings = &editor_builtin_bindings };
    } else {
        for (editor_builtin_bindings) |b| input_state.define(b.action);
        bindings.deinit();
        bindings.* = .{ .bindings = &editor_builtin_bindings };
    }
}

/// The editor's fallback input map, used until a project.config supplies one.
/// Play mode runs the same behaviors as the runtime, so the same actions must
/// be driven here — otherwise "it works in the game but not in the editor" is
/// the first thing a designer reports.
const editor_builtin_bindings = [_]project.runtime.ResolvedBinding{
    .{ .action = "move_left", .keys = &.{ 'A', 263 } },
    .{ .action = "move_right", .keys = &.{ 'D', 262 } },
    .{ .action = "jump", .keys = &.{32} },
};

/// The editor has no ECS signal bus yet, but sound events should not vanish:
/// they go to the console, which is where a designer looks when a cue does not
/// fire. Draining still keeps the ring empty and lets voices finish.
const FadeSignal = struct { amount: f32 = 0 };

fn audioEventToConsole(ctx: ?*anyopaque, kind: engine.audio.events.Kind, _: engine.audio.events.SoundSignal) void {
    const ed: *editor_state.Editor = @ptrCast(@alignCast(ctx orelse return));
    ed.log(.info, "audio: {s}", .{engine.audio.events.signalName(kind)});
}

fn onEngineLog(level: core.log.Level, line: []const u8) void {
    const c = log_console orelse return;
    const mapped: editor_state.ConsoleLevel = switch (level) {
        .err => .err,
        .warn => .warn,
        .info => .info,
        .debug => .info,
    };
    c.push(mapped, "{s}", .{line});
}

fn parseArgs(init: std.process.Init) Args {
    var args = Args{};
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return .{};
    defer it.deinit();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--project")) {
            if (it.next()) |p| args.project_path = p;
        } else if (std.mem.eql(u8, arg, "--scene")) {
            if (it.next()) |p| args.scene_path = p;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            args.headless = true;
        } else if (std.mem.eql(u8, arg, "--rmlui-only")) {
            args.rmlui_only = true;
        } else if (std.mem.eql(u8, arg, "--demo-menu")) {
            args.demo_menu = true;
        } else if (std.mem.eql(u8, arg, "--demo-game")) {
            args.demo_game = true;
        } else if (std.mem.eql(u8, arg, "--demo-script")) {
            args.demo_script = true;
        } else if (std.mem.eql(u8, arg, "--demo-debug")) {
            args.demo_debug = true;
        } else if (std.mem.eql(u8, arg, "--capture-detached")) {
            if (it.next()) |v| args.capture_detached = v;
        } else if (std.mem.eql(u8, arg, "--detach-window")) {
            args.detach_window = true;
        } else if (std.mem.eql(u8, arg, "--demo-left-tab")) {
            args.demo_left_tab = true;
        } else if (std.mem.eql(u8, arg, "--ui-probe-all")) {
            args.ui_probe_all = true;
        } else if (std.mem.eql(u8, arg, "--demo-goto")) {
            args.demo_goto = true;
        } else if (std.mem.eql(u8, arg, "--demo-collapse")) {
            args.demo_collapse = true;
        } else if (std.mem.eql(u8, arg, "--demo-platform-pointer")) {
            args.demo_platform_pointer = true;
        } else if (std.mem.eql(u8, arg, "--demo-click-audit")) {
            args.demo_click_audit = true;
        } else if (std.mem.eql(u8, arg, "--demo-code-error")) {
            args.demo_code_error = true;
        } else if (std.mem.eql(u8, arg, "--demo-outliner-physics")) {
            args.demo_outliner_physics = true;
        } else if (std.mem.eql(u8, arg, "--demo-console-warn")) {
            args.demo_console_warn = true;
        } else if (std.mem.eql(u8, arg, "--demo-console")) {
            args.demo_console = true;
        } else if (std.mem.eql(u8, arg, "--demo-rotate")) {
            args.demo_rotate = true;
        } else if (std.mem.eql(u8, arg, "--demo-scale")) {
            args.demo_scale = true;
        } else if (std.mem.eql(u8, arg, "--demo-search")) {
            args.demo_search = true;
        } else if (std.mem.eql(u8, arg, "--demo-float")) {
            args.demo_float = true;
        } else if (std.mem.eql(u8, arg, "--ui-probe-script")) {
            args.ui_probe_script = true;
        } else if (std.mem.eql(u8, arg, "--ui-drag")) {
            args.ui_drag = true;
        } else if (std.mem.eql(u8, arg, "--ui-probe")) {
            args.ui_probe = true;
        } else if (std.mem.eql(u8, arg, "--select")) {
            if (it.next()) |v| args.select = std.fmt.parseInt(usize, v, 10) catch null;
        } else if (std.mem.eql(u8, arg, "--capture")) {
            if (it.next()) |v| args.capture = v;
        } else if (std.mem.eql(u8, arg, "--imgui")) {
            // Legacy escape hatch while the remaining panels are ported.
            args.rmlui_only = false;
        } else if (std.mem.eql(u8, arg, "--gpu-smoke")) {
            args.gpu_smoke = true;
        } else if (std.mem.eql(u8, arg, "--vsync")) {
            if (it.next()) |v| args.vsync = onOff(v, true);
        } else if (std.mem.eql(u8, arg, "--physics-debug")) {
            if (it.next()) |v| args.physics_debug = onOff(v, true);
        } else if (std.mem.eql(u8, arg, "--frames")) {
            if (it.next()) |v| args.frames = std.fmt.parseInt(u64, v, 10) catch 0;
        } else if (std.mem.eql(u8, arg, "--empty-scene")) {
            args.empty_scene = true;
        } else if (std.mem.eql(u8, arg, "--smaa")) {
            if (it.next()) |v| args.smaa = onOff(v, true) else args.smaa = true;
        }
    }
    const dupe = struct {
        fn f(a: std.mem.Allocator, v: []const u8) []const u8 {
            return if (v.len == 0) v else a.dupe(u8, v) catch v;
        }
    }.f;
    args.project_path = dupe(init.gpa, args.project_path);
    args.scene_path = dupe(init.gpa, args.scene_path);
    args.capture = dupe(init.gpa, args.capture);
    args.capture_detached = dupe(init.gpa, args.capture_detached);
    return args;
}

fn onOff(value: []const u8, default: bool) bool {
    if (value.len == 0) return default;
    if (std.mem.startsWith(u8, value, "off") or std.mem.startsWith(u8, value, "OFF")) return false;
    if (std.mem.startsWith(u8, value, "0")) return false;
    if (std.mem.startsWith(u8, value, "no")) return false;
    return true;
}

/// The camera the scene is rendered through: the project's view when there is
/// one, and a pixel-for-pixel ortho when there is not (an empty scene still has
/// to render, or "nothing is wrong" and "nothing is set up" look identical).
fn sceneCamera(view: ?ecs.camera.View, width: u32, height: u32) render.Camera {
    const v = view orelse return render.makeCamera(@floatFromInt(width), @floatFromInt(height));
    return render.makeCameraCustom(v.viewProjection(), 0, 0, width, height);
}

/// The editor's camera lives in `Editor.viewport` (pan, zoom, persistence);
/// main only asks for the view each frame — the same `ecs.camera.View` the
/// runtime would read from a project, so switching to a real camera component
/// later is a query, not a rewrite.
/// The world's environment, or a neutral one. A scene with no `Environment`
/// component still has to light, or an unconfigured project renders black and
/// looks broken.
fn defaultEnvironment() ecs.components.Environment {
    return .{};
}

// ─── Headless smoke test ─────────────────────────────────────────────────────

/// The whole editor, minus a window. Runs the CPU half of a frame against the
/// null backend so a build can be checked without a display — which is the
/// situation CI is always in.
fn runHeadless(allocator: std.mem.Allocator, args: Args) !void {
    var tracker = core.tracker.TrackedAllocator{ .child = allocator };
    const boot_alloc = tracker.allocator();

    var world = ecs.World.init(boot_alloc);
    defer world.deinit();
    try world.reserveEntities(1000);
    try world.enableHierarchy();

    var physics_sys = physics.System.init(boot_alloc, .box2d, .{}) catch |err| {
        log.err("physics init: {s}", .{@errorName(err)});
        return err;
    };
    defer physics_sys.deinit();
    log.info("headless: physics ready", .{});

    if (!args.empty_scene) try spawnDemoScene(&world);

    physics_sys.syncLoad(&world);

    var dbg = physics.debug.PhysicsDebugRenderer.init(boot_alloc);
    defer dbg.deinit();
    try dbg.reserve(debug_quad_budget);

    dbg.collect(&world, physics_sys.getWorld());

    log.info("headless: {d} entities, {d} collider quads ({d} sensors)", .{
        world.entityCount(),
        dbg.quadSlice().len,
        dbg.stats.sensors_drawn,
    });
}

// ─── The built-in scene ──────────────────────────────────────────────────────

/// A 6×4 checker of tiles, so the panel and the 2D batcher have something to
/// show the moment the editor opens. Painted through the same `Store` the
/// brushes use, which is what makes it a smoke test rather than a fixture.
///
/// The pattern sits ABOVE the origin (the world's y grows up), where the demo
/// scene's floor is not, so the two never overlap and both read at a glance.
fn seedTilePattern(store: *tilemap_panel.Store) void {
    var y: i32 = 0;
    while (y < 4) : (y += 1) {
        var x: i32 = 0;
        while (x < 6) : (x += 1) {
            const tile: ecs.components.Tile = .{ .atlas_index = @intCast(1 + @mod(x + y * 6, 8)) };
            _ = store.setTile(x - 3, y, tile) catch {};
        }
    }
}

/// A scene small enough to read at a glance and large enough to prove every
/// body class the overlay knows how to colour: a floor, a dynamic box that
/// falls onto it, a kinematic platform, and a sensor.
///
/// It exists so the editor opens with something in it. An editor that boots to
/// an empty viewport reads as broken, and "is the tool broken or is my scene
/// empty" is a question nobody should have to answer to get started.
///
/// The layout is around the ORIGIN and compact, because the viewport opens
/// framed on the content: a scene spread over 800 units reads as a speck on
/// a big canvas, and a speck is not a first impression.
fn spawnDemoScene(world: *ecs.World) !void {
    const Transform = ecs.components.Transform;
    const Sprite = ecs.components.Sprite;
    const RigidBody2D = ecs.components.RigidBody2D;
    const Collider2D = ecs.components.Collider2D;

    // The floor. `body_type = 0` is fixed: it is the immovable green one.
    // It is BELOW the origin, because the world's y grows up.
    _ = try world.spawn(.{
        Transform{ .position = .{ .x = 0, .y = -120 }, .rotation = 0 },
        Sprite{ .size = .{ .x = 400, .y = 24 }, .tint = .{ 0.35, 0.37, 0.42, 1 } },
        RigidBody2D{ .body_type = 0 },
        Collider2D{ .size = .{ .x = 200, .y = 12 } },
    });

    // A box that falls. Orange while it moves, which is what makes the solver's
    // work visible: the overlay shows the body where the solver actually put it.
    _ = try world.spawn(.{
        Transform{ .position = .{ .x = -130, .y = 20 }, .rotation = 0 },
        Sprite{ .size = .{ .x = 32, .y = 32 }, .tint = .{ 0.9, 0.5, 0.2, 1 } },
        RigidBody2D{ .body_type = 2 },
        Collider2D{ .size = .{ .x = 16, .y = 16 } },
    });

    // A kinematic platform: moved by code, pushes the dynamic box, never falls.
    _ = try world.spawn(.{
        Transform{ .position = .{ .x = 100, .y = -40 }, .rotation = 0 },
        Sprite{ .size = .{ .x = 120, .y = 16 }, .tint = .{ 0.2, 0.7, 0.7, 1 } },
        RigidBody2D{ .body_type = 1 },
        Collider2D{ .size = .{ .x = 60, .y = 8 } },
    });

    // A sensor. Blue whatever it sits on: it detects, it never pushes, and that
    // is the one thing the overlay has to be able to show at a glance. It has
    // a sprite so it can be picked and dragged like anything else.
    _ = try world.spawn(.{
        Transform{ .position = .{ .x = -130, .y = -95 }, .rotation = 0 },
        Sprite{ .size = .{ .x = 48, .y = 8 }, .tint = .{ 0.25, 0.45, 0.9, 0.85 } },
        RigidBody2D{ .body_type = 2 },
        Collider2D{ .size = .{ .x = 24, .y = 4 }, .is_sensor = true },
    });
}

// ─── Main ────────────────────────────────────────────────────────────────────

pub fn main(init: std.process.Init) !void {
    const args = parseArgs(init);

    if (args.headless) return runHeadless(std.heap.c_allocator, args);

    // Every long-lived allocation is tracked, and while `in_frame` is armed a
    // frame may not allocate outside the arena. That is the spec §3.1 invariant
    // being VERIFIED rather than hoped for, and it is the reason the frame loop
    // below keeps every growing buffer outside its own body.
    var tracker = core.tracker.TrackedAllocator{ .child = std.heap.c_allocator };
    const boot_alloc = tracker.allocator();

    var frame_arena = try core.arena.FrameArena.init(boot_alloc, 32 * 1024 * 1024);
    defer frame_arena.deinit(boot_alloc);

    // ── Window ──────────────────────────────────────────────────────────────
    var window: platform.Window = undefined;
    var has_window = false;
    try platform.init();
    errdefer platform.deinit();
    window = try platform.Window.create(.{
        .gl_context = !engine.render.backend_sokol.BACKEND_D3D11,
        .title = "ember editor",
        .width = 1280,
        .height = 800,
        .resizable = true,
        .maximized = false,
    });
    has_window = true;
    platform.setUserPointer(window.handle, &window);
    defer {
        window.destroy();
        platform.deinit();
    }

    // ── Renderer ────────────────────────────────────────────────────────────
    const dawn = try engine.render.backend_sokol.Backend.create(
        boot_alloc,
        &window,
        window.fb_width,
        window.fb_height,
        .{ .max_sprites = 50_000, .vsync = args.vsync, .smaa = args.smaa },
    );
    var renderer = dawn.renderer();
    defer renderer.deinit();
    // Godot-style black viewport: the scene target clears to pure black here,
    // while an exported game keeps its own project clear colour. This is a
    // boot-time knob, never a per-frame uniform.
    renderer.setClearColor(.{ 0.125, 0.125, 0.125, 1 });

    var target = renderer.createOffscreenTarget(window.fb_width, window.fb_height);

    // ── The script surface ───────────────────────────────────────────────────
    // The vtables that cross from `render`/`audio` into `script` live here, by
    // value, with `ctx` pointers to THIS editor's objects. Created before the
    // subsystems they name, published to Lua once all of them exist.
    var contexts = script_contexts.Contexts.init(boot_alloc, renderer);
    defer contexts.deinit();

    // ── The editor's own UI (ImGui) ──────────────────────────────────────────
    //
    // The C allocator, NOT the tracked boot allocator, and that is deliberate:
    // the frame loop arms a no-allocation guard with `tracker.beginFrame()`,
    // and ImGui — plus the code pane's token and completion buffers — allocates
    // legitimately inside a frame. The editor overlay has its own budget and
    // disappears entirely in an export, which is exactly why it does not
    // belong inside the game frame's arena.
    // ── Code pane ───────────────────────────────────────────────────────────
    //
    // A real document on the real Lua lexer: type into it, Ctrl+S formats and
    // writes it, Ctrl+Space completes. It is what proves the editor's text
    // stack end to end rather than in a unit test.
    // A POOL of panes, not one: the Script workspace has VSCode-style document
    // tabs, and Quick Open must be able to open a second file without
    // allocating in the frame. All eight are allocated once at boot; the
    // editor initialises a slot the first time a document lands in it.
    var pane_pool = boot_alloc.alloc(code_pane.Pane, editor_state.max_panes) catch |err| {
        log.err("code pane pool allocation failed: {s}", .{@errorName(err)});
        return err;
    };
    defer boot_alloc.free(pane_pool);
    // The first pane opens on a project file when one was named, and on the built-in
    // sample otherwise — so `--project script.lua` edits a real file and a bare
    // run still shows a real document. A path of "." is the default and means
    // "none": the working directory is not a Lua file.
    const pane_owned: ?[]u8 = blk: {
        if (std.mem.eql(u8, args.project_path, ".")) break :blk null;
        break :blk std.Io.Dir.cwd().readFileAlloc(init.io, args.project_path, boot_alloc, .limited(4 << 20)) catch null;
    };
    defer if (pane_owned) |b| boot_alloc.free(b);
    const pane_source: []const u8 = pane_owned orelse code_pane.default_sample;
    const pane_path: []const u8 = if (pane_owned != null) args.project_path else "";
    pane_pool[0].init(boot_alloc, pane_path, pane_source) catch |err| {
        log.err("code pane init failed: {s}", .{@errorName(err)});
        return err;
    };

    // ── TileMap panel ───────────────────────────────────────────────────────
    //
    // The store owns the chunks, the panel owns the brush. Both live OUTSIDE
    // the frame guard because painting allocates (a new chunk is an append);
    // the panel's `draw` and `pushTiles` only read.
    var tile_store = tilemap_panel.Store.init(boot_alloc) catch |err| {
        log.err("tilemap store init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer tile_store.deinit();
    // Play-in-editor must use the SAME tile colliders as the exported game.
    var tilemap_physics = physics.tilemap.Tilemap.init(boot_alloc);
    defer tilemap_physics.deinit();
    var tilemap = tilemap_panel.Panel{ .store = &tile_store };

    // ── ECS World ───────────────────────────────────────────────────────────
    //
    // Ownership goes to the session model IMMEDIATELY, and everything below
    // borrows it through `world` (a `*ecs.World` with a stable address).
    //
    // Handing the model a BY-VALUE world and also deferring `world.deinit()`
    // is what crashed the editor on exit: `Model.init` copies the struct into a
    // heap cell, so the local and the cell end up pointing at the same
    // archetypes, and whichever was torn down second walks freed memory. One
    // owner, borrowed by everyone else, is the only arrangement that cannot
    // double-free.
    var session_model = Model.init(boot_alloc, ecs.World.init(boot_alloc)) catch |err| {
        log.err("session model init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer session_model.deinit();
    const world = session_model.world();

    try world.reserveEntities(10_000);
    try world.reserve(.{ ecs.components.Transform, ecs.components.Sprite }, 10_000);
    try world.enableHierarchy();

    // ── Editor ───────────────────────────────────────────────────────────────
    // The editor owns the shell's state, not the tools: `main` keeps the tile
    // panel and the code pane because their frame work (painting, lexing)
    // happens outside the no-allocation guard, next to the world they edit.
    var editor = editor_state.Editor.init(boot_alloc, &session_model);
    // From here on, engine log lines land in the Console panel as well.
    log_console = &editor.console;
    core.log.sink = onEngineLog;
    defer core.log.sink = null;
    defer editor.deinit();
    editor.tilemap = &tilemap;
    defer {
        // Tabs are a permutation of the pool after a close: deinit the ACTIVE
        // pointers, not the physical slots, or we free a closed pane twice
        // and leak the one that was shifted past `pane_count`.
        for (editor.pane_slots[0..editor.pane_count]) |maybe| {
            if (maybe) |pane| pane.deinit();
        }
    }
    editor.loadLayout();
    // Replay the theme saved in editor.layout onto the live UI context. This
    // has to sit after loadLayout and is the same two calls the View ▸ Theme
    // menu makes, so boot and an interactive switch take one path.
    // Store.get CREATES an entry at its default. Without seeding, opening the
    // View menu with --physics-debug off wrote `true` into the store and
    // switched the overlay on without a click.
    editor.setPanePool(pane_pool);
    editor.pane_count = 1;
    editor.active_pane = 0;
    editor.pane = &pane_pool[0];

    // Bind the panel to a REAL tile layer actor in this world before anything
    // paints. The actor carries the data path into the zson scene; the store
    // underneath is the same `ecs.tilemap.Store` the runtime and Lua read.
    tilemap.syncLayer(world, editor.scenePath()) catch |err| {
        log.err("tilemap layer init failed: {s}", .{@errorName(err)});
    };
    // Seed a small checker of tiles. An editor that opens onto an empty canvas
    // reads as broken even when it is not, and this also proves the
    // palette-to-batcher path end to end on the first frame.
    seedTilePattern(&tile_store);
    // The asset browser's Owner pointer. It cannot be set inside `init`
    // because an init returns a copy; the browser double-clicks back into this
    // editor's queued Open act, and that act belongs to this address.
    editor.assets.editor = &editor;
    // Launched on a file: show the file. The Scene tab is the default for a
    // project, and the Script tab is the only useful view for `--project x.lua`.
    if (pane_owned != null) editor.workspace = .script;
    // Launched on a scene: open it through the same deferred path the File menu
    // uses, so boot and a menu click cannot diverge (and so the load happens
    // outside the frame guard, where replacing a world is allowed).
    if (args.scene_path.len > 0) {
        editor.setSceneFile(args.scene_path);
        editor.requestOpen();
    }
    // A paint stroke is an edit: the document is now different on screen from
    // the one on disk, and the tab strip has to say so. The callback exists
    // because the panel is a value in `main` and the dirty flag lives in the
    // editor — and a global would be a second source of truth.
    tilemap.on_edit = markTileEdit;
    tilemap.edit_ctx = &editor;

    // A recovery file newer than the scene is work a crash left behind. The
    // editor says so at boot rather than silently taking it: the user may
    // prefer the file on disk, and the difference is theirs to judge.
    if (editor.autosave_recoverable) {
        editor.log(.warn, "unsaved work was recovered from {s} — File → Recover to restore it", .{
            editor.autosavePath(),
        });
    }

    // ── Input ───────────────────────────────────────────────────────────────
    var input_state = script.Input{};
    input_state.define("move_left");
    input_state.define("move_right");
    input_state.define("jump");
    var runtime_bindings = project.runtime.RuntimeConfig{ .bindings = &editor_builtin_bindings };
    defer runtime_bindings.deinit();

    // ── Scripting ───────────────────────────────────────────────────────────
    //
    // The behaviours run on the C allocator and hold a pointer to the world,
    // not a copy: `World` owns its storage and a second owner would free it.
    const script_alloc = std.heap.c_allocator;
    var behaviors: script.Behaviors = undefined;
    try behaviors.initWithHook(script_alloc, world, &input_state, null, editorRmluiVmHook);
    // RmlLua is attached to this VM before sandboxing; close RmlUI first.
    defer ember_rmlui_shutdown();
    defer behaviors.deinit();
    // Gameplay data (F8): .ember Data resources for `data.get` in Play.
    var data_registry = script.data.Registry.init(boot_alloc, script.data.fsLoad, null);
    defer data_registry.deinit();
    script.data.install(&data_registry);
    defer script.data.install(null);
    try behaviors.reserve(10_000);
    behaviors.lock();
    // The Play bridge: beginPlay calls `startAll` so actor `start`s run the
    // moment Play begins. Set here rather than in `Editor.init` because the
    // behaviors did not exist yet — same reason as `editor.assets.editor`.
    editor.behaviors = &behaviors;

    // ── Physics ─────────────────────────────────────────────────────────────
    var physics_sys = physics.System.init(boot_alloc, .box2d, .{}) catch |err| {
        log.err("physics init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer physics_sys.deinit();

    // The collision signal reaches LUA. The physics publishes contacts on the
    // world's typed bus, which only the Zig listeners see — so without this
    // bridge a script could not react to being touched, which in a 2D game is
    // the same as saying a script cannot play the game.
    behaviors.bridgeCollisions(world) catch |err| {
        log.warn("could not bridge the collision signal to Lua: {s}", .{@errorName(err)});
    };

    // Collision overlay. Collected OUTSIDE the frame's allocation guard because
    // its buffer grows with the body count; the reservation below is the only
    // place it is allowed to allocate. See the push loop in the render section
    // for how the quads reach the screen.
    var physics_debug = physics.debug.PhysicsDebugRenderer.init(boot_alloc);
    defer physics_debug.deinit();
    physics_debug.reserve(debug_quad_budget) catch |err| log.warn("physics debug reserve failed: {s}", .{@errorName(err)});

    physics_sys.syncLoad(world);

    // The scene's wiring, as a RELOAD HOOK.
    //
    // The editor's scene load REPLACES the world, and everything wired to the
    // old one goes with it: the signal queue's capacity (back to zero, so the
    // first contact panics the process), the entity slots, the archetypes a
    // spawn needs. A HOOK is re-established every time, so there is no "did you
    // remember" left to get wrong.
    const EditorWiring = struct {
        world: *ecs.World,
        /// The Lua signal bridge is wired to the WORLD, not to the editor. A
        /// reload replaces the world, so it has to be re-established here or
        /// `on_signal("collision")` dies silently after File > Reload.
        behaviors: *script.Behaviors,

        fn reload(ctx: ?*anyopaque, w: *ecs.World) void {
            // The world the hook is handed is the NEW one: the reload
            // REPLACES it, and everything reserved on the old one went with
            // it. A function cannot capture the outer `world`, and it must
            // not: the outer one is the world being replaced.
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.behaviors.bridgeCollisions(w) catch |err| {
                log.warn("collision bridge lost after reload: {s}", .{@errorName(err)});
            };
            w.reserveSignals(4096) catch {};
            w.reserveEntities(4096) catch {};
            // The two component sets a SPAWNED actor can need: a new archetype
            // is an ALLOCATION, and the frame's guard turns an allocation into
            // a panic.
            w.reserve(.{ ecs.components.Transform, ecs.components.Name }, 256) catch {};
            w.reserve(.{ ecs.components.Transform, ecs.components.Name, ecs.components.Script }, 256) catch {};
            // The archetypes `actor.add_component` can need: a component added
            // to an actor that does not have it yet means a NEW archetype.
            engine.script.fields.reserveAddable(w, 128) catch {};
        }
    };
    var editor_wiring = EditorWiring{ .world = world, .behaviors = &behaviors };
    world.onReload(.{ .ctx = @ptrCast(&editor_wiring), .run = EditorWiring.reload }) catch {};
    EditorWiring.reload(&editor_wiring, world);
    if (!args.empty_scene) spawnDemoScene(world) catch |err| {
        log.warn("demo scene spawn failed: {s}", .{@errorName(err)});
    };

    // Bodies for the scene that just arrived. A LOAD-TIME operation: it
    // allocates, and a frame may not.
    physics_sys.syncLoad(world);

    // The `save.*` bindings: a real manager with the same relative directory
    // the runtime uses, so a behavior's save survives an editor restart.
    var save_manager = engine.script.save.Manager.init(boot_alloc, std.Io.Threaded.global_single_threaded.io(), "saves");
    defer save_manager.deinit();

    // The `ai.*` bindings rasterize the level's colliders. Built here, after
    // the demo scene and its bodies exist, and rebuilt below whenever an edit
    // changes the world — a grid built once at boot would send an actor
    // through a wall the user just painted.
    var nav_grid = engine.script.nav.Grid.build(boot_alloc, world, engine.script.nav.default_cell) catch |err| {
        log.err("navigation grid: {s}", .{@errorName(err)});
        return err;
    };
    defer nav_grid.deinit();

    // Set when the set of ENTITIES changed since the last sync. Rebuilding the
    // solver's bodies allocates, so it happens here — outside the frame's
    // allocation guard — rather than at the edit site, which is inside one.
    //
    // Driven by the entity count rather than by every edit call site: a spawn, an
    // undo, a redone delete and a Lua `entity.create` all move that number, and
    // there is no single function every one of them must remember to call.
    var last_entity_count = world.entityCount();
    var physics_dirty = false;

    // ── Render systems ──────────────────────────────────────────────────────
    var r2d = render2d.Renderer2D.init(boot_alloc);
    defer r2d.deinit();
    // F9: editor-side material loading — the same shared loader (and hook)
    // as the runtime, so Play-in-editor previews user materials identically.
    // The directory list is filesystem-based (the editor's project root is
    // the cwd); reads go through the script data FS loader.
    var material_registry = render.shader_registry.Registry.init(boot_alloc);
    defer material_registry.deinit();
    var material_instances: [64]render.shader_registry.MaterialInstance = @splat(.{});
    var material_schemas: [64]?*render.shader_registry.Schema = @splat(null);
    var material_host = render.materials.Host{ .instances = &material_instances, .schemas = &material_schemas, .renderer = &renderer };
    const editor_materials = render.materials.loadMaterialsDir(boot_alloc, &renderer, &material_registry, &material_instances, &material_schemas, "materials", script.data.fsLoad, null);
    if (editor_materials > 0) {
        r2d.materials_enabled = true;
        script.material_hooks.hooks = .{ .set_param = render.materials.setParamHook, .ctx = &material_host };
    }
    // Sized ONCE at boot and then locked, which is the whole point of `lock`:
    // the frame loop drops instances rather than growing a buffer, so a scene
    // edit cannot make the editor allocate mid-frame.
    r2d.reserve(sprite_budget) catch |err| {
        log.err("2D batcher reserve failed: {s}", .{@errorName(err)});
        return err;
    };
    r2d.lock();

    var lighting = lighting_driver.Driver.init(boot_alloc, .medium) catch |err| {
        log.err("lighting init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer lighting.deinit();
    // `collect` appends with `appendAssumeCapacity`, and the editor never
    // called `reserve`: the first scene with a 2D light panicked on frame one.
    // One generous reservation covers an editor scene; the list is reused, so
    // it is paid once at boot, not per frame.
    lighting.lighting.reserve(1024, 256) catch |err|
        log.warn("lighting reserve failed: {s}", .{@errorName(err)});

    // Automatic occluders in the viewport use the SAME seam as the game: a
    // page's alpha becomes the silhouette the moment that page uploads. Eager
    // atlas creation here is the TODO in runtime/main.zig in miniature — a
    // binding-created manager would be too late for the first scene preview.
    const atlas_side: u32 = 2048;
    if (renderer.createAtlasManager(atlas_side, atlas_side)) |atlas_handle| {
        behaviors.ctx.atlas_manager = atlas_handle;
        const raw = @intFromPtr(atlas_handle);
        if (raw > 0 and raw - 1 < dawn.atlas_managers.items.len) {
            dawn.atlas_managers.items[raw - 1].onPageUploaded(
                &lighting,
                lighting_driver.Driver.registerCoverageForPage,
            );
        } else {
            log.warn("atlas coverage hook: handle outside the backend's manager list", .{});
        }
    } else {
        log.info("no sprite atlas (headless or no renderer): viewport shadows fall back to rectangles", .{});
    }

    var fader = fade.Fader{};

    var particles = particles_sys.System.init(boot_alloc);
    defer particles.deinit();
    particles.reserve(.{
        .max_particles = 65_536,
        .max_emitters = 256,
        .max_per_emitter = 4096,
    }) catch |err| log.warn("particle pool reserve failed: {s}", .{@errorName(err)});
    // Same discipline as the runtime: `fixed_dt` is the interpolation step the
    // renderer blends with, and `lock` makes an overfull pool DROP instead of
    // allocating inside the frame guard.
    particles.setFixedDt(fixed_dt);
    particles.lock();

    var anim_system = ecs.animation.System.init(boot_alloc);
    defer anim_system.deinit();
    // F9: animation trees (same registry the runtime installs).
    var anim_trees = ecs.animation_tree.Registry.init(boot_alloc);
    defer anim_trees.deinit();
    anim_system.trees = &anim_trees;

    // ── Assets ──────────────────────────────────────────────────────────────
    // The VFS is the single file access point: the manager reads through it
    // instead of touching paths itself, so a project root or a packed archive
    // changes nothing above this line.
    var assets_vfs = assets.VFS.init(
        boot_alloc,
        std.Io.Threaded.global_single_threaded.io(),
        asset_scan.projectRoot(),
        4096,
    ) catch |err| {
        log.err("asset vfs init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer assets_vfs.deinit();
    var assets_registry = assets.AssetManager.init(boot_alloc, asset_slots, asset_budget_bytes, &assets_vfs) catch |err| {
        log.err("asset manager init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer assets_registry.deinit();

    // The `hot_reload` half of `sprite.set_image`. The manager registers each
    // packed path here; the render sink is what writes new pixels into the
    // atlas. Polling happens outside the frame guard, next to the other
    // watchers, because a reload decodes a file and uploads a texture.
    var image_registry = assets.AssetRegistry.init(boot_alloc);
    defer image_registry.deinit();
    var asset_hot = assets.HotReload.init(boot_alloc, std.Io.Threaded.global_single_threaded.io(), &assets_vfs, &image_registry);
    defer asset_hot.deinit();
    var image_sink = render.asset_reload.ImageSink.forRenderer(renderer, &behaviors.ctx.atlas_manager);
    var image_reloader = render.asset_reload.Reloader{ .sink = image_sink.sink() };
    image_reloader.attach(&asset_hot);
    var image_watcher: ?platform.DirectoryWatcher = null;
    if (platform.watchDirectory(boot_alloc, "assets/sprites")) |w| {
        image_watcher = w;
    } else |err| {
        log.info("no image asset watch: {s}", .{@errorName(err)});
    }
    defer if (image_watcher) |*w| w.deinit(boot_alloc);

    // The editor's render bridge: what turns a browser click into pixels.
    // Created AFTER both of its owners exist; the addresses here (`renderer`,
    // `assets_registry`) hold for the whole run, which is what a pointer the
    // editor dereferences every spawn needs to be true.
    var asset_bridge = editor_state.RenderBridge{
        .renderer = &renderer,
        .assets = &assets_registry,
        .atlas = &behaviors.ctx.atlas_manager,
    };
    editor.bridge = &asset_bridge;

    // ── File watchers ───────────────────────────────────────────────────────
    // Polled OUTSIDE the frame guard: reloading decodes, and decoding blocks
    // and allocates. An editor that pays for an artist's save inside the loop it
    // is measuring reports a frame time that no game will ever see.
    var config_watcher: ?platform.FileWatcher = platform.watchFile(boot_alloc, project.config.default_path) catch null;
    defer if (config_watcher) |*w| w.deinit();
    var config_probe_ticks: u32 = 0;

    // The scene file's watcher, for the hot reload. It is re-armed when the
    // open scene changes, so the path it watches is kept here next to it.
    var scene_watcher: ?platform.FileWatcher = null;
    defer if (scene_watcher) |*w| w.deinit();
    var watched_scene_path: [256]u8 = undefined;
    var watched_scene_path_len: usize = 0;
    // inotify is not available everywhere (containers, some network mounts).
    // When watchFile fails, poll the file's mtime every half second instead:
    // hot reload degrades in latency, never in capability.
    var scene_poll_mtime_ns: i128 = 0;
    var scene_poll_ticks: u32 = 0;

    // The parsed config the watcher keeps fresh. Null when there is no
    // `project.config` beside the editor yet, which is a normal way to start a
    // project — not an error.
    var project_config: ?*project.config.Config = project.config.load(boot_alloc, project.config.default_path) catch null;
    defer if (project_config) |c| c.destroy(boot_alloc);
    applyDisplayConfig(&editor, project_config);
    applyPhysicsConfig(&physics_sys, project_config);
    applyGameplayConfig(&lighting, &input_state, &runtime_bindings, project_config);

    // ── M14R Phase 4: EditorContext (full-screen editor chrome) ───────────
    // The centre div in editor.rml is transparent: the scene target shows
    // through it. ImGui still draws the legacy chrome until each panel is
    // ported; both can coexist for one migration window.
    var editor_view: ?rmlui_ui.DocumentView = null;
    var ui: ui_driver.UiDriver = undefined;
    // True OS-level detached dock: its own GLFW window, Dawn target and
    // RmlUI EditorContext. Created only with --detach-window.
    var detached_window: ?platform.Window = null;
    var detached_backend: ?*engine.render.backend_sokol.Backend = null;
    var detached_renderer: ?@TypeOf(renderer) = null;
    var detached_ctx: ?*RmlContext = null;
    var detached_doc: u64 = 0;
    // Code pane: read the first behavior script ONCE at boot, then keep RML text.
    var code_text: [16384:0]u8 = @splat(0);
    // Heap, not stack: 128 slots x 16 KiB x 2 exceeds what is safe to keep on
    // the editor's stack frame.
    const code_cache = try boot_alloc.create([asset_scan.max_entries][16384:0]u8);
    code_cache.* = @splat(@splat(0));
    var code_source: [16384:0]u8 = @splat(0);
    var code_path_buf: [asset_scan.max_name:0]u8 = @splat(0);
    const code_source_cache = try boot_alloc.create([asset_scan.max_entries][16384:0]u8);
    code_source_cache.* = @splat(@splat(0));
    if (project_config) |cfg| {
        if (cfg.scripts.behavior.len != 0) {
            const io = std.Io.Threaded.global_single_threaded.io();
            const behavior_path = cfg.scripts.behavior[0];
            var source = std.Io.Dir.cwd().readFileAlloc(io, behavior_path, boot_alloc, .limited(8192)) catch "";
            if (source.len == 0 and !std.fs.path.isAbsolute(behavior_path)) {
                source = std.Io.Dir.cwd().readFileAlloc(io, std.fmt.allocPrint(boot_alloc, "../{s}", .{behavior_path}) catch behavior_path, boot_alloc, .limited(8192)) catch "";
            }
            const n = @min(source.len, code_source.len - 1);
            @memcpy(code_source[0..n], source[0..n]);
            code_source[n] = 0;
            code_pane.buildCodeMarkup(source, &code_text);
            if (args.demo_code_error) {
                const bad = "local hp = 10\nlocal speed = \nreturn hp\n";
                const bn = @min(bad.len, code_source.len - 1);
                @memcpy(code_source[0..bn], bad[0..bn]);
                code_source[bn] = 0;
                code_pane.buildCodeMarkup(bad, &code_text);
            }
            const cp = @min(cfg.scripts.behavior[0].len, code_path_buf.len - 1);
            @memcpy(code_path_buf[0..cp], cfg.scripts.behavior[0][0..cp]);
            code_path_buf[cp] = 0;
            log.info("ui code pane: {s} ({d} source bytes)", .{ cfg.scripts.behavior[0], n });
        }
    }

    // File explorer entries are cached at boot: no directory I/O in the frame.
    // The scan walks the whole project tree (every file type, skipping build
    // and engine-source folders) and records each file's size and mtime, so
    // the browser and its details footer are pure memory afterwards.
    var file_names: asset_scan.Names = @splat(@splat(0));
    var file_count: usize = 0;
    var file_metas: asset_scan.Metas = @splat(.{});
    var folders: asset_scan.Folders = @splat(@splat(0));
    var folder_count: usize = 0;
    asset_scan.scan(&file_names, &file_count, &file_metas, &folders, &folder_count);
    log.info("file explorer: {d} assets in {d} folders under '{s}'", .{ file_count, folder_count, asset_scan.projectRoot() });
    // Pre-read each script so clicking a file row never does I/O in a frame.
    seedCodeCaches(
        std.Io.Threaded.global_single_threaded.io(),
        &file_names,
        boot_alloc,
        code_cache,
        code_source_cache,
    );

    const editor_ui_context: ?*RmlContext = ember_rmlui_context_create(
        RMLUI_EDITOR_CONTEXT,
        window.fb_width,
        window.fb_height,
    );
    defer ember_rmlui_context_destroy(editor_ui_context);
    if (editor_ui_context) |c| {
        var ui_doc: u64 = 0;
        var path_buf: [256:0]u8 = undefined;
        for ([_][]const u8{
            "src/tools/editor/ui/editor.rml",
            "../src/tools/editor/ui/editor.rml",
            "../../src/tools/editor/ui/editor.rml",
            "./src/tools/editor/ui/editor.rml",
        }) |candidate| {
            const len = @min(candidate.len, path_buf.len - 1);
            @memcpy(path_buf[0..len], candidate[0..len]);
            path_buf[len] = 0;
            ui_doc = ember_rmlui_load_document(c, &path_buf);
            if (ui_doc != 0) break;
        }
        if (ui_doc == 0) {
            log.warn("editor RmlUI shell failed to load", .{});
        } else {
            editor_view = .{ .ctx = @ptrCast(c), .doc = ui_doc };
            ui.init(editor_view.?, &editor, &file_names, &folders, folder_count, &file_metas, code_cache, &code_text, &code_source, code_source_cache, std.mem.sliceTo(code_path_buf[0..], 0));
            loadWeave(&ui, boot_alloc);
            loadShaderGraph(&ui, boot_alloc);
            if (args.demo_menu) editor_view.?.dispatchClick("menu_file");
            if (args.demo_game) editor_view.?.dispatchClick("tab_game");
            if (args.demo_script) {
                editor_view.?.dispatchClick("file_row_0");
                editor_view.?.dispatchClick("tab_script");
                if (args.demo_code_error)
                    code_pane.buildCodeMarkup(std.mem.sliceTo(code_source[0..], 0), &code_text);
            }
            if (args.demo_debug) editor_view.?.dispatchClick("dock_debug");
            if (args.demo_float) editor_view.?.dispatchClick("hierarchy_float");
            if (args.demo_left_tab) editor_view.?.dispatchClick("left_tab_inspector");
            if (args.demo_goto) {
                editor_view.?.dispatchClick("tab_script");
                editor_view.?.setValue("goto_line", "9");
                editor_view.?.dispatchClick("code_goto");
            }
            if (args.demo_collapse) editor_view.?.dispatchClick("head_transform");
            if (args.demo_console_warn) {
                editor_view.?.dispatchClick("dock_console");
                editor_view.?.dispatchClick("console_warn");
            }
            if (args.demo_outliner_physics) editor_view.?.dispatchClick("outliner_physics");
            if (args.demo_console) editor_view.?.dispatchClick("dock_console");
            if (args.demo_rotate) editor_view.?.dispatchClick("tool_rotate");
            if (args.demo_scale) editor_view.?.dispatchClick("tool_scale");
            if (args.demo_search) {
                editor_view.?.setValue("inspector_search", "gravity");
                log.info("ui probe: inspector search -> gravity", .{});
            }
            ember_rmlui_prewarm(c);
            const textures = ember_rmlui_texture_count();
            var id: u32 = 1;
            while (id <= textures) : (id += 1) {
                var w: i32 = 0;
                var h: i32 = 0;
                const pixels = ember_rmlui_texture_pixels(id, &w, &h) orelse continue;
                if (w <= 0 or h <= 0) continue;
                const bytes: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
                renderer.createUiTexture(id, @intCast(w), @intCast(h), pixels[0..bytes]);
            }
            log.info("editor RmlUI shell loaded ({d} atlas texture(s))", .{textures});
            if (args.rmlui_only) {
                log.info("editor chrome: RMLUI-only; ImGui drawing disabled (use --imgui for legacy)", .{});
            }
        }
    }

    if (args.detach_window and has_window) {
        detached_window = platform.Window.create(.{
            .title = "ember - Hierarchy (detached)",
            .width = 420,
            .height = 560,
            .resizable = true,
            .maximized = false,
        }) catch null;
        if (detached_window) |*dw| {
            // Every GLFW window must carry its own Window pointer: the shared
            // platform callbacks dereference it on cursor/focus events.
            platform.setUserPointer(dw.handle, dw);
            const dbackend = engine.render.backend_sokol.Backend.create(
                boot_alloc,
                dw,
                dw.fb_width,
                dw.fb_height,
                .{ .max_sprites = 4_096, .vsync = args.vsync, .smaa = false },
            ) catch null;
            detached_backend = dbackend;
            if (dbackend) |b| {
                detached_renderer = b.renderer();
                detached_ctx = ember_rmlui_context_create(RMLUI_DETACHED_CONTEXT, dw.fb_width, dw.fb_height);
                if (detached_ctx) |dc| {
                    var dpath: [256:0]u8 = undefined;
                    for ([_][]const u8{
                        "src/tools/editor/ui/detached.rml",
                        "../src/tools/editor/ui/detached.rml",
                        "../../src/tools/editor/ui/detached.rml",
                    }) |candidate| {
                        const n = @min(candidate.len, dpath.len - 1);
                        @memcpy(dpath[0..n], candidate[0..n]);
                        dpath[n] = 0;
                        detached_doc = ember_rmlui_load_document(dc, &dpath);
                        if (detached_doc != 0) break;
                    }
                    if (detached_doc != 0) {
                        ember_rmlui_prewarm(dc);
                        const tex = ember_rmlui_texture_count();
                        var tid: u32 = 1;
                        while (tid <= tex) : (tid += 1) {
                            var w: i32 = 0;
                            var h: i32 = 0;
                            const pixels = ember_rmlui_texture_pixels(tid, &w, &h) orelse continue;
                            if (w <= 0 or h <= 0) continue;
                            const bytes: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
                            detached_renderer.?.createUiTexture(tid, @intCast(w), @intCast(h), pixels[0..bytes]);
                        }
                        detached_renderer.?.setUiSource(.{
                            .ctx = @ptrCast(dc),
                            .command_count = rmluiCommandCount,
                            .command_data = rmluiCommandData,
                            .vertex_count = rmluiVertexCount,
                            .vertex_data = rmluiVertexData,
                        });
                        log.info("detached dock: second GLFW window + RmlUI context ready ({d} draws)", .{
                            ember_rmlui_draw_count(dc),
                        });
                    } else log.warn("detached dock document failed to load", .{});
                }
            }
        }
    }

    // The script flow edits the project's behaviour table, so the editor holds
    // the same config the runtime reads (and not a copy). A config created by
    // the first script lands on this pointer in `preFrame`.
    editor.project_config = project_config;

    // The game clock: the global time scale. Owned here and published BEFORE
    // any script starts, exactly like the runtime — a global's `start()` that
    // calls `time.delta()` must not get the "no clock" zero answer.
    var game_time = core.loop.GameTime.init(fixed_dt);
    behaviors.ctx.time = &game_time;

    // M8: the mixer, built from the same section the runtime reads. A missing
    // device is a warning and a null context, not a dead editor.
    const audio_section: project.config.Audio = if (project_config) |c| c.audio else .{};
    const audio_system: ?*engine.audio.Audio = script_contexts.createAudio(boot_alloc, audio_section);
    defer if (audio_system) |sys| sys.destroy();
    // The mixer panel borrows this exact system. Like the asset browser's owner
    // pointer, it is set here rather than in `init`, which returns a copy.
    editor.audio.audio = audio_system;
    editor.audio.config = project_config;

    // Publish EVERY system the editor owns to Lua in one call, BEFORE any
    // global script's `start()` runs — the runtime publishes audio/physics/
    // lighting first for exactly this reason. `Behaviors.init` owns the other
    // five fields (machines, tweens, spatial, globals, actor hooks); the clock
    // is published a few lines below, before the first frame.
    contexts.publish(&behaviors.ctx, .{
        .renderer = &renderer,
        .physics = &physics_sys,
        .physics_debug = &physics_debug,
        .assets = &assets_registry,
        .hot_reload = &asset_hot,
        .lighting = &lighting,
        .fader = &fader,
        .particles = &particles,
        .animations = &anim_system,
        .anim_trees = &anim_trees,
        .saves = &save_manager,
        .tilemap = &tile_store.backend,
        .nav = &nav_grid,
        .audio = audio_system,
    });

    // ── Behaviour scripts from the config ────────────────────────────────
    // The `scripts { behavior "..." }` list, in the same order the runtime
    // loads it. The ORDER IS THE ID: `setBehaviorId(i + 1, ...)` is what makes
    // an entity's `Script {script: N}` meaningful, and without this block the
    // editor attached components the Play loop could never resolve.
    if (project_config) |c| {
        for (c.scripts.behavior, 0..) |path, i| {
            const io = std.Io.Threaded.global_single_threaded.io();
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, boot_alloc, .limited(assets.script_asset.default_max_bytes)) catch {
                log.warn("behavior script '{s}': file not found, skipping it", .{path});
                continue;
            };
            defer boot_alloc.free(bytes);
            const v = assets.script_asset.validate(bytes, assets.script_asset.default_max_bytes) catch |err| {
                log.warn("behavior script '{s}' rejected ({s}), skipping it", .{ path, @errorName(err) });
                continue;
            };
            const id = behaviors.load(path, v.source) catch |err| {
                log.warn("behavior script '{s}' failed to compile ({s})", .{ path, @errorName(err) });
                continue;
            };
            behaviors.setBehaviorId(@intCast(i + 1), id);
        }
        // Blueprints append after the Lua list with the same numbering the
        // runtime uses (config count + filename order), so Play-in-editor
        // and the exported game resolve `Script {script: N}` identically.
        {
            const root = asset_scan.projectRoot();
            var dir_buf: [512]u8 = undefined;
            const bp_dir: []const u8 = if (root.len > 0)
                (std.fmt.bufPrint(&dir_buf, "{s}/blueprints", .{root}) catch "blueprints")
            else
                "blueprints";
            _ = script.weave.loadBlueprintBehaviors(&behaviors, boot_alloc, bp_dir, @intCast(c.scripts.behavior.len + 1));
        }
        if (behaviors.behaviorCount() != 0) {
            log.info("behaviors: {d} script(s) declared", .{behaviors.behaviorCount()});
        }
    }

    // ── Global scripts from the config ───────────────────────────────────
    // The `scripts { global "..." }` section, mounted before the first frame
    // exactly like the runtime mounts them. Same one-file-one-try policy: a
    // bad path is a logged skip, not a dead editor.
    if (project_config) |c| {
        for (c.scripts.global) |path| {
            const io = std.Io.Threaded.global_single_threaded.io();
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, boot_alloc, .limited(assets.script_asset.default_max_bytes)) catch {
                log.warn("global script '{s}': file not found, skipping it", .{path});
                continue;
            };
            defer boot_alloc.free(bytes);
            const v = assets.script_asset.validate(bytes, assets.script_asset.default_max_bytes) catch |err| {
                log.warn("global script '{s}' rejected ({s}), skipping it", .{ path, @errorName(err) });
                continue;
            };
            const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
            const id = behaviors.loadGlobal(name, v.source) catch |err| {
                log.warn("global script '{s}' failed to compile ({s})", .{ path, @errorName(err) });
                continue;
            };
            behaviors.attachGlobal(id) catch |err| {
                log.warn("global script '{s}' failed to mount ({s})", .{ path, @errorName(err) });
            };
        }
        // Idempotent: any already-started actors are skipped; the globals just
        // mounted are the only ones whose `start` runs here.
        behaviors.startAll();
    }

    // ── Frame loop ──────────────────────────────────────────────────────────
    var loop = core.loop.FixedLoop.init(fixed_dt);
    // Debugger watch state for the breakpoint armed in the Debug dock.
    var bp_last_pos: ?ecs.components.Vec2 = null;
    // The editor's Play/Stop/Step is a SEPARATE switch from the game clock:
    // it decides whether the world runs at all, while the clock's scale decides
    // how fast it runs when it does.
    var limiter = core.loop.FrameLimiter.init(60, false);
    var view_w: f32 = @floatFromInt(window.fb_width);
    var view_h: f32 = @floatFromInt(window.fb_height);

    // Timer bridge for script timers.
    const timer_bridge = ecs.timer.SignalBridge{
        .ctx = &behaviors,
        .dispatch = struct {
            fn fire(ctx: ?*anyopaque, name: []const u8) void {
                const b: *script.Behaviors = @ptrCast(@alignCast(ctx.?));
                b.dispatchSignal(name);
            }
        }.fire,
    };

    var last_ns = core.time.monotonicNs();
    // Tiles the TileMap panel pushed on the last frame.
    var tiles_pushed: usize = 0;

    // ── Content browser file watch ─────────────────────────────────────────
    // One inotify watch on the folder the browser is showing: an external save
    // (another editor, a git checkout) queues a rescan instead of polling the
    // disk every frame. It follows the OPEN folder and is re-armed whenever
    // that changes, because a directory watch is not recursive.
    var browser_watcher: ?platform.DirectoryWatcher = null;
    defer if (browser_watcher) |*w| w.deinit(boot_alloc);
    var browser_watch_path: [300:0]u8 = @splat(0);
    var browser_watch_len: usize = 0;

    while (true) {
        // Frame limiter
        const pacing = limiter.wait(core.time.monotonicNs());
        limiter.sleep(pacing.wait_ns);
        if (has_window) {
            window.poll();
            if (window.shouldClose()) break;
            // Last line of defence for "the cursor disappeared": a compositor
            // can drop the OS pointer without a focus/enter callback, and this
            // editor has no ImGui platform backend to draw a replacement.
            // GLFW treats a repeated assignment as a no-op, so this is safe
            // and cheap. showCursor() also falls back to the platform default
            // arrow if glfwCreateStandardCursor returns null.
            window.showCursor();
        }
        // Input is driven BEFORE the fixed steps: a behavior's `fixed_update`
        // must read the keys pressed this frame, not the ones from last frame.
        input_state.beginFrame();
        if (has_window) {
            input_state.driveAll(
                runtime_bindings.bindings,
                editorKeyIsDown,
                editorKeyWasPressed,
                editorJoyIsDown,
                editorJoyWasPressed,
                @ptrCast(&window.input),
            );
        }

        // RmlUI gets the SAME input snapshot the game just consumed. Feeding it
        // here (before picking and before the queued edits drain) means a click
        // on a panel never also picks an actor behind it, and a typed character
        // goes to exactly one owner: the focused input or the Lua code pane.
        var over_ui: bool = false;
        if (has_window and editor_view != null) {
            ui.pumpInput(&window.input);
            over_ui = ui.pointer_over_ui;
            applyScriptShortcuts(&editor, &window.input, &ui);
            if (!ui.keyboardCaptured()) applyEditorShortcuts(&editor, &window.input, &ui);
        }

        // Resize handling
        if (has_window) {
            const fb = window.framebufferSize();
            if (window.resized or target.width != fb.w or target.height != fb.h) {
                window.resized = false;
                renderer.resize(fb.w, fb.h);
                ember_rmlui_context_resize(editor_ui_context, fb.w, fb.h);
                target = renderer.createOffscreenTarget(fb.w, fb.h);
                view_w = @floatFromInt(fb.w);
                view_h = @floatFromInt(fb.h);
            }
        }

        // Project config hot-reload
        if (config_watcher) |*w| {
            if (w.poll()) |changed| {
                if (changed) {
                    log.info("project.config changed, reloading...", .{});
                    if (project_config) |c| {
                        c.reload(boot_alloc, project.config.default_path) catch |err| {
                            log.warn("project.config reload failed: {s}", .{@errorName(err)});
                        };
                    }
                    applyDisplayConfig(&editor, project_config);
                    applyPhysicsConfig(&physics_sys, project_config);
                    applyGameplayConfig(&lighting, &input_state, &runtime_bindings, project_config);
                }
            } else |err| {
                log.warn("file watcher error: {s}", .{@errorName(err)});
            }
        }

        // A project.config created AFTER the editor started used to stay
        // invisible: load and watch were both one-shot at boot. Probe every
        // half second until it appears, then arm the watcher normally.
        if (project_config == null) {
            config_probe_ticks +%= 1;
            if (config_probe_ticks % 30 == 0) {
                if (project.config.load(boot_alloc, project.config.default_path)) |cfg| {
                    project_config = cfg;
                    applyDisplayConfig(&editor, cfg);
                    applyPhysicsConfig(&physics_sys, cfg);
                    applyGameplayConfig(&lighting, &input_state, &runtime_bindings, cfg);
                    if (config_watcher) |*w| w.deinit();
                    config_watcher = platform.watchFile(boot_alloc, project.config.default_path) catch null;
                    log.info("project.config appeared after boot — loaded", .{});
                } else |_| {}
            }
        }

        // M6: image asset reload. Same placement as the config poll: decoding
        // a PNG and uploading a texture belong OUTSIDE the frame guard.
        if (image_watcher) |*w| reloadChangedImages(&asset_hot, w);

        // ── Scene hot-reload ────────────────────────────────────────────────
        //
        // The scene file is watched so a change made OUTSIDE the editor (a
        // merge, a generator, a second instance) is noticed instead of being
        // silently overwritten by the next save.
        //
        // The editor does not reload on the spot: a reload replaces the world,
        // and the user may have unsaved work. The change is recorded, the
        // console says so, and File → Reload takes it.
        //
        // The watcher is polled OUTSIDE the frame guard (a poll is a syscall,
        // and the frame may not do work that blocks) and the reload itself is
        // a queued act, because replacing a world allocates.
        if (editor.hot_reload_enabled) {
            // The watched path follows the open scene: opening another file
            // means watching another file.
            const watched = editor.scenePath();
            if (!std.mem.eql(u8, watched, watched_scene_path[0..watched_scene_path_len])) {
                if (scene_watcher) |*old| old.deinit();
                scene_watcher = platform.watchFile(boot_alloc, watched) catch |err| blk: {
                    log.info("no kernel watch for {s} ({s}) — polling every 30 frames", .{ watched, @errorName(err) });
                    break :blk null;
                };
                @memcpy(watched_scene_path[0..watched.len], watched);
                watched_scene_path_len = watched.len;
                scene_poll_mtime_ns = 0; // establish a fresh baseline for the new file
            }
            if (scene_watcher == null) {
                // No kernel watch: stat every 30 frames. This runs in preFrame,
                // outside the no-I/O guard, and one stat per half second is
                // cheaper than losing hot reload entirely.
                scene_poll_ticks +%= 1;
                if (scene_poll_ticks % 30 == 0) {
                    const io = std.Io.Threaded.global_single_threaded.io();
                    if (std.Io.Dir.cwd().statFile(io, watched, .{})) |st| {
                        if (scene_poll_mtime_ns == 0) scene_poll_mtime_ns = st.mtime.nanoseconds;
                        if (st.mtime.nanoseconds != scene_poll_mtime_ns) {
                            scene_poll_mtime_ns = st.mtime.nanoseconds;
                            if (st.mtime.nanoseconds != editor.scene_mtime_ns) editor.notifySceneChanged();
                        }
                    } else |_| {}
                }
            }
            if (scene_watcher) |*w| {
                if (w.poll()) |changed| {
                    if (changed) {
                        // The editor's own save also trips the watcher. The
                        // mtime check is what tells the two apart: the editor
                        // records the mtime when it saves, and a change to a
                        // DIFFERENT mtime is somebody else.
                        const io = std.Io.Threaded.global_single_threaded.io();
                        const st = std.Io.Dir.cwd().statFile(io, watched, .{}) catch {
                            continue;
                        };
                        if (st.mtime.nanoseconds != editor.scene_mtime_ns) {
                            editor.notifySceneChanged();
                        }
                    }
                } else |err| {
                    log.warn("scene watcher error: {s}", .{@errorName(err)});
                }
            }
        }

        // The layout, and with it the region the scene is drawn in.
        //
        // The layout is computed HERE, before the frame, and not inside the
        // shell's draw: the camera shows the viewport's rectangle and the
        // pointer is measured from that rectangle's origin, so both need the
        // numbers before the pointer is read. The shell draws the same
        // numbers (it is handed them), which is what keeps the docks and the
        // viewport from disagreeing about where the scene is.
        const geom = layout_rmlui.layout(&editor, view_w, view_h);
        editor.viewport.region = .{ .x = geom.center_x, .y = geom.y0 + geom.view_tabs_h, .w = geom.center_w, .h = @max(geom.center_h - geom.view_tabs_h, 1) };

        // The camera, and the lighting mask sized for it.
        //
        // BOTH of these allocate — the mask, the SDF, the EDT scratch — and both
        // must run before `tracker.beginFrame` below, which panics on any
        // allocation outside the frame arena. Putting them inside the frame is
        // how the editor used to die on its second frame with a 4 MiB
        // allocation complaint that pointed at lighting rather than at the
        // ordering mistake that caused it.
        const camera_view: ?ecs.camera.View = editor.viewport.cameraView(view_w, view_h);
        const fb_w: u32 = if (has_window) window.framebufferSize().w else @intFromFloat(view_w);
        const fb_h: u32 = if (has_window) window.framebufferSize().h else @intFromFloat(view_h);
        lighting.resize(lighting_driver.Driver.viewFor(camera_view, fb_w, fb_h)) catch |err| log.warn("lighting mask resize failed: {s}", .{@errorName(err)});

        // The toolbar writes the reactive store while ImGui is drew, so this
        // read sees the LAST frame's value — one frame of latency, which is what
        // a checkbox in a rendered toolbar has and what makes the value stable
        // for the whole frame that follows.
        const overlay = args.physics_debug;

        // M15 collision overlay: collect the collider quads HERE, next to the
        // lighting resize and for the same reason. `collect` reads the physics
        // world's live transforms (so a fast body does not ghost by one step)
        // and its buffer can grow, which is exactly what `tracker.beginFrame`
        // below forbids inside the frame. The quads are pushed into the 2D
        // batcher further down, where pushing costs no allocation at all.
        if (overlay) {
            physics_debug.collect(world, physics_sys.getWorld());
        }

        // The code pane's frame work is the one part of the overlay that
        // ALLOCATES: an edit re-lexes the document, and applying the pane's
        // pending requests grows its undo stack. It runs here, ahead of the
        // guard, and the `draw` inside the frame only reads the cache this
        // warmed. Re-lexing inside the guard is how the editor died on its
        // first keystroke with "allocation of 132 bytes outside the frame".
        // The Lua buffer is NOT the whole window's keyboard. Typing in the
        // command palette, a rename box, Save As or the console used to edit
        // the open document too, because the pane got raw input regardless of
        // workspace or ImGui's capture flags.
        if (editor.workspace == .script) {
            // Route typing to the half under the pointer. The divider was
            // published by last frame's draw, so this is immediate, not a
            // one-frame-late reaction to a click.
            if (editor.split) {
                editor.split_side = if (window.input.mouse.x >= editor.split_divider_x) .right else .left;
            }
            if (editor.inputPane()) |active_pane| {
                if (has_window) {
                    active_pane.handleInput(&window.input);
                    active_pane.handleText(&window.input);
                }
                active_pane.applyRequests();
                _ = active_pane.tokens() catch {};
            }
            // The unfocused half still needs its diagnostics and outline kept
            // in sync — its draw reads the same cache the focused half writes.
            if (editor.split) {
                const other_i = if (editor.split_side == .right) editor.split_left else editor.split_right;
                if (editor.pane_slots[@min(other_i, editor.pane_count - 1)]) |p| {
                    p.applyRequests();
                    _ = p.tokens() catch {};
                }
            }
        }

        // ── TileMap brush, OUTSIDE the frame ───────────────────────────────
        //
        // Painting can create a chunk, and a chunk is an append — an
        // allocation, which the guard below forbids. So the brush runs here
        // and only the resulting quads are pushed inside the frame. It owns
        // left-click only while the Tiles tool is up: the cursor tool's
        // picking and gizmos share the same button and must not paint.
        if (has_window and camera_view != null and
            editor.workspace == .scene and editor.viewport.tool == .tile)
        {
            const m = window.input.mouse;
            // The brush belongs to the VIEWPORT, so the pointer has to be
            // over the viewport: a click on the console is not a tile.
            const inside = editor.viewport.region.contains(.{ .x = m.x, .y = m.y });
            const world_pos = camera_view.?.targetToWorld(.{ .x = m.x, .y = m.y });
            const tx: i32 = @intFromFloat(@floor(world_pos.x / tilemap.tile_size));
            const ty: i32 = @intFromFloat(@floor(world_pos.y / tilemap.tile_size));
            tilemap.hover = .{ tx, ty };

            if (m.buttons[0] and inside) {
                if (tilemap.drag_anchor == null) {
                    tilemap.drag_anchor = .{ tx, ty };
                    switch (tilemap.brush) {
                        .pencil, .eraser, .flood_fill, .picker => tilemap.paintAt(tx, ty, true) catch {},
                        else => {},
                    }
                } else switch (tilemap.brush) {
                    .pencil, .eraser => tilemap.paintAt(tx, ty, true) catch {},
                    else => {},
                }
            } else if (tilemap.drag_anchor != null) {
                // Released: a rectangle commits once, on the release edge.
                switch (tilemap.brush) {
                    .rect_fill, .rect_outline => tilemap.paintAt(tx, ty, true) catch {},
                    else => {},
                }
                tilemap.drag_anchor = null;
            }
        }

        // ── Viewport interaction ───────────────────────────────────────────
        //
        // The cursor tool's picking and gizmo drags. Pointer reads here, and
        // writes through the queued set — which preFrame below turns into
        // world state the render this very frame will show. A drag that
        // started in the scene follows the pointer even over the docks, so
        // everything above stays the authority it claims to be.
        // The Game tab is a VIEW, not an editing surface: no picking, no
        // marquee, no gizmo drag. The scene still renders through the same
        // camera, but the editor's hands are off it.
        if (has_window and editor.workspace != .game and editor.workspace != .curve and editor.workspace != .audio) {
            editor.viewport.update(&editor, window.input.mouse, false, fb_w, fb_h);
        }

        // The OS pointer mirrors what the gesture will do. A drag keeps its
        // cursor even when the pointer wanders over a dock — the gesture is
        // still live, and changing shape would say it had ended.
        if (has_window) {
            const scene_gesture = editor.workspace == .scene and
                (!over_ui or editor.viewport.grabbed != .none);
            if (scene_gesture and editor.viewport.tool == .cursor) {
                window.setCursor(switch (editor.viewport.cursorHint()) {
                    .arrow => .arrow,
                    .move => .hand,
                    .axis_x => .resize_h,
                    .axis_y => .resize_v,
                    .rotate => .crosshair,
                    .scale => .crosshair,
                });
            } else if (scene_gesture and editor.viewport.tool == .tile) {
                window.setCursor(.crosshair);
            } else {
                window.setCursor(.arrow);
            }
        }

        // A completed gizmo drag moved collider hosts while the simulation was
        // not stepping them: the physics overlay and the bodies must follow
        // the transform, not trail it. Playing worlds step on their own.
        // Same tool hygiene: the tile hover marker is a Tiles-tool thing.
        if (editor.viewport.takeEdited() and editor.play == .stopped) physics_dirty = true;
        if (editor.viewport.tool != .tile) tilemap.hover = null;

        // ── Editor pre-frame (queued edits, asset refresh, scene replace) ─────
        editor.preFrame();
        if (editor.should_quit) break;
        // New Project lands here, on the safe side of preFrame: the files are
        // already written and the Result is by value. No chdir — every other
        // path in the editor (assets, layout, watchers) is cwd-relative, so
        // only the pointers and the open scene move to the new project root.
        if (editor.takeNewProject()) |created| {
            if (project_config) |old| old.destroy(boot_alloc);
            project_config = project.config.load(boot_alloc, created.configSlice()) catch null;
            editor.project_config = project_config;
            applyDisplayConfig(&editor, project_config);
            applyPhysicsConfig(&physics_sys, project_config);
            applyGameplayConfig(&lighting, &input_state, &runtime_bindings, project_config);
            if (config_watcher) |*w| w.deinit();
            config_watcher = if (project_config != null)
                platform.watchFile(boot_alloc, project.config.default_path) catch null
            else
                null;
            editor.setSceneFile(created.sceneSlice());
            editor.requestOpen(); // the same queued path the File menu uses
            log.info("switched to project {s}", .{created.dirSlice()});
        }

        // A document opened THIS frame (Project double-click, Quick Open, the
        // Open menu) is loaded inside preFrame — AFTER the warm above. Its
        // token cache is still empty, and drawContents only reads cached
        // tokens. Re-lexing inside the guard below is the exact SIGABRT that
        // used to kill the editor when a script was opened. Warm every live
        // slot here, still outside the guard: an unchanged document costs one
        // integer compare, so this is not a per-frame lex.
        // Only the first `pane_count` slots are INITIALISED. `setPanePool`
        // points all eight slots into the pool, so iterating the whole array
        // would call tokens() on raw, never-inited Panes — another SIGABRT,
        // this time from a garbage token buffer.
        if (editor.workspace == .script) {
            var slot_i: usize = 0;
            while (slot_i < @min(editor.pane_count, editor.pane_slots.len)) : (slot_i += 1) {
                if (editor.pane_slots[slot_i]) |p| _ = p.tokens() catch {};
            }
        }
        // A structural edit (spawn, undo, a tile painted into a new entity) OR
        // an inspector edit to Transform/RigidBody/Collider/Layers means new
        // bodies. Both flags are consumed AFTER preFrame, where queued edits
        // land; rebuilding earlier left the solver a frame behind the panel.
        const entity_count = world.entityCount();
        if (entity_count != last_entity_count) {
            last_entity_count = entity_count;
            physics_dirty = true;
        }
        if (editor.world_geometry_dirty) {
            editor.world_geometry_dirty = false;
            physics_dirty = true;
        }
        if (physics_dirty) {
            physics_dirty = false;
            physics_sys.syncLoad(world);
            // The navigation grid is a SNAPSHOT of the colliders a script's
            // `ai.*` queries. A gizmo drag or a painted wall changes it, and a
            // rebuild allocates — hence here, not inside the guard.
            nav_grid.rebuild(world) catch |err| log.warn("navigation rebuild failed: {s}", .{@errorName(err)});
        }

        if (editor.takeSceneReplaced()) {
            physics_dirty = true;
            // `zson.replace` rebuilt the world in place: the layer actor the
            // panel painted is a NEW entity. Rebind WITHOUT reloading — unsaved
            // tiles must survive the Play snapshot/restore as well as Open.
            tilemap.rebind(world, editor.scenePath());
            // A new scene is a new set of contents: the viewport frames them
            // again, unless the user has already taken the camera somewhere
            // of their own.
            if (!editor.viewport.camera_touched) editor.viewport.needs_frame = true;
        }

        // ── Autosave ───────────────────────────────────────────────────────
        //
        // The TIMER runs here (it is a float, no allocation) and the WRITE is
        // queued: encoding a world allocates megabytes, and the frame's
        // allocation guard forbids that inside the frame. The queued act runs
        // in the next `preFrame`, on the safe side.
        _ = editor.tickAutosave(editor.frame_dt);

        // The editor's mixer is a preview surface: it needs the same clock and
        // event drain as the runtime, or streaming sounds stall and the event
        // ring fills with drops. Both run BEFORE the no-allocation guard.
        if (audio_system) |sys| {
            sys.beginFrame(frame_count);
            sys.drainEvents(.{ .ctx = &editor, .fire = audioEventToConsole });
            // The runtime tracks the camera; the editor's viewport is its
            // "ears". Without this, pan/attenuation use a listener stuck at 0.
            if (camera_view) |v| sys.setListener(v.cx, v.cy, 0);
        }

        // The lighting driver's world walk grows its scratch arrays; that is
        // load-time-class work and must happen BEFORE the no-allocation guard.
        // The render call below only uploads what this prepared.
        lighting.update(world, @intCast(core.time.monotonicNs()));

        // ── Content browser watch: refresh on an external change ──────────
        // The watch follows the open folder; the rescan is queued and drained
        // just below, outside the frame guard, like every other file op.
        if (editor_view != null and ui.dock == .project) {
            const folder = ui.currentFolder();
            const root = asset_scan.projectRoot();
            var want_buf: [300]u8 = undefined;
            const want = std.fmt.bufPrint(&want_buf, "{s}{s}{s}", .{
                root,
                if (root.len == 0 or folder.len == 0) "" else "/",
                folder,
            }) catch "";
            const watch_target = if (want.len == 0) "." else want;
            if (browser_watch_len != watch_target.len or
                !std.mem.eql(u8, browser_watch_path[0..browser_watch_len], watch_target))
            {
                if (browser_watcher) |*w| w.deinit(boot_alloc);
                browser_watcher = null;
                browser_watch_len = watch_target.len;
                @memcpy(browser_watch_path[0..watch_target.len], watch_target);
                browser_watch_path[watch_target.len] = 0;
                browser_watcher = platform.watchDirectory(boot_alloc, watch_target) catch null;
            }
            if (browser_watcher) |*w| {
                var names: [16][]const u8 = undefined;
                if (w.pollNames(&names) > 0) ui.requestRefresh();
            }
        } else if (browser_watcher) |*w| {
            w.deinit(boot_alloc);
            browser_watcher = null;
            browser_watch_len = 0;
        }
        if (editor_view != null) {
            if (ui.bp_reload_pending) {
                ui.bp_reload_pending = false;
                loadWeave(&ui, boot_alloc);
            }
            if (ui.sh_reload_pending) {
                ui.sh_reload_pending = false;
                loadShaderGraph(&ui, boot_alloc);
            }
            if (ui.bp_op_pending) {
                ui.bp_op_pending = false;
                applyGraphOp(&ui, true, boot_alloc);
            }
            if (ui.sh_op_pending) {
                ui.sh_op_pending = false;
                applyGraphOp(&ui, false, boot_alloc);
            }
            if (ui.bp_drag.persist_pending) {
                ui.bp_drag.persist_pending = false;
                persistGraphNode(&ui, true, boot_alloc);
            }
            if (ui.sh_drag.persist_pending) {
                ui.sh_drag.persist_pending = false;
                persistGraphNode(&ui, false, boot_alloc);
            }
            flushScriptEdit(&ui, &code_source, &code_text, code_cache, code_source_cache);
            flushFileOps(&ui, boot_alloc, &file_names, &file_count, &file_metas, &folders, &folder_count, code_cache, code_source_cache);
        }
        if (args.ui_probe_script and editor_view != null and frame_count == 2) {
            const view = editor_view.?;
            if (ui.selectScript("ui_probe.lua")) {
                view.dispatchClick("tab_script");
                view.dispatchClick("code_edit");
                view.setValue("code_editor", "-- edited by the RmlUI script probe\nlocal M = {}\nreturn M\n");
                view.dispatch("code_editor", "change");
                log.info("ui probe: script edit queued from DOM textarea", .{});
            }
        }
        if (args.ui_probe_script and editor_view != null and frame_count == 4) {
            log.info("ui probe: saved script head -> {s}", .{
                std.mem.sliceTo(code_source[0..], 0)[0..@min(std.mem.indexOfScalar(u8, &code_source, 0) orelse 0, 38)],
            });
        }

        // The full-control probe fires DOM clicks whose handlers allocate
        // (queued acts, path buffers): it runs HERE, before the guard arms,
        // against the previous frame's synced DOM. Inside the frame it
        // panicked on the tracker like any other boot-allocator use.
        if (args.ui_probe_all and editor_view != null and frame_count == 2) {
            const before = editor.layout.left;
            ui.probeAll();
            log.info("ui probe ALL: {d} controls fired; workspace={s} dock={s} filter={s} floating={} selected={} panels={}{}{}{} left {d:.0}->{d:.0}", .{
                ui_driver.action_count - 2,
                @tagName(editor.workspace),
                @tagName(ui.dock),
                std.mem.sliceTo(&ui.current_folder, 0),
                ui.floating_hierarchy,
                editor.selection != null,
                @intFromBool(editor.panels.hierarchy),
                @intFromBool(editor.panels.inspector),
                @intFromBool(editor.panels.assets),
                @intFromBool(editor.panels.console),
                before,
                editor.layout.left,
            });
        }

        // ── The allocation-guarded frame ───────────────────────────────────
        tracker.beginFrame(); // from here on: no allocations outside the arena
        world.lockAllocs(); // ECS growth/query-cache rebuilds defer to unlockAllocs
        frame_arena.beginFrame();

        // Real elapsed wall time, measured on the engine's own clock so the
        // simulation shares its notion of "now" with the profiler. The limiter's
        // wait is deliberately included: a fixed-step accumulator consumes wall
        // time, not "time we were not sleeping".
        const now_ns = core.time.monotonicNs();
        const frame_ns = now_ns - last_ns;
        last_ns = now_ns;
        const real_dt: f32 = @as(f32, @floatFromInt(frame_ns)) / std.time.ns_per_s;
        // The status bar reads the same number the simulation does, so "60 fps"
        // in the corner and the fixed-step accumulator cannot disagree.
        editor.frame_dt = real_dt;
        // The curve preview runs on wall-clock time, outside the allocation
        // guard and before the shell draws the curve field.
        editor.curve_panel.update(real_dt);
        const steps = loop.addTime(game_time.beginFrame(real_dt));

        // ── Editor overlay ─────────────────────────────────────────────────
        // ONE call: the shell owns every panel, including the code pane and the
        // tilemap tool. Drawing them here as well is what used to put two
        // copies of each window on screen.
        if (!args.rmlui_only) {}

        // The viewport used to carry a floating HUD with a SECOND toolbar. It
        // was an ImGui window sitting over the scene, so it swallowed the
        // pointer and made the scene feel "captured" even when the user was
        // nowhere near a button. All tools live in the main toolbar now; the
        // viewport is left alone so picking and gizmos get every click.

        // ── Fixed-step simulation ──────────────────────────────────────────
        // The Play menu is not decoration: stopped means the world does not
        // move, paused means exactly the steps the user asked for with Step.
        // The accumulator's leftover time is kept either way, so resuming does
        // not replay the pause as a burst.
        var steps_to_run = steps;
        switch (editor.play) {
            .stopped => steps_to_run = 0,
            .paused => steps_to_run = if (editor.takeStep()) 1 else 0,
            .playing => {},
        }
        var s: u32 = 0;
        while (s < steps_to_run) : (s += 1) {
            // The interpolation snapshot, first: `prev_*` is what the renderer
            // blends from, so it must be captured before anything writes a
            // transform this tick.
            world.captureTransforms();
            // The SAME order as the runtime. A different order in the editor
            // made timers fire a tick late and let the solver overwrite root
            // motion — Play-in-editor was playing a different game.
            ecs.timer.tick(world, fixed_dt, timer_bridge);
            anim_system.update(world, fixed_dt, timer_bridge);
            behaviors.tickTweens(fixed_dt);
            if (!script.debug.paused) behaviors.fixedUpdate(fixed_dt);
            // One press, one fixed step: extra catch-up steps must not see the
            // same edge (and fire a jump twice on a hitch).
            input_state.clearPressed();
            particles.fixedUpdate(world, fixed_dt);
            tilemap_physics.sync(world, &tile_store.backend, physics_sys.getWorld());
            _ = physics_sys.step(world, fixed_dt);
            // Root motion is LAST: a solver or behavior that wrote Transform
            // this tick must not overwrite the clip's baked displacement.
            anim_system.applyRootMotion(world, fixed_dt);
        }
        // Breakpoint: a real pause on the first fixed step that moves the
        // watched actor. The line number is the designer's annotation from the
        // Debug dock; the WATCH is the actual entity's Transform.
        if (editor_view != null) {
            if (ui.breakpoint) |watched| {
                if (world.get(watched, ecs.components.Transform)) |t| {
                    const now = t.position;
                    if (bp_last_pos) |prev| {
                        if (editor.play == .playing and
                            (@abs(now.x - prev.x) > 0.0001 or @abs(now.y - prev.y) > 0.0001))
                        {
                            editor.togglePlay();
                            log.info("debugger: breakpoint hit on line {d}", .{ui.breakpoint_line});
                        }
                    }
                    bp_last_pos = now;
                }
            } else bp_last_pos = null;
        }

        // The parent chains are DERIVED data: nothing refreshed them, so
        // Actor.worldPosition() read uninitialised scratch and "Set Parent"
        // changed nothing on screen. Resolve after the last transform write.
        if (steps_to_run > 0) world.hierarchy.resolve(world);
        // The activity tiers are distance-based: the editor's focus used to
        // stay at the origin, so a scene away from it tiered everything as far.
        physics_sys.setFocus(if (camera_view) |v|
            .{ .x = v.cx, .y = v.cy }
        else
            .{ .x = 0, .y = 0 });
        // A spawn+despawn inside one frame left a body for an actor that no
        // longer exists; the solver kept falling it forever.
        physics_sys.sweepDead(world);

        // ── Variable-step ──────────────────────────────────────────────────
        // The fixed steps consumed the frame's edge; re-assert it so a
        // behavior's `update` sees the same press as its `fixed_update`.
        if (has_window) {
            input_state.restoreEdges(runtime_bindings.bindings, editorKeyWasPressed, editorJoyWasPressed, @ptrCast(&window.input));
        }
        // The SCALED delta, the same one the accumulator got: a script must
        // not move faster than the world it is in.
        if (editor.simulationEnabled() and !script.debug.paused) behaviors.update(game_time.delta);
        behaviors.sweepDestroyed();
        behaviors.vm.gcStep();
        particles.beginFrame();
        // The 2D batcher is per-frame state: without this reset `count`,
        // `layers` and the monotonic flags survive into the next frame, so the
        // scene slowly turns into the union of every frame ever drawn.
        r2d.beginFrame();
        world.signals.drain();

        // ── Render ─────────────────────────────────────────────────────────
        renderer.beginFrame();
        if (has_window) renderer.acquireSurface();

        // The scene must be OPEN before anything is drawn into it. The Dawn
        // backend's sprite emitter returns early when no scene is active, so an
        // editor that skipped this compiled, ran, and showed a black window
        // with zero draw calls — no error anywhere to point at the omission.
        renderer.beginScene(target, sceneCamera(camera_view, fb_w, fb_h));

        // The editor grid: layer 0, pushed FIRST — the batcher's stable sort
        // keeps insertion order inside a layer, so the grid sits under every
        // sprite drawn after it, on the same single-pass instance stream.
        editor.viewport.pushUnderlay(&r2d);

        // M9: the CPU particles have been simulated all frame but were NEVER
        // collected, so a `particles.burst` from a behavior was invisible.
        // Collect them into the SAME batcher the sprites use, culled against
        // the viewport camera — exactly the runtime's draw path.
        particles.collect(
            &r2d,
            world,
            loop.alpha(),
            render2d.ViewRect.around(
                camera_view.?.cx,
                camera_view.?.cy,
                camera_view.?.viewport_w / camera_view.?.zoom * 0.5,
                camera_view.?.viewport_h / camera_view.?.zoom * 0.5,
                64,
            ),
        );

        r2d.collectFiltered(
            world,
            loop.alpha(),
            render2d.ViewRect.around(
                camera_view.?.cx,
                camera_view.?.cy,
                camera_view.?.viewport_w / camera_view.?.zoom * 0.5,
                camera_view.?.viewport_h / camera_view.?.zoom * 0.5,
                64,
            ),
            null,
        );

        // `render.stats()` must report THIS editor's frame, not zeros: the loop
        // already knows the world's entity count and the batcher's counters.
        behaviors.ctx.render_stats = .{
            .entities = @intCast(world.entityCount()),
            .instances = r2d.stats.instances,
            .culled = r2d.stats.culled,
            .hidden = r2d.stats.hidden,
        };

        // Collision overlay: push the collected quads into the same batcher the
        // sprites use, so they cost one more instanced draw rather than a
        // second pipeline. They are pushed AFTER `collectFiltered` so the
        // overlay is never frustum-culled against a scene that moved under it.
        if (overlay) {
            for (physics_debug.quadSlice()) |q| {
                _ = r2d.pushInstance(.{
                    .pos = q.pos,
                    .half = q.half,
                    .uv = .{ 0, 0, std.math.maxInt(u16), std.math.maxInt(u16) },
                    .color = q.color,
                    .slot = debug_slot,
                    .shape = 0,
                    .layer = debug_layer,
                });
            }
        }

        const tiles = tilemap.pushTiles(&r2d);
        tiles_pushed = tiles;

        // Sprites, the physics overlay and the tilemap are collected from three
        // different sources, so the batch is not layer-monotonic. Sort by layer
        // once here; the backend then groups atlas slots WITHIN each layer.
        r2d.sortByLayerNow();
        r2d.submit(renderer);

        // ── Lighting ───────────────────────────────────────────────────────
        var lighting_env = lighting_driver.Driver.environmentOf(world, defaultEnvironment());
        // The Lighting tab edits these live. Ambient, fog, bloom and the grade
        // still come from the scene's Environment component; only the look dials
        // are editor state, because bouncing and bleeding are renderer settings
        // and should not have to live on a scene actor to be editable.
        const look = .{ .bounce = @as(f32, 0.25), .bleed = @as(f32, 0.35), .ao = @as(f32, 0.6), .normals = @as(f32, 1.0) };
        lighting.bounce_intensity = look.bounce;
        lighting.bleed = look.bleed;
        lighting.ao_strength = look.ao;
        lighting.normal_strength = look.normals;
        lighting_env.bleed = look.bleed;
        lighting_env.ao_strength = look.ao;
        lighting_env.normal_strength = look.normals;
        lighting_env.bounce_intensity = look.bounce;
        _ = r2d.submitLights(renderer, lighting.frame(lighting_env));

        // Fader
        fader.update(real_dt);
        if (fader.just_finished) {
            // Same contract as the runtime: a finished fade is one event, so a
            // behavior can swap the level at the exact moment the screen is
            // clear instead of one frame later.
            timer_bridge.fire("scene_faded");
            if (world.signals.hasListeners("scene_faded")) {
                world.signals.emit(FadeSignal, "scene_faded", .{ .amount = fader.amount });
            }
        }

        // Compose. `endScene` is what resolves the scene (SMAA included) into
        // the swapchain, so everything that has to appear ON TOP of it must be
        // drawn after this line. The overlay used to be submitted before it,
        // and the UI was therefore painted over by the scene every frame: the
        // draw data was real (thousands of vertices per frame) and nothing was
        // on screen.
        renderer.endScene(args.smaa, .Medium);

        // ── Editor overlay on top ──────────────────────────────────────────
        //
        // The pass handle is valid ONLY for the duration of this call: the
        // backend ends and submits the overlay pass as soon as it returns.
        // Holding one across a frame is exactly the "works until the next
        // resize" WebGPU bug, so the context is never stored.
        // M14R: RmlUI editor chrome first; the legacy ImGui overlay still draws
        // on top until the remaining panels are ported.
        if (args.select) |slot| {
            if (frame_count == 1) {
                if (editor.world().entityAtSlot(slot)) |e| editor.select(e);
            }
        }
        if (editor_view != null) {
            ui.sync(geom, view_w, view_h);
            if (args.ui_drag and frame_count == 2) uiDragProbe(&editor, &ui, geom);
            if (args.demo_click_audit and frame_count == 3) ui.clickAudit();
            if (args.demo_platform_pointer and has_window and frame_count == 4) {
                window.syntheticResize(1000, 700);
                // The window manager may ignore a programmatic resize; force
                // the RmlUI context through the same resize ABI the frame loop
                // uses so hit-testing is exercised at the new size either way.
                ember_rmlui_context_resize(@ptrCast(editor_ui_context), 1000, 700);
                log.info("platform pointer: resized GLFW window + RmlUI context to 1000x700", .{});
            }
            if (args.demo_platform_pointer and has_window and editor_view != null and frame_count == 6) {
                var cw: i32 = 0;
                var ch: i32 = 0;
                ember_rmlui_context_size(@ptrCast(editor_ui_context), &cw, &ch);
                log.info("platform pointer: context {d}x{d}, fb {d}x{d}, dpi {d:.2}", .{
                    cw, ch, window.fb_width, window.fb_height, window.dpiScale(),
                });
                const v = editor_view.?;
                const dpi = window.dpiScale();
                const ids = [_][*:0]const u8{
                    "tool_cursor", "tool_grid",       "dock_project", "hierarchy_add",
                    "file_row_0",  "hierarchy_row_0",
                };
                var pok: usize = 0;
                for (ids) |id| {
                    const b = v.box(id) orelse continue;
                    if (b.w <= 0 or b.h <= 0) continue;
                    const fx = b.x + b.w / 2;
                    const fy = b.y + b.h / 2;
                    // Feed LOGICAL coordinates into the real GLFW cursor
                    // callback; it applies the same DPI scaling as a real move.
                    window.syntheticCursor(fx / dpi, fy / dpi);
                    window.syntheticButton(0, true);
                    window.syntheticButton(0, false);
                    ui.pumpInput(&window.input);
                    const hit = v.elementAt(@intFromFloat(fx), @intFromFloat(fy)) orelse "none";
                    const hit_text = std.mem.span(hit);
                    const id_text = std.mem.span(id);
                    const child_ok = std.mem.startsWith(u8, id_text, "file_row_") and
                        (std.mem.startsWith(u8, hit_text, "file_icon_") or
                            std.mem.startsWith(u8, hit_text, "file_name_"));
                    const hidden = std.mem.eql(u8, v.getStyle(id, "display") orelse "block", "none");
                    if (!hidden and (std.mem.eql(u8, hit_text, id_text) or child_ok)) {
                        pok += 1;
                        if (pok == 1) {
                            log.info("platform pointer: logical {d:.1},{d:.1} -> input {d:.1},{d:.1} (dpi {d:.2})", .{
                                fx / dpi, fy / dpi, window.input.mouse.x, window.input.mouse.y, dpi,
                            });
                        }
                    } else {
                        std.debug.print("PLATFORM POINTER FAIL: {s} hit={s} input={d},{d}\n", .{
                            std.mem.span(id), std.mem.span(hit), window.input.mouse.x, window.input.mouse.y,
                        });
                    }
                }
                std.debug.print("PLATFORM POINTER AUDIT: {d}/{d} controls OK\n", .{ pok, ids.len });
                window.syntheticResize(1280, 800);
            }
            if (args.demo_click_audit and frame_count == 3 and
                detached_ctx != null and detached_doc != 0)
            {
                const dv = rmlui_ui.DocumentView{
                    .ctx = @ptrCast(detached_ctx.?),
                    .doc = detached_doc,
                };
                const dr = rmlui_ui.InputRouter{ .ctx = @ptrCast(detached_ctx.?) };
                ember_rmlui_update(@ptrCast(detached_ctx.?), 0);
                var dok: usize = 0;
                var dtot: usize = 0;
                for (0..16) |i| {
                    var id_buf: [32:0]u8 = undefined;
                    const id = std.fmt.bufPrint(id_buf[0 .. id_buf.len - 1], "det_row_{d}", .{i}) catch continue;
                    id_buf[id.len] = 0;
                    const b = dv.box(&id_buf) orelse continue;
                    if (b.w <= 0 or b.h <= 0) continue;
                    dtot += 1;
                    const cx: c_int = @intFromFloat(b.x + b.w / 2);
                    const cy: c_int = @intFromFloat(b.y + b.h / 2);
                    const hit = dv.elementAt(cx, cy) orelse "none";
                    dr.mouseMove(cx, cy, 0);
                    dr.mouseButton(0, true, 0);
                    dr.mouseButton(0, false, 0);
                    if (std.mem.eql(u8, std.mem.span(hit), id)) dok += 1 else std.debug.print("DETACHED CLICK FAIL: {s} hit={s}\n", .{ id, std.mem.span(hit) });
                }
                std.debug.print("DETACHED CLICK AUDIT: {d}/{d} rows OK\n", .{ dok, dtot });
            }
            if (args.ui_probe and frame_count == 2) uiProbe(&editor, editor_view.?, &ui);
            // The write from frame 2 lands in preFrame on frame 3; queue the
            // read for frame 4 (file I/O is never allowed inside the guard).
            if (args.ui_probe and frame_count == 3) editor.pending_load_layout = true;
            if (args.ui_probe and frame_count == 4) {
                log.info("ui probe: layout reloaded -> left {d:.0} right {d:.0} console {d:.0}", .{
                    editor.layout.left, editor.layout.right, editor.layout.console,
                });
            }
        }
        if (frame_count == 1 or frame_count == 2 or frame_count == 60) {
            refreshEditorUiTextures(editor_ui_context, renderer);
        }
        pumpEditorUi(editor_ui_context, real_dt);
        if (editor_ui_context) |c| {
            // Periodic proof that the EditorContext actually produced geometry:
            // not a promise, a draw count from the C ABI RenderInterface.
            if (frame_count % 120 == 0) {
                log.info("editor RmlUI: {d} draw(s), {d} vertex/ices", .{
                    ember_rmlui_draw_count(c), ember_rmlui_vertex_count(c),
                });
            }
            renderer.drawUiOverlay(.{
                .ctx = @ptrCast(c),
                .command_count = rmluiCommandCount,
                .command_data = rmluiCommandData,
                .vertex_count = rmluiVertexCount,
                .vertex_data = rmluiVertexData,
            });
        }

        if (args.capture.len != 0 and frame_count == 5) {
            var capture_buf: [512:0]u8 = undefined;
            const n = @min(args.capture.len, capture_buf.len - 1);
            @memcpy(capture_buf[0..n], args.capture[0..n]);
            capture_buf[n] = 0;
            renderer.captureFrame(&capture_buf);
            log.info("frame captured to {s}", .{args.capture});
        }
        renderer.present();
        // A detached panel is a genuine second OS window: its own GLFW event
        // queue, its own RmlUI context and its own Dawn surface/present.
        if (detached_window) |*dw| {
            dw.poll();
            if (dw.shouldClose()) {
                detached_window = null;
                detached_ctx = null;
            } else {
                const fb = dw.framebufferSize();
                if (dw.resized) {
                    dw.resized = false;
                    detached_renderer.?.resize(fb.w, fb.h);
                    ember_rmlui_context_resize(detached_ctx, fb.w, fb.h);
                }
                pumpDetachedInput(detached_ctx, &dw.input);
                syncDetached(detached_ctx, detached_doc, &editor);
                ember_rmlui_update(detached_ctx, real_dt);
                ember_rmlui_render(detached_ctx);
                // An UI-only pass still owns the swapchain texture for this
                // frame; nothing else calls beginScene on this renderer.
                detached_renderer.?.acquireSurface();
                detached_renderer.?.drawUiOverlay(.{
                    .ctx = @ptrCast(detached_ctx.?),
                    .command_count = rmluiCommandCount,
                    .command_data = rmluiCommandData,
                    .vertex_count = rmluiVertexCount,
                    .vertex_data = rmluiVertexData,
                });
                detached_renderer.?.present();
                if (args.capture_detached.len != 0 and frame_count == 3) {
                    var cbuf: [512:0]u8 = undefined;
                    const cn = @min(args.capture_detached.len, cbuf.len - 1);
                    @memcpy(cbuf[0..cn], args.capture_detached[0..cn]);
                    cbuf[cn] = 0;
                    detached_renderer.?.captureFrame(&cbuf);
                    log.info("detached window captured to {s}", .{args.capture_detached});
                }
                dw.input.endFrame();
            }
        }
        // The frame's GPU cost, for the status bar. The editor's own CPU cost
        // is the frame time; the GPU's is the GPU's, and the two together are
        // what the frame is made of. Reporting one without the other is how
        // a display-bound editor looks like a CPU problem.
        editor.frame_gpu_ns = renderer.stats().gpu_ns;

        // Close the frame: the arena drains and the tracker's allocation guard
        // is disarmed. Without `endFrame` the guard stays armed from the first
        // frame on, and the NEXT frame's `lighting.resize` — which allocates
        // the mask before `beginFrame` — would panic on a 4 MiB allocation
        // inside the zone §3.1 forbids.
        frame_arena.endFrame();
        tracker.endFrame();
        world.unlockAllocs(); // deferred query-cache work lands here, outside the guard

        if (has_window) window.input.endFrame();

        frame_count += 1;
        if (args.frames != 0 and frame_count >= args.frames) break;
    }

    // A `--frames N` run that finished is a successful smoke test, so it says
    // what it drew rather than exiting silently: a CI log that prints nothing
    // cannot distinguish "worked" from "never started".
    if (args.frames != 0) {
        const st = renderer.stats();
        log.info("{d} frames, {d} entities, {d} draw calls, physics overlay: {d} bodies ({d} sensors), tiles: {d}, instances: {d}, tiles: {d}", .{
            frame_count,
            world.entityCount(),
            st.draw_calls,
            physics_debug.stats.bodies_drawn,
            physics_debug.stats.sensors_drawn,
            tiles_pushed,
            r2d.stats.instances,
            r2d.stats.instances,
        });
        log.info("tilemap panel drew {d} frames", .{tilemap_panel.draws});
    }
}

/// Polls the sprite directory and reloads the packed images a script actually
/// used. Mirrors the runtime's own helper, including the extension filter and
/// the synchronous GPU upload — the call is made outside the frame guard.
fn reloadChangedImages(hot: *assets.HotReload, watcher: *platform.DirectoryWatcher) void {
    var names: [16][]const u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = watcher.pollNames(&names);
    for (names[0..n]) |name| {
        if (!platform.isImageAsset(name)) continue;
        const path = std.fmt.bufPrint(&path_buf, "assets/sprites/{s}", .{name}) catch continue;
        _ = hot.reloadPath(path) catch |err| {
            log.warn("image reload of {s} failed: {s}", .{ path, @errorName(err) });
        };
    }
}

/// The tilemap panel's edit callback: mark the editor's document dirty.
fn markTileEdit(ctx: ?*anyopaque) void {
    const ed: *editor_state.Editor = @ptrCast(@alignCast(ctx.?));
    ed.dirty = true;
}

// Pull the panels' `test` blocks into the tools' test binary. A test build's
// root file must reference a file for its tests to be collected; these are
// imported anyway by the real program, but the reference alone is not the
// trigger — one comptime touch per file is.
test {
    _ = @import("editor_state.zig");
    _ = @import("prefab.zig");
    _ = @import("script_contexts.zig");
    // The typed UI controller and the browser's pure rules (filters, kinds,
    // size/date text, thumbnails, drop destinations).
    _ = @import("ui_driver.zig");
}

/// The reactive-store keys the editor's own UI keeps its state under.
///
/// Constants rather than literals at each use, so a rename is one line and a
/// typo is a compile error instead of a second, silently independent checkbox.
const ui_stores = editor_state.store_keys;

// ── Content browser integration ────────────────────────────────────────────

// The drag-and-drop path end to end, over the real document: a press on a
// tile, a release over a folder row, and the queued move it must produce.
// Everything is real except the GPU (the RML context runs headless here, the
// same trade `test-rmlui-ui` makes): the wiring is what is under test.
test "a tile dragged onto a folder row queues a move and does not open the file" {
    const testing = std.testing;

    var model = try session.model.Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = editor_state.Editor.init(testing.allocator, &model);
    defer ed.deinit();

    // RmlUI is initialised by the Lua attach (see `editorRmluiVmHook`), so the
    // test brings up a VM exactly like the editor does.
    var vm = try script.Vm.init(std.heap.c_allocator);
    defer vm.deinit();
    ember_rmlui_lua_attach(@ptrCast(vm.state().?));
    defer ember_rmlui_shutdown();
    const ctx = ember_rmlui_context_create(RMLUI_EDITOR_CONTEXT, 1280, 800) orelse return error.NoContext;
    defer ember_rmlui_context_destroy(ctx);
    const doc_id = ember_rmlui_load_document(ctx, "src/tools/editor/ui/editor.rml");
    if (doc_id == 0) return error.NoDocument;
    const view = rmlui_ui.DocumentView{ .ctx = @ptrCast(ctx), .doc = doc_id };

    // A project with two folders and one script in `scripts/`.
    var file_names: asset_scan.Names = @splat(@splat(0));
    var file_metas: asset_scan.Metas = @splat(.{});
    var folders: asset_scan.Folders = @splat(@splat(0));
    var folder_count: usize = 1; // row 0 is the root
    for ([_][]const u8{ "scripts", "prefabs", "scripts/ai" }) |name| {
        @memcpy(folders[folder_count][0..name.len], name);
        folder_count += 1;
    }
    const player = "scripts/player.lua";
    @memcpy(file_names[0][0..player.len], player);
    const other = "scripts/other.lua";
    // Slot 1 becomes the preview's image later; keep the second script in its
    // own slot so the search checks below still see both Lua files.
    @memcpy(file_names[2][0..other.len], other);

    const code_cache = try testing.allocator.create([asset_scan.max_entries][16384:0]u8);
    defer testing.allocator.destroy(code_cache);
    code_cache.* = @splat(@splat(0));
    const code_sources = try testing.allocator.create([asset_scan.max_entries][16384:0]u8);
    defer testing.allocator.destroy(code_sources);
    code_sources.* = @splat(@splat(0));
    var code_text: [16384:0]u8 = @splat(0);
    var code_source: [16384:0]u8 = @splat(0);

    var ui: ui_driver.UiDriver = undefined;
    ui.init(view, &ed, &file_names, &folders, folder_count, &file_metas, code_cache, &code_text, &code_source, code_sources, player);
    const geom = layout_rmlui.layout(&ed, 1280, 800);
    ui.sync(geom, 1280, 800);
    ember_rmlui_update(ctx, 0);

    // The grid shows the subfolder first, then the files by name.
    try testing.expectEqual(@as(usize, 3), ui.order_len);
    try testing.expect(std.meta.activeTag(ui.order[0]) == .folder);
    try testing.expect(std.meta.activeTag(ui.order[1]) == .file);
    try testing.expect(std.meta.activeTag(ui.order[2]) == .file);

    const folder_tile_box = view.box("file_row_0") orelse return error.NoTileBox;
    const other_box = view.box("file_row_1") orelse return error.NoTileBox;
    const tile_box = view.box("file_row_2") orelse return error.NoTileBox;
    const folder_box = view.box("folder_row_2") orelse return error.NoFolderBox;
    try testing.expect(tile_box.w > 0 and tile_box.h > 0);
    try testing.expect(folder_box.w > 0 and folder_box.h > 0);

    // Press on the file tile...
    var input: platform.Input = .{};
    input.mouse.x = tile_box.x + tile_box.w / 2;
    input.mouse.y = tile_box.y + tile_box.h / 2;
    input.mouse.pressed[0] = true;
    input.mouse.buttons[0] = true;
    ui.pumpInput(&input);

    // ...release over the `prefabs` row.
    input.mouse.pressed[0] = false;
    input.mouse.buttons[0] = false;
    input.mouse.x = folder_box.x + folder_box.w / 2;
    input.mouse.y = folder_box.y + folder_box.h / 2;
    ui.pumpInput(&input);

    const op = ui.pending_file_op orelse return error.NoDropOp;
    try testing.expectEqual(.rename, std.meta.activeTag(op));
    try testing.expectEqualStrings(player, std.mem.sliceTo(&op.rename.from, 0));
    try testing.expectEqualStrings("prefabs/player.lua", std.mem.sliceTo(&op.rename.to, 0));

    // The same drag from ANOTHER tile, released on the FOLDER TILE in the
    // grid: the folder is a drop target too, and the swallowed release keeps
    // it from being navigated. (A different tile also keeps the second press
    // from being RmlUI's double-click, which it detects on mousedown.)
    ui.pending_file_op = null;
    const folder_before = std.mem.sliceTo(&ui.current_folder, 0);
    input.mouse.x = other_box.x + other_box.w / 2;
    input.mouse.y = other_box.y + other_box.h / 2;
    input.mouse.pressed[0] = true;
    input.mouse.buttons[0] = true;
    ui.pumpInput(&input);
    input.mouse.pressed[0] = false;
    input.mouse.buttons[0] = false;
    input.mouse.x = folder_tile_box.x + folder_tile_box.w / 2;
    input.mouse.y = folder_tile_box.y + folder_tile_box.h / 2;
    ui.pumpInput(&input);
    const folder_op = ui.pending_file_op orelse return error.NoDropOp;
    try testing.expectEqualStrings("scripts/ai/other.lua", std.mem.sliceTo(&folder_op.rename.to, 0));
    // The drop did not navigate into the folder.
    try testing.expectEqualStrings(folder_before, std.mem.sliceTo(&ui.current_folder, 0));

    // The release was swallowed, so the browser never activated the script:
    // no tab was opened for it.
    try testing.expectEqual(@as(usize, 0), ui.tab_count);

    // A folder tile follows Unreal's rule: a click SELECTS it without
    // navigating, and Enter (or a double click) opens it.
    view.dispatchClick("file_row_0");
    try testing.expectEqual(@as(?usize, 3), ui.folder_tile_selected);
    try testing.expectEqualStrings("scripts", ui.currentFolder());
    input.presses[platform.glfw.KEY_ENTER] = 1;
    applyEditorShortcuts(&ed, &input, &ui);
    input.presses[platform.glfw.KEY_ENTER] = 0;
    try testing.expectEqualStrings("scripts/ai", ui.currentFolder());
    // Back to `scripts` for the rest of the checks.
    view.dispatchClick("folder_row_1");
    try testing.expectEqualStrings("scripts", ui.currentFolder());

    // Ctrl+Click spans views: the grid tile and the tree row share ONE folder
    // set, and a bulk delete from the grid drains through the same FileOp.
    ui.clearFolderMulti();
    input.mouse.ctrl = true;
    ui.pumpInput(&input);
    view.dispatchClick("file_row_0"); // scripts/ai tile
    view.dispatchClick("folder_row_2"); // prefabs tree row
    input.mouse.ctrl = false;
    ui.pumpInput(&input);
    try testing.expectEqual(@as(usize, 2), ui.folder_multi_count);
    try testing.expect(ui.folder_multi[3] and ui.folder_multi[2]);
    ui.browserDelete(); // arms the two-step delete
    ui.browserDelete(); // queues it
    const bulk = ui.pending_file_op orelse return error.NoBulkFolderDeleteOp;
    try testing.expectEqual(.delete_folder, std.meta.activeTag(bulk));
    try testing.expectEqual(@as(usize, 2), bulk.delete_folder.count);

    // The preview panel is the same fixed markup, filled from the boot
    // metadata: Space on a non-openable asset describes it without a disk read.
    const hero = "scripts/hero.png";
    file_names[1] = @splat(0); // the slot held another name before
    @memcpy(file_names[1][0..hero.len], hero);
    file_metas[1] = .{ .size = 4 << 20, .mtime_ns = 1622924906 * std.time.ns_per_s };
    ui.asset_row = 1;
    ui.browserPreview();
    try testing.expect(ui.preview_open);
    try testing.expectEqualStrings("hero.png", view.getText("preview_title").?);
    const meta_line = view.getText("preview_meta").?;
    try testing.expect(std.mem.indexOf(u8, meta_line, "Image") != null);
    try testing.expect(std.mem.indexOf(u8, meta_line, "4.0 MB") != null);
    try testing.expectEqualStrings("scripts/hero.png", view.getText("preview_path").?);
    var want_guid_buf: [32]u8 = undefined;
    const want_guid = assets.AssetGUID.fromPath("scripts/hero.png").toString(&want_guid_buf);
    try testing.expectEqualStrings(want_guid, view.getText("preview_guid").?);
    ui.closePreview();
    try testing.expect(!ui.preview_open);

    // Import opens the in-editor picker. The listing is filled by main, so the
    // test hands it one directly and drives the rows like a user would.
    ui.pending_file_op = null;
    view.dispatchClick("browser_import");
    try testing.expect(ui.pickerIsOpen());
    ui.pickerBegin("/tmp/opencode/import-probe");
    ui.pickerAdd("b.lua", false);
    ui.pickerAdd("folder", true);
    ui.pickerAdd("a.lua", false);
    ui.pickerEnd();
    // Directories first, then names.
    try testing.expect(ui.picker_is_dir[0]);
    try testing.expectEqualStrings("folder", std.mem.sliceTo(&ui.picker_names[0], 0));
    try testing.expectEqualStrings("a.lua", std.mem.sliceTo(&ui.picker_names[1], 0));
    try testing.expectEqualStrings("b.lua", std.mem.sliceTo(&ui.picker_names[2], 0));

    view.dispatchClick("import_row_1"); // a.lua
    view.dispatchClick("import_apply");
    const import_op = ui.pending_file_op orelse return error.NoImportOp;
    try testing.expectEqual(.import, std.meta.activeTag(import_op));
    try testing.expectEqualStrings("/tmp/opencode/import-probe/a.lua", std.mem.sliceTo(&import_op.import.source, 0));
    try testing.expectEqualStrings("scripts/a.lua", std.mem.sliceTo(&import_op.import.dest, 0));
    // Picking closes the modal.
    try testing.expect(!ui.pickerIsOpen());

    // Column headers of the list view drive the same sort state as the
    // toolbar button: a new column ascends, the active one flips.
    view.dispatchClick("browser_list");
    try testing.expect(ui.list_view);
    view.dispatchClick("col_size");
    try testing.expect(ui.sort_key == .size);
    try testing.expect(!ui.sort_desc);
    view.dispatchClick("col_size");
    try testing.expect(ui.sort_desc);
    view.dispatchClick("col_name");
    try testing.expect(ui.sort_key == .name);
    try testing.expect(!ui.sort_desc);

    // Folder tree multi-select: Ctrl+Click builds a set and the menu's Delete
    // removes all of it through the one FileOp drain. Start from an empty set:
    // the shared-selection check above left its own.
    ui.clearFolderMulti();
    input.mouse.ctrl = true;
    ui.pumpInput(&input);
    view.dispatchClick("folder_row_1"); // scripts
    view.dispatchClick("folder_row_3"); // scripts/ai
    input.mouse.ctrl = false;
    ui.pumpInput(&input);
    try testing.expectEqual(@as(usize, 2), ui.folder_multi_count);
    try testing.expect(ui.folder_multi[1] and ui.folder_multi[3]);
    // First press arms, the second queues (the same two-step as the menu).
    try testing.expect(!ui.deleteSelectedFolders());
    try testing.expect(ui.deleteSelectedFolders());
    const folder_del = ui.pending_file_op orelse return error.NoFolderDeleteOp;
    try testing.expectEqual(.delete_folder, std.meta.activeTag(folder_del));
    try testing.expectEqual(@as(usize, 2), folder_del.delete_folder.count);
    try testing.expectEqualStrings("scripts", std.mem.sliceTo(&folder_del.delete_folder.paths[0], 0));
    try testing.expectEqualStrings("scripts/ai", std.mem.sliceTo(&folder_del.delete_folder.paths[1], 0));

    // Keyboard navigation of the tree: with the pointer over it, the arrows
    // drive the tree cursor, Home/End jump, and Enter opens the row.
    input.mouse.x = folder_box.x + 5;
    input.mouse.y = folder_box.y + 5;
    ui.pumpInput(&input);
    input.presses[platform.glfw.KEY_DOWN] = 1;
    applyEditorShortcuts(&ed, &input, &ui);
    input.presses[platform.glfw.KEY_DOWN] = 0;
    try testing.expectEqual(@as(?usize, 0), ui.folder_cursor);
    input.presses[platform.glfw.KEY_END] = 1;
    applyEditorShortcuts(&ed, &input, &ui);
    input.presses[platform.glfw.KEY_END] = 0;
    try testing.expectEqual(@as(?usize, folder_count - 1), ui.folder_cursor);
    // The last row is `scripts/ai`: Enter navigates there.
    input.presses[platform.glfw.KEY_ENTER] = 1;
    applyEditorShortcuts(&ed, &input, &ui);
    input.presses[platform.glfw.KEY_ENTER] = 0;
    try testing.expectEqualStrings("scripts/ai", ui.currentFolder());
    // Navigation cleared the cursor; Home seeds it at the first row again.
    try testing.expectEqual(@as(?usize, null), ui.folder_cursor);
    input.presses[platform.glfw.KEY_HOME] = 1;
    applyEditorShortcuts(&ed, &input, &ui);
    input.presses[platform.glfw.KEY_HOME] = 0;
    try testing.expectEqual(@as(?usize, 0), ui.folder_cursor);

    // The context menu's desktop actions only QUEUE a FileOp; main drains it
    // outside the frame (the test never spawns xdg-open or a clipboard tool).
    ui.file_menu_slot = 1; // scripts/hero.png
    view.dispatchClick("tile_copy_path");
    const copy_op = ui.pending_file_op orelse return error.NoCopyOp;
    try testing.expectEqual(.copy_path, std.meta.activeTag(copy_op));
    try testing.expectEqualStrings("scripts/hero.png", std.mem.sliceTo(&copy_op.copy_path, 0));
    ui.file_menu_slot = 1;
    view.dispatchClick("tile_open_external");
    try testing.expectEqual(.open_external, std.meta.activeTag(ui.pending_file_op.?));

    // Inline rename: F2 edits the tile's name in place, and the commit goes
    // through the same validation and FileOp as the floating prompt.
    view.dispatchClick("folder_row_1"); // back to scripts
    ui.folder_tile_selected = null; // a file is the primary again
    ui.asset_row = 1; // scripts/hero.png
    ui.browserRename();
    try testing.expectEqual(@as(?usize, 1), ui.inline_row);
    view.setValue("file_edit_1", "renamed.png");
    view.dispatch("file_edit_1", "change");
    try testing.expectEqual(@as(?usize, null), ui.inline_row);
    const inline_op = ui.pending_file_op orelse return error.NoInlineRenameOp;
    try testing.expectEqual(.rename, std.meta.activeTag(inline_op));
    try testing.expectEqualStrings("scripts/hero.png", std.mem.sliceTo(&inline_op.rename.from, 0));
    try testing.expectEqualStrings("scripts/renamed.png", std.mem.sliceTo(&inline_op.rename.to, 0));

    // A folder TILE renames in place: the grid's own input, at its own row.
    view.dispatchClick("folder_row_1"); // back to scripts
    ui.folder_tile_selected = 3; // scripts/ai
    ui.browserRename();
    try testing.expectEqual(@as(?usize, 0), ui.inline_row);
    try testing.expectEqual(@as(?usize, null), ui.folder_inline_row);
    view.setValue("file_edit_0", "renamed");
    view.dispatch("file_edit_0", "change");
    try testing.expectEqual(@as(?usize, null), ui.inline_row);
    const tile_folder_op = ui.pending_file_op orelse return error.NoFolderInlineRenameOp;
    try testing.expectEqual(.rename_folder, std.meta.activeTag(tile_folder_op));
    try testing.expectEqualStrings("scripts/ai", std.mem.sliceTo(&tile_folder_op.rename_folder.from, 0));
    try testing.expectEqualStrings("scripts/renamed", std.mem.sliceTo(&tile_folder_op.rename_folder.to, 0));

    // The tree row keeps its own inline input.
    ui.file_menu_folder = 3;
    ui.file_menu_from_grid = false;
    view.dispatchClick("tile_rename");
    try testing.expectEqual(@as(?usize, 3), ui.folder_inline_row);
    view.setValue("folder_edit_3", "renamed2");
    view.dispatch("folder_edit_3", "change");
    try testing.expectEqual(@as(?usize, null), ui.folder_inline_row);
    const tree_folder_op = ui.pending_file_op orelse return error.NoTreeInlineRenameOp;
    try testing.expectEqual(.rename_folder, std.meta.activeTag(tree_folder_op));
    try testing.expectEqualStrings("scripts/ai", std.mem.sliceTo(&tree_folder_op.rename_folder.from, 0));
    try testing.expectEqualStrings("scripts/renamed2", std.mem.sliceTo(&tree_folder_op.rename_folder.to, 0));

    // The search box parses `type:`, `ext:` and free text into the same grid.
    // In `scripts` there are one folder tile and three files (hero.png,
    // other.lua, player.lua).
    view.setValue("browser_search", "type:folder");
    view.dispatch("browser_search", "input");
    ui.sync(geom, 1280, 800);
    try testing.expectEqual(@as(usize, 1), ui.order_len);
    view.setValue("browser_search", "ext:lua");
    view.dispatch("browser_search", "input");
    ui.sync(geom, 1280, 800);
    try testing.expectEqual(@as(usize, 2), ui.order_len);
    view.setValue("browser_search", "hero");
    view.dispatch("browser_search", "input");
    ui.sync(geom, 1280, 800);
    try testing.expectEqual(@as(usize, 1), ui.order_len);
    // Leave the browser as it was for anything after this test.
    view.setValue("browser_search", "");
    view.dispatch("browser_search", "input");

    // Marquee: press on empty grid space (right of the tile row), drag left
    // across the tiles, release. The band ADDS to the selection at press time.
    view.dispatchClick("browser_list"); // grid layout: the tiles are 104 px wide
    ui.clearMulti();
    ui.clearFolderMulti();
    // A folder in the base set proves the band is additive, not a reset.
    ui.folder_multi[2] = true;
    ui.folder_multi_count = 1;
    const grid_box = view.box("tile_grid") orelse return error.NoGridBox;
    const row_box = view.box("file_row_1") orelse return error.NoTileBox;
    // Four tiles occupy ~448 px, so 600 is empty space inside the grid.
    input.mouse.x = grid_box.x + 600;
    input.mouse.y = grid_box.y + 20;
    input.mouse.pressed[0] = true;
    input.mouse.buttons[0] = true;
    ui.pumpInput(&input);
    input.mouse.pressed[0] = false;
    input.mouse.x = row_box.x + row_box.w / 2;
    input.mouse.y = row_box.y + row_box.h / 2;
    ui.pumpInput(&input);
    input.mouse.buttons[0] = false;
    ui.pumpInput(&input);
    // The band covered tiles 1..3 (the three files right of the folder).
    try testing.expectEqual(@as(usize, 3), ui.multi_count);
    // The base selection survived, and no folder row was added by the band.
    try testing.expect(ui.folder_multi[2]);
    try testing.expectEqual(@as(usize, 1), ui.folder_multi_count);
    try testing.expect(ui.marquee_start == null);

    // Overlay cost: the CPU side of the editor chrome is one UiDriver.sync per
    // frame. Measure it over 120 frames against the ≤ 2 ms budget (spec §2).
    // This is the DOM/sync half only: the GPU draw cannot run in this env.
    var sync_ns: [10]u64 = undefined;
    var update_ns: [10]u64 = undefined;
    for (0..10) |i| {
        var t0 = core.time.monotonicNs();
        ui.sync(geom, 1280, 800);
        sync_ns[i] = core.time.monotonicNs() - t0;
        t0 = core.time.monotonicNs();
        ember_rmlui_update(ctx, 0);
        update_ns[i] = core.time.monotonicNs() - t0;
    }
    std.mem.sort(u64, &sync_ns, {}, std.sort.asc(u64));
    std.mem.sort(u64, &update_ns, {}, std.sort.asc(u64));
    std.debug.print("editor overlay: sync min {d} p50 {d} max {d} us · update min {d} p50 {d} max {d} us\n", .{
        sync_ns[0] / std.time.ns_per_us,      sync_ns[5] / std.time.ns_per_us,      sync_ns[9] / std.time.ns_per_us,
        update_ns[0] / std.time.ns_per_us,    update_ns[5] / std.time.ns_per_us,    update_ns[9] / std.time.ns_per_us,
    });
}
