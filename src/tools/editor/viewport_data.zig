//! The viewport — the editor's window onto the scene.
//!
//! ## What it is, in one line
//!
//! A camera over a REGION of the editor window, an adaptive grid, click-to-
//! select in the scene itself, and the three Godot-style gizmos: drag the body
//! to move it, the arrows to move it along one axis, the ring to rotate it and
//! the corners to scale it.
//!
//! ## The region, and why the camera is not the window
//!
//! The viewport is a RECTANGLE in the middle of the editor: the hierarchy is
//! on the left, the inspector on the right, the console at the bottom, and the
//! scene is what is left over. So the camera shows the REGION, the pointer is
//! measured from the region's origin, and the scene is projected into the
//! region (`View.setTarget`).
//!
//! It used to be the whole window, and the difference was visible every
//! frame: the camera centred on the WINDOW, so the middle of the viewport was
//! off-centre, the scene sat under the docks, and a good half of what the
//! camera showed was hidden behind the hierarchy. The grid made it obvious —
//! the axes were in the middle of the WINDOW, not the middle of the viewport.
//!
//! ## The two axes
//!
//! The world is y-UP (Box2D's convention, and the renderer's: a larger world
//! y is drawn HIGHER). The screen is y-DOWN (the framebuffer's convention, and
//! the mouse's). `ecs.camera.View` is the one place that translates between
//! them, and the viewport measures the pointer in the screen's convention
//! everywhere. A viewport that mixed the two would pick the entity mirrored
//! across the middle of the window, which is exactly what it used to do.
//!
//! ## Why there is no ImGui window behind it
//!
//! The centre of the shell is deliberately window-less: any window there would
//! swallow every pointer event before scene interaction could see one. So this
//! module reads the pointer from the raw platform `Mouse` — the exact source
//! the tilemap brush already uses — and `pointer_over_ui()` is the gate that
//! keeps the two worlds from fighting: an interaction happens only when the
//! last frame said the pointer was over empty scene, never over a dock or a
//! floating tool.
//!
//! ## Why the gizmo is drawn with RmlUI and not with the 2D batcher
//!
//! The selection outline, arrows and ring are DOM elements positioned from
//! `overlayGeometry()` each frame. Hit tests consume the SAME geometry, so the
//! pixels the designer sees are exactly the pixels the pointer picks. The
//! overlay lives above the transparent scene hole and is `pointer-events:
//! none`, so the viewport keeps the mouse while the layout keeps the pixels.
//!
//! ## Why the edits go through `queueSet` during a drag
//!
//! A long drag produces one `queueSet` per frame, which is exactly what
//! `Model.set` coalesces on the same (entity, component) key: the whole drag
//! lands as ONE undo act, and the world reflects the cursor the same frame (the
//! queue drains in `preFrame`, before the render). The `prev_*` snapshot
//! travels with the edit, so the sprite interpolator never rubber-bands an
//! edit the mouse is holding.
//!
//! ## Pick rules
//!
//! Only entities that have a `Sprite` are pickable — the sprite's scaled size
//! is the bounding box (rendering and picking can then never disagree about
//! what is under the pointer). Priority is the sprite's render layer, then its
//! stable `order`, then slot order: what you see on top is what you pick. The
//! current selection's handles beat everything else within a few pixels.

const std = @import("std");

const engine = @import("engine");
const platform = engine.platform;
const render2d = engine.render2d;
const ecs = engine.ecs;

const ed_mod = @import("editor_state.zig");
const Editor = ed_mod.Editor;
const Entity = ed_mod.Entity;

const Vec2 = @TypeOf(@as(ecs.components.Transform, undefined).position);

/// Which pointer behavior owns the viewport. The tile tool is the classic
/// brush (the TileMap panel's modes apply as-is); the cursor tool is the
/// scene editor: picking and gizmos.
pub const Tool = enum { cursor, tile };

/// Which gizmo the cursor tool shows. The three verbs every 2D editor has,
/// and the three keys that go with them (W, E, R).
pub const Gizmo = enum { move, rotate, scale };

/// Which part of the selection the pointer is touching.
pub const Handle = enum {
    none,
    /// The object itself: a free move.
    body,
    /// The local X arrow: a move along the object's OWN X axis.
    move_x,
    /// The local Y arrow.
    move_y,
    /// The rotation ring.
    rotate,
    /// The four scale corners, in screen order: top-left, top-right,
    /// bottom-right, bottom-left.
    scale_nw,
    scale_ne,
    scale_se,
    scale_sw,
    /// The edge handles, one per side: a single-axis scale that keeps the
    /// opposite edge anchored.
    scale_n,
    scale_e,
    scale_s,
    scale_w,
    /// The centre handle: a uniform scale.
    scale_center,
    /// The light's reach: the rim of a point light, or the beam length of a
    /// spot. Dragging it changes `radius`, not the Transform.
    light_radius,
    /// A spot's cone edge: dragging widens or narrows `cone_angle`.
    light_cone,
    /// A directional light's arrow: dragging turns its `angle`.
    light_dir,
    /// Collider edge handles (F9): dragging an edge resizes `Collider2D.size`
    /// with the opposite edge anchored (the `physics.reshape` gesture).
    collider_e,
    collider_w,
    collider_n,
    collider_s,
    /// A manual occluder polygon vertex (`LightOccluder2D.polygon` points).
    occluder_point,
};

/// The shape of the light on the selection, if any. The editor draws a
/// different gizmo per shape, and the hit tests must agree with the pixels.
pub const LightShape = enum { none, point, spot, directional };

/// What the OS pointer should look like over the scene. The platform maps
/// these to the standard GLFW cursors; the viewport only says what the
/// gesture under the pointer IS.
pub const CursorHint = enum { arrow, move, axis_x, axis_y, rotate, scale };

const min_zoom: f32 = 0.1;
const max_zoom: f32 = 12.0;
/// Touchpad gesture tuning. Two fingers pan; Ctrl + two fingers zooms around
/// the cursor. All values are per-frame and allocation-free.
const scroll_max_step: f32 = 48.0;
const scroll_smoothing: f32 = 0.35;
const scroll_deadzone: f32 = 0.25;
const scroll_zoom_per_unit: f32 = 0.005;
/// Base grid pitch in world units. The DRAWN grid adapts to zoom (so lines are
/// never tighter than the minimum screen spacing below), and the Move snap
/// follows the drawn cell, so what you snap to is exactly what you see.
///
/// The cell is deliberately FINE: a 16-unit base with a 12 px floor gives a
/// denser ruler than the old 32/24 pair, which read as four thick bands on a
/// laptop screen. Ceiling drops to 96 px so the grid halves sooner when you
/// zoom in — a grid that turns into three lonely lines is not a grid.
const grid_base: f32 = 16.0;
/// A grid line is never drawn closer together than this on screen (pixels).
const grid_min_px: f32 = 12.0;
/// ...and never FURTHER apart than this, or a zoomed-in view is three lonely
/// lines instead of a grid.
const grid_max_px: f32 = 96.0;
/// Handle hit radius, in screen pixels.
const handle_hit_px: f32 = 11.0;
/// Bounds for the move arrows' length, in screen pixels.
const arrow_len_min: f32 = 82.0;
const arrow_len_max: f32 = 160.0;
const arrow_pad: f32 = 48.0;
/// How far the rotation ring sits outside the box, in screen pixels.
const ring_pad: f32 = 32.0;
/// The directional light's steering ring and its arrow length, in screen px.
/// Exported so the RML overlay and the hit test cannot drift apart.
pub const light_ring_radius: f32 = 52.0;
pub const light_dir_len: f32 = 78.0;
/// The cone width a spot drag may reach, in radians.
const cone_min: f32 = 0.10471976; // 6°
const cone_max: f32 = 2.9670597; // 170°
/// The rotation snap step, in radians (15°, Godot's default).
const rotate_snap: f32 = std.math.pi / 12.0;

/// The same white-slot constant the physics overlay uses, so the editor's
/// own quads share its single white page.
const debug_slot: u8 = 255;
const grid_layer: u16 = 0;

/// Grid colors. Neutral grey only — the user asked for a black, OpenAI-like
/// chrome, and a blue grid was the last hue left in the surface. Three weights,
/// like Godot's: faint minors, brighter majors, and an emphasized line every
/// eight cells. Hierarchy is carried by ALPHA, not by hue, so the grid still
/// reads as measured space without tinting the scene. X/Y stay red/green.
///
/// Alpha stays low on purpose: a grid you notice is a grid you are reading
/// instead of the scene. The COLOR carries the hierarchy now, not thickness —
/// every line is one screen pixel wide no matter how far you zoom.
const col_grid_minor = [4]u8{ 26, 36, 50, 18 };
const col_grid_major = [4]u8{ 34, 46, 64, 30 };
const col_grid_emphasis = [4]u8{ 46, 62, 84, 46 };
/// The snap lattice is deliberately a different hue from the (neutral)
/// grid, so "these are the points I will snap to" is legible at a glance.
const col_snap_dot = [4]u8{ 88, 166, 255, 96 };
const col_axis_x = [4]u8{ 255, 77, 106, 84 };
const col_axis_y = [4]u8{ 62, 224, 138, 84 };

/// The rectangle of the editor window the scene is drawn in.
pub const Region = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 1,
    h: f32 = 1,

    /// Is a window-space point inside the region?
    pub fn contains(self: Region, p: Vec2) bool {
        return p.x >= self.x and p.x < self.x + self.w and
            p.y >= self.y and p.y < self.y + self.h;
    }

};

/// The selection's geometry, in SCREEN pixels (the window's).
///
/// Everything the gizmo draws and everything the pointer hits is in this
/// space: the pointer's coordinates are window pixels, so a handle that is
/// drawn in world units would have to be converted before every comparison.
/// One conversion, here, and the rest of the module never thinks about it.
/// Half extents a collider HANDLE should use per kind: box = size, circle =
/// (r, r), capsule approximated as its bounding box (r, r + |cap offset|).
fn colliderHalf(col: ecs.components.Collider2D) Vec2 {
    return switch (col.kind) {
        1 => .{ .x = col.size.x, .y = col.size.x },
        2 => .{ .x = col.size.x, .y = col.size.x + @abs(col.size.y) },
        else => col.size,
    };
}

const Box = struct {
    entity: Entity,
    /// The four corners in screen space, in the order top-left, top-right,
    /// bottom-right, bottom-left.
    corners: [4]Vec2,
    /// The pivot, in screen space.
    centre: Vec2,
    /// The base (the pivot) and tip of the two move arrows, in screen space.
    /// The shaft runs base→tip, radiating from the pivot like the reference
    /// 2D gizmo: the selection box already says where the sprite ends.
    x_base: Vec2,
    y_base: Vec2,
    x_tip: Vec2,
    y_tip: Vec2,
    /// The rotation ring's radius, in screen pixels.
    ring_radius: f32,
    /// The entity's transform, for the drags.
    position: Vec2,
    rotation: f32,
    scale: Vec2,
    /// The sprite's size in world units (before the scale).
    size: Vec2,
    /// Half the ORIENTED box in screen pixels. The box follows the sprite's
    /// own axes, so these are the half extents before rotation — not the
    /// larger axis-aligned bounds.
    screen_half: Vec2,
    /// The light riding this selection, if any. A light does not need a
    /// sprite: a spot on an empty actor is the normal way to light a room.
    light: LightShape = .none,
    light_enabled: bool = false,
    light_color: [4]f32 = .{ 1, 1, 1, 1 },
    /// Reach in SCREEN pixels, so the rim and the hit test are one number.
    light_radius: f32 = 0,
    /// Direction the beam points/travels, radians (screen space, y down).
    light_angle: f32 = 0,
    /// A spot's full opening, radians.
    light_cone: f32 = 0,
    /// A sun's 0..1 ELEVATION dial, or a lamp's height above the floor in world
    /// units. The gizmo uses it to draw a sun's arrow at the length of the
    /// shadow it casts, which is the one cue that makes the dial feel like a
    /// sun rather than a number.
    light_height: f32 = 0,
    /// Collider shape on the selection (F9): half extents + centre offset in
    /// the entity frame (world units, unscaled — physics ignores Transform
    /// scale for shapes), kind for the drag semantics (1 = circle radius).
    has_collider: bool = false,
    collider_half: Vec2 = .{},
    collider_offset: Vec2 = .{},
    collider_kind: u8 = 0,
    /// Manual occluder vertices in SCREEN space (only when mode == manual).
    occluder_screen: [8]Vec2 = @splat(.{}),
    occluder_count: u8 = 0,
};

/// One read of the selection's light components, normalized so the gizmo and
/// the drag code do not each branch on the component type.
pub const LightInfo = struct {
    shape: LightShape,
    enabled: bool,
    color: [4]f32,
    radius: f32,
    angle: f32,
    cone: f32,
    cast_shadows: bool,
    /// Directional: the 0..1 elevation dial. Point/spot: height above the
    /// floor in world units. Zero for a legacy `Light2D`.
    height: f32 = 0,
};

pub fn readLight(world: *ecs.World, e: Entity) ?LightInfo {
    if (world.get(e, ecs.components.DirectionalLight2D)) |l| return .{
        .shape = .directional,
        .enabled = l.base.enabled,
        .color = l.base.color,
        .radius = 0,
        .angle = l.angle,
        .cone = 0,
        .cast_shadows = l.base.cast_shadows,
        .height = l.height,
    };
    if (world.get(e, ecs.components.SpotLight2D)) |l| return .{
        .shape = .spot,
        .enabled = l.base.enabled,
        .color = l.base.color,
        .radius = l.radius,
        .angle = l.angle,
        .cone = @abs(l.cone_angle),
        .cast_shadows = l.base.cast_shadows,
        .height = l.height,
    };
    if (world.get(e, ecs.components.PointLight2D)) |l| return .{
        .shape = .point,
        .enabled = l.base.enabled,
        .color = l.base.color,
        .radius = l.radius,
        .angle = 0,
        .cone = 0,
        .cast_shadows = l.base.cast_shadows,
        .height = l.height,
    };
    return null;
}

