//! The editor shell — one window, fixed docks, one central workspace.
//!
//! ## The composition (Unity-style layout)
//!
//! ```text
//! +--------------------------------------------------------------+
//! | File  Edit  View  Theme  Play                    (menu, 28px)|
//! +--------------------------------------------------------------+
//! | move rotate scale · grid · 2D        ▶  ⏭  ⏹   (tools, 34px)|
//! +-----------+-----------------------------------+--------------+
//! | Hierarchy | [ Scene ][ Game ][ Script ]       |  Inspector   |
//! |           +-----------------------------------+  [Lighting]  |
//! |           |        the active viewport        |              |
//! |           |                                   |              |
//! +-----------+-----------------------------------+--------------+
//! | [ Project ][ Console ]  — one bottom dock, tabs to switch    |
//! +--------------------------------------------------------------+
//! | scene.zson · 25 entities · 60 fps · 16.6 ms       (status)   |
//! +--------------------------------------------------------------+
//! ```
//!
//! Three rules decide everything else:
//!
//! 1. **The docks never move.** Hierarchy left, Inspector right, Project /
//!    Console in ONE bottom dock. Switching a tab swaps ONLY the centre.
//! 2. **Play is chrome, not a tab.** The transport sits in the main toolbar,
//!    so it is visible from every workspace, and stopping the simulation is
//!    never "switch tabs first".
//! 3. **Every seam is draggable.** The widths live on the editor (`Layout`),
//!    not in ImGui's memory, so "Reset Layout" is one assignment and a window
//!    resize cannot leave a dock at 20% of the screen.
//!
//! ## Why the centre is EMPTY on the Scene tab
//!
//! A true hole in ImGui needs docking (ROADMAP). Until then the viewport is the
//! region where no window sits: a full-centre window would make `wantsMouse()`
//! true everywhere and swallow every tilemap brush stroke. The Scene workspace
//! therefore draws nothing in the centre, and only the chrome around it is
//! submitted.
//!
//! ## Why floating windows and not `layout.panel`
//!
//! `ui.layout.panel` is `BeginChild`: a region INSIDE a parent, so it cannot be
//! a dock. The docks are top-level windows pinned with `Cond.Always` and
//! `NoDecoration | NoMove`. The day ImGui docking is wired, this file switches
//! to `DockSpace` and the bodies do not change.

const std = @import("std");
const ui = @import("ui");
const cimgui = ui.cimgui;

const ed_mod = @import("editor_state.zig");
const Editor = ed_mod.Editor;
const new_project = @import("new_project.zig");

const hierarchy_mod = @import("hierarchy.zig");
const inspector_mod = @import("inspector.zig");
const console_mod = @import("console.zig");
const tilemap_panel_mod = @import("tilemap_panel.zig");
const viewport_mod = @import("viewport.zig");
const sprite_editor_mod = @import("sprite_editor.zig");
const engine = @import("engine");
const ecs = engine.ecs;

// ── Layout constants ───────────────────────────────────────────────────────
//
// One place, so the panels line up by construction and a change to the console
// height moves the two columns above it instead of leaving a gap.

/// The sprite editor panel, owned by `main` and lent to the dock's body
/// callback (a `fn(ctx)` has no userdata, exactly like `ed_mod.active`). The
/// panel is a workspace, not a floating tool, so it gets a whole dock.
pub var active_sprite: ?*sprite_editor_mod.Panel = null;

/// The floating TileMap tool: where the shell last put it, and whether the
/// user has moved it since.
var tool_applied = ui.cimgui.Vec2{ .x = 0, .y = 0 };
var tool_placed: bool = false;
var tool_moved: bool = false;

/// The floating tool's window flags: no saved settings (it is placed by the
/// layout, not remembered), and it does not come to the front when it is
/// clicked — a tool that jumps over the panel you were reading is a tool
/// that interrupts.
const tool_flags: u32 = cimgui.WindowFlags.NoSavedSettings |
    cimgui.WindowFlags.NoBringToFrontOnFocus;

const top_h: f32 = 28;
/// The full-width main toolbar (transform tools, gizmos, centred transport).
const toolbar_h: f32 = 34;
/// The tab strip above the viewport: Scene / Game / Script / Sprite.
const tabs_h: f32 = 30;
/// The tabs inside the bottom dock (Project / Console).
const bottom_tabs_h: f32 = 28;
const status_h: f32 = 22;
/// The drag target at a seam. Wider than the 2px line it draws: a 2px hit box
/// is a divider nobody can grab, and the visible thing stays 2px.
const grip_w: f32 = 7;
const transport_w: f32 = 104;

/// The viewport HUD was removed: it was a floating window that ate the pointer
/// and repeated the main toolbar. Nothing reserves space for it any more.
const hud_h: f32 = 0;
/// The viewport may never be squeezed below this by the side docks.
const min_center: f32 = 260;

/// The extra `WindowFlags` every pinned dock shares: no frame, no dragging, no
/// remembered geometry. `NoBringToFrontOnFocus` is what stops a click in the
/// hierarchy from putting the hierarchy on top of the inspector.
///
/// The flags are spelled out rather than written as `NoDecoration`, because
/// `NoDecoration` includes `NoScrollbar` — and a dock that lists a thousand
/// entities has to scroll. A dock is a PANEL: it draws its own header, so it
/// has no title bar, but its content is a document and the document scrolls.
const dock_flags: u32 = cimgui.WindowFlags.NoTitleBar |
    cimgui.WindowFlags.NoResize |
    cimgui.WindowFlags.NoCollapse |
    cimgui.WindowFlags.NoMove |
    cimgui.WindowFlags.NoSavedSettings |
    cimgui.WindowFlags.NoBringToFrontOnFocus;

/// Chrome strips (tabs, transport, status) must not scroll: their content is
/// exactly their height by construction, and a scrollbar in a 22px bar is a
/// bar that lost 10px to nothing.
const no_scroll: u32 = cimgui.WindowFlags.NoScrollbar | cimgui.WindowFlags.NoScrollWithMouse;

// ── Geometry ───────────────────────────────────────────────────────────────

/// Where every region goes this frame. Computed once, so two panels cannot
/// disagree about where the console starts.
///
/// It is computed by `main` BEFORE the frame, not inside `draw`, because the
/// viewport needs it: the scene is drawn into the centre rectangle, and the
/// pointer is measured from that rectangle's origin. A layout that only
/// existed while the docks were drawing would leave the viewport a frame
/// behind the panel it sits in.
pub const Geometry = struct {
    /// Top of the three columns (below menu + main toolbar).
    y0: f32,
    left: f32,
    right: f32,
    /// Total height of the bottom dock, INCLUDING its own tab strip.
    console_h: f32,
    center_x: f32,
    center_w: f32,
    center_h: f32,
    /// Height of the workspace tab strip carved out of the centre column.
    view_tabs_h: f32,
    /// Height of the History dock at the bottom of the right column.
    history_h: f32,
    status_y: f32,

    /// The rectangle the scene is drawn in: the centre column, from under the
    /// workspace tabs down to the bottom dock. The viewport is the absence of
    /// a window — the tab strip is a dock painted on top of its top edge.
    pub fn centerRect(self: Geometry) viewport_mod.Region {
        return .{
            .x = self.center_x,
            .y = self.y0 + self.view_tabs_h,
            .w = self.center_w,
            .h = @max(self.center_h - self.view_tabs_h, 1),
        };
    }
};

/// The layout for this frame. Public because the viewport needs the same
/// numbers the docks do, and two computations of the same layout are two
/// answers waiting to disagree.
pub fn layout(ed: *const Editor, w: f32, h: f32) Geometry {
    var g: Geometry = .{
        .y0 = top_h + (if (ed.show_scene_toolbar) toolbar_h else 0),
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
    // The side docks give room back to the viewport when the window shrinks,
    // proportionally, so neither one becomes the only one on screen.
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
    // Project and Console share this dock; it exists while EITHER is visible.
    g.console_h = if (ed.panels.assets or ed.panels.console)
        std.math.clamp(ed.layout.console, bottom_tabs_h + 80, columns_room * 0.6)
    else
        0;
    g.center_h = @max(columns_room - g.console_h, 1);
    // The tab strip belongs to the viewport, not to the side docks: hierarchy
    // and inspector line up with its top edge the way Unity's panels do.
    g.view_tabs_h = @min(tabs_h, g.center_h * 0.2);
    g.history_h = if (ed.show_history)
        @min(ed.layout.history, g.center_h * 0.45)
    else
        0;

    return g;
}

// ── The pinned-window helper ───────────────────────────────────────────────

const Dock = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    menu_bar: bool = false,
    /// False for the transport strip: it has to show the tab bar's surface
    /// behind it, or it is a 104px rectangle of a different colour.
    background: bool = true,
    /// Window padding override. `null` keeps the theme's (a dock's content has
    /// to breathe); chrome strips set their own so a 26px control fits in a
    /// 34px bar.
    pad: ?[2]f32 = null,
    extra_flags: u32 = 0,
};

/// A dock: a pinned, undecorated, square-cornered window that paints its own
/// surface. Everything in the shell that is not the viewport goes through here,
/// which is what keeps the chrome consistent.
fn dock(ctx: *ui.Context, id: []const u8, d: Dock, body: *const fn (ctx: *ui.Context) void) void {
    const t = &ctx.theme;

    var vars: c_int = 0;
    var cols: c_int = 0;
    cimgui.ember_ui_push_style_var_f(@backingInt(cimgui.StyleVar.WindowRounding), 0);
    vars += 1;
    // Child windows inherit the THEME's rounding (6px) unless a dock says
    // otherwise. A scrollable list or a split pane inside a square dock then
    // paints a rounded, darker blob over the square surface — the "black egg"
    // that shows up in the seam between the file browser and the inspector.
    // Children of a dock are part of the same panel: square corners, same
    // surface colour, no hole in the layout.
    cimgui.ember_ui_push_style_var_f(@backingInt(cimgui.StyleVar.ChildRounding), 0);
    vars += 1;
    if (d.pad) |p| {
        cimgui.ember_ui_push_style_var_v2(@backingInt(cimgui.StyleVar.WindowPadding), p[0], p[1]);
        vars += 1;
    }
    if (d.background) {
        // A dock is a SURFACE, not a hole in the window. The viewport behind it
        // is the scene, which has nothing to do with the docks' colour.
        cimgui.ember_ui_push_style_color(
            @backingInt(cimgui.Col.WindowBg),
            @intCast(t.colors.surface.pack()),
        );
        cols += 1;
        // Without this, an empty child region falls back to ImGui's ChildBg —
        // pure black — and reads as a missing panel rather than an empty one.
        cimgui.ember_ui_push_style_color(
            @backingInt(cimgui.Col.ChildBg),
            @intCast(t.colors.surface.pack()),
        );
        cols += 1;
    }
    defer {
        if (cols > 0) cimgui.ember_ui_pop_style_color(cols);
        cimgui.ember_ui_pop_style_var(vars);
    }

    ui.layout.floating(ctx, id, .{
        .x = d.x,
        .y = d.y,
        .w = d.w,
        .h = d.h,
        .resizable = false,
        .fixed = true,
        .menu_bar = d.menu_bar,
        .flags = dock_flags | d.extra_flags | (if (d.background) 0 else cimgui.WindowFlags.NoBackground),
    }, body);
}

// ── Draggable seams ────────────────────────────────────────────────────────
//
// `ui.layout.splitter` splits a region INSIDE one window (it lays out at the
// cursor). The docks are separate windows, so the seam between two of them is
// its own 7px window whose whole body is one invisible button. The trick is
// that it WRITES the value: the layout reads it next frame, and the drag is
// therefore one line of arithmetic instead of a re-layout pass.

const Grip = struct {
    id: []const u8,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    axis: enum { vertical, horizontal },
    /// The value this seam moves: a width, a height, or the split fraction.
    value: *f32,
    /// Which way a positive mouse delta moves the value. The inspector's seam
    /// is on its LEFT edge, so dragging right makes the inspector narrower.
    sign: f32 = 1,
    /// Deltas in pixels -> units of `value`. The split is a fraction of the
    /// column, so its scale is 1/height.
    scale: f32 = 1,
    min: f32 = 0,
    max: f32 = 10000,
};

/// The grip being drawn. `ui.layout.floating` takes a bare `fn (*Context) void`
/// and Zig has no closures, so the body reads this — immediate mode means it is
/// already set by the time `floating` calls the body, and cleared right after.
var grip_pending: Grip = undefined;

fn grip(ctx: *ui.Context, g: Grip) void {
    grip_pending = g;
    defer grip_pending = undefined;

    cimgui.ember_ui_push_style_var_v2(@backingInt(cimgui.StyleVar.WindowPadding), 0, 0);
    defer cimgui.ember_ui_pop_style_var(1);

    ui.layout.floating(ctx, g.id, .{
        .x = g.x,
        .y = g.y,
        .w = g.w,
        .h = g.h,
        .resizable = false,
        .fixed = true,
        .flags = dock_flags | no_scroll | cimgui.WindowFlags.NoBackground,
    }, gripBody);
}

