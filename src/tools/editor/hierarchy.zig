//! The hierarchy panel — the scene's entity tree.
//!
//! ## What it is, in one line
//!
//! A filtered, indented TREE of the world's live entities, where a click
//! selects, a click on the chevron folds, a double click renames, and the
//! toolbar creates, duplicates and deletes. It reads `Editor.selection` (the
//! UI's own, immediate authority) and writes through `Editor`'s queued
//! actions, because creating and destroying entities journal and therefore
//! allocate — see `editor_state.zig` for why that has to happen outside the
//! frame.
//!
//! ## Indentation is real, and folding is real
//!
//! Depth is read from the `Parent` component, so a child is drawn under its
//! parent with the position the actual scene graph gives it. A collapsed
//! ancestor hides every entity below it: the panel shows what the scene graph
//! shows, not a flat list with indents. The open state lives on the editor
//! keyed by entity index, so an undo that reshuffles slots does not un-fold
//! the tree behind the user's back.
//!
//! ## The scale guards
//!
//! Child detection is ONE pass per frame into a bitset (`buildChildMarks`),
//! so drawing n rows is O(n) rather than the quadratic scan it used to be.
//! The ancestor walk is bounded to 32 hops. Past `tree_limit` the panel falls
//! back to flat rendering: at that size the indent is less useful than the
//! frame time it would cost.
//!
//! ## Pick-parent mode
//!
//! `Editor.pick_parent` turns the next row click into "make the selection a
//! child of what was clicked". The mode is entered from the inspector's
//! `Parent` section — drag-and-drop re-parenting ALSO works: rows are drag
//! sources of `ember/entity` and drop targets for entities and files (see
//! `onRowDrop`), so the two ways to set a parent share the same queued act.
//! The click that lands is routed
//! through `Editor.pickParentClick`, so one click has one meaning.

const std = @import("std");
const ui = @import("ui");
const cimgui = ui.cimgui;

const ed_mod = @import("editor_state.zig");
const Editor = ed_mod.Editor;
const Entity = ed_mod.Entity;
const ecs = @import("engine").ecs;

/// Past this entity count the panel stops scanning per row (the child search
/// and the ancestor walk are both O(n·something)); it renders the flat list
/// the pre-tree version had. See the module comment.
const tree_limit: usize = 2000;

/// Published for the scroll body (a function pointer cannot close over the
/// editor).
pub var drawing: ?*Editor = null;

fn labelOf(world: *ecs.World, e: Entity, buf: []u8) []const u8 {
    if (world.get(e, ecs.components.Name)) |n| {
        if (n.len > 0) return n.slice();
    }
    return std.fmt.bufPrint(buf, "Entity #{d}", .{e.index}) catch "Entity";
}

/// How deep an entity sits. Bounded: a cycle in `Parent` (which the ECS does
/// not forbid) would otherwise hang the editor, and "the editor hangs on a bad
/// scene" is a worse failure than "the indent looks wrong".
fn depthOf(world: *ecs.World, e: Entity) u16 {
    var depth: u16 = 0;
    var cur = e;
    while (depth < 32) : (depth += 1) {
        const p = world.get(cur, ecs.components.Parent) orelse break;
        if (!world.isAlive(p.parent)) break;
        cur = p.parent;
    }
    return depth;
}

/// A linear scan per row, which is why `tree_limit` exists: the alternative is
/// a per-frame child index, and building one without allocating is work the
/// ECS has not been asked for yet.
/// One bit per entity SLOT, rebuilt in a single pass each frame. The old
/// `hasChildren` scanned every entity for every row: 2000 entities meant four
/// million parent lookups per frame, which is why a big scene crawled. Here it
/// is O(n) to build and O(1) per row, with no allocation in the frame.
const max_marked_entities = 65536;
var child_mark: [max_marked_entities]bool = undefined;

fn buildChildMarks(world: *ecs.World) void {
    @memset(&child_mark, false);
    var slot: usize = 0;
    while (slot < world.slotCount()) : (slot += 1) {
        const other = world.entityAtSlot(slot) orelse continue;
        if (world.get(other, ecs.components.Parent)) |p| {
            const idx = p.parent.index;
            if (!world.isAlive(p.parent)) continue;
            if (idx < child_mark.len) child_mark[idx] = true;
        }
    }
}