pub const Viewport = struct {
    tool: Tool = .cursor,
    /// Which gizmo the cursor tool shows.
    gizmo: Gizmo = .move,
    show_grid: bool = true,
    /// Grid contrast multiplier. The grid is a measuring aid, not scenery: at
    /// the default it recedes behind the sprites, and the slider next to the
    /// grid toggle lets you make it quieter still or bring it back while
    /// placing tiles. Never affects snapping — the pitch is independent.
    grid_opacity: f32 = 0.42,
    /// The game's target resolution, in GAME pixels — not editor pixels. Drawn
    /// as a centred safe-frame so "what will the player see" is a question the
    /// viewport answers instead of one you calculate in your head.
    game_resolution: Vec2 = .{ .x = 1280, .y = 720 },
    /// Game pixels per world unit for the safe-frame. Two means a 1280x720
    /// game occupies a 640x360 world-unit frame, which sits comfortably next
    /// to the demo scene's 400-unit floor.
    game_px_per_unit: f32 = 2.0,
    show_resolution: bool = true,
    /// Whether a drag snaps to the grid. Ctrl holds the override, so this is
    /// the default rather than a lock.
    snap: bool = true,
    /// Ctrl is down with the cursor tool and snapping enabled. The underlay
    /// draws the snap lattice exactly while this is true, so the grid shows
    /// WHERE the next drag will quantise instead of merely saying "snap on".
    snap_active: bool = false,

    /// The camera, persistent across frames and scenes (a viewport that snaps
    /// home on every undo is not a viewport). The runtime's own shape: the
    /// same `ecs.camera.View` a project camera would produce.
    cam: ecs.camera.View = .{ .cx = 0, .cy = 0, .zoom = 1 },

    /// Where the scene is drawn, in window pixels. Set by the shell's layout,
    /// once a frame, before the pointer is read.
    region: Region = .{},

    /// What the pointer is over this frame. Recomputed every `update` — a
    /// hover is never carried state.
    hover: ?Hover = null,
    /// The edit in progress. Held across frames while the button is down.
    grabbed: Handle = .none,
    grab_entity: ?Entity = null,

    // Grab-time snapshots of the transform and pointer geometry, written once
    // at grab: a drag must not compound on its own output.
    grabbed_pos: Vec2 = .{},
    grabbed_rot: f32 = 0,
    grabbed_scale: Vec2 = .{ .x = 1, .y = 1 },
    // Group transform (F9): when the grabbed entity is one of a
    // multi-selection, its move/rotate/uniform-scale drag carries the whole
    // selection around `group_pivot` (centre of the selection bounds at
    // grab). Snapshots are the grab-time transforms, so the drag applies
    // deltas and Escape restores exactly. Capped: a selection past the cap
    // groups its first members (the same policy as the marquee buffer).
    group_entities: [512]Entity = undefined,
    group_pos: [512]Vec2 = @splat(.{}),
    group_rot: [512]f32 = @splat(0),
    group_scale: [512]Vec2 = @splat(.{ .x = 1, .y = 1 }),
    group_count: usize = 0,
    group_pivot: Vec2 = .{},
    grabbed_size: Vec2 = .{ .x = 1, .y = 1 },
    // Grab-time light values, so Escape restores a light handle exactly like
    // it restores a transform.
    grabbed_light_radius: f32 = 0,
    grabbed_light_angle: f32 = 0,
    grabbed_light_cone: f32 = 0,
    // Grab-time collider/occluder snapshots for the shape handles (F9):
    // Escape restores them exactly like a transform grab.
    grabbed_collider_size: Vec2 = .{},
    grabbed_collider_offset: Vec2 = .{},
    grabbed_occluder: ecs.components.LightOccluder2D = .{},
    occluder_point_idx: u8 = 0,
    grabbed_light: LightShape = .none,
    /// The world point under the pointer at the grab. Every drag is measured
    /// from it, so a drag is a DELTA and not an absolute position — which is
    /// what makes an axis-constrained move along a rotated axis work.
    grab_mouse: Vec2 = .{},
    /// The angle around the pivot at the grab (the rotation drag's zero).
    grab_angle: f32 = 0,
    /// The pointer angle last frame and the accumulated rotation since the
    /// grab. Accumulating frame deltas is what lets a drag cross the ±π seam
    /// continuously instead of wrapping back inside a half turn.
    last_angle: f32 = 0,
    turn_accum: f32 = 0,
    /// The distance from the pivot at the grab (the uniform scale's zero).
    grab_radius: f32 = 0,
    /// Write-only flag for main: a completed drag means collider hosts moved
    /// while Box2D was not stepping them (`takeEdited` reads and clears it).
    edited_this_frame: bool = false,
    /// The world point under the pointer, for the HUD's readout.
    cursor_world: Vec2 = .{},
    /// The drag-select marquee: the box the user is dragging, in SCREEN
    /// pixels (the window's).
    ///
    /// It starts on empty space and it does NOT clear the selection when it
    /// starts: a press that turns into a drag must not have cleared the
    /// selection on the way, or a drag to select four things would have
    /// deselected first and reselected second, and the undo would show it.
    marquee_active: bool = false,
    marquee_start: Vec2 = .{},
    marquee_now: Vec2 = .{},
    /// How many objects are selected, read once a frame for the HUD. The
    /// viewport does not own the selection — the editor does — so it is a
    /// copy, refreshed where the editor is in reach.
    selected_count: usize = 0,
    /// Set when the viewport should fit the scene into the region: at boot,
    /// and after a scene is replaced. It is cleared the frame it is acted on.
    needs_frame: bool = true,
    /// Has the user moved the camera? A window resize re-frames the scene
    /// only while the camera is still where the editor put it: the moment
    /// somebody pans or zooms, the view is THEIRS and a resize leaves it
    /// alone.
    camera_touched: bool = false,
    /// Undrained touchpad scroll, in device units. A flick can deliver hundreds
    /// of pixels in one frame; damping it over a few frames is what turns a
    /// jump into a gesture. Capped below so a stalled event cannot accumulate.
    scroll_pending_x: f32 = 0,
    scroll_pending_y: f32 = 0,
    /// The region's size last frame, so a resize is noticed.
    last_region: Vec2 = .{},

    pub const Hover = union(enum) {
        none,
        entity: Entity,
        handle: Handle,
    };

    // ── Camera helpers ───────────────────────────────────────────────────

    /// Sizes the camera to the REGION and tells it where that region sits in
    /// the render target, then returns the view the renderer consumes.
    pub fn cameraView(vp: *Viewport, fb_w: f32, fb_h: f32) ecs.camera.View {
        vp.cam.viewport_w = @max(vp.region.w, 1);
        vp.cam.viewport_h = @max(vp.region.h, 1);
        vp.cam.setTarget(vp.region.x, vp.region.y, fb_w, fb_h);
        return vp.cam;
    }

    /// Center the camera on the selection and fit it — the F key. A no-op
    /// without a selection.
    ///
    /// Fitting as well as centring is the difference between "focused on" and
    /// "a 32-pixel sprite at 400 %": the second is technically centred and
    /// practically useless.
    pub fn centerOnSelection(vp: *Viewport, ed: *Editor) void {
        const e = ed.selection orelse return;
        const t = ed.world().get(e, ecs.components.Transform) orelse return;
        vp.cam.cx = t.position.x;
        vp.cam.cy = t.position.y;
        if (ed.world().get(e, ecs.components.Sprite)) |sp| {
            const w = @max(sp.size.x * @abs(t.scale.x), 1);
            const h = @max(sp.size.y * @abs(t.scale.y), 1);
            const zoom = @min(@min(vp.region.w / (w * 4.0), vp.region.h / (h * 4.0)), 8.0);
            vp.cam.zoom = std.math.clamp(zoom, min_zoom, max_zoom);
        } else if (vp.cam.zoom < 1) {
            vp.cam.zoom = 1;
        }
        vp.hover = null;
        vp.camera_touched = true;
    }

    /// Fits everything in the scene into the region: the zoom that shows the
    /// lot, centred on the middle of it.
    ///
    /// This is what the editor opens on. A viewport that opens on the origin
    /// of a world whose content is 600 units away is a viewport that opens
    /// EMPTY, and an empty viewport reads as a broken one.
    pub fn frameAll(vp: *Viewport, ed: *Editor) void {
        const world = ed.world();
        var min_x = std.math.inf(f32);
        var min_y = std.math.inf(f32);
        var max_x = -std.math.inf(f32);
        var max_y = -std.math.inf(f32);
        var found = false;

        var slot: usize = 0;
        while (slot < world.slotCount()) : (slot += 1) {
            const e = world.entityAtSlot(slot) orelse continue;
            const t = world.get(e, ecs.components.Transform) orelse continue;
            const sp = world.get(e, ecs.components.Sprite) orelse continue;
            if (!sp.visible) continue;
            const hx = sp.size.x * 0.5 * @abs(t.scale.x);
            const hy = sp.size.y * 0.5 * @abs(t.scale.y);
            if (hx <= 0 or hy <= 0) continue;
            min_x = @min(min_x, t.position.x - hx);
            max_x = @max(max_x, t.position.x + hx);
            min_y = @min(min_y, t.position.y - hy);
            max_y = @max(max_y, t.position.y + hy);
            found = true;
        }

        if (!found) {
            vp.recenter();
            return;
        }

        const w = @max(max_x - min_x, 1);
        const h = @max(max_y - min_y, 1);
        // A margin, so the content does not touch the edge of the region: an
        // object flush against the border reads as cut off.
        const margin: f32 = 1.15;
        const zoom_x = vp.region.w / (w * margin);
        const zoom_y = vp.region.h / (h * margin);
        vp.cam.zoom = std.math.clamp(@min(zoom_x, zoom_y), min_zoom, max_zoom);
        vp.cam.cx = (min_x + max_x) * 0.5;
        vp.cam.cy = (min_y + max_y) * 0.5;
        vp.hover = null;
    }

    /// Home view: the origin, one-to-one.
    pub fn recenter(vp: *Viewport) void {
        vp.cam.cx = 0;
        vp.cam.cy = 0;
        vp.cam.zoom = 1;
        vp.hover = null;
        vp.camera_touched = true;
    }

    /// The grid pitch that IS drawn this frame — and what Move-snap follows.
    ///
    /// It adapts in BOTH directions, and the second direction is the one that
    /// matters when you zoom in: a grid whose cell is 400 pixels wide is not a
    /// grid, it is three lonely lines with very thick strokes between them.
    /// The cell halves until the lines are a comfortable distance apart, and
    /// doubles when they would be a smear.
    ///
    /// The cell is also the SNAP step, so what you snap to is exactly what you
    /// see — at any zoom.
    pub fn gridCell(vp: *const Viewport) f32 {
        var cell = grid_base;
        while (cell * vp.cam.zoom < grid_min_px) cell *= 2;
        while (cell * vp.cam.zoom > grid_max_px) cell /= 2;
        return cell;
    }

    /// The pointer in the region's own coordinates (the space the camera's
    /// screen maths speaks).
    pub fn localPoint(vp: *const Viewport, window_point: Vec2) Vec2 {
        return .{ .x = window_point.x - vp.region.x, .y = window_point.y - vp.region.y };
    }

    // ── Pointer handling (main calls this outside the frame guard) ───────

    pub fn update(
        vp: *Viewport,
        ed: *Editor,
        m: platform.Mouse,
        over_ui: bool,
        fb_w: u32,
        fb_h: u32,
    ) void {
        _ = vp.cameraView(
            @as(f32, @floatFromInt(fb_w)),
            @as(f32, @floatFromInt(fb_h)),
        );
        const mouse: Vec2 = .{ .x = m.x, .y = m.y };
        // The pointer belongs to the scene only while it is over the scene.
        // The docks are ImGui windows and `wantsMouse` covers them, but the
        // seams between them are not windows, and a click on a seam must not
        // pick whatever happens to be behind it.
        const in_region = vp.region.contains(mouse);
        const local = vp.localPoint(mouse);
        vp.cursor_world = vp.cam.targetToWorld(mouse);
        vp.selected_count = ed.selectedCount();
        vp.snap_active = vp.snap and m.ctrl and vp.tool == .cursor;

        // The first frame with a known region — and every frame after a scene
        // is replaced — fits the content into the view. An editor that opens
        // on the origin of a world whose content is elsewhere opens EMPTY.
        //
        // A RESIZE re-frames too, while the camera is still the editor's:
        // the compositor resizes the window right after it opens, and a
        // framing computed for the old size is a framing for a window that
        // is not there any more.
        const region_size = Vec2{ .x = vp.region.w, .y = vp.region.h };
        if (region_size.x != vp.last_region.x or region_size.y != vp.last_region.y) {
            vp.last_region = region_size;
            if (!vp.camera_touched) vp.needs_frame = true;
        }
        if (vp.needs_frame) {
            vp.needs_frame = false;
            vp.frameAll(ed);
        }

        // Touchpad scroll (two fingers = pan, Ctrl + two fingers = zoom).
        // A single flick can deliver a large delta in one frame, so clamp it
        // and drain a FRACTION per frame. The leftover is capped too: a stalled
        // gesture must not keep panning after the fingers leave the pad.
        if (m.scroll_fine and !over_ui and in_region and
            (m.wheel_x != 0 or m.wheel_y != 0 or vp.scroll_pending_x != 0 or vp.scroll_pending_y != 0))
        {
            const dx = std.math.clamp(m.wheel_x, -scroll_max_step, scroll_max_step);
            const dy = std.math.clamp(m.wheel_y, -scroll_max_step, scroll_max_step);
            vp.scroll_pending_x = std.math.clamp(vp.scroll_pending_x + dx, -3 * scroll_max_step, 3 * scroll_max_step);
            vp.scroll_pending_y = std.math.clamp(vp.scroll_pending_y + dy, -3 * scroll_max_step, 3 * scroll_max_step);
            const ax = vp.scroll_pending_x * scroll_smoothing;
            const ay = vp.scroll_pending_y * scroll_smoothing;
            vp.scroll_pending_x -= ax;
            vp.scroll_pending_y -= ay;

            if (@abs(ax) > scroll_deadzone or @abs(ay) > scroll_deadzone) {
                if (m.ctrl) {
                    const anchor = vp.cursor_world;
                    vp.cam.zoom = std.math.clamp(
                        vp.cam.zoom * @exp(-ay * scroll_zoom_per_unit),
                        min_zoom,
                        max_zoom,
                    );
                    const half = vp.cam.halfExtents();
                    vp.cam.cx = anchor.x + half.x - local.x / vp.cam.zoom;
                    vp.cam.cy = anchor.y - half.y + local.y / vp.cam.zoom;
                } else {
                    vp.cam.cx -= ax / vp.cam.zoom;
                    // Screen Y grows down, world Y grows up.
                    vp.cam.cy += ay / vp.cam.zoom;
                }
                vp.camera_touched = true;
            }
        } else {
            // Never let a gesture that ended over a dock resume over the scene.
            vp.scroll_pending_x = 0;
            vp.scroll_pending_y = 0;
        }

        // Wheel zoom: multiplicative (so the same wheel travel feels the same
        // at any depth), anchored at the cursor, and only over the scene. A
        // discrete wheel click keeps the original behaviour; smooth deltas are
        // handled above.
        if (!m.scroll_fine and !over_ui and in_region and m.wheel_y != 0) {
            const anchor = vp.cursor_world;
            vp.cam.zoom *= std.math.pow(f32, 2, m.wheel_y * 0.25);
            vp.cam.zoom = std.math.clamp(vp.cam.zoom, min_zoom, max_zoom);
            // The anchor must still be under the cursor at the new zoom: the
            // camera's centre moves by exactly what the zoom took away.
            const half = vp.cam.halfExtents();
            vp.cam.cx = anchor.x + half.x - local.x / vp.cam.zoom;
            vp.cam.cy = anchor.y - half.y + local.y / vp.cam.zoom;
            vp.camera_touched = true;
        }

        // Pan: middle-button drag. Free in both tools, over everything — the
        // one gesture that always means "move my window onto the world".
        if (!over_ui and in_region and m.buttons[2]) {
            vp.cam.cx -= m.dx / vp.cam.zoom;
            // The screen's y grows DOWN and the world's grows UP, so a drag
            // downwards moves the camera UP.
            vp.cam.cy += m.dy / vp.cam.zoom;
            vp.camera_touched = true;
        }

        if (vp.tool == .cursor and !over_ui and in_region) {
            const mouse_w = vp.cursor_world;
            if (vp.grabbed == .none and !vp.marquee_active) vp.refreshHover(ed, mouse, mouse_w);

            if (m.justPressed(0)) vp.beginGrab(ed, mouse, mouse_w, m.ctrl);
            if (m.buttons[0] and vp.grabbed != .none) {
                vp.dragTo(ed, mouse_w, m.ctrl, m.shift);
            } else if (!m.buttons[0]) {
                vp.releaseGrab();
            }
        } else {
            // The pointer belongs to UI or to the tile tool — but a drag that
            // started in the scene keeps following the pointer. Cutting a
            // drag off because the cursor grazed a dock is how gizmos lose
            // the user's trust.
            if (vp.grabbed != .none) {
                if (m.buttons[0]) {
                    vp.dragTo(ed, vp.cursor_world, m.ctrl, m.shift);
                } else {
                    vp.releaseGrab();
                }
            } else {
                vp.hover = null;
            }
        }

        // The marquee follows the pointer wherever it goes, and it ends on
        // the release — not on the press, because a press that turns into a
        // drag must not clear the selection on the way.
        if (vp.marquee_active) {
            vp.marquee_now = mouse;
            if (!m.buttons[0]) vp.finishMarquee(ed);
        }
    }

    /// The pointer belongs to this viewport's edit this frame? Set by
    /// `dragTo` and consumed by main (once) — a completed drag means collider
    /// hosts moved while Box2D was not stepping, and the overlay must follow.
    /// One-shot: returns and clears the edited flag. Readonly, no allocation.
    pub fn takeEdited(vp: *Viewport) bool {
        const v = vp.edited_this_frame;
        vp.edited_this_frame = false;
        return v;
    }

    // ── Pointer handling (main calls this outside the frame guard) ───────

    fn releaseGrab(vp: *Viewport) void {
        vp.grabbed = .none;
        vp.grab_entity = null;
        vp.group_count = 0;
    }

    /// What the pointer is about to do. The shell maps this to an OS cursor,
    /// so the hand tells the user the same thing the highlight does.
    pub fn cursorHint(vp: *const Viewport) CursorHint {
        const h: Handle = if (vp.grabbed != .none)
            vp.grabbed
        else if (vp.hover) |hover| switch (hover) {
            .handle => |handle| handle,
            else => .none,
        } else .none;
        return switch (h) {
            .body => .move,
            .move_x => .axis_x,
            .move_y => .axis_y,
            .scale_e, .scale_w => .axis_x,
            .scale_n, .scale_s => .axis_y,
            .rotate => .rotate,
            .scale_nw, .scale_ne, .scale_se, .scale_sw, .scale_center => .scale,
            .light_radius => .scale,
            .collider_e, .collider_w => .axis_x,
            .collider_n, .collider_s => .axis_y,
            .occluder_point => .move,
            .light_cone, .light_dir => .rotate,
            .none => .arrow,
        };
    }

    /// Escape during a gesture: a drag is rolled back to its grab snapshot, a
    /// marquee is simply dropped. Returns true when there was something to
    /// cancel, so the shortcut does not also close a menu behind the drag.
    pub fn cancelGesture(vp: *Viewport, ed: *Editor) bool {
        if (vp.marquee_active) {
            vp.marquee_active = false;
            return true;
        }
        if (vp.grabbed == .none) return false;
        if (vp.grab_entity) |e| {
            if (ed.world().isAlive(e)) {
                if (ed.world().get(e, ecs.components.Transform)) |current| {
                    var t = current;
                    t.position = vp.grabbed_pos;
                    t.rotation = vp.grabbed_rot;
                    t.scale = vp.grabbed_scale;
                    t.prev_position = t.position;
                    t.prev_rotation = t.rotation;
                    t.prev_scale = t.scale;
                    ed.queueSet(e, ecs.components.Transform, t.*);
                }
            }
        }
        if (vp.grab_entity) |e| {
            if (ed.world().isAlive(e)) vp.restoreLightGrab(ed, e);
        }
        // Group members restore to their grab snapshots too.
        for (0..vp.group_count) |i| {
            const ge = vp.group_entities[i];
            if (!ed.world().isAlive(ge)) continue;
            if (ed.world().get(ge, ecs.components.Transform)) |current| {
                var gt = current.*;
                gt.position = vp.group_pos[i];
                gt.rotation = vp.group_rot[i];
                gt.scale = vp.group_scale[i];
                gt.prev_position = gt.position;
                gt.prev_rotation = gt.rotation;
                gt.prev_scale = gt.scale;
                ed.queueSet(ge, ecs.components.Transform, gt);
            }
        }
        // Shape handles restore their own components (the transform restore
        // above already carried the collider anchor compensation back).
        if (vp.grab_entity) |e| {
            if (ed.world().isAlive(e)) {
                switch (vp.grabbed) {
                    .collider_e, .collider_w, .collider_n, .collider_s => {
                        if (ed.world().get(e, ecs.components.Collider2D)) |cur| {
                            var n = cur.*;
                            n.size = vp.grabbed_collider_size;
                            ed.queueSet(e, ecs.components.Collider2D, n);
                        }
                    },
                    .occluder_point => {
                        if (ed.world().get(e, ecs.components.LightOccluder2D)) |cur| {
                            var n = cur.*;
                            n.polygon = vp.grabbed_occluder.polygon;
                            ed.queueSet(e, ecs.components.LightOccluder2D, n);
                        }
                    },
                    else => {},
                }
            }
        }
        vp.releaseGrab();
        vp.edited_this_frame = true;
        return true;
    }

    fn restoreLightGrab(vp: *Viewport, ed: *Editor, e: Entity) void {
        const world = ed.world();
        switch (vp.grabbed) {
            .light_radius => {
                if (world.get(e, ecs.components.PointLight2D)) |l| {
                    var n = l.*;
                    n.radius = vp.grabbed_light_radius;
                    ed.queueSet(e, ecs.components.PointLight2D, n);
                } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.radius = vp.grabbed_light_radius;
                    ed.queueSet(e, ecs.components.SpotLight2D, n);
                }
            },
            .light_cone => {
                if (world.get(e, ecs.components.SpotLight2D)) |l| {
                    var n = l.*;
                    n.cone_angle = vp.grabbed_light_cone;
                    ed.queueSet(e, ecs.components.SpotLight2D, n);
                }
            },
            .light_dir => {
                if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
                    var n = l.*;
                    n.angle = vp.grabbed_light_angle;
                    ed.queueSet(e, ecs.components.DirectionalLight2D, n);
                }
            },
            else => {},
        }
    }

    fn refreshHover(vp: *Viewport, ed: *Editor, mouse: Vec2, mouse_w: Vec2) void {
        vp.hover = .none;

        // Handles of the current selection beat any entity: they are drawn on
        // top of it, so they must win the pick that way too.
        if (ed.selection) |sel| {
            if (ed.world().isAlive(sel)) {
                if (vp.hitHandle(ed, sel, mouse)) |h| {
                    vp.hover = .{ .handle = h };
                    return;
                }
            }
        }

        if (pickEntity(ed.world(), mouse_w, vp.cam.zoom)) |e| vp.hover = .{ .entity = e };
    }

    fn beginGrab(vp: *Viewport, ed: *Editor, mouse: Vec2, mouse_w: Vec2, ctrl: bool) void {
        const h = vp.hover orelse return;
        switch (h) {
            .none => {
                // Empty space starts a MARQUEE. The selection is cleared when
                // the drag ends without having caught anything — a click that
                // turns into a drag must not have cleared the selection on
                // the way.
                vp.marquee_active = true;
                vp.marquee_start = mouse;
                vp.marquee_now = mouse;
            },
            .entity => |e| {
                if (!ed.world().isAlive(e)) return;
                const t = ed.world().get(e, ecs.components.Transform) orelse return;
                // Ctrl+click ADDS to the selection and does not start a drag:
                // the second Ctrl+click of a multi-select is a selection, not
                // the beginning of a move.
                if (ctrl) {
                    ed.selectAdd(e);
                    ed.reveal_selection = true;
                    return;
                }
                ed.select(e);
                // The hierarchy follows a viewport pick: the two panels are
                // views of ONE selection, and a selected object the tree keeps
                // scrolled out of sight is a selection half the editor cannot
                // see.
                ed.reveal_selection = true;
                // Dragging the object itself MOVES it, but only when the
                // gizmo says so: in the rotate and scale modes a drag on the
                // body does nothing, exactly as it does in Godot.
                if (vp.gizmo == .move) {
                    vp.grabbed = .body;
                    vp.grab_entity = e;
                    vp.snapshot(ed, e, t, mouse_w);
                }
            },
            .handle => |handle| {
                const sel = ed.selection orelse return;
                const t = ed.world().get(sel, ecs.components.Transform) orelse return;
                vp.grabbed = handle;
                vp.grab_entity = sel;
                vp.snapshot(ed, sel, t, mouse_w);
            },
        }
    }

    /// The marquee ends: the entities it caught become the selection.
    fn finishMarquee(vp: *Viewport, ed: *Editor) void {
        vp.marquee_active = false;
        const w = @abs(vp.marquee_now.x - vp.marquee_start.x);
        const h = @abs(vp.marquee_now.y - vp.marquee_start.y);
        if (w < 4 and h < 4) {
            // A click, not a drag: it clears the selection.
            ed.clearSelection();
            return;
        }

        // The box in world units. The pointer's two corners are enough: the
        // camera is uniform, so a screen rectangle is a world rectangle.
        const a = vp.cam.targetToWorld(vp.marquee_start);
        const b = vp.cam.targetToWorld(vp.marquee_now);
        const min_x = @min(a.x, b.x);
        const max_x = @max(a.x, b.x);
        const min_y = @min(a.y, b.y);
        const max_y = @max(a.y, b.y);

        const world = ed.world();
        const count = entitiesInRect(
            world,
            min_x,
            max_x,
            min_y,
            max_y,
            ed.marquee[0..],
        );

        ed.marquee_len = count;
        ed.marquee_pending = true;
        // The CURRENT object is the first one caught, so the inspector has
        // something to bind to the moment the box is released.
        if (count > 0) {
            ed.selection = ed.marquee[0];
        } else {
            ed.clearSelection();
        }
    }

    fn snapshot(vp: *Viewport, ed: *Editor, e: Entity, t: *const ecs.components.Transform, mouse_w: Vec2) void {
        vp.grab_entity = e;
        vp.grabbed_pos = t.position;
        vp.grabbed_rot = t.rotation;
        vp.grabbed_scale = t.scale;
        vp.grab_mouse = mouse_w;
        // The sprite's size is what scale multiplies. A selection without one
        // (picked in an earlier frame, sprite removed since) still moves.
        const sp = ed.world().get(e, ecs.components.Sprite);
        vp.grabbed_size = if (sp) |s| s.size else .{ .x = 1, .y = 1 };
        const light = readLight(ed.world(), e);
        vp.grabbed_light = if (light) |l| l.shape else .none;
        vp.grabbed_light_radius = if (light) |l| l.radius else 0;
        vp.grabbed_light_angle = if (light) |l| l.angle else 0;
        vp.grabbed_light_cone = if (light) |l| l.cone else 0;
        if (ed.world().get(e, ecs.components.Collider2D)) |col| {
            vp.grabbed_collider_size = col.size;
            vp.grabbed_collider_offset = col.offset;
        }
        if (ed.world().get(e, ecs.components.LightOccluder2D)) |occ| {
            vp.grabbed_occluder = occ.*;
        }
        // The angle and the radius at the grab: the rotation and the uniform
        // scale are both measured from here, so the handle does not jump when
        // the drag starts.
        const rel = mouse_w.sub(t.position);
        vp.grab_angle = std.math.atan2(rel.y, rel.x);
        vp.last_angle = vp.grab_angle;
        vp.turn_accum = 0;
        vp.grab_radius = @sqrt(rel.x * rel.x + rel.y * rel.y);
        // Group snapshot: the whole selection, when the grabbed entity is
        // part of a multi-selection. Pivot = bounds centre of positions.
        vp.group_count = 0;
        if (ed.selectedCount() > 1 and ed.isSelected(e)) {
            var lo = t.position;
            var hi = t.position;
            for (ed.model.selected()) |se| {
                if (vp.group_count >= vp.group_entities.len) break;
                const st = ed.world().get(se, ecs.components.Transform) orelse continue;
                vp.group_entities[vp.group_count] = se;
                vp.group_pos[vp.group_count] = st.position;
                vp.group_rot[vp.group_count] = st.rotation;
                vp.group_scale[vp.group_count] = st.scale;
                vp.group_count += 1;
                lo.x = @min(lo.x, st.position.x);
                lo.y = @min(lo.y, st.position.y);
                hi.x = @max(hi.x, st.position.x);
                hi.y = @max(hi.y, st.position.y);
            }
            if (vp.group_count > 1) {
                vp.group_pivot = .{ .x = (lo.x + hi.x) * 0.5, .y = (lo.y + hi.y) * 0.5 };
            } else {
                vp.group_count = 0;
            }
        }
    }

    /// Applies a finished primary drag to the rest of the group. Move uses
    /// the primary's position delta; rotate turns every member around the
    /// pivot by the primary's angle delta; uniform scale multiplies offsets
    /// from the pivot and each member's own scale by the primary's ratio.
    fn applyGroupDrag(vp: *Viewport, ed: *Editor, primary: Entity, t: *const ecs.components.Transform) void {
        if (vp.group_count <= 1) return;
        const world = ed.world();
        var delta: Vec2 = .{};
        var turn: f32 = 0;
        var ratio: Vec2 = .{ .x = 1, .y = 1 };
        switch (vp.grabbed) {
            .body, .move_x, .move_y => delta = t.position.sub(vp.grabbed_pos),
            .rotate => turn = wrapPi(t.rotation - vp.grabbed_rot),
            .scale_center => {
                ratio.x = if (vp.grabbed_scale.x != 0) t.scale.x / vp.grabbed_scale.x else 1;
                ratio.y = if (vp.grabbed_scale.y != 0) t.scale.y / vp.grabbed_scale.y else 1;
            },
            else => return,
        }
        const c = @cos(turn);
        const sn = @sin(turn);
        for (0..vp.group_count) |i| {
            const ge = vp.group_entities[i];
            if (ge.index == primary.index and ge.generation == primary.generation) continue;
            if (!world.isAlive(ge)) continue;
            const cur = world.get(ge, ecs.components.Transform) orelse continue;
            var next = cur.*;
            switch (vp.grabbed) {
                .body, .move_x, .move_y => {
                    next.position = vp.group_pos[i].add(delta);
                },
                .rotate => {
                    const rel = vp.group_pos[i].sub(vp.group_pivot);
                    next.position = .{
                        .x = vp.group_pivot.x + rel.x * c - rel.y * sn,
                        .y = vp.group_pivot.y + rel.x * sn + rel.y * c,
                    };
                    next.rotation = wrapPi(vp.group_rot[i] + turn);
                },
                .scale_center => {
                    const rel = vp.group_pos[i].sub(vp.group_pivot);
                    next.position = .{
                        .x = vp.group_pivot.x + rel.x * ratio.x,
                        .y = vp.group_pivot.y + rel.y * ratio.y,
                    };
                    next.scale = .{
                        .x = clampScale(vp.group_scale[i].x * ratio.x),
                        .y = clampScale(vp.group_scale[i].y * ratio.y),
                    };
                },
                else => unreachable,
            }
            next.prev_position = next.position;
            next.prev_rotation = next.rotation;
            next.prev_scale = next.scale;
            ed.queueSet(ge, ecs.components.Transform, next);
        }
    }

    /// Light handles edit the LIGHT, not the Transform: a radius drag that
    /// also moved the lamp would slide the hotspot out from under the beam.
    fn dragLight(vp: *Viewport, ed: *Editor, e: Entity, mouse_w: Vec2, snap: bool) void {
        const world = ed.world();
        const t = world.get(e, ecs.components.Transform) orelse return;
        const info = readLight(world, e) orelse return;
        const rel = mouse_w.sub(t.position);

        if (vp.grabbed == .light_radius) {
            var r = @max(@sqrt(rel.x * rel.x + rel.y * rel.y), 1);
            if (snap) r = @max(@round(r / vp.gridCell()) * vp.gridCell(), 1);
            if (world.get(e, ecs.components.PointLight2D)) |l| {
                var n = l.*;
                n.radius = r;
                ed.queueSet(e, ecs.components.PointLight2D, n);
            } else if (world.get(e, ecs.components.SpotLight2D)) |l| {
                var n = l.*;
                n.radius = r;
                ed.queueSet(e, ecs.components.SpotLight2D, n);
            }
            return;
        }

        if (vp.grabbed == .light_cone) {
            if (info.shape != .spot) return;
            const a = std.math.atan2(rel.y, rel.x);
            var cone = std.math.clamp(@abs(wrapPi(a - info.angle)) * 2.0, cone_min, cone_max);
            if (snap) cone = @round(cone / rotate_snap) * rotate_snap;
            if (world.get(e, ecs.components.SpotLight2D)) |l| {
                var n = l.*;
                n.cone_angle = cone;
                ed.queueSet(e, ecs.components.SpotLight2D, n);
            }
            return;
        }

        // light_dir: the sun's travel direction. Snap to 15° like a transform.
        var a = std.math.atan2(rel.y, rel.x);
        if (snap) a = @round(a / rotate_snap) * rotate_snap;
        if (world.get(e, ecs.components.DirectionalLight2D)) |l| {
            var n = l.*;
            n.angle = wrapPi(a);
            ed.queueSet(e, ecs.components.DirectionalLight2D, n);
        }
    }

    fn dragTo(vp: *Viewport, ed: *Editor, mouse_w: Vec2, ctrl: bool, shift: bool) void {
        const e = vp.grab_entity orelse return;
        const world = ed.world();
        if (!world.isAlive(e)) {
            vp.releaseGrab();
            return;
        }
        var t = world.get(e, ecs.components.Transform) orelse {
            vp.releaseGrab();
            return;
        };

        const snap = ctrl and vp.snap;

        switch (vp.grabbed) {
            .light_radius, .light_cone, .light_dir => {
                vp.dragLight(ed, e, mouse_w, snap);
                vp.edited_this_frame = true;
                return;
            },
            .collider_e, .collider_w, .collider_n, .collider_s => {
                vp.dragCollider(ed, e, mouse_w, snap);
                vp.edited_this_frame = true;
                return;
            },
            .occluder_point => {
                vp.dragOccluderPoint(ed, e, mouse_w, snap);
                vp.edited_this_frame = true;
                return;
            },
            else => {},
        }

        switch (vp.grabbed) {
            .none => {},
            .body => {
                // A free move: the delta from the grab, so the object keeps
                // the point of itself that was clicked.
                const delta = mouse_w.sub(vp.grab_mouse);
                var pos = vp.grabbed_pos.add(delta);
                if (snap) pos = vp.snapToGrid(pos);
                t.position = pos;
            },
            .move_x, .move_y => {
                // The drag follows the object's OWN axis, so a rotated object
                // moves along the arrow the user is holding.
                // Local (Unity's default) follows the object's own rotated
                // axes; Global uses the world axes. The toggle in the scene
                // toolbar writes `ed.transform_space`, so the two agree.
                const axis = if (ed.transform_space == .global)
                    (if (vp.grabbed == .move_x) Vec2{ .x = 1, .y = 0 } else Vec2{ .x = 0, .y = 1 })
                else if (vp.grabbed == .move_x)
                    Vec2{ .x = @cos(vp.grabbed_rot), .y = @sin(vp.grabbed_rot) }
                else
                    Vec2{ .x = -@sin(vp.grabbed_rot), .y = @cos(vp.grabbed_rot) };
                const delta = mouse_w.sub(vp.grab_mouse);
                const along = delta.x * axis.x + delta.y * axis.y;
                var pos = vp.grabbed_pos.add(axis.scale(along));
                // Snapping an axis-constrained move must snap ALONG the axis.
                // Snapping both components (the free-move rule) would pull a
                // rotated object off the very line the user grabbed.
                if (snap) pos = vp.snapAlongAxis(pos, vp.grabbed_pos, axis);
                t.position = pos;
            },
            .rotate => {
                // The handle rides the pointer's angle around the pivot. The
                // angle at the grab is the zero, so the rotation is a DELTA
                // and the object does not snap to a hard angle when the drag
                // starts.
                const rel = mouse_w.sub(vp.grabbed_pos);
                const a = std.math.atan2(rel.y, rel.x);
                vp.turn_accum += wrapPi(a - vp.last_angle);
                vp.last_angle = a;
                var rot = vp.grabbed_rot + vp.turn_accum;
                if (snap) rot = @round(rot / rotate_snap) * rotate_snap;
                // Store the equivalent angle in (-π, π]: the drag can pass
                // 180° but a transform should not carry ten redundant turns.
                t.rotation = wrapPi(rot);
            },
            .scale_nw, .scale_ne, .scale_se, .scale_sw => {
                // Anchored scaling: the opposite corner stays put, exactly as
                // it does in Godot/Unity. Scaling from the centre makes the
                // object crawl across the screen while the pointer tries to
                // hold one corner — the gesture never settles.
                const c = @cos(vp.grabbed_rot);
                const s = @sin(vp.grabbed_rot);
                const sign: Vec2 = switch (vp.grabbed) {
                    .scale_nw => .{ .x = -1, .y = 1 },
                    .scale_ne => .{ .x = 1, .y = 1 },
                    .scale_se => .{ .x = 1, .y = -1 },
                    .scale_sw => .{ .x = -1, .y = -1 },
                    else => .{ .x = 1, .y = 1 },
                };
                const hx = @max(vp.grabbed_size.x * 0.5, 0.0001);
                const hy = @max(vp.grabbed_size.y * 0.5, 0.0001);

                // The anchor is the OPPOSITE corner at grab time. The pointer
                // is measured from it in the object's frame: the diagonal is
                // 2 * half * scale, so the scale falls out directly.
                const anchor_local = Vec2{
                    .x = -sign.x * hx * vp.grabbed_scale.x,
                    .y = -sign.y * hy * vp.grabbed_scale.y,
                };
                const anchor_world = vp.grabbed_pos.add(.{
                    .x = anchor_local.x * c - anchor_local.y * s,
                    .y = anchor_local.x * s + anchor_local.y * c,
                });
                const rel = mouse_w.sub(anchor_world);
                const local: Vec2 = .{
                    .x = rel.x * c + rel.y * s,
                    .y = -rel.x * s + rel.y * c,
                };
                var sx = local.x / (sign.x * hx * 2.0);
                var sy = local.y / (sign.y * hy * 2.0);
                if (shift) {
                    // Uniform scaling preserves the EXISTING aspect ratio: the
                    // larger relative change wins and both axes follow it. A
                    // plain max(sx, sy) would deform a non-square sprite the
                    // instant Shift is held.
                    const kx = @abs(sx / vp.grabbed_scale.x);
                    const ky = @abs(sy / vp.grabbed_scale.y);
                    const k = @max(kx, ky);
                    sx = if (sx < 0) -@abs(vp.grabbed_scale.x) * k else @abs(vp.grabbed_scale.x) * k;
                    sy = if (sy < 0) -@abs(vp.grabbed_scale.y) * k else @abs(vp.grabbed_scale.y) * k;
                }
                if (snap) {
                    sx = @round(sx * 10.0) / 10.0;
                    sy = @round(sy * 10.0) / 10.0;
                }
                const fx = clampScale(sx);
                const fy = clampScale(sy);
                t.scale.x = fx;
                t.scale.y = fy;

                // Re-seat the centre so the anchor corner did not move for the
                // CLAMPED scale, not just the raw pointer scale.
                const half_new = Vec2{ .x = sign.x * hx * fx, .y = sign.y * hy * fy };
                t.position = anchor_world.add(.{
                    .x = half_new.x * c - half_new.y * s,
                    .y = half_new.x * s + half_new.y * c,
                });
            },
            .scale_n, .scale_e, .scale_s, .scale_w => {
                // Single-axis scaling from an edge handle: the OPPOSITE edge
                // stays anchored and the other axis is untouched. Shift is
                // deliberately ignored here — an edge handle that suddenly
                // scales both axes is no longer an edge handle.
                const c = @cos(vp.grabbed_rot);
                const s = @sin(vp.grabbed_rot);
                const sign: Vec2 = switch (vp.grabbed) {
                    .scale_n => .{ .x = 0, .y = 1 },
                    .scale_e => .{ .x = 1, .y = 0 },
                    .scale_s => .{ .x = 0, .y = -1 },
                    .scale_w => .{ .x = -1, .y = 0 },
                    else => .{ .x = 1, .y = 1 },
                };
                const hx = @max(vp.grabbed_size.x * 0.5, 0.0001);
                const hy = @max(vp.grabbed_size.y * 0.5, 0.0001);

                const anchor_local = Vec2{
                    .x = -sign.x * hx * vp.grabbed_scale.x,
                    .y = -sign.y * hy * vp.grabbed_scale.y,
                };
                const anchor_world = vp.grabbed_pos.add(.{
                    .x = anchor_local.x * c - anchor_local.y * s,
                    .y = anchor_local.x * s + anchor_local.y * c,
                });
                const rel = mouse_w.sub(anchor_world);
                const local: Vec2 = .{
                    .x = rel.x * c + rel.y * s,
                    .y = -rel.x * s + rel.y * c,
                };

                var sx = vp.grabbed_scale.x;
                var sy = vp.grabbed_scale.y;
                if (sign.x != 0) sx = local.x / (sign.x * hx * 2.0);
                if (sign.y != 0) sy = local.y / (sign.y * hy * 2.0);
                if (snap) {
                    sx = @round(sx * 10.0) / 10.0;
                    sy = @round(sy * 10.0) / 10.0;
                }
                const fx = clampScale(sx);
                const fy = clampScale(sy);
                t.scale.x = fx;
                t.scale.y = fy;

                const half_new = Vec2{ .x = sign.x * hx * fx, .y = sign.y * hy * fy };
                t.position = anchor_world.add(.{
                    .x = half_new.x * c - half_new.y * s,
                    .y = half_new.x * s + half_new.y * c,
                });
            },
            .scale_center => {
                // Uniform: the ratio of the distances from the pivot.
                const rel = mouse_w.sub(vp.grabbed_pos);
                const d = @sqrt(rel.x * rel.x + rel.y * rel.y);
                const ratio = if (vp.grab_radius > 0.0001) d / vp.grab_radius else 1.0;
                var s = vp.grabbed_scale;
                s.x = clampScale(s.x * ratio);
                s.y = clampScale(s.y * ratio);
                if (snap) {
                    s.x = @round(s.x * 10.0) / 10.0;
                    s.y = @round(s.y * 10.0) / 10.0;
                }
                t.scale = s;
            },
            // Handled above, before the transform write: light/shape drags
            // edit their own components, not the Transform.
            .light_radius, .light_cone, .light_dir => {},
            .collider_e, .collider_w, .collider_n, .collider_s, .occluder_point => {},
        }

        // One undo act per drag (Model.set coalesces the key) — and the
        // interpolator's previous snapshot travels with it, so nothing
        // rubber-bands while the mouse holds the object.
        t.prev_position = t.position;
        t.prev_rotation = t.rotation;
        t.prev_scale = t.scale;
        ed.queueSet(e, ecs.components.Transform, t.*);
        vp.applyGroupDrag(ed, e, t);
        vp.edited_this_frame = true;
    }

    /// The grid cell a position snaps to. The cell that is DRAWN, so what you
    /// snap to is exactly what you see.
    fn snapToGrid(vp: *const Viewport, p: Vec2) Vec2 {
        const cell = vp.gridCell();
        return .{
            .x = @round(p.x / cell) * cell,
            .y = @round(p.y / cell) * cell,
        };
    }

    /// Snap a constrained move ALONG its axis, keeping the object on the line
    /// through `base`. The world projection of the axis is snapped to the
    /// drawn grid, then converted back into a delta along the axis.
    fn snapAlongAxis(vp: *const Viewport, p: Vec2, base: Vec2, axis: Vec2) Vec2 {
        const cell = vp.gridCell();
        const along = p.x * axis.x + p.y * axis.y;
        const base_along = base.x * axis.x + base.y * axis.y;
        const snapped = @round(along / cell) * cell;
        return base.add(axis.scale(snapped - base_along));
    }

    // ── Handle geometry (hit-testing and drawing share it) ───────────────

    /// The selection's geometry in screen pixels, or null when it has no
    /// sprite (a selection without one still moves, but there is no box to
    /// draw and no corners to hit).
    fn selectionBox(vp: *Viewport, ed: *Editor, sel: Entity) ?Box {
        const t = ed.world().get(sel, ecs.components.Transform) orelse return null;
        const sp = ed.world().get(sel, ecs.components.Sprite);
        const light = readLight(ed.world(), sel);
        // A light with no sprite is still a selectable actor: that is how a
        // room gets lit without an invisible quad pretending to be a lamp.
        if (sp == null and light == null) return null;
        const hx = if (sp) |s| s.size.x * 0.5 * @abs(t.scale.x) else 0;
        const hy = if (sp) |s| s.size.y * 0.5 * @abs(t.scale.y) else 0;

        // The local corners, in the object's frame (y up): the top-left is at
        // (-x, +y).
        const local_corners = [_]Vec2{
            .{ .x = -hx, .y = hy },
            .{ .x = hx, .y = hy },
            .{ .x = hx, .y = -hy },
            .{ .x = -hx, .y = -hy },
        };
        const c = @cos(t.rotation);
        const s = @sin(t.rotation);
        var corners: [4]Vec2 = undefined;
        for (local_corners, 0..) |l, i| {
            const world = Vec2{
                .x = t.position.x + l.x * c - l.y * s,
                .y = t.position.y + l.x * s + l.y * c,
            };
            corners[i] = vp.cam.worldToTarget(world);
        }

        const centre = vp.cam.worldToTarget(t.position);
        // The arrows follow the ACTIVE transform space: Local rides the
        // object's own axes, Global stays on the world axes. Drawing local
        // arrows while dragging globally is the classic "the arrow lied" bug.
        const is_local = ed.transform_space == .local;
        // The screen's y grows down, so a world direction (x, y) is a screen
        // direction (x, -y).
        const x_dir = if (is_local) Vec2{ .x = c, .y = -s } else Vec2{ .x = 1, .y = 0 };
        const y_dir = if (is_local) Vec2{ .x = -s, .y = -c } else Vec2{ .x = 0, .y = -1 };
        const half_screen_x = hx * vp.cam.zoom;
        const half_screen_y = hy * vp.cam.zoom;
        const half_diag = @sqrt(half_screen_x * half_screen_x + half_screen_y * half_screen_y);
        // The gizmo speaks screen angles (y grows down); the component stores
        // world angles (y grows up). Convert once, here, so the rim/drag maths
        // never has to remember which convention it is in.
        const light_angle_screen = if (light) |l| -l.angle else 0;
        // The arrows radiate from the PIVOT, as in the reference gizmo: the
        // box already says where the sprite ends, and a shaft that starts at
        // its edge reads as part of the box instead of as an axis.
        //
        // Their length follows the selection: a fixed 86 px arrow disappears
        // inside a large sprite and crowds a small one. The reference's own
        // clamp keeps the gizmo readable at both extremes.
        const collider = ed.world().get(sel, ecs.components.Collider2D);
        var occluder_screen: [8]Vec2 = @splat(.{});
        var occluder_count: u8 = 0;
        if (ed.world().get(sel, ecs.components.LightOccluder2D)) |occ| {
            if (occ.mode == .manual) {
                const n = occ.polygon.vertexCount();
                occluder_count = @intCast(n);
                for (0..n) |i| {
                    const world_pt = Vec2{
                        .x = t.position.x + occ.polygon.points[i * 2],
                        .y = t.position.y + occ.polygon.points[i * 2 + 1],
                    };
                    occluder_screen[i] = vp.cam.worldToTarget(world_pt);
                }
            }
        }
        const arrow = std.math.clamp(half_diag + arrow_pad, arrow_len_min, arrow_len_max);
        const x_base = centre;
        const y_base = centre;

        return .{
            .entity = sel,
            .corners = corners,
            .centre = centre,
            .x_base = x_base,
            .y_base = y_base,
            .x_tip = x_base.add(x_dir.scale(arrow)),
            .y_tip = y_base.add(y_dir.scale(arrow)),
            .ring_radius = @max(half_diag + ring_pad, 64.0),
            .position = t.position,
            .rotation = t.rotation,
            .scale = t.scale,
            .size = if (sp) |spr| spr.size else .{ .x = 0, .y = 0 },
            .screen_half = .{ .x = half_screen_x, .y = half_screen_y },
            .light = if (light) |l| l.shape else .none,
            .light_enabled = if (light) |l| l.enabled else false,
            .light_color = if (light) |l| l.color else .{ 1, 1, 1, 1 },
            .light_radius = if (light) |l| l.radius * vp.cam.zoom else 0,
            .light_angle = light_angle_screen,
            .light_cone = if (light) |l| l.cone else 0,
            .light_height = if (light) |l| l.height else 0,
            .has_collider = collider != null,
            .collider_half = if (collider) |col| colliderHalf(col.*) else .{},
            .collider_offset = if (collider) |col| col.offset else .{},
            .collider_kind = if (collider) |col| col.kind else 0,
            .occluder_screen = occluder_screen,
            .occluder_count = occluder_count,
        };
    }

    /// Which handle, if any, is under the pointer.
    fn hitHandle(vp: *Viewport, ed: *Editor, sel: Entity, mouse: Vec2) ?Handle {
        const box = vp.selectionBox(ed, sel) orelse return null;
        // Light handles win over the transform gizmo: they are the only way
        // to size a beam, and they sit outside the box where an arrow would
        // otherwise steal the click. They are drawn under the transform gizmo
        // but their hit areas do not overlap it except at the pivot.
        if (box.light != .none and box.light_enabled) {
            if (vp.hitLightHandle(box, mouse)) |h| return h;
        }
        // Shape handles (F9) win over the transform gizmo like light handles
        // do: they sit on the collider edges / polygon vertices, exactly
        // where a move arrow or scale corner would otherwise steal the click.
        if (box.occluder_count > 0) {
            for (0..box.occluder_count) |i| {
                if (near(box.occluder_screen[i], mouse, handle_hit_px)) {
                    vp.occluder_point_idx = @intCast(i);
                    return .occluder_point;
                }
            }
        }
        if (box.has_collider) {
            if (vp.hitColliderHandle(box, mouse)) |h| return h;
        }
        return switch (vp.gizmo) {
            .move => vp.hitMoveHandle(box, mouse),
            .rotate => vp.hitRotateHandle(box, mouse),
            .scale => vp.hitScaleHandle(box, mouse),
        };
    }

    fn hitLightHandle(vp: *Viewport, box: Box, mouse: Vec2) ?Handle {
        _ = vp;
        switch (box.light) {
            .none => {},
            .point => {
                const rim: Vec2 = .{
                    .x = box.centre.x + @cos(box.light_angle) * box.light_radius,
                    .y = box.centre.y + @sin(box.light_angle) * box.light_radius,
                };
                if (near(rim, mouse, 15)) return .light_radius;
                if (@abs(distance(mouse, box.centre) - box.light_radius) <= 10) return .light_radius;
            },
            .spot => {
                const half = box.light_cone * 0.5;
                const a0 = box.light_angle - half;
                const a1 = box.light_angle + half;
                const rim: Vec2 = .{
                    .x = box.centre.x + @cos(box.light_angle) * box.light_radius,
                    .y = box.centre.y + @sin(box.light_angle) * box.light_radius,
                };
                if (near(rim, mouse, 15)) return .light_radius;
                const e0: Vec2 = .{
                    .x = box.centre.x + @cos(a0) * box.light_radius,
                    .y = box.centre.y + @sin(a0) * box.light_radius,
                };
                const e1: Vec2 = .{
                    .x = box.centre.x + @cos(a1) * box.light_radius,
                    .y = box.centre.y + @sin(a1) * box.light_radius,
                };
                if (near(e0, mouse, 14) or near(e1, mouse, 14)) return .light_cone;
                if (segmentNear(box.centre, e0, mouse, 9)) return .light_cone;
                if (segmentNear(box.centre, e1, mouse, 9)) return .light_cone;
            },
            .directional => {
                const d = distance(mouse, box.centre);
                if (@abs(d - light_ring_radius) <= 14) return .light_dir;
                const tip: Vec2 = .{
                    .x = box.centre.x + @cos(box.light_angle) * light_dir_len,
                    .y = box.centre.y + @sin(box.light_angle) * light_dir_len,
                };
                if (near(tip, mouse, 15)) return .light_dir;
                if (segmentNear(box.centre, tip, mouse, 10)) return .light_dir;
            },
        }
        return null;
    }

    fn colliderEdgeMid(vp: *Viewport, box: Box, dir: Vec2) Vec2 {
        const c = @cos(box.rotation);
        const s = @sin(box.rotation);
        const local = Vec2{
            .x = box.collider_offset.x + dir.x * box.collider_half.x,
            .y = box.collider_offset.y + dir.y * box.collider_half.y,
        };
        const world_pt = Vec2{
            .x = box.position.x + local.x * c - local.y * s,
            .y = box.position.y + local.x * s + local.y * c,
        };
        return vp.cam.worldToTarget(world_pt);
    }

    fn hitColliderHandle(vp: *Viewport, box: Box, mouse: Vec2) ?Handle {
        if (near(vp.colliderEdgeMid(box, .{ .x = 1, .y = 0 }), mouse, handle_hit_px)) return .collider_e;
        if (near(vp.colliderEdgeMid(box, .{ .x = -1, .y = 0 }), mouse, handle_hit_px)) return .collider_w;
        if (near(vp.colliderEdgeMid(box, .{ .x = 0, .y = 1 }), mouse, handle_hit_px)) return .collider_n;
        if (near(vp.colliderEdgeMid(box, .{ .x = 0, .y = -1 }), mouse, handle_hit_px)) return .collider_s;
        return null;
    }

    /// Collider edge drag (F9): the dragged edge follows the pointer in the
    /// entity frame, the opposite edge stays anchored (position compensates),
    /// circles resize by radius on either axis.
    fn dragCollider(vp: *Viewport, ed: *Editor, e: Entity, mouse_w: Vec2, snap: bool) void {
        const world = ed.world();
        var t = (world.get(e, ecs.components.Transform) orelse return).*;
        var col = (world.get(e, ecs.components.Collider2D) orelse return).*;
        const c = @cos(t.rotation);
        const sn = @sin(t.rotation);
        const rel = mouse_w.sub(vp.grabbed_pos);
        const local = Vec2{
            .x = rel.x * c + rel.y * sn,
            .y = -rel.x * sn + rel.y * c,
        };
        const half = vp.grabbed_collider_size;
        const off = vp.grabbed_collider_offset;
        var new_half = half;
        var center_local = off;
        const min_half: f32 = 0.05;
        switch (vp.grabbed) {
            .collider_e => {
                new_half.x = @max(min_half, (local.x - (off.x - half.x)) / 2);
                center_local.x = (off.x - half.x) + new_half.x;
            },
            .collider_w => {
                new_half.x = @max(min_half, ((off.x + half.x) - local.x) / 2);
                center_local.x = (off.x + half.x) - new_half.x;
            },
            .collider_n => {
                new_half.y = @max(min_half, (local.y - (off.y - half.y)) / 2);
                center_local.y = (off.y - half.y) + new_half.y;
            },
            .collider_s => {
                new_half.y = @max(min_half, ((off.y + half.y) - local.y) / 2);
                center_local.y = (off.y + half.y) - new_half.y;
            },
            else => return,
        }
        if (snap) {
            const step = vp.gridCell() * 0.5;
            new_half.x = @max(min_half, @round(new_half.x / step) * step);
            new_half.y = @max(min_half, @round(new_half.y / step) * step);
            // Recompute the centre from the snapped edges so the anchor holds.
            switch (vp.grabbed) {
                .collider_e => center_local.x = (off.x - half.x) + new_half.x,
                .collider_w => center_local.x = (off.x + half.x) - new_half.x,
                .collider_n => center_local.y = (off.y - half.y) + new_half.y,
                .collider_s => center_local.y = (off.y + half.y) - new_half.y,
                else => unreachable,
            }
        }
        if (col.kind == 1) {
            // Circle: size.x is the radius; keep both axes equal.
            const r = if (vp.grabbed == .collider_e or vp.grabbed == .collider_w) new_half.x else new_half.y;
            new_half = .{ .x = r, .y = r };
        }
        col.size = new_half;
        ed.queueSet(e, ecs.components.Collider2D, col);
        const delta_local = center_local.sub(off);
        t.position = vp.grabbed_pos.add(.{
            .x = delta_local.x * c - delta_local.y * sn,
            .y = delta_local.x * sn + delta_local.y * c,
        });
        t.prev_position = t.position;
        t.prev_rotation = t.rotation;
        t.prev_scale = t.scale;
        ed.queueSet(e, ecs.components.Transform, t);
    }

    /// Occluder vertex drag (F9): points are local offsets from the actor
    /// position (the rasterizer applies no rotation/scale), so the inverse
    /// is a plain subtraction.
    fn dragOccluderPoint(vp: *Viewport, ed: *Editor, e: Entity, mouse_w: Vec2, snap: bool) void {
        const world = ed.world();
        var occ = (world.get(e, ecs.components.LightOccluder2D) orelse return).*;
        const t = (world.get(e, ecs.components.Transform) orelse return).*;
        const count = occ.polygon.vertexCount();
        if (count == 0) return;
        const idx: usize = @min(vp.occluder_point_idx, @as(u8, @intCast(count - 1)));
        var world_pt = mouse_w;
        if (snap) world_pt = vp.snapToGrid(world_pt);
        const local = world_pt.sub(t.position);
        occ.polygon.points[idx * 2] = local.x;
        occ.polygon.points[idx * 2 + 1] = local.y;
        ed.queueSet(e, ecs.components.LightOccluder2D, occ);
    }

    fn hitMoveHandle(vp: *Viewport, box: Box, mouse: Vec2) ?Handle {
        _ = vp;
        // The arrows first: they are drawn on top of the box. The whole shaft
        // is a handle, not just the tip — a designer aims at the line they can
        // see, and a handle that only answers within 11 px of its end is a
        // handle that appears broken. A dead zone around the pivot keeps the
        // centre reserved for the free move, where both axes cross.
        if (near(box.centre, mouse, handle_hit_px * 0.8)) return .body;
        if (near(box.x_tip, mouse, handle_hit_px)) return .move_x;
        if (near(box.y_tip, mouse, handle_hit_px)) return .move_y;
        if (segmentNear(box.x_base, box.x_tip, mouse, handle_hit_px * 0.6)) return .move_x;
        if (segmentNear(box.y_base, box.y_tip, mouse, handle_hit_px * 0.6)) return .move_y;
        if (pointInBox(box, mouse)) return .body;
        return null;
    }

    fn hitRotateHandle(vp: *Viewport, box: Box, mouse: Vec2) ?Handle {
        _ = vp;
        const d = distance(mouse, box.centre);
        if (@abs(d - box.ring_radius) <= handle_hit_px) return .rotate;
        return null;
    }

    fn hitScaleHandle(vp: *Viewport, box: Box, mouse: Vec2) ?Handle {
        _ = vp;
        // The visible handles are adaptive (see syncGizmo), and the hit test
        // must agree with the pixels or an invisible corner eats the click
        // meant for the centre. Small boxes show the uniform handle only.
        const box_w = @abs(box.screen_half.x) * 2.0;
        const box_h = @abs(box.screen_half.y) * 2.0;
        const min_side = @min(box_w, box_h);
        if (min_side >= 32) {
            const radius = if (min_side < 56) 9.0 else handle_hit_px;
            if (near(box.corners[0], mouse, radius)) return .scale_nw;
            if (near(box.corners[1], mouse, radius)) return .scale_ne;
            if (near(box.corners[2], mouse, radius)) return .scale_se;
            if (near(box.corners[3], mouse, radius)) return .scale_sw;
        }
        if (box_w >= 96 and box_h >= 96) {
            if (near(edgeMid(box.corners[0], box.corners[1]), mouse, handle_hit_px * 0.85)) return .scale_n;
            if (near(edgeMid(box.corners[1], box.corners[2]), mouse, handle_hit_px * 0.85)) return .scale_e;
            if (near(edgeMid(box.corners[2], box.corners[3]), mouse, handle_hit_px * 0.85)) return .scale_s;
            if (near(edgeMid(box.corners[3], box.corners[0]), mouse, handle_hit_px * 0.85)) return .scale_w;
        }
        if (near(box.centre, mouse, handle_hit_px)) return .scale_center;
        return null;
    }

    // ── DOM overlay geometry ─────────────────────────────────────────────

    /// Screen-space geometry for the RML gizmo overlay. The DOM elements that
    /// draw the box, ring and handles are positioned from THIS struct, and
    /// `hitHandle` above picks against the same `Box` — no duplicated maths.
    pub const Overlay = struct {
        corners: [4]Vec2,
        centre: Vec2,
        x_base: Vec2,
        y_base: Vec2,
        x_tip: Vec2,
        y_tip: Vec2,
        ring_radius: f32,
        rotation: f32,
        gizmo: Gizmo,
        /// The ORIENTED box, in screen pixels. Drawn rotated about its own
        /// centre so a rotated sprite is wrapped by a box that follows it,
        /// not by the larger axis-aligned bounds it happens to fit.
        box_w: f32,
        box_h: f32,
        /// Handle under the pointer this frame, and the one being dragged.
        /// The overlay uses them to highlight what the gesture will do — the
        /// cursor alone is not feedback.
        hover: Handle,
        held: Handle,
        /// One-line numeric readout for the active drag, ASCII only: fonts in
        /// the chrome are not guaranteed to carry the delta/degree glyphs.
        readout: [40]u8 = std.mem.zeroes([40]u8),
        readout_len: usize = 0,
        /// The light on the selection, if any. The driver draws the matching
        /// rim/cone/arrow and fades nothing in when the light is disabled.
        light: LightShape = .none,
        light_enabled: bool = false,
        light_color: [4]f32 = .{ 1, 1, 1, 1 },
        light_radius: f32 = 0,
        light_angle: f32 = 0,
        light_cone: f32 = 0,
        /// A sun's elevation dial, carried through so the gizmo can draw its
        /// arrow at the length of the shadow it casts.
        light_height: f32 = 0,
        /// Collider outline (F9): corners in screen space, same order as
        /// `corners`; drawn only when `has_collider`.
        collider_corners: [4]Vec2 = @splat(.{}),
        has_collider: bool = false,
        /// Manual occluder vertices in screen space for the handle squares.
        occluder_screen: [8]Vec2 = @splat(.{}),
        occluder_count: u8 = 0,
    };

    pub fn overlayGeometry(vp: *Viewport, ed: *Editor) ?Overlay {
        const sel = ed.selection orelse return null;
        if (!ed.world().isAlive(sel)) return null;
        const box = vp.selectionBox(ed, sel) orelse return null;
        const hover: Handle = if (vp.grabbed != .none)
            vp.grabbed
        else if (vp.hover) |h| switch (h) {
            .handle => |handle| handle,
            else => .none,
        } else .none;
        var out: Overlay = .{
            .corners = box.corners,
            .centre = box.centre,
            .x_base = box.x_base,
            .y_base = box.y_base,
            .x_tip = box.x_tip,
            .y_tip = box.y_tip,
            .ring_radius = box.ring_radius,
            .rotation = box.rotation,
            .gizmo = vp.gizmo,
            .box_w = @max(box.screen_half.x * 2.0, 1.0),
            .box_h = @max(box.screen_half.y * 2.0, 1.0),
            .hover = hover,
            .held = vp.grabbed,
            .light = box.light,
            .light_enabled = box.light_enabled,
            .light_color = box.light_color,
            .light_radius = box.light_radius,
            .light_angle = box.light_angle,
            .light_cone = box.light_cone,
            .light_height = box.light_height,
            .has_collider = box.has_collider,
            .occluder_screen = box.occluder_screen,
            .occluder_count = box.occluder_count,
        };
        if (box.has_collider) {
            const cc = @cos(box.rotation);
            const cs = @sin(box.rotation);
            const locals = [_]Vec2{
                .{ .x = box.collider_offset.x - box.collider_half.x, .y = box.collider_offset.y + box.collider_half.y },
                .{ .x = box.collider_offset.x + box.collider_half.x, .y = box.collider_offset.y + box.collider_half.y },
                .{ .x = box.collider_offset.x + box.collider_half.x, .y = box.collider_offset.y - box.collider_half.y },
                .{ .x = box.collider_offset.x - box.collider_half.x, .y = box.collider_offset.y - box.collider_half.y },
            };
            for (locals, 0..) |l, i| {
                const world_pt = Vec2{
                    .x = box.position.x + l.x * cc - l.y * cs,
                    .y = box.position.y + l.x * cs + l.y * cc,
                };
                out.collider_corners[i] = vp.cam.worldToTarget(world_pt);
            }
        }
        vp.fillReadout(&out, box, ed);
        return out;
    }

    /// The numbers a drag is producing, formatted where the values live. The
    /// readout is what turns a gizmo from "the box moved" into "the box moved
    /// 12.5 units", which is the difference between eyeballing and editing.
    fn fillReadout(vp: *Viewport, out: *Overlay, box: Box, ed: *Editor) void {
        if (vp.grabbed == .none) return;
        if (vp.grab_entity == null or !vp.grab_entity.?.eql(box.entity)) return;
        const dx = box.position.x - vp.grabbed_pos.x;
        const dy = box.position.y - vp.grabbed_pos.y;
        const written: []const u8 = switch (vp.grabbed) {
            .body => std.fmt.bufPrint(&out.readout, "x {d:.1}  y {d:.1}", .{ dx, dy }) catch "",
            .move_x, .move_y => blk: {
                // The same axis the drag followed: world axes in Global space,
                // the object's own rotated axes in Local (the default).
                const local = ed.transform_space == .local;
                const c = @cos(vp.grabbed_rot);
                const s = @sin(vp.grabbed_rot);
                const along = if (vp.grabbed == .move_x)
                    (if (local) dx * c + dy * s else dx)
                else
                    (if (local) -dx * s + dy * c else dy);
                const name: u8 = if (vp.grabbed == .move_x) 'X' else 'Y';
                break :blk std.fmt.bufPrint(&out.readout, "{c} {d:.1}", .{ name, along }) catch "";
            },
            .rotate => std.fmt.bufPrint(&out.readout, "{d:.1} deg", .{wrapPi(box.rotation) * 180.0 / std.math.pi}) catch "",
            .light_radius => std.fmt.bufPrint(&out.readout, "r {d:.0}", .{box.light_radius / vp.cam.zoom}) catch "",
            .light_cone => std.fmt.bufPrint(&out.readout, "cone {d:.0} deg", .{box.light_cone * 180.0 / std.math.pi}) catch "",
            .light_dir => std.fmt.bufPrint(&out.readout, "dir {d:.0} deg", .{wrapPi(-box.light_angle) * 180.0 / std.math.pi}) catch "",
            .scale_nw, .scale_ne, .scale_se, .scale_sw,
            .scale_n, .scale_e, .scale_s, .scale_w, .scale_center =>
                std.fmt.bufPrint(&out.readout, "{d:.2} x {d:.2}", .{ box.scale.x, box.scale.y }) catch "",
            .collider_e, .collider_w, .collider_n, .collider_s =>
                std.fmt.bufPrint(&out.readout, "w {d:.1}  h {d:.1}", .{ box.collider_half.x * 2, box.collider_half.y * 2 }) catch "",
            .occluder_point => std.fmt.bufPrint(&out.readout, "pt {d}", .{vp.occluder_point_idx + 1}) catch "",
            .none => "",
        };
        out.readout_len = written.len;
    }

    // ── Drawing ──────────────────────────────────────────────────────────

    /// The grid: pushed BEFORE the sprites, on layer 0, and the batcher's
    /// stable counting sort keeps insertion order inside a layer — so the
    /// grid is under every entity of its layer, every time, with no second
    /// draw pass to pay for.
    pub fn pushUnderlay(vp: *Viewport, r2d: *render2d.Renderer2D) void {
        if (!vp.show_grid and !vp.snap_active) return;

        const bounds = vp.cam.worldBounds();
        const cell = vp.gridCell();
        const zoom = vp.cam.zoom;

        // The snap lattice: a dot on every second grid intersection while
        // Ctrl is held. Two cells apart keeps it from reading as a texture at
        // low zoom; the cap keeps a 4K viewport from flooding the batch.
        if (vp.snap_active) {
            const step = cell * 2.0;
            // A 1080p view at the tightest grid spacing is ~3.6k dots; the cap
            // is a backstop, not a design limit, so it must sit above that.
            const cap: usize = 4096;
            var dots: usize = 0;
            var dx = @floor(bounds.min.x / step) * step;
            while (dx <= bounds.max.x and dots < cap) : (dx += step) {
                var dy = @floor(bounds.min.y / step) * step;
                while (dy <= bounds.max.y and dots < cap) : (dy += step) {
                    _ = r2d.pushInstance(.{
                        .pos = .{ dx, dy },
                        .half = .{ 1.5 / zoom, 1.5 / zoom },
                        .uv = .{ 0, 0, std.math.maxInt(u16), std.math.maxInt(u16) },
                        .color = col_snap_dot,
                        .slot = debug_slot,
                        .shape = 0,
                        .layer = grid_layer,
                    });
                    dots += 1;
                }
            }
        }
        if (!vp.show_grid) return;

        // A one-screen-pixel-thick line, which means its world thickness must
        // follow the zoom.
        const thin = 1.0 / zoom;
        var quads: usize = 0;
        const cap: usize = 1024; // hard cap; a 4K screen at min zoom fits under it

        // A major line every 4 minors, and a stronger anchor every 8 — the
        // three-level rhythm that makes a fine grid readable at a glance.
        const major_every = 4.0 * cell;
        const emphasis_every = 8.0 * cell;

        // The world's y grows UP, so the TOP of the screen is the world's
        // LARGEST y. The grid starts there and walks down.
        var gx = @floor(bounds.min.x / cell) * cell;
        while (gx <= bounds.max.x) : (gx += cell) {
            if (quads >= cap) break;
            if (!isOriginLine(gx, thin)) {
                const color = gridColor(gx, major_every, emphasis_every, thin);
                _ = r2d.pushInstance(.{
                    .pos = .{ gx, vp.cam.cy },
                    .half = .{ thin, vp.cam.viewport_h / zoom },
                    .uv = .{ 0, 0, std.math.maxInt(u16), std.math.maxInt(u16) },
                    .color = withGridOpacity(color, vp.grid_opacity),
                    .slot = debug_slot,
                    .shape = 0,
                    .layer = grid_layer,
                });
                quads += 1;
            }
        }

        var gy = @floor(bounds.max.y / cell) * cell;
        while (gy >= bounds.min.y) : (gy -= cell) {
            if (quads >= cap) break;
            if (!isOriginLine(gy, thin)) {
                const color = gridColor(gy, major_every, emphasis_every, thin);
                _ = r2d.pushInstance(.{
                    .pos = .{ vp.cam.cx, gy },
                    .half = .{ vp.cam.viewport_w / zoom, thin },
                    .uv = .{ 0, 0, std.math.maxInt(u16), std.math.maxInt(u16) },
                    .color = withGridOpacity(color, vp.grid_opacity),
                    .slot = debug_slot,
                    .shape = 0,
                    .layer = grid_layer,
                });
                quads += 1;
            }
        }

        // World axes through the origin, in the two colors Godot taught
        // everyone to read: red across (X), green down (Y).
        //
        // One pixel wide, like every other line: an axis that is thicker
        // than the grid it belongs to reads as a bug, not as an emphasis.
        _ = r2d.pushInstance(.{
            .pos = .{ vp.cam.cx, 0 },
            .half = .{ vp.cam.viewport_w / zoom, thin },
            .uv = .{ 0, 0, std.math.maxInt(u16), std.math.maxInt(u16) },
            .color = withGridOpacity(col_axis_x, vp.grid_opacity),
            .slot = debug_slot,
            .shape = 0,
            .layer = grid_layer,
        });
        _ = r2d.pushInstance(.{
            .pos = .{ 0, vp.cam.cy },
            .half = .{ thin, vp.cam.viewport_h / zoom },
            .uv = .{ 0, 0, std.math.maxInt(u16), std.math.maxInt(u16) },
            .color = withGridOpacity(col_axis_y, vp.grid_opacity),
            .slot = debug_slot,
            .shape = 0,
            .layer = grid_layer,
        });
    }

};