fn gripBody(ctx: *ui.Context) void {
    const g = grip_pending;
    const t = &ctx.theme;

    const avail = ui.draw.contentAvail();
    _ = cimgui.ember_ui_invisible_button(ui.cimgui.textLit("##grip"), @max(avail.x, 1), @max(avail.y, 1), 0);
    const hovered = cimgui.ember_ui_is_item_hovered(cimgui.HoveredFlags.None) != 0;
    const active = cimgui.ember_ui_is_item_active() != 0;

    if (active) {
        const mouse = &ctx.window.input.mouse;
        const delta = if (g.axis == .vertical) mouse.dx else mouse.dy;
        if (delta != 0) {
            const next = g.value.* + delta * g.sign * g.scale;
            g.value.* = std.math.clamp(next, g.min, @max(g.max, g.min));
        }
    }

    const r = ui.draw.itemRect();
    const list = ui.draw.itemList();
    // A 2px line, not a filled 7px band: the band is the GRAB TARGET. Idle is
    // the same border colour as every other rule, so an untouched layout reads
    // as panels separated by hairlines rather than by stripes.
    const col = if (active)
        t.colors.accent
    else if (hovered)
        t.colors.border_strong
    else
        t.colors.border;

    switch (g.axis) {
        .vertical => {
            const cx = (r.min.x + r.max.x) * 0.5;
            list.rect(ui.draw.rect(cx - 1, r.min.y, cx + 1, r.max.y), col, 0);
        },
        .horizontal => {
            const cy = (r.min.y + r.max.y) * 0.5;
            list.rect(ui.draw.rect(r.min.x, cy - 1, r.max.x, cy + 1), col, 0);
        },
    }
}

// ── Panel bodies ───────────────────────────────────────────────────────────

//
// `ui.layout.floating` takes a `*const fn(*Context) void` and Zig has no
// closures, so each body reaches the editor through `ed_mod.active` — set once
// per frame by `draw` and cleared at the end of it.

fn drawHierarchy(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const count = ed.model.entityCount();
    var buf: [48]u8 = undefined;
    header(ctx, std.fmt.bufPrint(&buf, "Hierarchy  ({d})", .{count}) catch "Hierarchy", .panel_hierarchy);
    hierarchy_mod.draw(ed, ctx);
}

const StripTab = struct {
    id: [:0]const u8,
    label: []const u8,
    icon: ?ui.Icon = null,
    dot: ?ui.Rgba = null,
};

/// A row of tabs for editor chrome, drawn from the same primitives as the
/// transport buttons. `ui.Tabs` reserves a full-width bar row and then submits
/// its items on the NEXT row — fine for a tall panel, invisible in a 30px
/// strip. Here the hit box, the paint and the label share one rectangle, and
/// `SameLine` keeps all the tabs on the row they are painted on.
fn drawTabStrip(ctx: *ui.Context, tabs: []const StripTab, selected: *usize, height: f32, underline: bool) void {
    const t = &ctx.theme;
    const m = t.metrics;
    const list = ui.draw.itemList();
    const h = @min(@max(height, 22), tabs_h + 6);

    for (tabs, 0..) |tab, i| {
        if (i != 0) cimgui.ember_ui_same_line(0, 0);
        const icon_w: f32 = if (tab.icon != null) 20 else 0;
        const dot_w: f32 = if (tab.dot != null) 10 else 0;
        const w = m.pad_x() * 2 + icon_w + ui.draw.textSize(tab.label).x + dot_w;
        const hit = ui.widget.submit(tab.id, w, h, false);
        const sel = i == selected.*;

        if (sel) {
            list.rect(hit.rect, t.colors.surface_hi, m.radius_sm());
            if (underline) {
                list.rect(
                    ui.draw.rect(hit.rect.min.x, hit.rect.min.y, hit.rect.max.x, hit.rect.min.y + m.focus_ring()),
                    t.colors.accent,
                    1,
                );
            }
        } else if (hit.hovered) {
            list.rect(hit.rect, t.colors.surface_hi.withAlpha(0.5), m.radius_sm());
        }

        const fg = if (sel) t.colors.text else t.colors.text_dim;
        var tx = hit.rect.min.x + m.pad_x();
        if (tab.icon) |icon| {
            ui.icons.render(list, icon, .{ .x = tx + 8, .y = ui.draw.center(hit.rect).y }, fg, 16, 0);
            tx += icon_w;
        }
        list.text(.{ .x = tx, .y = hit.rect.min.y + (h - 16) * 0.5 }, fg, tab.label);
        if (tab.dot) |dot| {
            list.circle(.{ .x = hit.rect.max.x - 6, .y = ui.draw.center(hit.rect).y }, 3, dot);
        }
        if (hit.clicked) selected.* = i;
    }
}

/// Unity's Inspector header: two real tabs and the lock, on a strip that is
/// present even when nothing is selected. The tabs used to live inside the
/// scroll body, which meant they vanished exactly when the user wanted them —
/// to switch to Lighting with an empty scene.
fn drawInspector(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    inspectorTabs(ctx);
    inspector_mod.draw(ed, ctx);
}

fn inspectorTabs(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const t = &ctx.theme;

    const tabs = [_]StripTab{
        .{ .id = "inspector.components", .label = "Inspector" },
        .{ .id = "inspector.lighting", .label = "Lighting" },
    };
    var sel: usize = if (ed.inspector_mode == .components) 0 else 1;
    drawTabStrip(ctx, &tabs, &sel, tabs_h, true);
    ed.inspector_mode = if (sel == 0) .components else .lighting;

    // The lock sits on the same header row, next to the tabs.
    cimgui.ember_ui_same_line(0, @max(t.metrics.gap() * 2, 4));
    if (ui.button.icon(.{
        .ctx = ctx,
        .id = "insp.lock.header",
        .icon = .lock_,
        .variant = if (ed.inspector_locked) .primary else .icon,
        .tooltip = if (ed.inspector_locked) "Unlock inspector" else "Lock inspector on this entity",
    })) ed.toggleInspectorLock();
}

fn drawHistory(ctx: *ui.Context) void {
    header(ctx, "History", .list_);
    _ = ui.list.scrollable(ctx, "hist.scroll", -1, drawHistoryRows);
}

fn drawHistoryRows(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const model = ed.model;
    const total = model.historyLen();
    if (total == 0) {
        ui.text.caption(ctx, "no edits yet");
        return;
    }
    // Newest first, like every undo history. Index `i + 1` is the cursor we
    // land on if we revert that act: undoing the last act returns to `total-1`.
    var i: usize = total;
    while (i > 0) {
        i -= 1;
        const label = model.historyLabel(i);
        const done = i + 1 <= model.undoDepth();
        var id_buf: [40]u8 = undefined;
        if (ui.Button(.{
            .ctx = ctx,
            .id = std.fmt.bufPrint(&id_buf, "hist.{d}", .{i}) catch "hist.item",
            .text = label,
            .variant = if (i + 1 == model.undoDepth()) .primary else .ghost,
            .width = @max(ui.draw.contentAvail().x - 4, 1),
            .tooltip = if (done) "Revert to here" else "Redo to here",
        })) {
            ed.pending_history_target = i + 1;
        }
    }
}

/// The bottom dock shows ONE of the two panels at a time. Both are real
/// panels — the tab bar only decides which one owns the region — so the asset
/// browser is no longer squeezed into a 200px left-column strip and the log
/// can be widened to read a stack trace.
fn drawBottomDock(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;

    // A hidden panel loses its tab. If the visible tab was just hidden, fall
    // through to the other one rather than showing an empty strip.
    var tabs_buf: [2]StripTab = undefined;
    var index_map: [2]ed_mod.BottomTab = undefined;
    var n: usize = 0;
    if (ed.panels.assets) {
        tabs_buf[n] = .{ .id = "bottom.project", .label = "Project", .icon = .folder };
        index_map[n] = .project;
        n += 1;
    }
    if (ed.panels.console) {
        tabs_buf[n] = .{
            .id = "bottom.console",
            .label = "Console",
            .icon = .list_,
            .dot = if (ed.console.errorCount() > 0) ctx.theme.colors.danger else null,
        };
        index_map[n] = .console;
        n += 1;
    }
    if (n == 0) return;

    var selected: usize = 0;
    for (index_map[0..n], 0..) |tab, i| {
        if (tab == ed.bottom_tab) selected = i;
    }
    drawTabStrip(ctx, tabs_buf[0..n], &selected, bottom_tabs_h, false);
    ed.bottom_tab = index_map[@min(selected, n - 1)];

    // The tab row leaves the cursor on the next line, so the panel body starts
    // exactly below the strip.
    drawBottomBody(ctx, @min(selected, n - 1));
}

fn drawBottomBody(ctx: *ui.Context, index: usize) void {
    const ed = ed_mod.active.?;
    // Resolve the index against the SAME visible-tab list drawBottomDock built.
    var n: usize = 0;
    if (ed.panels.assets) {
        if (n == index) {
            ed.assets.draw(ctx);
            return;
        }
        n += 1;
    }
    if (ed.panels.console) {
        if (n == index) {
            console_mod.draw(&ed.console, ctx);
            drawConsolePrompt(ctx);
            return;
        }
        n += 1;
    }
    // A panel was hidden between the tab strip and the body (a queued action
    // can do that). Leave an explanation rather than an unexplained blank.
    ui.text.caption(ctx, "no visible panel");
}

/// The `>` prompt at the bottom of the console. Commands are dispatched through
/// the SAME table as the command palette, so adding an action to one cannot
/// silently miss from the other. History and completion are fixed buffers on
/// `Console`: nothing here allocates inside the frame.
fn drawConsolePrompt(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const c = &ed.console;
    const gap = ctx.theme.metrics.gap();

    cimgui.ember_ui_separator();
    ui.text.caption(ctx, ">");
    cimgui.ember_ui_same_line(0, gap);

    _ = ui.input.textField(.{
        .ctx = ctx,
        .id = "console.prompt",
        .buf = &c.command_buf,
        .capacity = @intCast(c.command_buf.len),
        .placeholder = "command…  (help, clear, echo, or any palette action)",
        .width = @max(ui.draw.contentAvail().x - 6, 40),
        .on_enter = onConsoleEnter,
        .ctx_arg = ed,
    });
    const focused = cimgui.ember_ui_is_item_focused() != 0;

    // Up/Down walk the history, Tab completes the first matching palette
    // action. All three are ignored unless the prompt owns the focus.
    if (focused and cimgui.ember_ui_is_key_pressed(@backingInt(ui.keys.Key.UpArrow), 0) != 0 and c.command_cursor > 0) {
        c.command_cursor -= 1;
        copyIntoCommandBuf(c, c.historyAt(c.command_cursor));
    }
    if (focused and cimgui.ember_ui_is_key_pressed(@backingInt(ui.keys.Key.DownArrow), 0) != 0 and c.command_cursor < c.command_history_len) {
        c.command_cursor += 1;
        if (c.command_cursor == c.command_history_len) {
            c.command_buf[0] = 0;
        } else {
            copyIntoCommandBuf(c, c.historyAt(c.command_cursor));
        }
    }
    if (focused and cimgui.ember_ui_is_key_pressed(@backingInt(ui.keys.Key.Tab), 0) != 0) {
        if (firstCommandMatch(std.mem.sliceTo(&c.command_buf, 0))) |title| copyIntoCommandBuf(c, title);
    }

    if (firstCommandMatch(std.mem.sliceTo(&c.command_buf, 0))) |title| {
        var hint_buf: [96]u8 = undefined;
        const hint = std.fmt.bufPrint(&hint_buf, "Tab  {s}", .{title}) catch "";
        ui.text.caption(ctx, hint);
    }
}

fn copyIntoCommandBuf(c: *console_mod.Console, text: []const u8) void {
    const n = @min(text.len, c.command_buf.len - 1);
    @memcpy(c.command_buf[0..n], text[0..n]);
    c.command_buf[n] = 0;
}

fn startsWithFold(text: []const u8, prefix: []const u8) bool {
    if (prefix.len > text.len) return false;
    for (prefix, 0..) |ch, i| {
        if (std.ascii.toLower(ch) != std.ascii.toLower(text[i])) return false;
    }
    return true;
}

fn firstCommandMatch(query: []const u8) ?[]const u8 {
    if (query.len == 0) return null;
    for (commands) |cmd| {
        if (startsWithFold(cmd.title, query)) return cmd.title;
    }
    return null;
}

fn onConsoleEnter(arg: ?*anyopaque) void {
    const ed: *ed_mod.Editor = @ptrCast(@alignCast(arg orelse return));
    const c = &ed.console;
    const raw = std.mem.sliceTo(&c.command_buf, 0);
    const line = std.mem.trim(u8, raw, " \t\r");
    if (line.len == 0) return;

    ed.log(.info, "> {s}", .{line});
    c.pushCommand(line);
    c.command_buf[0] = 0;

    if (std.ascii.eqlIgnoreCase(line, "help")) {
        for (commands) |cmd| ed.log(.info, "  {s}  — {s}", .{ cmd.title, cmd.path });
        ed.log(.info, "  Clear  — empty the console", .{});
        ed.log(.info, "  Echo   — repeat the rest of the line", .{});
        return;
    }
    if (std.ascii.eqlIgnoreCase(line, "clear")) {
        c.clear();
        return;
    }
    if (startsWithFold(line, "echo ")) {
        ed.log(.info, "{s}", .{std.mem.trim(u8, line[5..], " \t")});
        return;
    }
    if (std.ascii.eqlIgnoreCase(line, "fps")) {
        ed.log(.info, "{d:.0} fps · {d:.1} ms", .{ if (ed.frame_dt > 0) 1 / ed.frame_dt else @as(f32, 0), ed.frame_dt * 1000.0 });
        return;
    }
    for (commands) |cmd| {
        if (std.ascii.eqlIgnoreCase(line, cmd.title)) {
            cmd.run(ed);
            ed.log(.success, "{s}", .{cmd.title});
            return;
        }
    }
    ed.log(.err, "unknown command '{s}' — try help", .{line});
}