fn hasChildren(e: Entity) bool {
    return e.index < child_mark.len and child_mark[e.index];
}

/// True when a COLLAPSED ancestor owns this row: the tree does not draw what a
/// fold hides. Bounded, like everything that walks `Parent`.
fn hiddenByFold(world: *ecs.World, ed: *Editor, e: Entity) bool {
    var cur = e;
    var hops: usize = 0;
    while (hops < 32) : (hops += 1) {
        const p = world.get(cur, ecs.components.Parent) orelse return false;
        if (!world.isAlive(p.parent)) return false;
        if (!ed.treeOpen(p.parent)) return true;
        cur = p.parent;
    }
    return false;
}

/// The icon is the most interesting thing on the entity: a camera looks like a
/// camera, a scripted actor has a gear. Three cases, checked in order, and
/// everything else is a Game Object cube — the point is to make a long list
/// scannable by silhouette, not to enumerate every component.
fn iconOf(world: *ecs.World, e: Entity) ui.icons.Icon {
    if (world.has(e, ecs.components.Camera2D)) return .camera;
    if (world.has(e, ecs.components.Script)) return .gear;
    if (world.has(e, ecs.components.ParticleEmitter2D)) return .dot_;
    if (world.has(e, ecs.components.Light2D)) return .info_;
    return .object;
}