/// Half the box's extent along an arbitrary screen direction: the support
/// function of an oriented box. It places an arrow's base on the box edge for
/// BOTH transform spaces, where a local arrow can use `screen_half` directly.
fn boxSupportHalf(half: Vec2, local_x: Vec2, local_y: Vec2, dir: Vec2) f32 {
    const px = dir.x * local_x.x + dir.y * local_x.y;
    const py = dir.x * local_y.x + dir.y * local_y.y;
    return @abs(half.x * px) + @abs(half.y * py);
}

fn edgeMid(a: Vec2, b: Vec2) Vec2 {
    return .{ .x = (a.x + b.x) * 0.5, .y = (a.y + b.y) * 0.5 };
}

/// Is `p` within `px` of the segment `a`-`b`?
fn segmentNear(a: Vec2, b: Vec2, p: Vec2, px: f32) bool {
    const abx = b.x - a.x;
    const aby = b.y - a.y;
    const len2 = abx * abx + aby * aby;
    if (len2 < 0.0001) return near(a, p, px);
    const t = std.math.clamp(((p.x - a.x) * abx + (p.y - a.y) * aby) / len2, 0.0, 1.0);
    const q = Vec2{ .x = a.x + abx * t, .y = a.y + aby * t };
    return near(q, p, px);
}

