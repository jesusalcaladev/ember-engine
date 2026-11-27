//! `ui.widgets.list_` — rows, and trees made of rows.
//!
//! ## Why the list is drawn rather than composed from ImGui's
//!
//! ImGui's `ListBox` and `Selectable` are fine and look like ImGui. An editor's
//! hierarchy tree has three requirements they do not meet:
//!
//! 1. **A row is a container.** A row has an icon, a name, a right-aligned
//!    value, a hover state, a selected state and a drag target. That is a
//!    layout, not a label.
//! 2. **Indentation is pixels, not a widget.** A tree at depth 6 has to line
//!    up its icons, and the indentation has to be one number in one place.
//! 3. **The tree's state is a path.** Which nodes are open is UI state and
//!    belongs in the `Store` under `hierarchy/open/<actor>`, not in a
//!    recursive C++ struct.
//!
//! So a row is one function and a tree is a function that calls itself, and the
//! whole thing is ~200 lines with no allocation per frame.

const std = @import("std");
const cimgui = @import("../cimgui.zig");
const theme = @import("../theme.zig");
const draw = @import("../draw.zig");
const icons = @import("../icons.zig");
const widget = @import("widget.zig");
const Context = @import("../context.zig").Context;
const getBool = @import("../reactive.zig").getBool;

/// One row's content. A struct of slices and optionals, so a row can be built
/// from anything (a filesystem entry, an ECS actor, a search result) without
/// the list module knowing what any of them are.
/// The trailing value, in the mono face at the faint colour.
fn TrailingInFont(at: cimgui.Vec2, s: []const u8, col: cimgui.Rgba) void {
    draw.itemList().text(at, col, s);
}

pub const Row = struct {
    id: []const u8,
    label: []const u8,
    icon: ?icons.Icon = null,
    /// The row's disclosure state: null for a leaf, true open, false closed.
    /// The triangle gets its OWN hit target before the icon, so folding a
    /// branch is one click on the arrow instead of a click that also changes
    /// the selection.
    chevron: ?bool = null,
    /// Draw the icon on a small rounded tile, the way Unity draws a Game
    /// Object's cube and the Project panel draws an asset. The tile is what
    /// makes a long list scannable by shape and colour instead of by text.
    icon_box: bool = false,
    /// The tile's tint. Defaults to a neutral surface; a coloured tint says
    /// "this kind of thing" (script, sprite, scene) before the label is read.
    icon_tint: ?cimgui.Rgba = null,
    /// Right-aligned, dim: a file size, an actor type, a line number.
    trailing: []const u8 = "",
    /// Depth in a tree, in ROWS. Zero for a flat list. In rows rather than
    /// pixels so the icons line up no matter what the font size is.
    depth: u16 = 0,
    /// A small coloured dot for a modified/unsaved state.
    dot: ?cimgui.Rgba = null,
    selectable: bool = true,
    /// The row is being dragged.
    dragging: bool = false,
    /// A drop target is hovering here.
    drop_target: bool = false,
    selected: bool = false,
    hovered: bool = false,

    /// Drag SOURCE data. Set for rows that are draggable. `data`'s bytes are
    /// copied by ImGui at `set_drag_drop_payload` time, so a stack buffer is
    /// fine — but the slice must outlive this one `row()` call, which it does
    /// by being built next to it.
    drag: ?DragSrc = null,
    /// Drop TARGET kinds the row accepts, e.g. entity drops and file drops on
    /// one hierarchy row at once.
    drop: ?[]const [:0]const u8 = null,
};

/// The bytes a source carries. ImGui serializes them at source-open, so they
/// may live anywhere; the payload bytes handed BACK to a target are valid only
/// between `begin_drag_drop_target` and `end_drag_drop_target`.
pub const DragSrc = struct {
    kind: [:0]const u8,
    data: []const u8,
    /// What shows under the cursor while the row is dragged. A row's label is
    /// the honest default.
    preview: []const u8 = "",
};

pub const RowOptions = struct {
    ctx: *Context,
    height: f32 = 0,
    /// Draws the row with a left accent bar. The selection cue that survives a
    /// greyscale screenshot, a colour-blind user and a projector.
    accent_bar: bool = true,
    indent: f32 = 16.0,
    icon_size: f32 = 16.0,
    on_click: ?*const fn (ctx: ?*anyopaque, row_id: []const u8) void = null,
    on_activate: ?*const fn (ctx: ?*anyopaque, row_id: []const u8) void = null,
    /// A drop was ACCEPTED on a kind this row declared. `payload` points at
    /// ImGui's drag buffer: the callback must copy what it keeps before
    /// returning (the widget ends the target right after the callback).
    on_drop: ?*const fn (ctx: ?*anyopaque, row_id: []const u8, kind: []const u8, payload: []const u8) void = null,
    ctx_arg: ?*anyopaque = null,
};