fn drawTilemap(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    // Did the user drag the tool? The window's position is not the one the
    // shell put there, so the tool is theirs now and stops following the
    // layout.
    const p = ui.draw.windowPos();
    if (tool_placed and (p.x != tool_applied.x or p.y != tool_applied.y)) {
        tool_moved = true;
    }

    if (ed.tilemap) |panel| {
        panel.drawContents(ctx);
    } else {
        ui.text.caption(ctx, "no tilemap panel");
    }
}

/// The sprite workspace's dock body. The panel pointer is lent by `main` the
/// same way `ed_mod.active` is: a dock callback is a bare `fn(ctx)`, so this is
/// the one place that reaches the panel without owning it.
fn drawSprite(ctx: *ui.Context) void {
    if (active_sprite) |panel| {
        panel.draw(ctx);
    } else {
        ui.text.caption(ctx, "sprite editor unavailable");
    }
}

/// The document outline: functions and locals from the SAME parse that feeds
/// diagnostics and completion. Clicking a row jumps the caret; no analysis
/// happens here — the rows were computed outside the frame guard.
fn drawOutline(ctx: *ui.Context) void {
    header(ctx, "Outline", .list_);
    const ed = ed_mod.active.?;
    const pane = ed.activePane() orelse {
        ui.text.caption(ctx, "no document");
        return;
    };
    if (pane.outline_rows.len == 0) {
        ui.text.caption(ctx, "no symbols in this file");
        return;
    }
    _ = ui.list.scrollable(ctx, "outline.scroll", -1, drawOutlineRows);
}

fn drawOutlineRows(ctx: *ui.Context) void {
    const pane = ed_mod.active.?.activePane() orelse return;
    for (pane.outline_rows) |row| {
        const r = ui.list.row(.{
            .id = std.fmt.bufPrint(&outline_id_buf, "outline.{d}", .{row.start}) catch "outline",
            .label = row.name,
            .icon = if (row.kind == .fun) .play else .dot_,
            .depth = row.depth,
        }, .{ .ctx = ctx, .indent = 12 });
        if (r.clicked or r.activated) pane.jumpTo(row.start);
    }
}

var outline_id_buf: [40]u8 = undefined;

/// The Godot-style Help panel. It takes the Outline's slot while open, so the
/// right column never grows a fourth dock and the answer appears where the user
/// was already looking. Ctrl+Click fills `help_topic`.
fn drawHelp(ctx: *ui.Context) void {
    header(ctx, "Help", .file);
    const pane = ed_mod.active.?.activePane() orelse {
        ui.text.caption(ctx, "no document");
        return;
    };
    if (pane.help_topic == null) {
        ui.text.caption(ctx, "Ctrl+Click a name to read its documentation");
        return;
    }
    _ = ui.list.scrollable(ctx, "help.scroll", -1, drawHelpBody);
}

fn drawHelpBody(ctx: *ui.Context) void {
    const pane = ed_mod.active.?.activePane() orelse return;
    const topic = pane.help_topic orelse return;
    if (ui.button.icon(.{
        .ctx = ctx,
        .id = "help.close",
        .icon = .close,
        .variant = .icon,
        .tooltip = "Close help",
    })) {
        pane.help_open = false;
        pane.help_topic = null;
    }
    ui.layout.space(ctx, 0.5);
    ui.text.caption(ctx, topic.name);
    if (topic.signature.len > 0) ui.text.caption(ctx, topic.signature);
    if (topic.summary.len > 0) {
        ui.layout.space(ctx, 0.5);
        ui.text.caption(ctx, topic.summary);
    }
    for (topic.params) |p| {
        var line_buf: [160]u8 = undefined;
        var def_buf: [64]u8 = undefined;
        const default = if (p.default) |d|
            std.fmt.bufPrint(&def_buf, " = {s}", .{d}) catch ""
        else
            "";
        const line = std.fmt.bufPrint(&line_buf, "{s}: {s}{s}", .{
            p.name, @tagName(p.kind), default,
        }) catch continue;
        ui.text.caption(ctx, line);
        if (p.doc.len > 0) ui.text.caption(ctx, p.doc);
    }
    for (topic.returns) |r| {
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "→ {s}  {s}", .{ @tagName(r.kind), r.doc }) catch continue;
        ui.text.caption(ctx, line);
    }
    if (topic.example.len > 0) {
        ui.layout.space(ctx, 1);
        ui.text.caption(ctx, "Example:");
        ui.text.caption(ctx, topic.example);
    }
}

fn drawCurve(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    ed.curve_panel.draw(ctx);
}

fn drawAudio(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    ed.audio_panel.save_flag = &ed.pending_save_mixer;
    ed.audio_panel.draw(ctx, ed.audio.audio);
}

fn drawPane(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    if (ed.pane_count == 0) {
        ui.text.caption(ctx, "no code pane");
        return;
    }

    // ── Document tabs ─────────────────────────────────────────────────────
    // A tab is ONE surface: icon, filename, dirty dot and close live inside
    // the same rectangle, the active tab shares the editor's background and
    // carries a 2px accent rule on top — the VSCode shape. The previous strip
    // was a primary button plus a separate close button floating next to it,
    // which read as two unrelated controls and doubled the width per document.
    const t = &ctx.theme;
    const tab_h: f32 = 30.0;
    const bar_origin = ui.draw.cursorScreenPos();
    const bar_local = ui.draw.cursorPos();
    const bar_w = ui.draw.contentAvail().x;
    const tab_list = ui.draw.itemList();
    const bar = ui.draw.rect(bar_origin.x, bar_origin.y, bar_origin.x + bar_w, bar_origin.y + tab_h);
    tab_list.rect(bar, t.colors.surface, 0);
    tab_list.separator(ui.draw.rect(bar.min.x, bar.max.y - 1, bar.max.x, bar.max.y), t.colors.border);

    var tab_rects: [ed_mod.max_panes]cimgui.Rect = undefined;
    var tab_count: usize = 0;
    var tab_x = bar_origin.x;
    var i: usize = 0;
    while (i < ed.pane_count) : (i += 1) {
        const pane = ed.pane_slots[i] orelse continue;
        var label_buf: [96]u8 = undefined;
        var id_buf: [32]u8 = undefined;
        var close_buf: [32]u8 = undefined;
        const base_label = if (pane.path.len > 0)
            std.fs.path.basename(pane.path)
        else
            std.fmt.bufPrint(&label_buf, "Untitled-{d}", .{i + 1}) catch "Untitled";
        const label_w = @min(ui.draw.textSize(base_label).x, 168.0);
        const dirty = pane.buffer.isDirty();
        const w = label_w + 52 + (if (dirty) @as(f32, 10) else 0);
        if (tab_x + w > bar_origin.x + bar_w and i != 0) break; // no room; tabs scroll later

        const r = ui.draw.rect(tab_x, bar_origin.y, tab_x + w, bar_origin.y + tab_h - 1);
        const active = i == ed.active_pane;
        const hovered = ctx.window.input.mouse.x >= r.min.x and ctx.window.input.mouse.x <= r.max.x and
            ctx.window.input.mouse.y >= r.min.y and ctx.window.input.mouse.y <= r.max.y;
        tab_list.rect(r, if (active) t.colors.bg else if (hovered) t.colors.surface_hi else t.colors.surface, 0);
        if (active) {
            tab_list.rect(ui.draw.rect(r.min.x, r.min.y, r.max.x, r.min.y + 2), t.colors.accent, 0);
        } else {
            tab_list.separator(ui.draw.rect(r.max.x - 1, r.min.y + 6, r.max.x, r.max.y - 6), t.colors.border);
        }

        tab_list.pushClip(r, true);
        ui.icons.render(tab_list, .file, .{ .x = r.min.x + 10, .y = r.min.y + (tab_h - 14) * 0.5 }, if (active) t.colors.accent_text else t.colors.text_faint, 12, 0);
        tab_list.text(.{ .x = r.min.x + 28, .y = r.min.y + (tab_h - 16) * 0.5 }, if (active) t.colors.text else t.colors.text_dim, base_label);
        if (dirty) {
            const dx = @min(r.min.x + 28 + ui.draw.textSize(base_label).x + 6, r.max.x - 22);
            tab_list.circle(.{ .x = dx + 3, .y = r.min.y + tab_h * 0.5 }, 3.0, t.colors.accent_text);
        }
        tab_list.popClip();

        // The tab's hit area and the close hit area are siblings, not nested:
        // the close button is submitted over the last 22px of the tab.
        ui.draw.setCursorPos(.{ .x = tab_x, .y = bar_origin.y });
        const hit = ui.widget.submit(ui.cimgui.text(std.fmt.bufPrint(&id_buf, "doc.tab.{d}", .{i}) catch "doc.tab"), w - 24, tab_h - 1, false);
        if (hit.clicked) {
            ed.active_pane = i;
            ed.pane = pane;
            if (ed.split) ed.split_left = i;
        }
        ui.draw.setCursorPos(.{ .x = bar_local.x + (tab_x - bar_origin.x) + w - 22, .y = bar_local.y + 5 });
        if (ui.button.icon(.{
            .ctx = ctx,
            .id = std.fmt.bufPrint(&close_buf, "doc.close.{d}", .{i}) catch "doc.close",
            .icon = .close,
            .width = 18,
            .height = 20,
            .tooltip = "Close (Ctrl+W)",
        })) ed.requestClosePane(i);
        tab_rects[i] = r;
        tab_count += 1;
        tab_x += w;
    }

    // ── Drag to reorder ────────────────────────────────────────────────────
    // `tab_rects` came from the buttons themselves, so the hit area matches
    // what the user sees instead of an estimate from the label width.
    {
        const mouse = &ctx.window.input.mouse;
        if (mouse.justPressed(0)) {
            ed.drag_tab = null;
            for (tab_rects[0..tab_count], 0..) |r, idx| {
                if (mouse.x >= r.min.x and mouse.x <= r.max.x and
                    mouse.y >= r.min.y and mouse.y <= r.max.y)
                {
                    ed.drag_tab = idx;
                    ed.drag_start_x = mouse.x;
                    break;
                }
            }
        }
        if (ed.drag_tab) |from| {
            if (!mouse.down(0)) {
                ed.drag_tab = null;
            } else {
                const width = @max(tab_rects[from].max.x - tab_rects[from].min.x, 40.0);
                const dx = mouse.x - ed.drag_start_x;
                if (dx >= width and from + 1 < ed.pane_count) {
                    ed.moveTab(from, from + 1);
                    ed.drag_tab = null;
                } else if (dx <= -width and from > 0) {
                    ed.moveTab(from, from - 1);
                    ed.drag_tab = null;
                }
            }
        }
    }
    // The tab bar is painted with draw-lists, but the layout cursor still sits
    // after the LAST close button. Park it at the start of the row below the
    // bar: otherwise `contentAvail()` measures from the last tab's right edge
    // and the editor below is squeezed into whatever width is left.
    ui.draw.setCursorPos(.{ .x = bar_local.x, .y = bar_local.y + tab_h });

    // ── Split editor ──────────────────────────────────────────────────────
    // Two child regions inside the SAME dock: the outer shell, the menu and
    // the tab strip stay shared, and each half gets the full pane chrome.
    if (!ed.split or ed.pane_count < 2) {
        ed.split = false;
        if (ed.activePane()) |pane| pane.drawContents(ctx, 0);
        return;
    }

    const avail = ui.draw.contentAvail();
    const area = ui.draw.cursorScreenPos();
    const gap = ctx.theme.metrics.gap();
    const half_w = @max((avail.x - gap) * 0.5, 80.0);
    const left_i = @min(ed.split_left, ed.pane_count - 1);
    const right_i = @min(ed.split_right, ed.pane_count - 1);

    // The divider is published BEFORE the draw ends so the input loop of the
    // NEXT frame can choose the half under the pointer without waiting for a
    // click to be processed here.
    ed.split_divider_x = area.x + half_w + gap * 0.5;
    const mouse = &ctx.window.input.mouse;
    if (mouse.x >= area.x and mouse.x <= area.x + avail.x and mouse.justPressed(0)) {
        ed.split_side = if (mouse.x < ed.split_divider_x) .left else .right;
    }

    ui.cimgui.ember_ui_push_id_str(ui.cimgui.text("split.left"));
    const left_visible = ui.cimgui.ember_ui_begin_child("pane", half_w, avail.y, 0, 0) != 0;
    if (left_visible) {
        if (ed.pane_slots[left_i]) |p| p.drawContents(ctx, 0);
    }
    ui.cimgui.ember_ui_end_child();
    ui.cimgui.ember_ui_pop_id();

    ui.cimgui.ember_ui_same_line(0, gap);

    ui.cimgui.ember_ui_push_id_str(ui.cimgui.text("split.right"));
    const right_visible = ui.cimgui.ember_ui_begin_child("pane", 0, avail.y, 0, 0) != 0;
    if (right_visible) {
        if (ed.pane_slots[right_i]) |p| p.drawContents(ctx, 0);
    }
    ui.cimgui.ember_ui_end_child();
    ui.cimgui.ember_ui_pop_id();

    // A visible seam. Without it two code views read as one document with a
    // mysterious gap in the middle. The tab strip above took its own list
    // (`tab_list`); this one is for the seam at the END of the same window.
    const seam_list = ui.draw.itemList();
    const sx = area.x + half_w + gap * 0.5;
    seam_list.rect(ui.draw.rect(sx - 1, area.y, sx + 1, area.y + avail.y), ctx.theme.colors.border_strong, 0);
}