fn near(a: Vec2, b: Vec2, px: f32) bool {
    const dx = a.x - b.x;
    const dy = a.y - b.y;
    return dx * dx + dy * dy <= px * px;
}

fn distance(a: Vec2, b: Vec2) f32 {
    const dx = a.x - b.x;
    const dy = a.y - b.y;
    return @sqrt(dx * dx + dy * dy);
}

/// Is the point inside the selection's (possibly rotated) box?
fn pointInBox(box: Box, p: Vec2) bool {
    // The corners are in screen space and the box is a parallelogram, so the
    // test is done in the box's own frame: the vectors from the top-left
    // corner to the top-right and to the bottom-left are the box's axes.
    const ex = Vec2{ .x = box.corners[1].x - box.corners[0].x, .y = box.corners[1].y - box.corners[0].y };
    const ey = Vec2{ .x = box.corners[3].x - box.corners[0].x, .y = box.corners[3].y - box.corners[0].y };
    const rel = Vec2{ .x = p.x - box.corners[0].x, .y = p.y - box.corners[0].y };
    const det = ex.x * ey.y - ex.y * ey.x;
    if (@abs(det) < 0.0001) return false;
    const u = (rel.x * ey.y - rel.y * ey.x) / det;
    const v = (ex.x * rel.y - ex.y * rel.x) / det;
    return u >= 0 and u <= 1 and v >= 0 and v <= 1;
}