/// Draws one row and returns what happened to it.
pub const RowResult = struct {
    clicked: bool = false,
    /// The disclosure triangle was clicked. Separate from `clicked` because a
    /// fold is not a selection: a hierarchy that selects whenever it folds
    /// loses the object the user was editing.
    chevron_clicked: bool = false,
    /// Double click, or Enter while focused.
    activated: bool = false,
    hovered: bool = false,
    rect: cimgui.Rect = .{},
};

pub fn row(r: Row, o: RowOptions) RowResult {
    const t = &o.ctx.theme;
    const m = t.metrics;
    const h = if (o.height > 0) o.height else m.row_h();
    const w = @max(draw.contentAvail().x, 1);

    cimgui.ember_ui_push_id_str(cimgui.text(r.id));
    const hit = widget.submit("row", w, h, !r.selectable);
    const list = draw.itemList();

    const rect = hit.rect;
    // A row painted as a drop target while a drag is in flight over it: the
    // widget knows the dragged state itself, so callers do not have to reach
    // for ImGui flags and every list gets the same affordance.
    const is_drop_target = r.drop != null and
        cimgui.ember_ui_is_drag_drop_active() != 0 and
        (r.hovered or hit.hovered);
    if (r.drop_target or is_drop_target) {
        list.rect(rect, t.colors.accent_soft, m.radius_sm());
        list.rectOutline(rect, t.colors.accent, m.radius_sm(), 1.5);
    } else if (r.selected) {
        list.rect(rect, t.colors.accent_soft, m.radius_sm());
        if (o.accent_bar) {
            // 2px, full height, at the row's left edge. The selection cue that
            // is not a background colour, because a selected row that is only
            // "a bit bluer" is invisible on a bad monitor.
            list.rect(draw.rect(rect.min.x + 1, rect.min.y + 4, rect.min.x + 3, rect.max.y - 4), t.colors.accent, 1);
        }
    } else if (r.hovered or hit.hovered) {
        list.rect(rect, t.colors.surface_hi.withAlpha(0.6), m.radius_sm());
    }
    if (r.dragging) {
        list.rectOutline(rect, t.colors.border_focus, m.radius_sm(), 1);
    }

    var x = rect.min.x + m.pad_x() + @as(f32, @floatFromInt(r.depth)) * o.indent;
    const cy = rect.min.y + h * 0.5;

    const chevron_x = x;
    if (r.chevron) |open| {
        icons.render(
            list,
            if (open) .chevron_down else .chevron_right,
            .{ .x = x + 7, .y = cy },
            t.colors.text_dim,
            14,
            0,
        );
        x += 16;
    }
    if (r.dot) |d| {
        list.circle(.{ .x = x + 3, .y = cy }, 3, d);
        x += 12;
    }
    if (r.icon) |ic| {
        if (r.icon_box) {
            // A tile, not a bare glyph: 20px square, a tinted fill and the icon
            // inside it. This is the Unity silhouette — a list of rows is read
            // by the shape on the left before any text is recognised.
            const side = o.icon_size + 4.0;
            const box = draw.rect(x, cy - side * 0.5, x + side, cy + side * 0.5);
            const tint = r.icon_tint orelse t.colors.text_dim;
            list.rect(box, tint.withAlpha(0.14), m.radius_sm());
            list.rectOutline(box, tint.withAlpha(0.28), m.radius_sm(), 1);
            icons.render(list, ic, draw.center(box), tint, o.icon_size, 0);
            x += side + m.gap();
        } else {
            icons.render(list, ic, .{ .x = x + o.icon_size * 0.5, .y = cy }, t.colors.text_dim, o.icon_size, 0);
            x += o.icon_size + m.gap();
        }
    }
    var label_room = @max(rect.max.x - x - m.pad_x(), 8);
    if (r.trailing.len > 0) {
        const size = draw.textSize(r.trailing);
        o.ctx.withFont(.mono, TrailingInFont, .{
            cimgui.Vec2{ .x = rect.max.x - size.x - m.pad_x(), .y = cy - size.y * 0.5 },
            r.trailing,
            o.ctx.theme.colors.text_faint,
        });
        label_room = @max(label_room - size.x - m.gap(), 8);
    }
    // The label is measured against the space that is actually left, so a long
    // name is cut by its own row instead of running under the trailing value.
    list.text(
        .{ .x = x, .y = rect.min.y + (h - 16) * 0.5 },
        if (r.selected) t.colors.text else if (r.selectable) t.colors.text else t.colors.text_faint,
        widget.fitText(r.label, label_room),
    );

    var result: RowResult = .{ .hovered = hit.hovered, .rect = rect };

    // Drag source: open while the row is held and the pointer has moved at
    // least the lock threshold. A plain click still falls through to the
    // normal `clicked` path — a drag that never became a drag must not eat the
    // selection it started on.
    if (r.drag) |d| {
        if (cimgui.ember_ui_is_item_active() != 0 and
            cimgui.ember_ui_is_mouse_dragging(0, 4) != 0 and
            cimgui.ember_ui_begin_drag_drop_source(0) != 0)
        {
            _ = cimgui.ember_ui_set_drag_drop_payload(d.kind.ptr, d.data.ptr, @intCast(d.data.len));
            if (d.preview.len > 0) cimgui.ember_ui_text(cimgui.text(d.preview));
            cimgui.ember_ui_end_drag_drop_source();
        }
    }

    if (r.selectable and hit.clicked) {
        result.clicked = true;
        if (o.on_click) |cb| cb(o.ctx_arg, r.id);
    }
    // Double click, while the pointer is over THIS row. The previous version
    // asked `IsItemDeactivatedAfterEdit`, which is an InputText/InputFloat
    // signal: an InvisibleButton never reports it, so a row could be clicked
    // twice all day and never "activate" — which is why renaming in the
    // hierarchy looked implemented and did nothing.
    if (r.selectable and hit.hovered and
        cimgui.ember_ui_is_mouse_double_clicked(@intFromEnum(cimgui.MouseButton.Left)) != 0)
    {
        result.activated = true;
        if (o.on_activate) |cb| cb(o.ctx_arg, r.id);
    }
    // The fold arrow's own hit target, stacked over the row's left edge. It is
    // submitted AFTER the row, so ImGui gives it the click; the row's selection
    // is cancelled so folding a branch does not re-select the object under the
    // cursor.
    if (r.chevron != null) {
        const after = draw.cursorPos();
        draw.setCursorPos(.{ .x = chevron_x, .y = rect.min.y });
        cimgui.ember_ui_push_id_str(cimgui.textLit("chev"));
        _ = cimgui.ember_ui_invisible_button("hit", 16, h, 0);
        if (cimgui.ember_ui_is_item_hovered(cimgui.HoveredFlags.None) != 0 and
            cimgui.ember_ui_is_item_clicked(@intFromEnum(cimgui.MouseButton.Left)) != 0)
        {
            result.chevron_clicked = true;
            result.clicked = false;
        }
        cimgui.ember_ui_pop_id();
        draw.setCursorPos(after);
    }
    // Drop target: declare, accept, hand the bytes to the callback, close. The
    // payload bytes belong to ImGui and die with `end_drag_drop_target`, which
    // is why the callback is the contract and not a returned slice.
    if (r.drop) |kinds| {
        if (cimgui.ember_ui_begin_drag_drop_target() != 0) {
            for (kinds) |kind| {
                var size: c_uint = 0;
                if (cimgui.ember_ui_accept_drag_drop_payload(kind.ptr, 0, &size)) |bytes| {
                    // The bytes are an unknown-length pointer until cast; the
                    // cast is free and the length is what the shim wrote.
                    const data: [*]const u8 = @ptrCast(bytes);
                    if (o.on_drop) |cb| cb(o.ctx_arg, r.id, kind, data[0..size]);
                }
            }
            cimgui.ember_ui_end_drag_drop_target();
        }
    }

    cimgui.ember_ui_pop_id();
    return result;
}