/// A panel's own title. Pinned docks have no ImGui title bar, so without this
/// the layout is four anonymous regions. The 28px accent rule under the label
/// is the chrome's one signature: the same mark on every dock, so "where a
/// panel starts" is readable from across the room.
///
/// The ICON is the point of the header: a picture of a tree says "hierarchy"
/// before the word does, and it is the same picture the tab uses, so the panel
/// and its tab look like the same thing.
fn header(ctx: *ui.Context, name: []const u8, icon: ui.Icon) void {
    const t = &ctx.theme;

    // The icon is an ITEM, not a picture painted on top of the panel: a dummy
    // reserves its box, the icon is drawn in that box, and the title follows
    // it. Painting it by hand meant guessing where the panel's content
    // started, and the guess was wrong — the icon ended up in the top-left
    // corner of the screen, and the panel had no icon at all.
    cimgui.ember_ui_dummy(16, 16);
    const r = ui.draw.itemRect();
    ui.icons.render(ui.draw.itemList(), icon, ui.draw.center(r), t.colors.text_dim, 16, 0);
    cimgui.ember_ui_same_line(0, 6);

    ui.text.title(ctx, name);
    const after = ui.draw.cursorPos();
    ui.draw.itemList().rect(
        ui.draw.rect(r.min.x, after.y + 1, r.min.x + 28, after.y + 3),
        t.colors.accent,
        1,
    );
    ui.layout.space(ctx, 0.5);
}

// ── Frame ──────────────────────────────────────────────────────────────────

/// Draws the entire editor UI for one frame. Called from `main.zig` inside the
/// ImGui frame, after `ui_ctx.newFrame` and before `ui_ctx.drawCommands`.
///
/// The geometry comes in from the caller: `main` computes it before the
/// frame, because the viewport needs the same numbers (the scene is drawn
/// into the centre rectangle) and two computations of a layout are two
/// answers waiting to disagree.
pub fn draw(ed: *Editor, ctx: *ui.Context, fb_w: u32, g: Geometry) void {
    ed_mod.active = ed;
    defer ed_mod.active = null;

    handleShortcuts(ed, ctx);

    const w: f32 = @floatFromInt(fb_w);

    // ── Menu bar ──────────────────────────────────────────────────────────
    dock(ctx, "editor.menubar", .{
        .x = 0,
        .y = 0,
        .w = w,
        .h = top_h,
        .menu_bar = true,
        // No padding: ImGui draws the bar at the window's top, and the theme's
        // 12px padding would push it down by its own height.
        .pad = .{ 0, 0 },
    }, drawMenuBar);

    // ── Main toolbar (Unity puts one strip above every dock) ──────────────
    if (ed.show_scene_toolbar) {
        dock(ctx, "editor.toolbar", .{
            .x = 0,
            .y = top_h,
            .w = w,
            .h = toolbar_h,
            .pad = .{ 8, 2 },
            .extra_flags = no_scroll,
        }, if (ed.workspace == .game) drawGameToolbar else drawSceneToolbar);
    }

    // ── Workspace tabs: the centre column only ────────────────────────────
    dock(ctx, "editor.tabs", .{
        .x = g.center_x,
        .y = g.y0,
        .w = g.center_w,
        .h = g.view_tabs_h,
        .pad = .{ 6, 0 },
        .extra_flags = no_scroll,
    }, drawWorkspaceTabs);

    // ── Left column: hierarchy above, file explorer below ────────────────
    // `Layout.split` existed in the saved layout but nothing used it. It is
    // the share of the column the hierarchy takes; the rest is the explorer,
    // so an editor has its files next to its code instead of behind a tab.
    // ONE Unity-style Hierarchy, full height. The old left "Explorer" was a
    // second file tree beside the bottom Project tab: two views of one cache,
    // two places to click, and two selections that could drift. Files live in
    // Project; the left column is the entity tree and nothing else.
    if (ed.panels.hierarchy) {
        dock(ctx, "editor.hierarchy", .{
            .x = 0,
            .y = g.y0,
            .w = g.left,
            .h = g.center_h,
        }, drawHierarchy);
    }

    // ── Centre: the active workspace ──────────────────────────────────────
    //
    // Scene and Game draw NOTHING here: the viewport is the absence of a
    // window, and the tab strip above is the only dock in the column. Script and
    // Sprite get a real window, starting BELOW the strip.
    const content_y = g.y0 + g.view_tabs_h;
    const content_h = @max(g.center_h - g.view_tabs_h, 1);
    if (ed.workspace == .script) {
        dock(ctx, "editor.workspace.pane", .{
            .x = g.center_x,
            .y = content_y,
            .w = g.center_w,
            .h = content_h,
        }, drawPane);
    }
    if (ed.workspace == .sprite) {
        // The sprite editor owns the whole centre dock: a canvas under a live
        // scene is a canvas you cannot read, exactly like the script pane.
        dock(ctx, "editor.sprite", .{
            .x = g.center_x,
            .y = content_y,
            .w = g.center_w,
            .h = content_h,
        }, drawSprite);
    }
    if (ed.workspace == .curve) {
        dock(ctx, "editor.curve", .{
            .x = g.center_x,
            .y = content_y,
            .w = g.center_w,
            .h = content_h,
        }, drawCurve);
    }
    if (ed.workspace == .audio) {
        dock(ctx, "editor.audio", .{
            .x = g.center_x,
            .y = content_y,
            .w = g.center_w,
            .h = content_h,
        }, drawAudio);
    }

    // ── Right column: inspector ───────────────────────────────────────────
    if (ed.panels.inspector) {
        // The Outline sits BETWEEN the Inspector and History — the place VS
        // Code and Godot give the document's structure. Its height is clamped
        // so a short window cannot leave the inspector with zero space.
        const show_help = ed.workspace == .script and if (ed.activePane()) |p| p.help_open else false;
        const slot_h: f32 = if (ed.workspace == .script and (ed.panels.outline or show_help))
            @min(180.0, @max(g.center_h * 0.28, 60.0))
        else
            0;
        dock(ctx, "editor.inspector", .{
            .x = w - g.right,
            .y = g.y0,
            .w = g.right,
            .h = g.center_h - g.history_h - slot_h,
        }, drawInspector);

        if (slot_h > 0) {
            dock(ctx, if (show_help) "editor.help" else "editor.outline", .{
                .x = w - g.right,
                .y = g.y0 + g.center_h - g.history_h - slot_h,
                .w = g.right,
                .h = slot_h,
            }, if (show_help) drawHelp else drawOutline);
        }

        if (ed.show_history and g.history_h > 0) {
            dock(ctx, "editor.history", .{
                .x = w - g.right,
                .y = g.y0 + g.center_h - g.history_h,
                .w = g.right,
                .h = g.history_h,
            }, drawHistory);
        }
    }

    // ── Bottom: one dock, Project / Console tabs ──────────────────────────
    // It stops at the Inspector's left edge: Unity keeps the inspector full-
    // height, and a log that runs underneath it is a log you cannot read.
    if (g.console_h > 0) {
        dock(ctx, "editor.bottom", .{
            .x = 0,
            .y = g.status_y - g.console_h,
            .w = w - g.right,
            .h = g.console_h,
            .pad = .{ 6, 0 },
        }, drawBottomDock);
    }

    dock(ctx, "editor.status", .{
        .x = 0,
        .y = g.status_y,
        .w = w,
        .h = status_h,
        .pad = .{ 12, 2 },
        .extra_flags = no_scroll,
    }, drawStatus);

    // ── Seams ─────────────────────────────────────────────────────────────
    //
    // LAST among the docks: ImGui's hit test goes to the topmost window, and a
    // seam that is under the panel it separates cannot be grabbed.
    if (g.left > 0) {
        grip(ctx, .{
            .id = "editor.seam.left",
            .x = g.left - grip_w * 0.5,
            .y = g.y0,
            .w = grip_w,
            .h = g.center_h,
            .axis = .vertical,
            .value = &ed.layout.left,
            .min = 150,
            .max = @max(w - g.right - min_center, 150),
        });
    }
    if (g.right > 0) {
        grip(ctx, .{
            .id = "editor.seam.right",
            .x = w - g.right - grip_w * 0.5,
            .y = g.y0,
            .w = grip_w,
            .h = g.center_h,
            .axis = .vertical,
            .value = &ed.layout.right,
            .sign = -1,
            .min = 200,
            .max = @max(w - g.left - min_center, 200),
        });
    }
    if (g.console_h > 0) {
        const columns_room = @max(g.status_y - g.y0, 1);
        grip(ctx, .{
            .id = "editor.seam.console",
            .x = 0,
            .y = g.status_y - g.console_h - grip_w * 0.5,
            .w = w - g.right,
            .h = grip_w,
            .axis = .horizontal,
            .value = &ed.layout.console,
            .sign = -1,
            .min = bottom_tabs_h + 80,
            .max = @max(columns_room * 0.6, bottom_tabs_h + 80),
        });
    }

    // ── TileMap: a real floating tool window ──────────────────────────────
    // Not pinned: it is a tool the user puts where they want it, and it has an
    // ImGui title bar so it can be moved and closed like one. It belongs to the
    // SCENE workspace — a paint palette floating over the code editor is a tool
    // for a document that is not on screen.
    //
    // It FOLLOWS the viewport's right edge until the user drags it: a tool
    // that stays where the layout used to be is a tool parked in the middle
    // of the scene.
    //
    // The window is begun HERE rather than through `ui.layout.floating`,
    // because the placement needs the LAST word on ImGui's position
    // condition: `SetNextWindowPos` keeps the condition of the last call, and
    // a "first use" condition is ignored from the second frame on — which
    // would leave the tool exactly where the layout used to be.
    if (ed.panels.tilemap and ed.workspace == .scene) {
        // The panel is as wide as the viewport allows: a 300-pixel tool in a
        // 340-pixel viewport is a tool that covers the viewport.
        const tw = @min(@as(f32, 300), @max(g.center_w - 48, 180));
        const th: f32 = 430;
        const tx = @max(g.center_x + g.center_w - tw - 12, g.center_x + 8);
        // Below the viewport's HUD, not beside it: in a narrow viewport the
        // two would overlap, and two panels on top of each other is not a
        // layout.
        const ty = g.y0 + g.view_tabs_h + 12 + hud_h;
        if (!tool_moved and (!tool_placed or tx != tool_applied.x or ty != tool_applied.y)) {
            cimgui.ember_ui_set_next_window_pos(tx, ty, @backingInt(cimgui.Cond.Always));
            tool_applied = .{ .x = tx, .y = ty };
            tool_placed = true;
        }
        // The size is set ONCE: after that the user's own resize stands.
        cimgui.ember_ui_set_next_window_size(tw, th, @backingInt(cimgui.Cond.FirstUseEver));
        // A tool window is a PANEL like any dock. Without these pushes it keeps
        // the theme's 8px rounding and a dark default background, and its
        // bottom-right corner paints a rounded black blob over the scene —
        // the artefact that reads as a hole between the file list and the
        // inspector.
        cimgui.ember_ui_push_style_var_f(@backingInt(cimgui.StyleVar.WindowRounding), 0);
        cimgui.ember_ui_push_style_var_f(@backingInt(cimgui.StyleVar.ChildRounding), 0);
        cimgui.ember_ui_push_style_color(
            @backingInt(cimgui.Col.WindowBg),
            @intCast(ctx.theme.colors.surface.pack()),
        );
        cimgui.ember_ui_push_style_color(
            @backingInt(cimgui.Col.ChildBg),
            @intCast(ctx.theme.colors.surface.pack()),
        );
        if (cimgui.ember_ui_begin(cimgui.text("TileMap"), @bitCast(tool_flags)) != 0) {
            drawTilemap(ctx);
        }
        cimgui.ember_ui_end();
        cimgui.ember_ui_pop_style_color(2);
        cimgui.ember_ui_pop_style_var(2);
    }

    // ── Component picker ──────────────────────────────────────────────────
    if (ed.component_picker_open) {
        ui.Modal(.{
            .ctx = ctx,
            .id = "add_component",
            .title = "Add Component",
            .width = 360,
            .open = &ed.component_picker_open,
            .body = drawComponentPickerBody,
        });
        if (!ed.component_picker_open) ed.component_picker_entity = null;
    }

    // ── Prefab picker ────────────────────────────────────────────────────
    // The list of prefab files, and the button that instantiates the selected
    // one. The list is read from the editor's cache — the scan that fills it
    // ran when the menu item was clicked, outside the frame.
    if (ed.prefab_picker_open) {
        ui.Modal(.{
            .ctx = ctx,
            .id = "prefab_picker",
            .title = "Instantiate Prefab",
            .width = 380,
            .open = &ed.prefab_picker_open,
            .body = drawPrefabPickerBody,
            .footer = drawPrefabPickerFooter,
        });
    }

    // ── New Behaviour Script ─────────────────────────────────────────────
    if (ed.new_script_open) {
        ui.Modal(.{
            .ctx = ctx,
            .id = "new_script",
            .title = "New Behaviour Script",
            .width = 400,
            .open = &ed.new_script_open,
            .body = drawNewScriptBody,
            .footer = drawNewScriptFooter,
        });
    }

    // ── Save As ───────────────────────────────────────────────────────────
    if (ed.save_as_open) {
        ui.Modal(.{
            .ctx = ctx,
            .id = "save_as",
            .title = "Save Scene As…",
            .width = 460,
            .open = &ed.save_as_open,
            .body = drawSaveAsBody,
            .footer = drawSaveAsFooter,
        });
    }

    // ── New Project ─────────────────────────────────────────────────────────
    // Call unconditionally: ui.Modal owns the popup lifecycle, Escape and the
    // "open on the frame it was asked" rule. The nested Browse picker draws
    // from entries scanned in preFrame, so draw itself never touches the disk.
    new_project.draw(ctx, &ed.new_project);

    // ── Command palette (Ctrl+Shift+P) ────────────────────────────────────
    if (ed.palette_open) {
        ui.Modal(.{
            .ctx = ctx,
            .id = "command_palette",
            .title = if (ed.palette_files) "Quick Open" else "Command Palette",
            .width = 520,
            .height = 420,
            .open = &ed.palette_open,
            .body = drawPaletteBody,
        });
    }

    // ── Collision layer names ─────────────────────────────────────────────
    // Godot keeps them in Project Settings; the editor keeps them on its own
    // state. The dialog is the only writer, which is what keeps the inspector's
    // grid and the physics filter reading the same table.
    if (ed.layer_names_open) {
        ui.Modal(.{
            .ctx = ctx,
            .id = "layer_names",
            .title = "Collision Layer Names",
            .width = 300,
            .open = &ed.layer_names_open,
            .body = drawLayerNamesBody,
            .footer = drawLayerNamesFooter,
        });
    }
}