fn hoverHandle(h: ?Viewport.Hover, kind: Handle) bool {
    const u = h orelse return false;
    return switch (u) {
        .handle => |handle| handle == kind,
        else => false,
    };
}

/// A scale of zero is a rendering bug, not a feature: keep at least a sliver
/// on each axis, either sign (flipping across the center stays legal).
fn clampScale(s: f32) f32 {
    if (s > 0 and s < 0.01) return 0.01;
    if (s < 0 and s > -0.01) return -0.01;
    // Exactly zero is a hole, not a sprite.
    if (s == 0) return 0.01;
    return s;
}

fn wrapPi(a: f32) f32 {
    var r = @mod(a + std.math.pi, std.math.tau);
    if (r < 0) r += std.math.tau;
    return r - std.math.pi;
}

/// True when a grid line at coordinate `v` is the origin line (the axes draw
/// their own colored lines through 0).
fn isOriginLine(v: f32, thin: f32) bool {
    return @abs(v) < thin;
}

/// The weight of a grid line at world coordinate `v`. Three levels, so the
/// eye can count cells without counting pixels: plain, major, emphasized.
///
/// The tolerance is the line's own world thickness — a line is emphasized if
/// the anchor passes through it, even when rounding put the coordinate a
/// fraction of a pixel off.
fn gridColor(v: f32, major_every: f32, emphasis_every: f32, thin: f32) [4]u8 {
    if (@abs(@rem(v, emphasis_every)) < thin) return col_grid_emphasis;
    if (@abs(@rem(v, major_every)) < thin) return col_grid_major;
    return col_grid_minor;
}