/// A scrollable region. Every list in the editor goes through this, because the
/// clipping is the thing that is easy to forget and obvious when it is missing:
/// a tree that draws past the bottom of its panel paints over the status bar.
pub fn scrollable(ctx: *Context, id: []const u8, height: f32, body: *const fn (ctx: *Context) void) bool {
    const avail = draw.contentAvail();
    const h = if (height < 0) avail.y + height else @min(height, avail.y);
    cimgui.ember_ui_push_id_str(cimgui.text(id));
    const visible = cimgui.ember_ui_begin_child("scroll", 0, @max(h, 1), 0, 0) != 0;
    if (visible) body(ctx);
    cimgui.ember_ui_end_child();
    cimgui.ember_ui_pop_id();
    return visible;
}

// ── Tree ─────────────────────────────────────────────────────────────────

pub const TreeNode = struct {
    /// The path suffix used for the open/closed state in the store. It has to
    /// be stable AND unique per node, which is why it is a path and not an
    /// index: a tree that is rebuilt from a filtered list has different indices
    /// every frame, and every node would close.
    id: []const u8,
    label: []const u8,
    icon: ?icons.Icon = null,
    depth: u16 = 0,
    children: ?*const fn (ctx: *Context) void = null,
    trailing: []const u8 = "",
    dot: ?cimgui.Rgba = null,
    selected: bool = false,
};