/// The prefab list. Each row is a file in `prefabs/`; the selected one is
/// what the footer button instantiates.
fn drawPrefabPickerBody(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const list = ed.prefabList();
    if (list.len == 0) {
        ui.text.caption(ctx, "no prefabs yet — Edit → Create Prefab From Selection");
        return;
    }
    for (list, 0..) |entry, i| {
        const name = std.mem.sliceTo(entry[0..], 0);
        if (ui.Button(.{
            .ctx = ctx,
            .id = name,
            .text = name,
            .variant = if (ed.prefabListSelected() == i) .primary else .ghost,
            .width = @max(ui.draw.contentAvail().x, 1),
        })) {
            ed.setPrefabListSelected(i);
        }
    }
}

fn drawPrefabPickerFooter(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    if (ed.prefabListLen() == 0) return;
    const list = ed.prefabList();
    const sel = ed.prefabListSelected();
    if (sel >= list.len) return;
    const path = std.mem.sliceTo(list[sel][0..], 0);
    if (ui.Button(.{
        .ctx = ctx,
        .id = "prefab_instantiate",
        .text = "Instantiate",
        .variant = .primary,
        .width = @max(ui.draw.contentAvail().x, 1),
    })) {
        ed.requestInstantiatePrefab(path);
        ed.prefab_picker_open = false;
    }
}

/// The layer-names dialog: one field per bit, in the order the bits read in
/// the masks. Editing writes the editor's own fixed buffers, so a frame may
/// do it in place with no allocation and no queue.
fn drawLayerNamesBody(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    ui.text.caption(ctx, "bit 1 is the first; names also appear in the Layer/Mask grid");
    ui.layout.space(ctx, 1);
    var i: usize = 0;
    while (i < ed_mod.layer_bits) : (i += 1) {
        var id_buf: [24]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "ln.{d}", .{i}) catch "ln";
        var num_buf: [8]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{i + 1}) catch "?";
        _ = ui.input.textField(.{
            .ctx = ctx,
            .id = id,
            .label = num,
            .buf = &ed.layer_names[i],
            .capacity = @intCast(ed_mod.layer_name_len - 1),
        });
    }
}

fn drawLayerNamesFooter(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    if (ui.Button(.{ .ctx = ctx, .id = "ln.reset", .text = "Reset names", .icon = .refresh, .variant = .ghost })) {
        ed.resetLayerNames();
        ed.log(.info, "layer names reset", .{});
    }
    ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
    if (ui.Button(.{ .ctx = ctx, .id = "ln.close", .text = "Close", .variant = .primary })) {
        ed.layer_names_open = false;
        ed.log(.info, "layer names applied", .{});
    }
}

// ── Workspace tabs ─────────────────────────────────────────────────────────

/// The view's tab strip: Scene / Game / Script / Sprite. The tab widget draws
/// the bar only; the workspace itself is the region BELOW it, which is why the
/// body callback is empty.
fn drawWorkspaceTabs(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const t = &ctx.theme;
    var selected: usize = switch (ed.workspace) {
        .scene => 0,
        .game => 1,
        .script => 2,
        .sprite => 3,
        .curve => 4,
        .audio => 5,
    };

    // A dot rather than " *": a label that changes width makes a tab row jump
    // under the pointer the moment the scene becomes dirty.
    const tabs = [_]StripTab{
        .{ .id = "wstab.scene", .label = "Scene", .icon = .camera, .dot = if (ed.dirty) t.colors.warning else null },
        .{ .id = "wstab.game", .label = "Game", .icon = .play },
        .{ .id = "wstab.script", .label = "Script", .icon = .file },
        .{ .id = "wstab.sprite", .label = "Sprite", .icon = .layers },
        .{ .id = "wstab.curve", .label = "Curve", .icon = .link },
        .{ .id = "wstab.audio", .label = "Audio", .icon = .info_ },
    };
    drawTabStrip(ctx, &tabs, &selected, tabs_h, true);
    ed.workspace = switch (selected) {
        0 => .scene,
        1 => .game,
        2 => .script,
        3 => .sprite,
        4 => .curve,
        else => .audio,
    };
}

// ── Main toolbar ───────────────────────────────────────────────────────────
//
// Unity's strip above every dock. Every control here is a REAL toggle of a
// viewport or inspector flag — a toolbar full of decorative buttons is worse
// than no toolbar, because the user clicks them once and never trusts it again.

/// The Game view's half of the toolbar: no gizmos (there is nothing to edit in
/// a game view), just the display settings that change what the player sees.
fn drawGameToolbar(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const vp = &ed.viewport;
    const gap = ctx.theme.metrics.gap();
    const bar_w = ui.draw.contentAvail().x;

    ui.text.caption(ctx, "Game");
    cimgui.ember_ui_same_line(0, gap * 2);
    ui.text.caption(ctx, "Free Aspect");
    cimgui.ember_ui_same_line(0, gap * 2);
    if (ui.button.icon(.{
        .ctx = ctx,
        .id = "game.frame",
        .icon = .grid,
        .variant = if (vp.show_resolution) .primary else .ghost,
        .tooltip = "Show the target resolution frame",
    })) vp.show_resolution = !vp.show_resolution;

    drawCenteredTransport(ctx, bar_w);
}

/// Is there room for one more control before the centred transport?
///
/// The strip is ONE row. A slider that does not fit must not be painted over
/// Play: that is how a bare opacity pill ended up reading as a blue "0.42"
/// glued to the Local button. Non-essential controls drop out first; the
/// tools, the gizmo and the transport never do.
fn toolbarRoom(ctx: *ui.Context, bar_w: f32, need: f32) bool {
    const local = ui.draw.cursorPos();
    const center_left = @max((bar_w - transport_w) * 0.5 - ctx.theme.metrics.gap() * 2, 0);
    return local.x + need <= center_left;
}

/// A small, READ-ONLY badge (the "2D" projection label). A button that cannot
/// be clicked is a lie; a badge says what is true about the scene.
fn toolbarBadge(ctx: *ui.Context, label: []const u8, col: ui.Rgba) void {
    const t = &ctx.theme;
    const m = t.metrics;
    const h = m.row_h();
    const w = ui.draw.textSize(label).x + m.pad_x() * 2;
    const p = ui.draw.cursorScreenPos();
    const r = ui.draw.rect(p.x, p.y, p.x + w, p.y + h);
    const list = ui.draw.windowList();
    list.rect(r, t.colors.surface_hi, m.radius_sm());
    list.rectOutline(r, t.colors.border, m.radius_sm(), 1);
    list.text(.{ .x = p.x + m.pad_x(), .y = p.y + (h - 16) * 0.5 }, col, label);
    cimgui.ember_ui_dummy(w, h);
}

/// A thin rule between toolbar groups. The whole point of grouping is that the
/// eye can find a tool without reading every icon; a bigger gap alone is easy
/// to miss when the strip is busy.
fn toolbarDivider(ctx: *ui.Context) void {
    const cur = ui.draw.cursorScreenPos();
    ui.draw.itemList().rect(
        ui.draw.rect(cur.x, cur.y + 4, cur.x + 1, cur.y + 20),
        ctx.theme.colors.border_strong,
        0,
    );
    cimgui.ember_ui_dummy(1, 1);
    cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap() * 2);
}

/// The one and only scene toolbar.
///
/// It used to mirror a floating HUD over the viewport: two rows of the same
/// icons, plus a resolution toggle, a snap toggle and a grid-opacity slider.
/// Fourteen controls in one strip is not a toolbar, it is a control panel —
/// and the duplicate over the scene swallowed the pointer. Everything that is
/// not needed on every edit is in the View menu now.
fn drawSceneToolbar(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const vp = &ed.viewport;
    const t = &ctx.theme;
    const gap = t.metrics.gap();
    // Captured before the tools consume the row: the transport is centred in
    // the BAR, not in whatever space the last button happened to leave.
    const bar_w = ui.draw.contentAvail().x;

    // 1. What am I editing with?
    if (ui.button.icon(.{ .ctx = ctx, .id = "tb.cursor", .icon = .cursor, .variant = if (vp.tool == .cursor) .primary else .ghost, .tooltip = "Cursor (Q) — pick entities" })) vp.tool = .cursor;
    cimgui.ember_ui_same_line(0, gap);
    if (ui.button.icon(.{ .ctx = ctx, .id = "tb.tile", .icon = .tiles, .variant = if (vp.tool == .tile) .primary else .ghost, .tooltip = "Tiles (T) — paint the tilemap" })) vp.tool = .tile;
    cimgui.ember_ui_same_line(0, gap);
    toolbarDivider(ctx);

    // 2. How am I transforming it?
    if (ui.button.icon(.{ .ctx = ctx, .id = "tb.move", .icon = .move, .variant = if (vp.gizmo == .move) .primary else .ghost, .tooltip = "Move (W)" })) vp.gizmo = .move;
    cimgui.ember_ui_same_line(0, gap);
    if (ui.button.icon(.{ .ctx = ctx, .id = "tb.rotate", .icon = .rotate, .variant = if (vp.gizmo == .rotate) .primary else .ghost, .tooltip = "Rotate (E)" })) vp.gizmo = .rotate;
    cimgui.ember_ui_same_line(0, gap);
    if (ui.button.icon(.{ .ctx = ctx, .id = "tb.scale", .icon = .scale, .variant = if (vp.gizmo == .scale) .primary else .ghost, .tooltip = "Scale (R)" })) vp.gizmo = .scale;
    cimgui.ember_ui_same_line(0, gap);
    toolbarDivider(ctx);

    // 3. How is the scene shown?
    if (ui.button.icon(.{ .ctx = ctx, .id = "tb.grid", .icon = .grid, .variant = if (vp.show_grid) .primary else .ghost, .tooltip = "Show grid" })) vp.show_grid = !vp.show_grid;
    cimgui.ember_ui_same_line(0, gap);
    // The opacity slider used to be an unlabelled 72px pill: on screen it read
    // as a blue "0.42" stuck to Local, which looks like a decoration, not a
    // setting. Give it a label and a fixed slot, and make it the FIRST thing
    // to drop when the window is too narrow for it and the transport.
    if (toolbarRoom(ctx, bar_w, 116)) {
        ui.text.caption(ctx, "Grid");
        cimgui.ember_ui_same_line(0, gap);
        _ = ui.input.slider(.{
            .ctx = ctx,
            .id = "tb.grid.opacity",
            .value = &vp.grid_opacity,
            .min = 0,
            .max = 1,
            .format = "%.2f",
            .label_slot = 0,
            .width = 72,
        });
        cimgui.ember_ui_same_line(0, gap);
    }
    toolbarDivider(ctx);

    // 4. Transform space and projection. Local/Global changes how the move
    // gizmo interprets its axes; "2D" is a fact about the engine, not a toggle.
    if (toolbarRoom(ctx, bar_w, 108)) {
        const space_label: []const u8 = if (ed.transform_space == .local) "Local" else "Global";
        if (ui.Button(.{
            .ctx = ctx,
            .id = "tb.space",
            .text = space_label,
            .variant = .secondary,
            .tooltip = "Local axes (object) / Global axes (world)",
        })) ed.transform_space = if (ed.transform_space == .local) .global else .local;
        cimgui.ember_ui_same_line(0, gap);
        toolbarBadge(ctx, "2D", t.colors.text_dim);
    }

    // Lighting used to have a button here too. It is a tab in the Inspector
    // header now; two entry points for one state is one too many, and dropping
    // the 100px button leaves the centred transport clear at 1000px windows.

    drawCenteredTransport(ctx, bar_w);
}