/// Applies the user's grid-opacity to a line colour. The RGB stays put — the
/// grid is neutral grey in every theme — and only its alpha moves, so lowering
/// contrast never introduces a hue. Clamped so an out-of-range value (an old
/// layout file, a bad drag) cannot wrap the byte.
fn withGridOpacity(color: [4]u8, opacity: f32) [4]u8 {
    var out = color;
    const a = @as(f32, @floatFromInt(color[3])) * std.math.clamp(opacity, 0.0, 1.0);
    out[3] = @intFromFloat(@round(a));
    return out;
}

/// A dashed line, in screen pixels. Used for the game-resolution frame: a
/// solid box would read as another sprite, while a dash says "guide, not
fn entitiesInRect(
    world: *ecs.World,
    min_x: f32,
    max_x: f32,
    min_y: f32,
    max_y: f32,
    out: []Entity,
) usize {
    var count: usize = 0;
    var slot: usize = 0;
    while (slot < world.slotCount()) : (slot += 1) {
        const e = world.entityAtSlot(slot) orelse continue;
        const t = world.get(e, ecs.components.Transform) orelse continue;
        const sp = world.get(e, ecs.components.Sprite) orelse continue;
        if (!sp.visible) continue;
        const hx = sp.size.x * 0.5 * @abs(t.scale.x);
        const hy = sp.size.y * 0.5 * @abs(t.scale.y);
        if (t.position.x + hx < min_x) continue;
        if (t.position.x - hx > max_x) continue;
        if (t.position.y + hy < min_y) continue;
        if (t.position.y - hy > max_y) continue;
        if (count >= out.len) break;
        out[count] = e;
        count += 1;
    }
    return count;
}