/// The tile colour behind the entity icon. A camera is accent, a script is
/// warning, an emitter is success, everything else is the neutral cube. It is
/// the Project panel's language applied to the scene: colour says the KIND,
/// the icon says the THING.
fn iconTint(ctx: *ui.Context, world: *ecs.World, e: Entity) ui.Rgba {
    const c = ctx.theme.colors;
    if (world.has(e, ecs.components.Camera2D)) return c.accent;
    if (world.has(e, ecs.components.Script)) return c.warning;
    if (world.has(e, ecs.components.Light2D)) return c.warning;
    if (world.has(e, ecs.components.ParticleEmitter2D)) return c.success;
    return c.text_dim;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

fn onRenameEnter(_: ?*anyopaque) void {
    ed_mod.active.?.commitRename();
}

fn matchesChip(world: *ecs.World, e: Entity, chip: ed_mod.HierarchyFilter) bool {
    return switch (chip) {
        .all => true,
        .camera => world.has(e, ecs.components.Camera2D),
        .physics => world.has(e, ecs.components.RigidBody2D) or world.has(e, ecs.components.Collider2D),
        .script => world.has(e, ecs.components.Script),
        .particles => world.has(e, ecs.components.ParticleEmitter2D),
    };
}

fn scrollBody(ctx: *ui.Context) void {
    const ed = drawing.?;
    const world = ed.world();
    // A selection made outside this panel (the viewport, a creation, Quick
    // Open) opens its ancestors and is scrolled into view exactly once.
    const reveal = ed.reveal_selection;
    if (reveal) {
        if (ed.selection) |sel| {
            if (world.isAlive(sel)) ed.openTreePath(sel);
        }
    }

    // The row id text: both parts of the handle, because the drop callback
    // reaches the TARGET through it (a row id that drops its generation
    // would survive undos it must not).
    var id_buf: [28]u8 = undefined;
    var label_buf: [64]u8 = undefined;
    var shown: usize = 0;
    const as_tree = world.entityCount() <= tree_limit;

    var slot: usize = 0;
    while (slot < world.slotCount()) : (slot += 1) {
        const e = world.entityAtSlot(slot) orelse continue;
        const label = labelOf(world, e, &label_buf);
        if (!containsIgnoreCase(label, std.mem.sliceTo(&ed.filter_buf, 0))) continue;
        if (!matchesChip(world, e, ed.hierarchy_filter)) continue;
        if (as_tree and hiddenByFold(world, ed, e)) continue;

        // The rename row replaces the normal row rather than sitting next to
        // it: two rows for one entity is how a list starts lying about its own
        // length.
        if (ed.renaming) |target| {
            if (target.index == e.index and target.generation == e.generation) {
                _ = ui.input.textField(.{
                    .ctx = ctx,
                    .id = "rename",
                    .buf = &ed.rename_buf,
                    .capacity = @intCast(ed.rename_buf.len - 1),
                    .placeholder = "name",
                    .on_enter = onRenameEnter,
                });
                ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
                if (ui.button.icon(.{ .ctx = ctx, .id = "rename.ok", .icon = .check, .variant = .icon, .tooltip = "Rename (Enter)" })) {
                    ed.commitRename();
                }
                ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
                if (ui.button.icon(.{ .ctx = ctx, .id = "rename.no", .icon = .close, .variant = .icon, .tooltip = "Cancel (Esc)" })) {
                    ed.cancelRename();
                }
                shown += 1;
                continue;
            }
        }

        const depth = depthOf(world, e);
        const kids = as_tree and hasChildren(e);

        // The drag payload, built per row: 8 fixed bytes nobody else writes.
        var entity_bytes: [8]u8 = undefined;
        ed_mod.encodeEntity(e, &entity_bytes);

        const r = ui.list.row(
            .{
                // The id carries both parts of the handle, because the drop
                // callback reaches the TARGET through it — a plain index
                // would name a row that a subsequent undo could re-point.
                .id = std.fmt.bufPrint(&id_buf, "e{d}g{d}", .{ e.index, e.generation }) catch "ent",
                .label = label,
                // The entity's own icon is always the tile; folding is the
                // arrow in front of it. The old row replaced one with the
                // other, so a parent's cube disappeared when it had children.
                .icon = iconOf(world, e),
                .chevron = if (kids) ed.treeOpen(e) else null,
                .icon_box = true,
                .icon_tint = iconTint(ctx, world, e),
                .depth = depth,
                .selected = isSelected(ed, e),
                .drag = .{ .kind = ed_mod.drag_kinds.entity, .data = &entity_bytes, .preview = label },
                .drop = &drop_kinds,
            },
            .{ .ctx = ctx, .on_drop = onRowDrop },
        );

        // The selection follows the viewport: a tree that scrolls away from
        // the object the user just picked in the scene is a second, invisible
        // selection. This scrolls the row into view once per external pick.
        if (reveal) {
            if (ed.selection) |sel| {
                if (sel.index == e.index and sel.generation == e.generation) {
                    cimgui.ember_ui_set_scroll_here_y(0.5);
                }
            }
        }

        // Pick-parent mode: the click re-parents instead of selecting, and the
        // banner (drawn by `draw`) tells the user that is the deal.
        if (r.clicked and !ed.pickParentClick(e)) {
            shown += 1;
            continue;
        }
        if (r.clicked) {
            // Ctrl+click ADDS to the selection: the same gesture the viewport
            // uses, so the two panels speak one language.
            if (ctrlHeld()) {
                ed.selectAdd(e);
            } else {
                ed.select(e);
            }
        }
        if (r.activated) ed.beginRename(e);

        if (r.chevron_clicked) ed.toggleTree(e);
        shown += 1;
    }

    if (shown == 0) {
        ui.text.caption(ctx, if (world.entityCount() == 0) "the scene is empty" else "no entity matches the filter");
    }
    ed.reveal_selection = false;
}

/// Is this entity in the selection?
///
/// The whole SET, not just the current object: a multi-selection the
/// hierarchy does not show is a multi-selection the user cannot see.
fn isSelected(ed: *Editor, e: Entity) bool {
    // The current object is written on click; the SET is applied to the model
    // later in preFrame. Considering both means the row highlights in the same
    // frame the inspector and the gizmo react, not one frame later.
    if (ed.selection) |current| {
        if (current.index == e.index and current.generation == e.generation) return true;
    }
    return ed.isSelected(e);
}

/// Is a modifier held? ImGui owns the keyboard state (the window feeds it),
/// so the panel asks ImGui rather than the platform layer — one input path,
/// and the one that knows whether a text field is focused.
fn ctrlHeld() bool {
    return ui.cimgui.ember_ui_is_key_down(@intFromEnum(ui.keys.Key.LeftCtrl)) != 0 or
        ui.cimgui.ember_ui_is_key_down(@intFromEnum(ui.keys.Key.RightCtrl)) != 0;
}

/// The kinds a hierarchy row accepts, declared once — the row's `drop` needs a
/// stable address for the duration of the frame, and every row shares it.
const drop_kinds = [_][:0]const u8{ ed_mod.drag_kinds.entity, ed_mod.drag_kinds.file };

/// `e{index}g{generation}` — the inverse of the row id the tree writes.
fn parseRowEntity(row_id: []const u8) ?Entity {
    if (row_id.len < 3 or row_id[0] != 'e') return null;
    const gen_pos = std.mem.indexOfScalar(u8, row_id, 'g') orelse return null;
    const index = std.fmt.parseInt(u32, row_id[1..gen_pos], 10) catch return null;
    const gen = std.fmt.parseInt(u32, row_id[gen_pos + 1 ..], 10) catch return null;
    return Entity{ .index = index, .generation = gen };
}

/// What a drop on a row means, once, for both payload kinds:
/// an entity drop re-parents THE DRAGGED entity under the row's entity
/// (with the editor's cycle guard sitting in `reparent`), a FILE drop takes
/// the payload's extension: an image spawns a sprite child, a scene opens.
///
/// It runs inside the frame, so it only writes pending state — the acts land
/// in `preFrame`, outside the allocation guard, like always.
fn onRowDrop(arg: ?*anyopaque, row_id: []const u8, kind: []const u8, payload: []const u8) void {
    _ = arg;
    const ed = drawing orelse return;
    const target = parseRowEntity(row_id) orelse return;
    const w = ed.world();
    if (!w.isAlive(target)) return;

    if (std.mem.eql(u8, kind, ed_mod.drag_kinds.entity)) {
        const child = ed_mod.decodeEntity(payload) orelse return;
        if (child.index == target.index and child.generation == target.generation) return;
        if (!w.isAlive(child)) return;
        ed.pending_reparent_child = child;
        ed.pending_reparent_parent = target;
        return;
    }

    if (std.mem.eql(u8, kind, ed_mod.drag_kinds.file)) {
        // The payload is a NUL-terminated relative path.
        const path = std.mem.sliceTo(payload, 0);
        if (path.len == 0) return;
        const ext = extOf(path);
        if (std.ascii.eqlIgnoreCase(ext, "zson")) {
            ed.openFile(path);
        } else if (std.ascii.eqlIgnoreCase(ext, "lua")) {
            // Unity's most-used gesture: drag a script onto a Game Object.
            // The path is registered as a project behaviour and becomes this
            // entity's `Script` component in `preFrame`.
            ed.requestAttachScript(path, target);
        } else if (isImageExt(ext)) {
            ed.requestSpawnSpriteUnder(path, target);
        } else {
            ed.log(.warn, "'{s}': no importer for this file kind yet", .{path});
        }
    }
}

fn extOf(path: []const u8) []const u8 {
    const name = if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    return name[dot + 1 ..];
}

fn isImageExt(ext: []const u8) bool {
    inline for (.{ "png", "jpg", "jpeg", "bmp", "tga", "webp" }) |img| {
        if (std.ascii.eqlIgnoreCase(ext, img)) return true;
    }
    return false;
}

pub fn draw(ed: *Editor, ctx: *ui.Context) void {
    drawing = ed;
    const world = ed.world();
    buildChildMarks(world);

    // Toolbar: ONE create button, one overflow menu, one filter. The old row
    // was five icons plus a count plus five filter chips, which is a control
    // panel, not a hierarchy — and the panel header already shows the count.
    const gap = ctx.theme.metrics.gap();
    if (ui.button.icon(.{ .ctx = ctx, .id = "h.create", .icon = .plus, .variant = .primary, .tooltip = "Create entity" })) {
        ed.requestCreate();
    }
    ui.cimgui.ember_ui_same_line(0, gap);
    if (ui.button.icon(.{ .ctx = ctx, .id = "h.more", .icon = .dots, .variant = .icon, .tooltip = "Hierarchy actions" })) {
        _ = cimgui.ember_ui_open_popup(cimgui.text("h.more.popup"));
    }
    if (cimgui.ember_ui_begin_popup(cimgui.text("h.more.popup"), 0) != 0) {
        var sel: c_int = 0;
        cimgui.ember_ui_set_next_item_width(180);
        if (cimgui.ember_ui_menu_item(cimgui.text("Duplicate"), cimgui.text("Ctrl+D"), &sel, 0) != 0) ed.requestDuplicate();
        if (cimgui.ember_ui_menu_item(cimgui.text("Delete"), cimgui.text("Del"), &sel, 0) != 0) ed.requestDelete();
        cimgui.ember_ui_separator();
        if (cimgui.ember_ui_menu_item(cimgui.text("Expand All"), null, &sel, 0) != 0) ed.setAllTreeOpen(true);
        if (cimgui.ember_ui_menu_item(cimgui.text("Collapse All"), null, &sel, 0) != 0) ed.setAllTreeOpen(false);
        cimgui.ember_ui_separator();
        if (cimgui.ember_ui_menu_item(cimgui.text("Frame Selection"), cimgui.text("F"), &sel, 0) != 0) {
            ed.viewport.centerOnSelection(ed);
        }
        cimgui.ember_ui_end_popup();
    }

    // The filter is a select, not five chips: the enum already has five names
    // and a dropdown costs one line instead of a whole row.
    ui.cimgui.ember_ui_same_line(0, gap);
    var filter_index: usize = @intFromEnum(ed.hierarchy_filter);
    const filter_opts = [_]ui.select.Option{
        .{ .value = 0, .label = "All entities" },
        .{ .value = 1, .label = "Cameras" },
        .{ .value = 2, .label = "Physics" },
        .{ .value = 3, .label = "Scripts" },
        .{ .value = 4, .label = "Particles" },
    };
    if (ui.select.select(.{
        .ctx = ctx,
        .id = "h.filter.kind",
        .options = &filter_opts,
        .selected = &filter_index,
        .label_slot = 0,
        .width = @max(ui.draw.contentAvail().x, 90),
        .tooltip = "Show only entities with this component",
    })) {
        ed.hierarchy_filter = @enumFromInt(filter_index);
    }

    ui.layout.space(ctx, 0.8);
    _ = ui.input.search(.{
        .ctx = ctx,
        .id = "h.filter",
        .buf = &ed.filter_buf,
        .capacity = @intCast(ed.filter_buf.len),
        .placeholder = "Search entities…",
    });

    // The pick-parent banner. An affordance that changes what a click does
    // with no visible notice is a bug wearing an editor's clothes.
    if (ed.pick_parent) {
        ui.layout.space(ctx, 1);
        const t = &ctx.theme;
        var buf: [128]u8 = undefined;
        // The child can disappear between the click that armed the pick and
        // this draw (Delete, Stop, Open, New Scene). Never assume the handle.
        const child = ed.selection orelse {
            ed.pick_parent = false;
            return;
        };
        const name = if (world.get(child, ecs.components.Name)) |n| n.slice() else "select";
        const msg = std.fmt.bufPrint(&buf, "picking parent for {s} — Esc to cancel", .{name}) catch "picking parent";
        const list = ui.draw.itemList();
        const rect_min = ui.draw.cursorPos();
        const w = @max(ui.draw.contentAvail().x, 1);
        const h = ctx.theme.metrics.row_h();
        list.rect(ui.draw.rect(rect_min.x, rect_min.y, rect_min.x + w, rect_min.y + h), t.colors.warning.withAlpha(0.15), t.metrics.radius_sm());
        list.text(.{ .x = rect_min.x + t.metrics.pad_x(), .y = rect_min.y + (h - 14) * 0.5 }, t.colors.warning, msg);
        cimgui.ember_ui_dummy(w, h);
    }

    ui.layout.space(ctx, 0.8);
    // The list owns the rest of the panel. The old 22px footer repeated the
    // entity count that the panel header already shows and the active filter
    // that the select above already displays; two readouts for one fact read
    // as two facts.
    _ = ui.list.scrollable(ctx, "h.scroll", -1, scrollBody);
}