/// Play / Pause / Step live in the main toolbar's own window. As a separate
/// pinned window they were painted UNDER the toolbar (both share the same
/// rectangle, and ImGui's pinned windows keep their creation order), so the
/// transport never appeared. Drawing them in the toolbar window removes the
/// second window entirely and places the controls where Unity has them.
fn drawCenteredTransport(ctx: *ui.Context, bar_w: f32) void {
    cimgui.ember_ui_set_cursor_pos(@max((bar_w - transport_w) * 0.5, 0), 2);
    drawTransport(ctx);
}

// ── Transport ──────────────────────────────────────────────────────────────
//
// Play is GLOBAL (ROADMAP M5.7): one row over every workspace, so it is never
// "switch to the Scene tab first". The icons are the colours of the actions
// they perform — play is green, stop is red — because that is the one place in
// an editor where a colour is not decoration.

fn drawTransport(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const t = &ctx.theme;
    const m = t.metrics;

    // One grouped surface, so the three controls read as ONE transport rather
    // than three icons that happen to be neighbours. Without it the green and
    // red float on the toolbar and the eye has to find the group every time.
    const p = ui.draw.cursorScreenPos();
    const bg = ui.draw.rect(p.x - 4, p.y - 1, p.x + transport_w, p.y + m.row_h() + 2);
    const bg_list = ui.draw.windowList();
    bg_list.rect(bg, t.colors.surface_hi, m.radius_sm());
    bg_list.rectOutline(bg, t.colors.border, m.radius_sm(), 1);

    const play_icon: ui.Icon = if (ed.play == .playing) .pause else .play;
    const play_col = if (ed.play == .playing) t.colors.warning else t.colors.play;
    const play_tip = if (ed.play == .playing) "Pause (F5)" else "Play (F5)";
    if (transportButton(ctx, "tr.play", play_icon, play_col, true, play_tip)) ed.togglePlay();

    cimgui.ember_ui_same_line(0, 4);
    if (transportButton(ctx, "tr.step", .skip_end, t.colors.text_dim, true, "Step one fixed tick (F6)")) ed.step();

    cimgui.ember_ui_same_line(0, 4);
    if (transportButton(ctx, "tr.stop", .stop, t.colors.stop, ed.play != .stopped, "Stop (Shift+F5)")) ed.stop();
}

/// An icon button with an explicit colour. `ui.button.icon` paints with the
/// text colour, which is right for a toolbar and wrong for the transport: the
/// one place an icon has to say "go" or "halt" on its own.
fn transportButton(
    ctx: *ui.Context,
    id: []const u8,
    icon: ui.Icon,
    col: ui.Rgba,
    enabled: bool,
    tip: []const u8,
) bool {
    const t = &ctx.theme;
    const m = t.metrics;
    const size = m.icon_btn() - 2;
    const hit = ui.widget.submit(cimgui.text(id), size, size, !enabled);

    const list = ui.draw.windowList();
    if (hit.state != .idle) list.rect(hit.rect, ui.theme.fill(t, hit.state), m.radius_sm());
    ui.icons.render(
        list,
        icon,
        ui.draw.center(hit.rect),
        if (enabled) col else col.withAlpha(0.35),
        16,
        0,
    );
    if (hit.hovered) cimgui.ember_ui_set_tooltip(cimgui.text(tip));
    return hit.clicked;
}

// ── Status bar ─────────────────────────────────────────────────────────────

fn fileName(p: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| {
        if (i + 1 < p.len) return p[i + 1 ..];
    }
    return p;
}

fn playLabel(state: ed_mod.PlayState) []const u8 {
    return switch (state) {
        .stopped => "stopped",
        .playing => "playing",
        .paused => "paused",
    };
}

fn playColor(t: *const ui.Theme, state: ed_mod.PlayState) ui.Rgba {
    return switch (state) {
        .stopped => t.colors.text_faint,
        .playing => t.colors.success,
        .paused => t.colors.warning,
    };
}

/// The bar along the bottom: what document is open, how big it is, and what the
/// frame costs. Drawn with the window's draw list at measured positions rather
/// than with three ImGui items, because a right-aligned cluster needs the
/// WIDTHS, and `spacerToEnd` positions the next item at the edge rather than
/// its right end.
fn drawStatus(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const t = &ctx.theme;

    const avail = ui.draw.contentAvail();
    cimgui.ember_ui_dummy(@max(avail.x, 1), 1);
    const bar = ui.draw.itemRect();
    const list = ui.draw.itemList();
    const y = bar.min.y;

    var left_buf: [192]u8 = undefined;
    const left = std.fmt.bufPrint(&left_buf, "{s}{s}   ·   {d} entities   ·   {s}", .{
        fileName(ed.scenePath()),
        if (ed.dirty) " *" else "",
        ed.model.entityCount(),
        @tagName(ed.workspace),
    }) catch "editor";

    // VS Code puts the caret position in the status bar. The code pane already
    // prints it in its own footer, but the footer is not visible when the
    // console is the active bottom tab — the status bar always is.
    var left_full: [256]u8 = undefined;
    var caret_buf: [64]u8 = undefined;
    var left_text = left;
    if (ed.workspace == .script) {
        if (ed.activePane()) |pane| {
            const lc = pane.buffer.lineColOfOffset(pane.cursor.pos);
            const extra = std.fmt.bufPrint(&caret_buf, "   ·   Ln {d}, Col {d}", .{ lc.line + 1, lc.col + 1 }) catch "";
            left_text = std.fmt.bufPrint(&left_full, "{s}{s}", .{ left, extra }) catch left;
        }
    }
    list.text(.{ .x = bar.min.x, .y = y }, t.colors.text_dim, left_text);

    // Right cluster, measured and drawn right to left from the bar's edge.
    var tail_buf: [160]u8 = undefined;
    const fps: f32 = if (ed.frame_dt > 0) 1 / ed.frame_dt else 0;
    // The GPU's share of the frame, next to the frame's own cost.
    //
    // One number without the other is how a display-bound editor looks like a
    // CPU problem: the frame is 40 ms, the editor's own work is 5 ms, and the
    // other 35 ms is the display refusing to take another frame. Saying so is
    // the difference between "the editor is slow" and "the editor is waiting".
    const gpu_ms = @as(f64, @floatFromInt(ed.frame_gpu_ns)) / 1e6;
    // The viewport's pixel size is a first-class readout, not a mystery: the
    // user asked to see the size the game/view is rendered at, and the status
    // bar is where every editor puts the numbers it never wants to hunt for.
    const view_w: i32 = @intFromFloat(@max(ed.viewport.region.w, 0));
    const view_h: i32 = @intFromFloat(@max(ed.viewport.region.h, 0));
    const tail = std.fmt.bufPrint(&tail_buf, "   ·   {d:.0} fps   ·   {d:.1} ms   ·   gpu {d:.1} ms   ·   view {d}x{d}", .{
        fps,
        ed.frame_dt * 1000.0,
        gpu_ms,
        view_w,
        view_h,
    }) catch "";

    const state = playLabel(ed.play);
    const state_w = ui.draw.textSize(state).x;
    const tail_w = ui.draw.textSize(tail).x;
    const x = bar.max.x - state_w - tail_w;
    list.text(.{ .x = x, .y = y }, playColor(t, ed.play), state);
    list.text(.{ .x = x + state_w, .y = y }, t.colors.text_faint, tail);
}

fn onSaveAsEnter(arg: ?*anyopaque) void {
    const ed: *ed_mod.Editor = @ptrCast(@alignCast(arg orelse return));
    ed.applySaveAs();
}

fn drawSaveAsBody(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    ui.text.caption(ctx, "Path relative to the project root:");
    _ = ui.input.textField(.{
        .ctx = ctx,
        .id = "save_as.path",
        .buf = &ed.save_as_path,
        .capacity = @intCast(ed.save_as_path.len - 1),
        .placeholder = "scenes/mylevel.zson",
        .width = @max(ui.draw.contentAvail().x - 4, 1),
        .on_enter = onSaveAsEnter,
        .ctx_arg = ed,
    });
}

fn drawSaveAsFooter(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    if (ui.Button(.{
        .ctx = ctx,
        .id = "save_as.ok",
        .text = "Save",
        .icon = .save,
        .variant = .primary,
    })) ed.applySaveAs();
    ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
    if (ui.Button(.{
        .ctx = ctx,
        .id = "save_as.cancel",
        .text = "Cancel",
        .variant = .ghost,
    })) ed.save_as_open = false;
}

// ── Command palette ────────────────────────────────────────────────────────
//
// VSCode's Ctrl+Shift+P, on the real editor: ONE list of every action the
// menu bar can perform, searchable by name or by its menu path. The point is
// not the search — it is that the palette and the menus are driven by the
// same table, so an action can be added to one without silently missing from
// the other.

const Command = struct {
    title: []const u8,
    path: []const u8,
    run: *const fn (*ed_mod.Editor) void,
};

fn cmdNewScene(ed: *ed_mod.Editor) void {
    ed.requestNewScene();
}
fn cmdOpenScene(ed: *ed_mod.Editor) void {
    ed.requestOpen();
}
fn cmdSaveScene(ed: *ed_mod.Editor) void {
    ed.requestSave();
}
fn cmdCreateEntity(ed: *ed_mod.Editor) void {
    ed.requestCreate();
}
fn cmdDuplicate(ed: *ed_mod.Editor) void {
    ed.requestDuplicate();
}
fn cmdDelete(ed: *ed_mod.Editor) void {
    ed.requestDelete();
}
fn cmdUndo(ed: *ed_mod.Editor) void {
    ed.requestUndo();
}
fn cmdRedo(ed: *ed_mod.Editor) void {
    ed.requestRedo();
}
/// Always toggles. The old guard made the palette and console entry point a
/// no-op while the world was running, even though its name says "Play / Pause".
fn cmdPlay(ed: *ed_mod.Editor) void {
    ed.togglePlay();
}
fn cmdStop(ed: *ed_mod.Editor) void {
    if (ed.play != .stopped) ed.stop();
}
fn cmdStep(ed: *ed_mod.Editor) void {
    ed.step();
}
fn cmdInstantiatePrefab(ed: *ed_mod.Editor) void {
    ed.requestPrefabPicker();
}
fn cmdLayerNames(ed: *ed_mod.Editor) void {
    ed.layer_names_open = true;
}
fn cmdCurveEditor(ed: *ed_mod.Editor) void {
    ed.workspace = .curve;
}
fn cmdAudioMixer(ed: *ed_mod.Editor) void {
    ed.workspace = .audio;
}
fn cmdSceneView(ed: *ed_mod.Editor) void {
    ed.workspace = .scene;
}
fn cmdGameView(ed: *ed_mod.Editor) void {
    ed.workspace = .game;
}
fn cmdShowConsole(ed: *ed_mod.Editor) void {
    ed.panels.console = true;
    ed.bottom_tab = .console;
}
fn cmdShowProject(ed: *ed_mod.Editor) void {
    ed.panels.assets = true;
    ed.bottom_tab = .project;
}
fn cmdNewProject(ed: *ed_mod.Editor) void {
    ed.requestNewProject();
}