/// Topmost entity under the world point. "Topmost" = the highest sprite
/// layer, then the stable order inside it, then the later slot — the exact
/// tie-breaks the renderer's painter's sort uses, so picking and drawing
/// can never disagree about what is on top.
fn pickEntity(world: *ecs.World, mouse_w: Vec2, zoom: f32) ?Entity {
    var best: ?Entity = null;
    var best_layer: u16 = 0;
    var best_order: i32 = std.math.minInt(i32);
    var best_slot: usize = 0;

    var slot: usize = 0;
    while (slot < world.slotCount()) : (slot += 1) {
        const e = world.entityAtSlot(slot) orelse continue;
        const t = world.get(e, ecs.components.Transform) orelse continue;
        const sp = world.get(e, ecs.components.Sprite) orelse continue;
        if (!sp.visible) continue;
        const hx = sp.size.x * 0.5 * @abs(t.scale.x);
        const hy = sp.size.y * 0.5 * @abs(t.scale.y);
        if (hx <= 0 or hy <= 0) continue;
        if (@abs(mouse_w.x - t.position.x) > hx) continue;
        if (@abs(mouse_w.y - t.position.y) > hy) continue;

        const better = best == null or
            sp.layer > best_layer or
            (sp.layer == best_layer and (sp.order > best_order or
                (sp.order == best_order and slot >= best_slot)));
        if (better) {
            best = e;
            best_layer = sp.layer;
            best_order = sp.order;
            best_slot = slot;
        }
    }
    if (best != null) return best;

    // A light without a sprite has no quad to click, so its pivot is the
    // target. The screen-space radius keeps it clickable at every zoom, and
    // it is deliberately small: clicking inside a 500-unit light should not
    // select it, or a lamp would swallow every click in the room.
    var pick_slot: usize = 0;
    while (pick_slot < world.slotCount()) : (pick_slot += 1) {
        const e = world.entityAtSlot(pick_slot) orelse continue;
        if (world.get(e, ecs.components.Sprite) != null) continue;
        const t = world.get(e, ecs.components.Transform) orelse continue;
        if (readLight(world, e) == null) continue;
        const dx = (mouse_w.x - t.position.x) * zoom;
        const dy = (mouse_w.y - t.position.y) * zoom;
        if (dx * dx + dy * dy <= 14.0 * 14.0) return e;
    }
    return best;
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "viewport: wrapPi unwraps a rotation so 359°→1° spins the short way" {
    // A drag that crosses the ±180° seam must not teleport the rotation:
    // a pointer sweep of −6.2 rad past the seam resolves to +0.08 forward,
    // not to a −6.2 spin the long way round.
    try testing.expectApproxEqAbs(@as(f32, -6.2 + std.math.tau), wrapPi(-6.2), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.5), wrapPi(0.5), 0.001);
}

test "viewport: grid opacity only moves alpha, never hue, and clamps" {
    const base = col_grid_major;
    const half = withGridOpacity(base, 0.5);
    try testing.expectEqual(base[0], half[0]);
    try testing.expectEqual(base[1], half[1]);
    try testing.expectEqual(base[2], half[2]);
    try testing.expect(half[3] < base[3]);
    const zero = withGridOpacity(base, -3);
    try testing.expectEqual(@as(u8, 0), zero[3]);
    const full = withGridOpacity(base, 9);
    try testing.expectEqual(base[3], full[3]);
}

test "viewport: grid cell widens as the camera zooms out" {
    // Zoomed IN, the cell HALVES once the lines would be further apart than
    // `grid_max_px` (96 px): the base 16-unit cell at zoom 8 would be 128 px
    // apart, which is not a grid but three lonely lines. It adapts both ways.
    const vp = Viewport{ .cam = .{ .zoom = 8 } };
    try testing.expectEqual(grid_base / 2, vp.gridCell());
    try testing.expect(vp.gridCell() * vp.cam.zoom <= grid_max_px);
    // At zoom 4 the cell still fits, so it stays: a grid that halves too
    // eagerly is a grid that is never still.
    const mid = Viewport{ .cam = .{ .zoom = 4 } };
    try testing.expectEqual(grid_base, mid.gridCell());
    // Zoomed far out, lines every 16 world units would be sub-pixel soup:
    // the cell must double until it clears the minimum screen spacing.
    var vp_out = Viewport{ .cam = .{ .zoom = 0.3 } };
    try testing.expect(vp_out.gridCell() > grid_base);
    try testing.expect(vp_out.gridCell() * vp_out.cam.zoom >= grid_min_px);
}

test "viewport: the finer grid stays readable at both zoom extremes" {
    // The adaptive cell must hold its screen spacing at the limits of the
    // zoom range, or the grid turns into a smear (zoomed out) or three lonely
    // lines (zoomed in) exactly when you need it most.
    const vp_near = Viewport{ .cam = .{ .zoom = max_zoom } };
    try testing.expect(vp_near.gridCell() * vp_near.cam.zoom <= grid_max_px);
    const vp_far = Viewport{ .cam = .{ .zoom = min_zoom } };
    try testing.expect(vp_far.gridCell() * vp_far.cam.zoom >= grid_min_px);
    try testing.expect(vp_far.gridCell() > grid_base);
}