pub const Tree = struct {
    ctx: *Context,
    /// The store key PREFIX, e.g. "hierarchy/open". Each node appends "/id".
    open_prefix: []const u8,
    nodes: []const TreeNode,
    selected: *usize,
    height: f32 = 0,
    indent: f32 = 16.0,
    /// 0 = closed, 1 = open, 2 = leaf. Read from the store per node, so the
    /// tree's shape survives a rebuild, a filter and a scene reload.
    on_activate: ?*const fn (ctx: ?*anyopaque, node_id: []const u8) void = null,
    ctx_arg: ?*anyopaque = null,
};

/// Draws a tree. The open state lives in the `Store`, which is the whole reason
/// this function is 40 lines instead of a recursive data structure with
/// lifetimes: the shape is UI state, and UI state has a home.
pub fn tree(t: Tree) void {
    var self = t;
    for (self.nodes, 0..) |node, i| {
        const has_children = node.children != null;
        var key_buf: [256]u8 = undefined;
        const open = if (has_children) getBool(&self.ctx.store, join(&key_buf, self.open_prefix, node.id), false) else false;

        var r: Row = .{
            .id = node.id,
            .label = node.label,
            .icon = node.icon orelse (if (has_children) .folder_open else .file),
            .depth = node.depth,
            .trailing = node.trailing,
            .dot = node.dot,
            .selected = self.selected.* == i,
        };
        // The chevron is drawn by the row's icon slot when the node has
        // children, so a tree's expand control is in the same column for every
        // depth — which is what makes a tree scannable.
        if (has_children) {
            r.icon = if (open) .chevron_down else .chevron_right;
        }
        const res = row(r, .{
            .ctx = self.ctx,
            .on_click = onTreeClick,
            .on_activate = self.on_activate,
            .ctx_arg = self.ctx_arg,
        });
        if (res.clicked) {
            self.selected.* = i;
            if (has_children) {
                self.ctx.store.set(join(&key_buf, self.open_prefix, node.id), bool, !open) catch {};
            }
        }
        if (has_children and open) {
            self.indent += 1;
            node.children.?(self.ctx);
            self.indent -= 1;
        }
    }
}

fn onTreeClick(arg: ?*anyopaque, node_id: []const u8) void {
    _ = node_id;
    _ = arg;
}

/// `prefix + "/" + id` into a stack buffer. Ids are paths, and paths are short;
/// the alternative is an allocation per node per frame, which is the kind of
/// thing that turns a 200-node tree into a GC event.
fn join(buf: []u8, prefix: []const u8, id: []const u8) [:0]const u8 {
    // A stack buffer survives as long as the RETURNED SLICE is used, which is
    // the same statement: the caller uses the key to look a store slot, inside
    // the same call, and never past it. Returning `buf[... :0]` from a `var`
    // that is local to this frame is the use-after-scope that the first version
    // had — it compiled, and every node's key was the memory of the last one.
    if (prefix.len + id.len + 2 > buf.len) {
        return prefix[0..@min(prefix.len, buf.len - 1) :0];
    }
    @memcpy(buf[0..prefix.len], prefix);
    buf[prefix.len] = '/';
    @memcpy(buf[prefix.len + 1 ..][0..id.len], id);
    const n = prefix.len + 1 + id.len;
    buf[n] = 0;
    return buf[0..n :0];
}

test "ui list: a node's store key is the prefix, a slash, and the id" {
    // The identity rule, as a test: two nodes with the same label in different
    // places must NOT share an open/closed state, and this is what guarantees
    // they do not.
    var a_buf: [256]u8 = undefined;
    const key = join(&a_buf, "hierarchy/open", "actors/player");
    try std.testing.expectEqualStrings("hierarchy/open/actors/player", key);
    var b_buf: [256]u8 = undefined;
    const other = join(&b_buf, "hierarchy/open", "actors/enemy");
    try std.testing.expect(!std.mem.eql(u8, key, other));
}