const commands = [_]Command{
    .{ .title = "New Project…", .path = "File > New Project", .run = cmdNewProject },
    .{ .title = "New Scene", .path = "File > New Scene", .run = cmdNewScene },
    .{ .title = "Open Scene…", .path = "File > Open Scene", .run = cmdOpenScene },
    .{ .title = "Save Scene", .path = "File > Save Scene", .run = cmdSaveScene },
    .{ .title = "Create Entity", .path = "Edit > Create Entity", .run = cmdCreateEntity },
    .{ .title = "Duplicate", .path = "Edit > Duplicate", .run = cmdDuplicate },
    .{ .title = "Delete", .path = "Edit > Delete", .run = cmdDelete },
    .{ .title = "Undo", .path = "Edit > Undo", .run = cmdUndo },
    .{ .title = "Redo", .path = "Edit > Redo", .run = cmdRedo },
    .{ .title = "Play / Pause", .path = "View > Play", .run = cmdPlay },
    .{ .title = "Stop", .path = "View > Stop", .run = cmdStop },
    .{ .title = "Step One Frame", .path = "View > Step", .run = cmdStep },
    .{ .title = "Instantiate Prefab…", .path = "Asset > Instantiate Prefab", .run = cmdInstantiatePrefab },
    .{ .title = "Edit Collision Layers", .path = "Edit > Layer Names", .run = cmdLayerNames },
    .{ .title = "Curve Editor", .path = "View > Curve Editor", .run = cmdCurveEditor },
    .{ .title = "Audio Mixer", .path = "View > Audio Mixer", .run = cmdAudioMixer },
    .{ .title = "Scene View", .path = "View > Scene", .run = cmdSceneView },
    .{ .title = "Game View", .path = "View > Game", .run = cmdGameView },
    .{ .title = "Show Console", .path = "View > Console", .run = cmdShowConsole },
    .{ .title = "Show Project", .path = "View > Asset Browser", .run = cmdShowProject },
};

/// Case-insensitive substring, the way a fuzzy command search should behave:
/// typing "save" finds both "Save Scene" and "File > Save Scene".
fn containsFold(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (needle, 0..) |c, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(c)) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

/// Rows are indices into EITHER `commands` or `ed.quick_files`, depending on
/// the mode. One palette widget, two data sources — the same gesture, the same
/// keyboard, no second implementation to drift.
fn paletteMatches(ed: *ed_mod.Editor, out: *[256]usize) usize {
    const query = std.mem.sliceTo(&ed.palette_query, 0);
    var n: usize = 0;
    if (ed.palette_files) {
        for (ed.quick_files.items[0..ed.quick_len], 0..) |entry, i| {
            const path = std.mem.sliceTo(&entry, 0);
            if (containsFold(path, query)) {
                if (n >= out.len) break;
                out[n] = i;
                n += 1;
            }
        }
    } else {
        for (commands, 0..) |cmd, i| {
            if (containsFold(cmd.title, query) or containsFold(cmd.path, query)) {
                if (n >= out.len) break;
                out[n] = i;
                n += 1;
            }
        }
    }
    return n;
}

fn runPaletteRow(ed: *ed_mod.Editor, row: usize) void {
    var matches: [256]usize = undefined;
    const n = paletteMatches(ed, &matches);
    if (n == 0 or row >= n) return;
    if (ed.palette_files) {
        const entry = ed.quick_files.items[matches[row]];
        ed.requestOpenDocument(std.mem.sliceTo(&entry, 0));
        ed.palette_open = false; // the document opens behind a modal otherwise
    } else {
        const cmd = commands[matches[row]];
        cmd.run(ed);
        ed.palette_open = false;
        ed.log(.info, "command: {s}", .{cmd.title});
    }
}

fn onPaletteEnter(arg: ?*anyopaque) void {
    const ed: *ed_mod.Editor = @ptrCast(@alignCast(arg orelse return));
    var matches: [256]usize = undefined;
    const n = paletteMatches(ed, &matches);
    if (n == 0) return;
    runPaletteRow(ed, @min(ed.palette_selected, n - 1));
}

fn drawPaletteBody(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    _ = ui.input.textField(.{
        .ctx = ctx,
        .id = "palette.query",
        .buf = &ed.palette_query,
        .capacity = @intCast(ed.palette_query.len - 1),
        .placeholder = "Type a command…",
        .width = @max(ui.draw.contentAvail().x - 4, 1),
        .on_enter = onPaletteEnter,
        .ctx_arg = ed,
    });
    ui.layout.space(ctx, 1);

    var matches: [256]usize = undefined;
    const n = paletteMatches(ed, &matches);
    if (n == 0) {
        ui.text.caption(ctx, "No matching commands");
        return;
    }
    if (ed.palette_selected >= n) ed.palette_selected = n - 1;

    // Up/Down move the selection without leaving the text field. ImGui owns
    // the key state, so this is the same path the rest of the shell uses.
    if (cimgui.ember_ui_is_key_pressed(@backingInt(ui.keys.Key.UpArrow), 0) != 0) {
        ed.palette_selected = if (ed.palette_selected == 0) n - 1 else ed.palette_selected - 1;
    }
    if (cimgui.ember_ui_is_key_pressed(@backingInt(ui.keys.Key.DownArrow), 0) != 0) {
        ed.palette_selected = (ed.palette_selected + 1) % n;
    }

    for (matches[0..n], 0..) |_, row| {
        var label_buf: [160]u8 = undefined;
        var id_buf: [32]u8 = undefined;
        const label = if (ed.palette_files)
            std.mem.sliceTo(&ed.quick_files.items[matches[row]], 0)
        else blk: {
            const cmd = commands[matches[row]];
            break :blk std.fmt.bufPrint(&label_buf, "{s}   {s}", .{ cmd.title, cmd.path }) catch cmd.title;
        };
        const id = std.fmt.bufPrint(&id_buf, "palette.{d}", .{row}) catch "palette.item";
        if (ui.Button(.{
            .ctx = ctx,
            .id = id,
            .text = label,
            .variant = if (row == ed.palette_selected) .primary else .ghost,
            .width = @max(ui.draw.contentAvail().x - 4, 1),
            .tooltip = if (ed.palette_files) "Enter to open" else "Enter to run",
        })) {
            runPaletteRow(ed, row);
        }
    }
}

// ── Shortcuts ──────────────────────────────────────────────────────────────
//
// The labels in the menus are part of the UI, so they have to be true: every
// shortcut printed there is handled here, and nothing is handled that is not
// printed. ImGui owns the keyboard state (the window feeds it, see `ui.keys`),
// so these ask ImGui rather than the platform layer — one input path, and it is
// the one that knows whether a text field is focused.

fn keyPressed(k: ui.keys.Key) bool {
    return cimgui.ember_ui_is_key_pressed(@backingInt(k), 0) != 0;
}

fn keyDown(k: ui.keys.Key) bool {
    return cimgui.ember_ui_is_key_down(@backingInt(k)) != 0;
}

fn handleShortcuts(ed: *Editor, ctx: *ui.Context) void {
    const ctrl = keyDown(.LeftCtrl) or keyDown(.RightCtrl);
    const shift = keyDown(.LeftShift) or keyDown(.RightShift);

    // Transport keys work even while a field is focused: stopping the scene is
    // not a document edit and must never be swallowed by an editor.
    if (keyPressed(.F5)) {
        if (shift) ed.stop() else ed.togglePlay();
        return;
    }
    if (keyPressed(.F6)) {
        ed.step();
        return;
    }

    if (ctrl and keyPressed(.P) and !ed.palette_open) {
        if (shift) ed.openCommandPalette() else ed.requestQuickOpen();
        return;
    }

    // The palette owns the keyboard while it is open: Up/Down move its
    // selection and Enter runs a command, so no document shortcut may fire.
    if (ed.palette_open) {
        if (keyPressed(.Escape)) ed.palette_open = false;
        return;
    }
    // Escape leaves the pick-a-parent mode. It sits with the transport keys
    // because cancelling a mode is not a document edit either.
    if (ed.pick_parent and keyPressed(.Escape)) {
        ed.cancelPickParent();
        ed.log(.info, "pick parent cancelled", .{});
    }

    // Everything below edits the document or the selection, so it waits for the
    // keyboard to be free: Ctrl+S while typing "s" is a save, but a bare "s" is
    // a character.
    if (!ctx.shortcutAllowed()) return;

    // In Script, the code pane owns Ctrl+S/Z/Y: it formats and writes the
    // DOCUMENT and undoes document edits. The shell must not also save the
    // scene or undo scene history on the same keystroke.
    // Ctrl+Shift+S is Save As, never "save the document": the pane only owns
    // the unmodified chord. The old check swallowed the shifted one too.
    const doc_key = ed.workspace == .script and ctrl and !shift and
        (keyPressed(.S) or keyPressed(.Z) or keyPressed(.Y));
    // Ctrl+Tab cycles open documents. VS Code trains this into every muscle
    // memory; without it the only way between two files is a mouse click on a
    // tab that may be off-screen.
    if (ed.workspace == .script and ctrl and keyPressed(.Tab) and ed.pane_count > 1) {
        ed.active_pane = (ed.active_pane + 1) % ed.pane_count;
        ed.pane = ed.activePane();
        if (ed.split) ed.split_left = ed.active_pane;
        return;
    }
    if (ed.workspace == .script and ctrl and keyPressed(.Backslash)) {
        ed.toggleSplit();
        return;
    }
    // Ctrl+Shift+Left/Right reorders the active tab — the keyboard form of the
    // drag gesture, and the one that works when the strip has scrolled away.
    if (ed.workspace == .script and ctrl and shift and keyPressed(.LeftArrow) and ed.active_pane > 0) {
        ed.moveTab(ed.active_pane, ed.active_pane - 1);
        return;
    }
    if (ed.workspace == .script and ctrl and shift and keyPressed(.RightArrow) and ed.active_pane + 1 < ed.pane_count) {
        ed.moveTab(ed.active_pane, ed.active_pane + 1);
        return;
    }
    if (doc_key) {
        // handled by the pane
    } else if (ctrl and shift and keyPressed(.S)) {
        ed.requestSaveAs();
    } else if (ctrl and keyPressed(.S)) {
        ed.requestSave();
    } else if (ctrl and keyPressed(.O)) {
        ed.requestOpen();
    } else if (ctrl and keyPressed(.N)) {
        if (shift) ed.requestCreate() else ed.requestNewScene();
    } else if (ctrl and keyPressed(.Z)) {
        if (shift) ed.requestRedo() else ed.requestUndo();
    } else if (ctrl and keyPressed(.Y)) {
        ed.requestRedo();
    } else if (ctrl and keyPressed(.D)) {
        ed.requestDuplicate();
    } else if (keyPressed(.Delete)) {
        ed.requestDelete();
    } else if (keyPressed(.F2)) {
        if (ed.selection) |e| ed.beginRename(e);
    } else if (keyPressed(.Q)) {
        ed.viewport.tool = .cursor;
    } else if (keyPressed(.T)) {
        ed.viewport.tool = .tile;
    } else if (ctrl and keyPressed(.W)) {
        if (ed.pane_count > 0) ed.requestClosePane(ed.active_pane);
    } else if (keyPressed(.W)) {
        ed.viewport.gizmo = .move;
    } else if (keyPressed(.E)) {
        ed.viewport.gizmo = .rotate;
    } else if (keyPressed(.R)) {
        ed.viewport.gizmo = .scale;
    } else if (keyPressed(.F)) {
        ed.viewport.centerOnSelection(ed);
    } else if (keyPressed(.Home)) {
        ed.viewport.recenter();
    }
}

// ── Menus ──────────────────────────────────────────────────────────────────