test "viewport: grid lines get one of three weights" {
    const major: f32 = 4.0 * grid_base;
    const emphasis: f32 = 8.0 * grid_base;
    try testing.expectEqual(col_grid_minor, gridColor(grid_base, major, emphasis, 0.1));
    try testing.expectEqual(col_grid_major, gridColor(major, major, emphasis, 0.1));
    try testing.expectEqual(col_grid_emphasis, gridColor(emphasis, major, emphasis, 0.1));
}

test "viewport: the origin line is never drawn twice" {
    try testing.expect(isOriginLine(0, 1.0));
    try testing.expect(isOriginLine(0.5, 1.0)); // within the line's thickness
    try testing.expect(!isOriginLine(2.0, 1.0));
}

test "viewport: the region decides where the pointer is measured from" {
    // The pointer is in WINDOW pixels and the camera speaks REGION pixels, so
    // the region is subtracted. Getting this wrong is what put a click
    // half a screen away from the thing it hit.
    const vp = Viewport{ .region = .{ .x = 300, .y = 100, .w = 800, .h = 600 } };
    const local = vp.localPoint(.{ .x = 500, .y = 250 });
    try testing.expectApproxEqAbs(@as(f32, 200), local.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 150), local.y, 0.001);

    // And the region is a real hit test: a click on the inspector is not a
    // click on the scene.
    try testing.expect(vp.region.contains(.{ .x = 300, .y = 100 }));
    try testing.expect(!vp.region.contains(.{ .x = 299, .y = 100 }));
    try testing.expect(!vp.region.contains(.{ .x = 300, .y = 99 }));
}

test "viewport: a scale of zero is a sliver, not a hole" {
    try testing.expectApproxEqAbs(@as(f32, 0.01), clampScale(0.0), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.01), clampScale(-0.0), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.01), clampScale(0.001), 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 2.5), clampScale(2.5), 0.0001);
    // A flip across the centre stays legal: negative scales are legal.
    try testing.expectApproxEqAbs(@as(f32, -3.0), clampScale(-3.0), 0.0001);
}

test "viewport: an axis-constrained snap stays on its axis" {
    const vp = Viewport{};
    // Global X at base y=7: only x moves, so the object stays on its line.
    const on_x = vp.snapAlongAxis(.{ .x = 20, .y = 7 }, .{ .x = 3, .y = 7 }, .{ .x = 1, .y = 0 });
    try testing.expectApproxEqAbs(@as(f32, 16), on_x.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 7), on_x.y, 0.001);

    // Global Y: the same guarantee on the other axis.
    const on_y = vp.snapAlongAxis(.{ .x = 3, .y = 20 }, .{ .x = 3, .y = 7 }, .{ .x = 0, .y = 1 });
    try testing.expectApproxEqAbs(@as(f32, 3), on_y.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 16), on_y.y, 0.001);

    // A rotated local axis: the result is still exactly ON the axis, and its
    // projection is a grid multiple. The old both-components snap did neither.
    const a = std.math.sqrt1_2;
    const diag = Vec2{ .x = a, .y = a };
    const on_diag = vp.snapAlongAxis(.{ .x = 10, .y = 10 }, .{ .x = 0, .y = 0 }, diag);
    const projection = on_diag.x * diag.x + on_diag.y * diag.y;
    try testing.expectApproxEqAbs(@as(f32, 16), projection, 0.001);
    try testing.expectApproxEqAbs(on_diag.x, on_diag.y, 0.001);
}

test "viewport: the arrow base sits on the rotated box edge" {
    const half = Vec2{ .x = 10, .y = 20 };
    // Axis-aligned: the support half is simply the matching half extent.
    try testing.expectApproxEqAbs(@as(f32, 10), boxSupportHalf(half, .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 }, .{ .x = 1, .y = 0 }), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 20), boxSupportHalf(half, .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 }, .{ .x = 0, .y = 1 }), 0.001);
    // Diagonal: both half extents contribute through their projections.
    try testing.expectApproxEqAbs(@as(f32, 22), boxSupportHalf(half, .{ .x = 1, .y = 0 }, .{ .x = 0, .y = 1 }, .{ .x = 0.6, .y = 0.8 }), 0.001);
}

test "viewport: the marquee catches what it touches" {
    var world = ecs.World.init(testing.allocator);
    defer world.deinit();

    const a = try world.spawn(.{
        ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
        ecs.components.Sprite{ .size = .{ .x = 20, .y = 20 } },
    });
    const b = try world.spawn(.{
        ecs.components.Transform{ .position = .{ .x = 100, .y = 0 } },
        ecs.components.Sprite{ .size = .{ .x = 20, .y = 20 } },
    });
    const hidden = try world.spawn(.{
        ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
        ecs.components.Sprite{ .size = .{ .x = 20, .y = 20 }, .visible = false },
    });

    var out: [8]Entity = undefined;

    // A box around the first one catches it and NOT the one a hundred units
    // away.
    const one = entitiesInRect(&world, -15, 15, -15, 15, out[0..]);
    try testing.expectEqual(@as(usize, 1), one);
    try testing.expectEqual(a.index, out[0].index);

    // A box that reaches the second one catches both.
    const two = entitiesInRect(&world, -15, 115, -15, 15, out[0..]);
    try testing.expectEqual(@as(usize, 2), two);
    try testing.expectEqual(a.index, out[0].index);
    try testing.expectEqual(b.index, out[1].index);

    // An INVISIBLE sprite is not caught: a selection of something the user
    // cannot see is a selection they cannot make.
    _ = hidden;
    const vis = entitiesInRect(&world, -1000, 1000, -1000, 1000, out[0..]);
    try testing.expectEqual(@as(usize, 2), vis);

    // A box that touches an entity's EDGE catches it: "did the box touch it"
    // is the question, not "did the box swallow it". The first sprite spans
    // x ∈ [-10, 10], so a box from 9 catches it.
    const edge = entitiesInRect(&world, 9, 12, -2, 2, out[0..]);
    try testing.expectEqual(@as(usize, 1), edge);
    try testing.expectEqual(a.index, out[0].index);

    // And the second one, which is a hundred units away, is not caught by it.
    const far = entitiesInRect(&world, 9, 12, -2, 2, out[0..]);
    try testing.expectEqual(@as(usize, 1), far);
    try testing.expectEqual(a.index, out[0].index);
}

test "viewport: dragging a spot's radius and cone edits the component" {
    var model = try ed_mod.Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const e = try ed.world().spawn(.{
        ecs.components.Transform{ .position = .{ .x = 10, .y = 10 } },
        ecs.components.SpotLight2D{ .radius = 100, .angle = 0, .cone_angle = 0.5 },
    });
    var vp = Viewport{};

    // The radius follows the distance from the pivot, in world units.
    vp.grabbed = .light_radius;
    vp.dragLight(&ed, e, .{ .x = 190, .y = 10 }, false);
    ed.preFrame();
    const after_radius = ed.world().get(e, ecs.components.SpotLight2D) orelse
        return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 180), after_radius.radius, 0.01);

    // Dragging an edge to 0.3 rad off-axis opens the cone around the fixed
    // direction: the full opening is twice that offset.
    const mx = 10 + @cos(0.3) * 100;
    const my = 10 + @sin(0.3) * 100;
    vp.grabbed = .light_cone;
    vp.dragLight(&ed, e, .{ .x = mx, .y = my }, false);
    ed.preFrame();
    const after_cone = ed.world().get(e, ecs.components.SpotLight2D) orelse
        return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 0.6), after_cone.cone_angle, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0), after_cone.angle, 0.001);
}

test "viewport: dragging a sun's direction steers the light, not the transform" {
    var model = try ed_mod.Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const e = try ed.world().spawn(.{
        ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
        ecs.components.DirectionalLight2D{ .angle = 0 },
    });
    var vp = Viewport{};
    vp.grabbed = .light_dir;

    // World y is up, so a pointer above the pivot is +90°.
    vp.dragLight(&ed, e, .{ .x = 0, .y = 50 }, false);
    ed.preFrame();
    const light = ed.world().get(e, ecs.components.DirectionalLight2D) orelse
        return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(std.math.pi * 0.5, light.angle, 0.001);

    const t = ed.world().get(e, ecs.components.Transform) orelse
        return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 0), t.rotation, 0.001);
}

test "viewport: a move drag carries the whole selection (group transform)" {
    var model = try ed_mod.Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const a = try ed.world().spawn(.{
        ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
        ecs.components.Sprite{},
    });
    const b = try ed.world().spawn(.{
        ecs.components.Transform{ .position = .{ .x = 100, .y = 0 } },
        ecs.components.Sprite{},
    });
    ed.select(a);
    ed.selectAdd(b);
    ed.preFrame();

    var vp = Viewport{};
    const ta = ed.world().get(a, ecs.components.Transform).?;
    vp.snapshot(&ed, a, ta, .{ .x = 0, .y = 0 });
    try testing.expectEqual(@as(usize, 2), vp.group_count);

    vp.grabbed = .body;
    vp.dragTo(&ed, .{ .x = 30, .y = 40 }, false, false);
    ed.preFrame();

    const ta2 = ed.world().get(a, ecs.components.Transform).?;
    const tb2 = ed.world().get(b, ecs.components.Transform).?;
    try testing.expectApproxEqAbs(@as(f32, 30), ta2.position.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 130), tb2.position.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 40), tb2.position.y, 0.001);
}

test "viewport: a rotate drag turns the selection around its pivot" {
    var model = try ed_mod.Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const a = try ed.world().spawn(.{
        ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
        ecs.components.Sprite{},
    });
    const b = try ed.world().spawn(.{
        ecs.components.Transform{ .position = .{ .x = 100, .y = 0 } },
        ecs.components.Sprite{},
    });
    ed.select(a);
    ed.selectAdd(b);
    ed.preFrame();

    var vp = Viewport{};
    const ta = ed.world().get(a, ecs.components.Transform).?;
    vp.snapshot(&ed, a, ta, .{ .x = 100, .y = 0 });
    vp.grabbed = .rotate;
    // Pointer to +90° around A: B swings from (100,0) to (50,50) around the
    // pivot (50,0), and both rotations gain +90°.
    vp.dragTo(&ed, .{ .x = 0, .y = 100 }, false, false);
    ed.preFrame();

    const tb = ed.world().get(b, ecs.components.Transform).?;
    try testing.expectApproxEqAbs(@as(f32, 50), tb.position.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 50), tb.position.y, 0.01);
    try testing.expectApproxEqAbs(std.math.pi * 0.5, tb.rotation, 0.001);

    // Escape restores the whole group to the grab snapshot.
    try testing.expect(vp.cancelGesture(&ed));
    ed.preFrame();
    const tb3 = ed.world().get(b, ecs.components.Transform).?;
    try testing.expectApproxEqAbs(@as(f32, 100), tb3.position.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0), tb3.rotation, 0.001);
}

test "viewport: collider east drag resizes anchored at the west edge (F9)" {
    var model = try ed_mod.Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const a = try ed.world().spawn(.{
        ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
        ecs.components.Sprite{},
        ecs.components.Collider2D{ .size = .{ .x = 20, .y = 10 } },
    });
    ed.select(a);
    ed.preFrame();

    var vp = Viewport{};
    const ta = ed.world().get(a, ecs.components.Transform).?;
    vp.snapshot(&ed, a, ta, .{ .x = 20, .y = 0 });
    vp.grabbed = .collider_e;
    vp.dragTo(&ed, .{ .x = 35, .y = 0 }, false, false);
    ed.preFrame();

    const col = ed.world().get(a, ecs.components.Collider2D).?;
    const t2 = ed.world().get(a, ecs.components.Transform).?;
    // West edge anchored at world -20: half grows 20 -> 27.5, centre shifts +7.5.
    try testing.expectApproxEqAbs(@as(f32, 27.5), col.size.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 10), col.size.y, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 7.5), t2.position.x, 0.001);

    try testing.expect(vp.cancelGesture(&ed));
    ed.preFrame();
    const col3 = ed.world().get(a, ecs.components.Collider2D).?;
    const t3 = ed.world().get(a, ecs.components.Transform).?;
    try testing.expectApproxEqAbs(@as(f32, 20), col3.size.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0), t3.position.x, 0.001);
}

test "viewport: occluder vertex drag moves the local point, Escape restores (F9)" {
    var model = try ed_mod.Model.init(testing.allocator, ecs.World.init(testing.allocator));
    defer model.deinit();
    var ed = Editor.init(testing.allocator, &model);
    defer ed.deinit();

    const a = try ed.world().spawn(.{
        ecs.components.Transform{ .position = .{ .x = 100, .y = 100 } },
        ecs.components.Sprite{},
        ecs.components.LightOccluder2D{
            .mode = .manual,
            .polygon = .{
                .points = .{ -10, -10, 10, -10, 10, 10, -10, 10, 0, 0, 0, 0, 0, 0, 0, 0 },
                .count = 4,
            },
        },
    });
    ed.select(a);
    ed.preFrame();

    var vp = Viewport{};
    const ta = ed.world().get(a, ecs.components.Transform).?;
    vp.snapshot(&ed, a, ta, .{ .x = 110, .y = 90 });
    vp.grabbed = .occluder_point;
    vp.occluder_point_idx = 1;
    vp.dragTo(&ed, .{ .x = 130, .y = 90 }, false, false);
    ed.preFrame();

    const occ = ed.world().get(a, ecs.components.LightOccluder2D).?;
    try testing.expectApproxEqAbs(@as(f32, 30), occ.polygon.points[2], 0.001);
    try testing.expectApproxEqAbs(@as(f32, -10), occ.polygon.points[3], 0.001);

    try testing.expect(vp.cancelGesture(&ed));
    ed.preFrame();
    const occ2 = ed.world().get(a, ecs.components.LightOccluder2D).?;
    try testing.expectApproxEqAbs(@as(f32, 10), occ2.polygon.points[2], 0.001);
}