fn drawMenuBar(ctx: *ui.Context) void {
    if (cimgui.ember_ui_begin_menu_bar(cimgui.text("##menubar")) == 0) return;
    defer cimgui.ember_ui_end_menu_bar();

    const ed = ed_mod.active.?;
    const has_selection = ed.selection != null and ed.world().isAlive(ed.selection.?);

    // ── File ──────────────────────────────────────────────────────────────
    if (cimgui.ember_ui_begin_menu(cimgui.text("File"), 1) != 0) {
        if (menuItem("New Project…", "", true)) ed.requestNewProject();
        if (menuItem("New Scene", "Ctrl+N", true)) ed.requestNewScene();
        if (menuItem("Open Scene…", "Ctrl+O", true)) ed.requestOpen();
        if (menuItem("Save Scene", "Ctrl+S", true)) ed.requestSave();
        if (menuItem("Save Scene As…", "Ctrl+Shift+S", true)) ed.requestSaveAs();
        _ = cimgui.ember_ui_separator();
        // The external editor needs a FILE, not a scene: enable this only for
        // an active document that actually has a path. Disabled items are the
        // existing menu's way of saying "this has no target" without a modal.
        const has_document = if (ed.activePane()) |p| p.path.len > 0 else false;
        if (menuItem("Open in External Editor", "", has_document)) {
            if (ed.activePane()) |p| ed.queueExternalOpen(p.path);
        }
        _ = cimgui.ember_ui_separator();
        // The reload item is only worth a click when there IS something to
        // take: the scene file changed on disk, or a recovery file is waiting.
        const reload_label: []const u8 = if (ed.autosave_recoverable)
            "Recover Unsaved Work…"
        else if (ed.sceneChangedOnDisk())
            "Reload Scene From Disk"
        else
            "Reload Scene From Disk";
        if (menuItem(reload_label, "", ed.autosave_recoverable or ed.sceneChangedOnDisk())) {
            ed.requestRecoverAutosave();
        }
        if (menuItem("Save Recovery Copy Now", "", true)) ed.requestAutosaveNow();
        _ = cimgui.ember_ui_separator();
        if (menuItem("Quit", "Alt+F4", true)) ed.should_quit = true;
        cimgui.ember_ui_end_menu();
    }

    // ── Edit ──────────────────────────────────────────────────────────────
    if (cimgui.ember_ui_begin_menu(cimgui.text("Edit"), 1) != 0) {
        var und_buf: [64]u8 = undefined;
        var red_buf: [64]u8 = undefined;
        const undo_label = if (ed.model.undoLabel()) |l|
            std.fmt.bufPrint(&und_buf, "Undo {s}", .{l}) catch "Undo"
        else
            "Undo";
        const redo_label = if (ed.model.redoLabel()) |l|
            std.fmt.bufPrint(&red_buf, "Redo {s}", .{l}) catch "Redo"
        else
            "Redo";
        if (menuItem(undo_label, "Ctrl+Z", ed.model.canUndo())) ed.requestUndo();
        if (menuItem(redo_label, "Ctrl+Y", ed.model.canRedo())) ed.requestRedo();
        _ = cimgui.ember_ui_separator();
        if (menuItem("Create Entity", "Ctrl+Shift+N", true)) ed.requestCreate();
        if (menuItem("Duplicate", "Ctrl+D", has_selection)) ed.requestDuplicate();
        if (menuItem("Delete", "Del", has_selection)) ed.requestDelete();
        if (menuItem("Rename", "F2", has_selection)) {
            if (ed.selection) |e| ed.beginRename(e);
        }
        _ = cimgui.ember_ui_separator();
        // Prefabs. "Create" needs a selection (it makes a prefab OF it);
        // "Revert" needs a selection that IS an instance.
        if (menuItem("Create Prefab From Selection", "", has_selection)) ed.requestCreatePrefab();
        if (menuItem("Instantiate Prefab…", "", true)) ed.requestPrefabPicker();
        if (menuItem("Revert To Prefab", "", has_selection and ed.selectionIsPrefabInstance())) {
            ed.requestRevertPrefab();
        }
        _ = cimgui.ember_ui_separator();
        if (menuItem("Collision Layer Names…", "", true)) ed.layer_names_open = true;
        _ = cimgui.ember_ui_separator();
        if (menuItem("Command Palette…", "Ctrl+Shift+P", true)) ed.openCommandPalette();
        if (menuItem("Quick Open Script…", "Ctrl+P", true)) ed.requestQuickOpen();
        cimgui.ember_ui_end_menu();
    }

    // ── View ──────────────────────────────────────────────────────────────
    if (cimgui.ember_ui_begin_menu(cimgui.text("View"), 1) != 0) {
        menuToggle("Hierarchy", &ed.panels.hierarchy);
        menuToggle("Inspector", &ed.panels.inspector);
        menuToggle("Asset Browser", &ed.panels.assets);
        menuToggle("Console", &ed.panels.console);
        menuToggle("TileMap", &ed.panels.tilemap);
        menuToggle("Main Toolbar", &ed.show_scene_toolbar);
        menuToggle("History", &ed.show_history);
        menuToggle("Outline", &ed.panels.outline);
        if (menuItem("Split Editor", "Ctrl+\\", ed.pane_count > 1)) ed.toggleSplit();
        _ = cimgui.ember_ui_separator();
        // The collision overlay is the reactive store's, not the editor's: the
        // render path reads it by name every frame. This menu item is the only
        // control that writes it, and without it the overlay could only be
        // turned on from the command line.
        menuToggleStore(ctx, "Physics Overlay", ui_stores.physics_debug);
        // These two used to sit in the toolbar, where they cost 64px and made
        // the strip unreadable. They are still one click away, just not in the
        // way of the tools people use every frame.
        menuToggle("Resolution Frame", &ed.viewport.show_resolution);
        menuToggle("Snap To Grid", &ed.viewport.snap);
        _ = cimgui.ember_ui_separator();
        if (menuItem("Scene", "", ed.workspace != .scene)) ed.workspace = .scene;
        if (menuItem("Game", "", ed.workspace != .game)) ed.workspace = .game;
        if (menuItem("Script", "", ed.workspace != .script)) ed.workspace = .script;
        if (menuItem("Sprite Editor", "", ed.workspace != .sprite)) ed.workspace = .sprite;
        if (menuItem("Curve Editor", "", ed.workspace != .curve)) ed.workspace = .curve;
        if (menuItem("Audio Mixer", "", ed.workspace != .audio)) ed.workspace = .audio;
        _ = cimgui.ember_ui_separator();
        if (menuItem("Save Layout", "", true)) ed.requestSaveLayout();
        if (menuItem("Load Layout", "", true)) ed.requestLoadLayout();
        if (menuItem("Reset Layout", "", true)) {
            ed.panels = .{};
            ed.layout = .{};
            ed.workspace = .scene;
            ed.bottom_tab = .project;
        }
        cimgui.ember_ui_end_menu();
    }

    // ── Theme ─────────────────────────────────────────────────────────────
    // Three named chrome schemes. `Context.applyTheme` is the hook that exists
    // for exactly this: the palette is data and repainting the whole editor is
    // one call. The semantic colours are identical in every preset, so a
    // switch can change the mood without changing what a red error means.
    if (cimgui.ember_ui_begin_menu(cimgui.text("Theme"), 1) != 0) {
        inline for ([_]ui.Preset{ .unity, .mono, .ember, .ice }) |preset| {
            var selected: c_int = if (ctx.theme.preset == preset) 1 else 0;
            if (cimgui.ember_ui_menu_item(
                cimgui.text(preset.label()),
                null,
                &selected,
                0,
            ) != 0) {
                ctx.theme.usePreset(preset);
                ed.theme_preset = preset; // so Save Layout can persist the choice
                ctx.applyTheme();
            }
            cimgui.ember_ui_spacing();
        }
        cimgui.ember_ui_end_menu();
    }

    // ── Play ──────────────────────────────────────────────────────────────
    if (cimgui.ember_ui_begin_menu(cimgui.text("Play"), 1) != 0) {
        const play_label: []const u8 = switch (ed.play) {
            .stopped => "Play",
            .playing => "Pause",
            .paused => "Resume",
        };
        if (menuItem(play_label, "F5", true)) ed.togglePlay();
        if (menuItem("Step", "F6", ed.play == .paused)) ed.step();
        if (menuItem("Stop", "Shift+F5", ed.play != .stopped)) ed.stop();
        _ = cimgui.ember_ui_separator();
        var label_buf: [48]u8 = undefined;
        const state = std.fmt.bufPrint(&label_buf, "state: {s}", .{@tagName(ed.play)}) catch "state";
        // A disabled item as a readout: the menu is the cheapest status bar.
        _ = menuItem(state, "", false);
        cimgui.ember_ui_end_menu();
    }
}

/// A plain action item. Returns true on the frame it was clicked.
fn menuItem(label: []const u8, shortcut: []const u8, enabled: bool) bool {
    const flags: c_int = if (enabled) 0 else @intCast(cimgui.MenuItemFlags.Disabled);
    const clicked = cimgui.ember_ui_menu_item(
        cimgui.text(label),
        if (shortcut.len > 0) cimgui.text(shortcut) else null,
        null,
        flags,
    ) != 0;
    // ImGui packs menu rows tight. One spacing step between rows is the
    // difference between a list of options and a wall of text.
    cimgui.ember_ui_spacing();
    return clicked;
}

/// The reactive store keys the editor's own view state lives under. Constants
/// rather than literals at each use, so a rename is one line and a typo is a
/// second, silently independent checkbox.
const ui_stores = ed_mod.store_keys;

/// A checkbox item whose value is a `reactive.Store` bool. Used for state that
/// the RENDER path reads directly, where a field on `Editor` would be a second
/// source of truth.
fn menuToggleStore(ctx: *ui.Context, label: []const u8, key: []const u8) void {
    var v: c_int = if (ui.reactive.getBool(&ctx.store, key, true)) 1 else 0;
    if (cimgui.ember_ui_menu_item(cimgui.text(label), null, &v, 0) != 0) {
        ctx.store.set(key, bool, v != 0) catch {};
    }
    cimgui.ember_ui_spacing();
}

/// A checkbox item — the shape a visibility toggle takes in a menu.
fn menuToggle(label: []const u8, value: *bool) void {
    var v: c_int = if (value.*) 1 else 0;
    // The shim flips `selected` itself when the item is clicked, which is why
    // the value is read back rather than inverted here.
    if (cimgui.ember_ui_menu_item(cimgui.text(label), null, &v, 0) != 0) {
        value.* = v != 0;
    }
    cimgui.ember_ui_spacing();
}

// ── Component picker ───────────────────────────────────────────────────────

fn drawComponentPickerBody(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    const world = ed.world();
    const e = ed.component_picker_entity orelse {
        ui.text.caption(ctx, "nothing selected");
        return;
    };

    var buf: [96]u8 = undefined;
    const name = if (world.get(e, ecs.components.Name)) |n| n.slice() else "entity";
    ui.text.caption(ctx, std.fmt.bufPrint(&buf, "add to {s}", .{name}) catch "add a component");
    _ = ui.input.search(.{
        .ctx = ctx,
        .id = "picker.search",
        .buf = &ed.component_picker_query,
        .capacity = @intCast(ed.component_picker_query.len),
        .placeholder = "Search components and scripts…",
    });
    ui.layout.space(ctx, 0.6);
    const query = std.mem.sliceTo(&ed.component_picker_query, 0);

    // ── Scripts ─────────────────────────────────────────────────────────
    // A behaviour is what a user means when they say "add logic to this
    // object", so scripts are the FIRST section, not a footnote below 28
    // components. The rows are the project's Lua files; the path becomes a
    // behaviour index when it is attached.
    ui.text.caption(ctx, "Scripts");
    if (ui.Button(.{
        .ctx = ctx,
        .id = "picker.script.new",
        .text = "New Script…",
        .icon = .plus,
        .variant = .primary,
        .width = @max(ui.draw.contentAvail().x, 1),
    })) {
        ed.requestNewScript("scripts", e);
        ed.component_picker_open = false;
    }
    var scripts: usize = 0;
    for (ed.quick_files.items[0..ed.quick_len]) |entry| {
        const path = std.mem.sliceTo(&entry, 0);
        if (!containsFold(path, query)) continue;
        var id_buf: [200]u8 = undefined;
        if (ui.Button(.{
            .ctx = ctx,
            .id = std.fmt.bufPrint(&id_buf, "picker.script.{s}", .{path}) catch "picker.script",
            .text = std.fs.path.basename(path),
            .icon = .gear,
            .variant = .ghost,
            .width = @max(ui.draw.contentAvail().x, 1),
            .tooltip = path,
        })) {
            ed.requestAttachScript(path, e);
            ed.component_picker_open = false;
        }
        scripts += 1;
    }
    if (scripts == 0 and query.len == 0) {
        ui.text.caption(ctx, "no scripts yet — New Script creates one in scripts/");
    }

    ui.cimgui.ember_ui_separator();
    ui.text.caption(ctx, "Components");
    var listed: usize = 0;
    inline for (ecs.components.entries, 0..) |entry, i| {
        if (comptime entry.type == ecs.components.Name) continue;
        if (!world.has(e, entry.type) and containsFold(entry.name, query)) {
            if (ui.Button(.{
                .ctx = ctx,
                .id = entry.name,
                .text = entry.name,
                .variant = .ghost,
                .width = @max(ui.draw.contentAvail().x, 1),
            })) {
                ed.pending_add_component = @intCast(i);
                ed.component_picker_open = false;
            }
            listed += 1;
        }
    }
    if (listed == 0) {
        ui.text.caption(ctx, if (query.len == 0) "every component is already present" else "no component matches");
    }
}

/// The New Behaviour Script dialog. The file is not written here; the Create
/// button queues that work for `preFrame` (a frame may not touch the disk),
/// which is also why the dialog closes immediately on Create.
fn drawNewScriptBody(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    var dir_buf: [200]u8 = undefined;
    ui.text.caption(ctx, std.fmt.bufPrint(&dir_buf, "Creates a Lua behaviour in {s}/", .{ed.newScriptDir()}) catch "Creates a Lua behaviour");
    ui.layout.space(ctx, 0.6);
    _ = ui.input.textField(.{
        .ctx = ctx,
        .id = "new_script.name",
        .buf = &ed.new_script_name,
        .capacity = @intCast(ed.new_script_name.len - 1),
        .placeholder = "PlayerController",
        .width = @max(ui.draw.contentAvail().x - 4, 1),
        .on_enter = onNewScriptEnter,
        .ctx_arg = ed,
    });
    ui.text.caption(ctx, "letters, digits and underscores; the .lua extension is added");
    ui.text.caption(ctx, "the new script is declared in project.config and attached to the selection");
}

fn onNewScriptEnter(arg: ?*anyopaque) void {
    const ed: *ed_mod.Editor = @ptrCast(@alignCast(arg orelse return));
    ed.beginCreateScript();
}

fn drawNewScriptFooter(ctx: *ui.Context) void {
    const ed = ed_mod.active.?;
    if (ui.Button(.{
        .ctx = ctx,
        .id = "new_script.create",
        .text = "Create and Attach",
        .icon = .plus,
        .variant = .primary,
    })) ed.beginCreateScript();
    ui.cimgui.ember_ui_same_line(0, ctx.theme.metrics.gap());
    if (ui.Button(.{
        .ctx = ctx,
        .id = "new_script.cancel",
        .text = "Cancel",
        .variant = .ghost,
    })) ed.new_script_open = false;
}
