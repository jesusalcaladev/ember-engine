//! Binding metadata registry — the single source of truth for everything the
//! Lua surface exposes (ROADMAP M3, M5.5).
//!
//! Every function handed to Lua is described here ONCE, in comptime data:
//! signature, parameters (type + default), return value, a one-line summary and
//! a runnable example. From this one table we derive, with no hand-written
//! duplication:
//! - the in-engine autocomplete + tooltips (M5.5),
//! - the Ctrl+Click help panel (M5.5),
//! - the static docs site (M12),
//! - the **EmmyLua/LuaLS stubs** so VS Code/Neovim/Zed autocomplete the same
//!   API the engine actually ships (`stubs.zig`).
//!
//! It is also the gate for the gameplay toolkit (ROADMAP M4.5): `rand`, `noise`,
//! the state-machine component and the steering helpers land through this same
//! registry, so none of them can ship without a summary, typed params, typed
//! returns and a runnable example.
//!
//! The rule the roadmap states — "no metadata → the binding does not merge" —
//! is enforced mechanically: `bindings.zig` registers its C functions through
//! `assertAllDocumented`, a comptime check that every registered name has an
//! entry here with a non-empty summary and example, AND that every entry here
//! names a real registered binding. A new binding without metadata — or a
//! stale entry for a deleted one — is a compile error, not a review comment.
//!
//! Why comptime structs and not Zig doc-comments: Zig does not expose
//! `///`-comments through `@typeInfo`, so "doc-comments" as a *reflection*
//! source is not available. Declaring the metadata as explicit comptime data
//! next to the registry is the equivalent that actually compiles, and it keeps
//! the example (which must be real Lua, not prose) in a first-class field.

const std = @import("std");

/// The Lua-visible type of a parameter or return. Drives both the help panel
/// and the stub annotations (`---@param`), so the two can never disagree.
pub const Kind = enum {
    number,
    integer,
    string,
    boolean,
    vec2,
    /// A three-component vector table (`x`, `y`, `z`) from the parked 3D math layer.
    vec3,
    rect2,
    /// A Lua table. Present because `physics.stats()` returns one, and a stub
    /// that said `any` for it would tell an editor nothing about the shape it
    /// is about to autocomplete.
    table,
    actor,
    any,

    pub fn luaName(self: Kind) []const u8 {
        return switch (self) {
            .number => "number",
            .integer => "integer",
            .string => "string",
            .boolean => "boolean",
            .vec2 => "Vec2",
            .vec3 => "Vec3",
            .rect2 => "Rect2",
            .table => "table",
            .actor => "Actor",
            .any => "any",
        };
    }
};

/// One parameter: its Lua name, its type, an optional default (rendered in the
/// signature and the stub) and an optional per-parameter note.
pub const Param = struct {
    name: []const u8,
    kind: Kind,
    default: ?[]const u8 = null,
    doc: []const u8 = "",
};

/// One return value: its type and an optional description.
pub const Return = struct {
    kind: Kind,
    doc: []const u8 = "",
};

/// A documented numeric constant exposed as a field of a module table.
///
/// Constants are NOT bindings: they have no C function, no context upvalue and
/// no arguments. They need their own registry so the same mechanical gate that
/// forbids an undocumented function also forbids a `math.pi` that exists in
/// the stubs but not in the VM (or the other way round).
pub const Constant = struct {
    name: []const u8,
    module: []const u8,
    /// The exact Lua literal, written verbatim into the generated stubs.
    literal: []const u8,
    /// The value pushed into the module table at registration time.
    value: f64,
    summary: []const u8,
    example: []const u8,
};

/// One documented binding. `name` is the fully-qualified Lua name
/// (`"actor.get_position"`, `"math.clamp"`); `module` groups it for the stubs
/// and the docs index.
pub const Binding = struct {
    name: []const u8,
    module: []const u8,
    /// Human-readable signature, e.g. `"get_position(self) -> number, number"`.
    signature: []const u8,
    /// One-line description shown in the tooltip and the docs index.
    summary: []const u8,
    params: []const Param = &.{},
    /// Typed return values; empty slice when the function returns nothing.
    returns: []const Return = &.{},
    /// A complete, runnable Lua snippet. Must be real Lua: the M3 criterion is
    /// "every API exposed to Lua has metadata + example".
    example: []const u8,
};

// ── The registry ─────────────────────────────────────────────────────────────

/// Every binding the engine hands to Lua, documented. Append-only: order is the
/// order the docs index and the stubs list them in, and `bindings.zig` asserts
/// this set and its own registration are identical (no drift, no undocumented
/// binding).
///
/// The examples are real Lua and are the M3 acceptance criterion: "every API
/// exposed to Lua has metadata + example". They are also the only place the
/// argument shapes are pinned down (e.g. `vec2.dist` accepting either two vec2
/// tables or four numbers), so keep them honest when a signature changes.
pub const bindings = [_]Binding{
    // ── actor: the per-behavior `self` surface ──────────────────────────────
    .{
        .name = "actor.get_position",
        .module = "actor",
        .signature = "actor.get_position(self) -> number, number",
        .summary = "World-space position of this actor as x, y.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "x in world units (pixels unless the game scales them)" },
            .{ .kind = .number, .doc = "y in world units" },
        },
        .example =
        \\local x, y = actor.get_position(self)
        \\log.info("player at " .. x .. ", " .. y)
        ,
    },
    .{
        .name = "actor.set_position",
        .module = "actor",
        .signature = "actor.set_position(self, x, y)",
        .summary = "Sets the world-space position of this actor.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number },
            .{ .name = "y", .kind = .number },
        },
        .returns = &.{},
        .example =
        \\actor.set_position(self, 100, 200)
        ,
    },
    .{
        .name = "actor.translate",
        .module = "actor",
        .signature = "actor.translate(self, dx, dy)",
        .summary = "Moves the actor by a delta, relative to its current position.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "dx", .kind = .number },
            .{ .name = "dy", .kind = .number },
        },
        .returns = &.{},
        .example =
        \\-- move right by 5 units this frame
        \\actor.translate(self, 5, 0)
        ,
    },
    .{
        .name = "actor.move_by",
        .module = "actor",
        .signature = "actor.move_by(self, dx, dy)",
        .summary = "Read-modify-write move: adds a delta to the actor's position in ONE call.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "dx", .kind = .number },
            .{ .name = "dy", .kind = .number },
        },
        .returns = &.{},
        .example =
        \\-- the fast way to move: one Lua->C call instead of two
        \\actor.move_by(self, math.cos(self.heading) * 120 * dt, math.sin(self.heading) * 120 * dt)
        ,
    },
    .{
        .name = "actor.get_rotation",
        .module = "actor",
        .signature = "actor.get_rotation(self) -> number",
        .summary = "Rotation of this actor in radians (clockwise on screen).",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "angle in radians" },
        },
        .example =
        \\local angle = actor.get_rotation(self)
        \\log.info("heading: " .. math.round(math.rad_to_deg(angle)) .. "°")
        ,
    },
    .{
        .name = "actor.set_rotation",
        .module = "actor",
        .signature = "actor.set_rotation(self, radians)",
        .summary = "Sets the rotation of this actor, in radians.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "radians", .kind = .number, .doc = "angle in radians (positive = clockwise on screen)" },
        },
        .returns = &.{},
        .example =
        \\actor.set_rotation(self, math.rad_to_deg(90))
        ,
    },
    .{
        .name = "actor.get_name",
        .module = "actor",
        .signature = "actor.get_name(self) -> string",
        .summary = "The Name component of this actor, or an empty string when it has none.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .string, .doc = "the actor's name, or empty string" },
        },
        .example =
        \\log.info("hello from " .. actor.get_name(self))
        ,
    },
    .{
        .name = "actor.emit",
        .module = "actor",
        .signature = "actor.emit(self, event)",
        .summary = "Queues a signal on this actor; listeners run on the next drain, in stable spawn order.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "event", .kind = .string, .doc = "signal name, matched by listeners on the same name" },
        },
        .returns = &.{},
        .example =
        \\actor.emit(self, "hit")   -- a listener's on_signal("hit") fires next drain
        ,
    },
    .{
        .name = "actor.get_half_size",
        .module = "actor",
        .signature = "actor.get_half_size(self) -> number, number",
        .summary = "Half the sprite's extent: the half-width and half-height of what is drawn.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "half width (0 if no Sprite component)" },
            .{ .kind = .number, .doc = "half height (0 if no Sprite component)" },
        },
        .example =
        \\local hw, hh = actor.get_half_size(self)
        \\-- a point test with no rect needed:
        \\local inside = math.abs(click_x - self.px) <= hw
        ,
    },
    // ── actor: spatial queries between actors ──────────────────────────────
    .{
        .name = "actor.distance_to",
        .module = "actor",
        .signature = "actor.distance_to(self, other) -> number",
        .summary = "Distance between this actor and another, in world units (pixels by default).",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "other", .kind = .actor, .doc = "any other behavior's self table" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "distance in world units" },
        },
        .example =
        \\local d = actor.distance_to(self, other)
        \\if d < 50 then log.info("too close!") end
        ,
    },
    .{
        .name = "actor.distance_to_point",
        .module = "actor",
        .signature = "actor.distance_to_point(self, x, y) -> number",
        .summary = "Distance from this actor to a bare point (a click, a marker, a waypoint).",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number },
            .{ .name = "y", .kind = .number },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "distance in world units" },
        },
        .example =
        \\local d = actor.distance_to_point(self, 640, 360)
        \\log.info("dist to center: " .. math.round(d))
        ,
    },
    .{
        .name = "actor.distance_squared_to",
        .module = "actor",
        .signature = "actor.distance_squared_to(self, other) -> number",
        .summary = "Squared distance: the comparison form, with no square root.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "other", .kind = .actor },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "distance squared; compare against radius*radius" },
        },
        .example =
        \\-- "is it within 100 units?" without a sqrt
        \\if actor.distance_squared_to(self, other) <= 100 * 100 then end
        ,
    },
    .{
        .name = "actor.is_within_radius",
        .module = "actor",
        .signature = "actor.is_within_radius(self, other, radius) -> boolean",
        .summary = "True when the other actor is within `radius` world units of this one.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "other", .kind = .actor },
            .{ .name = "radius", .kind = .number },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true if within radius, false otherwise" },
        },
        .example =
        \\if actor.is_within_radius(self, other, 200) then
        \\  log.info("close!")
        \\end
        ,
    },
    .{
        .name = "actor.is_within_radius_of_point",
        .module = "actor",
        .signature = "actor.is_within_radius_of_point(self, x, y, radius) -> boolean",
        .summary = "True when a bare point is within `radius` of this actor.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number },
            .{ .name = "y", .kind = .number },
            .{ .name = "radius", .kind = .number },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true if point is within radius" },
        },
        .example =
        \\-- was this actor clicked?
        \\if actor.is_within_radius_of_point(self, mouse_x, mouse_y, 64) then
        \\  actor.emit(self, "clicked")
        \\end
        ,
    },
    .{
        .name = "actor.set_transform",
        .module = "actor",
        .signature = "actor.set_transform(self, x, y, rot?, scale?)",
        .summary = "Batch set: position, rotation and scale in one call.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number },
            .{ .name = "y", .kind = .number },
            .{ .name = "rot", .kind = .number },
            .{ .name = "scale", .kind = .number },
        },
        .returns = &.{},
        .example =
        \\actor.set_transform(self, 100, 200, 1.57, 1.0)
        ,
    },
    .{
        .name = "actor.get_all",
        .module = "actor",
        .signature = "actor.get_all(self) -> table",
        .summary = "Batch get: all actor components as one table (replaces N bindings).",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .table, .doc = "table of component values" }},
        .example =
        \\local data = actor.get_all(self)
        \\local pos = data.transform.position
        ,
    },
    .{
        .name = "actor.direction_to",
        .module = "actor",
        .signature = "actor.direction_to(self, other) -> number, number",
        .summary = "Unit vector pointing from this actor to the other.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "other", .kind = .actor },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "dx in [-1, 1]; 0 when actors coincide" },
            .{ .kind = .number, .doc = "dy in [-1, 1]; 0 when actors coincide" },
        },
        .example =
        \\local dx, dy = actor.direction_to(self, other)
        \\actor.move_by(self, dx * 60 * dt, dy * 60 * dt)
        ,
    },
    .{
        .name = "actor.angle_to",
        .module = "actor",
        .signature = "actor.angle_to(self, other) -> number",
        .summary = "Angle from this actor to the other, relative to +X; positive is clockwise.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "other", .kind = .actor },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "angle in radians" },
        },
        .example =
        \\actor.set_rotation(self, actor.angle_to(self, other))  -- face the player
        ,
    },

    // ── actor: physics (M4) ──────────────────────────────────────────────
    .{
        .name = "physics.stats",
        .module = "physics",
        .signature = "physics.stats() -> table",
        .summary = "Engine counters: broadphase health, what the solver is thinking about, what the activity system decided.",
        .params = &.{},
        .returns = &.{.{ .kind = .table, .doc = "with pairs, pairs_per_body, tree_height, static_tree_height, solver_bytes, bodies, shapes, contacts, islands, sleeping, simulated, active_fraction, transitions" }},
        .example =
        \\- "why is this scene slow? start here."
        \\local s = physics.stats()
        \\if s.pairs_per_body > 8 then
        \\  -- the broadphase is no longer rejecting pairs: something is awake
        \\  -- that should not be. Look at sleeping and simulated.
        \\end
        ,
    },
    .{
        .name = "physics.set_view",
        .module = "physics",
        .signature = "physics.set_view(cx, cy, half_w, half_h, enabled)",
        .summary = "Tells the engine what the camera can see. Enabling this turns on physics view culling.",
        .params = &.{
            .{ .name = "cx", .kind = .number, .doc = "view centre x in world units" },
            .{ .name = "cy", .kind = .number, .doc = "view centre y in world units" },
            .{ .name = "half_w", .kind = .number, .doc = "half the view width, plus a margin" },
            .{ .name = "half_h", .kind = .number, .doc = "half the view height, plus a margin" },
            .{ .name = "enabled", .kind = .boolean, .doc = "false to fall back to distance tiers alone" },
        },
        .returns = &.{},
        .example =
        \\-- once a frame, from the camera
        \\physics.set_view(camera.cx, camera.cy, camera.half_w, camera.half_h, true)
        ,
    },
    .{
        .name = "physics.set_focus",
        .module = "physics",
        .signature = "physics.set_focus(x, y)",
        .summary = "Where the player is. Bodies are tiered by their distance to this point.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "player x in world units" },
            .{ .name = "y", .kind = .number, .doc = "player y in world units" },
        },
        .returns = &.{},
        .example =
        \\physics.set_focus(player.px, player.py)
        ,
    },
    .{
        .name = "physics.create_shape",
        .module = "physics",
        .signature = "physics.create_shape(self, kind, half_w, half_h)",
        .summary = "Gives an actor a solid shape, creating the solver body if it has none.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "kind", .kind = .integer, .doc = "0 box, 1 circle, 2 capsule, 3 cylinder, 4 polygon" },
            .{ .name = "half_w", .kind = .number, .doc = "half width in world units" },
            .{ .name = "half_h", .kind = .number, .doc = "half height in world units" },
        },
        .returns = &.{
        },
        .example =
        \\physics.create_shape(self, 0, 16, 16)
        ,
    },
    .{
        .name = "physics.reshape",
        .module = "physics",
        .signature = "physics.reshape(self, kind, half_w, half_h)",
        .summary = "Replaces an actor's shape in place. Safe to call every frame while dragging a handle.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "kind", .kind = .integer, .doc = "0 box, 1 circle, 2 capsule, 3 cylinder, 4 polygon" },
            .{ .name = "half_w", .kind = .number, .doc = "half width in world units" },
            .{ .name = "half_h", .kind = .number, .doc = "half height in world units" },
        },
        .returns = &.{
        },
        .example =
        \\-- called every frame while the gizmo is dragged
        \\physics.reshape(self, 0, drag.w, drag.h)
        ,
    },
    .{
        .name = "physics.set_material",
        .module = "physics",
        .signature = "physics.set_material(self, friction, restitution, density)",
        .summary = "Sets an actor's surface material.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "friction", .kind = .number, .doc = "0 slippery to 1 grippy" },
            .{ .name = "restitution", .kind = .number, .doc = "0 no bounce to 1 full bounce" },
            .{ .name = "density", .kind = .number, .doc = "mass per area" },
        },
        .returns = &.{
        },
        .example =
        \\physics.set_material(self, 0.9, 0.0, 1.0)
        ,
    },
    .{
        .name = "physics.set_sensor",
        .module = "physics",
        .signature = "physics.set_sensor(self, is_sensor)",
        .summary = "Turns a shape into a trigger volume: reports overlaps, generates no contact response.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "is_sensor", .kind = .boolean, .doc = "true for a trigger" },
        },
        .returns = &.{
        },
        .example =
        \\physics.set_sensor(self, true)  -- a coin pickup        ,
    },
    .{
        .name = "physics.set_layers",
        .module = "physics",
        .signature = "physics.set_layers(self, layer_mask, collide_mask)",
        .summary = "Assigns collision layers as bitmasks. Two shapes interact only if each is on a layer the other's mask has.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "layer_mask", .kind = .integer, .doc = "which layers this actor is on" },
            .{ .name = "collide_mask", .kind = .integer, .doc = "which layers it is willing to interact with" },
        },
        .returns = &.{
        },
        .example =
        \\physics.set_layers(self, 1, 2)  -- on layer 1, hits layer 2        ,
    },
    .{
        .name = "physics.set_body_type",
        .module = "physics",
        .signature = "physics.set_body_type(self, kind)",
        .summary = "Changes how an actor is simulated: 0 fixed, 1 kinematic, 2 dynamic.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "kind", .kind = .integer, .doc = "0 fixed, 1 kinematic, 2 dynamic" },
        },
        .returns = &.{
        },
        .example =
        \\physics.set_body_type(self, 0)  -- a static platform        ,
    },
    .{
        .name = "physics.set_body_enabled",
        .module = "physics",
        .signature = "physics.set_body_enabled(self, enabled)",
        .summary = "Turns collision on or off without destroying the shape. The editor's eye toggle.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "enabled", .kind = .boolean, .doc = "false to make it intangible" },
        },
        .returns = &.{
        },
        .example =
        \\physics.set_body_enabled(self, not editor.hidden)
        ,
    },
    .{
        .name = "physics.overlap_rect",
        .module = "physics",
        .signature = "physics.overlap_rect(cx, cy, half_w, half_h, mask?) -> integer, actor...",
        .summary = "Every actor overlapping a box. The selection query, and the AREA query: \"what is in this box\". Approximate: a shape is found when a ray crosses it. The optional fifth argument is a LAYER mask — only the actors whose `CollisionLayers.layer` is in the mask are returned, which is how a trigger asks about the one kind of actor it cares about.",
        .params = &.{
            .{ .name = "cx", .kind = .number, .doc = "box centre x" },
            .{ .name = "cy", .kind = .number, .doc = "box centre y" },
            .{ .name = "half_w", .kind = .number, .doc = "half the box width" },
            .{ .name = "half_h", .kind = .number, .doc = "half the box height" },
            .{ .name = "mask", .kind = .number, .doc = "optional: a layer mask" },
        },
        .returns = &.{
            .{ .kind = .integer, .doc = "how many actors were found" },
            .{ .kind = .actor, .doc = "each one, as varargs" },
        },
        .example =
        \\local n, a, b = physics.overlap_rect(mx, my, 80, 80)
        ,
    },
    .{
        .name = "physics.overlap_circle",
        .module = "physics",
        .signature = "physics.overlap_circle(cx, cy, radius, mask?) -> integer, actor...",
        .summary = "Every actor overlapping a circle. Exact (unlike the ray-grid `overlap_rect`): the right query for an explosion radius, a pickup area or a small click target. The optional fourth argument is a LAYER mask.",
        .params = &.{
            .{ .name = "cx", .kind = .number, .doc = "circle centre x" },
            .{ .name = "cy", .kind = .number, .doc = "circle centre y" },
            .{ .name = "radius", .kind = .number, .doc = "circle radius" },
            .{ .name = "mask", .kind = .number, .doc = "optional: a layer mask" },
        },
        .returns = &.{
            .{ .kind = .integer, .doc = "how many actors were found" },
            .{ .kind = .actor, .doc = "each one, as varargs" },
        },
        .example =
        \\local n, a, b = physics.overlap_circle(px, py, 48)
        ,
    },
    .{
        .name = "physics.contains_point",
        .module = "physics",
        .signature = "physics.contains_point(x, y) -> actor|nil",
        .summary = "The actor under a point, for click-to-select.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "point x in world units" },
            .{ .name = "y", .kind = .number, .doc = "point y in world units" },
        },
        .returns = &.{
            .{ .kind = .actor, .doc = "the actor found, or nil" },
        },
        .example =
        \\local hit = physics.contains_point(mx, my)
        ,
    },
    // ── audio (M8) ──────────────────────────────────────────────────────────
    .{
        .name = "audio.play_file",
        .module = "audio",
        .signature = "audio.play_file(path, opts?) -> voice",
        .summary = "Plays a sound file and returns a handle. Load-time/preview: it may decode, so keep gameplay on a resident slot.",
        .params = &.{
            .{ .name = "path", .kind = .string, .doc = "path to the sound file, relative to the project root" },
            .{ .name = "opts", .kind = .table, .doc = "{ bus, bus_name, volume, pitch, max_distance, spread, loop, priority }" },
        },
        .returns = &.{
            .{ .kind = .any, .doc = "a voice handle, or nil when it could not load" },
        },
        .example =
        \\local boom = audio.play_file("sfx/boom.wav", { bus_name = "sfx", volume = 0.8 })
        \\if boom then log.info("boom is playing") end
        ,
    },
    .{
        .name = "audio.play_stream",
        .module = "audio",
        .signature = "audio.play_stream(path, opts?) -> voice",
        .summary = "Plays a sound STREAMED from disk: only a small window is resident and the frame loop keeps it fed. Use it for long music.",
        .params = &.{
            .{ .name = "path", .kind = .string, .doc = "path to the sound file, relative to the project root" },
            .{ .name = "opts", .kind = .table, .doc = "{ bus, bus_name, volume, pitch, max_distance, spread, loop, priority }" },
        },
        .returns = &.{
            .{ .kind = .any, .doc = "a voice handle, or nil when it could not open" },
        },
        .example =
        \\local music = audio.play_stream("music/theme.ogg", { loop = true, bus_name = "music" })
        ,
    },
    .{
        .name = "audio.stop",
        .module = "audio",
        .signature = "audio.stop(voice)",
        .summary = "Stops one playing sound. A stale handle is a no-op.",
        .params = &.{.{ .name = "voice", .kind = .any }},
        .returns = &.{},
        .example =
        \\audio.stop(boom)
        ,
    },
    .{
        .name = "audio.stop_all",
        .module = "audio",
        .signature = "audio.stop_all()",
        .summary = "Stops every playing sound. The Play/Stop hook: leaves the mixer silent and exact.",
        .params = &.{},
        .returns = &.{},
        .example =
        \\audio.stop_all()
        ,
    },
    .{
        .name = "audio.set_volume",
        .module = "audio",
        .signature = "audio.set_volume(voice, volume)",
        .summary = "Changes a playing sound's own volume (before bus gain).",
        .params = &.{
            .{ .name = "voice", .kind = .any },
            .{ .name = "volume", .kind = .number, .doc = "1 is full; >1 is allowed and soft-clipped" },
        },
        .returns = &.{},
        .example =
        \\audio.set_volume(boom, 0.5)
        ,
    },
    .{
        .name = "audio.set_pitch",
        .module = "audio",
        .signature = "audio.set_pitch(voice, pitch)",
        .summary = "Changes a playing sound's pitch (the resample ratio): 2 is an octave up.",
        .params = &.{
            .{ .name = "voice", .kind = .any },
            .{ .name = "pitch", .kind = .number, .doc = "1 is original" },
        },
        .returns = &.{},
        .example =
        \\audio.set_pitch(boom, 0.8)  -- lower and slower
        ,
    },
    .{
        .name = "audio.is_playing",
        .module = "audio",
        .signature = "audio.is_playing(voice) -> boolean",
        .summary = "Whether a voice is still playing. False for a stale handle.",
        .params = &.{.{ .name = "voice", .kind = .any }},
        .returns = &.{.{ .kind = .boolean, .doc = "true while the sound is audible" }},
        .example =
        \\if not audio.is_playing(boom) then log.info("done") end
        ,
    },
    .{
        .name = "audio.set_master_volume",
        .module = "audio",
        .signature = "audio.set_master_volume(gain)",
        .summary = "Sets the master volume (bus 0). Applies to everything.",
        .params = &.{.{ .name = "gain", .kind = .number, .doc = "1 is full" }},
        .returns = &.{},
        .example =
        \\audio.set_master_volume(0.6)
        ,
    },
    .{
        .name = "audio.set_listener",
        .module = "audio",
        .signature = "audio.set_listener(x, y, rotation?)",
        .summary = "Where the ears are and which way they face. The rotation turns the stereo field: a sound to the world-east pans right when the ears face +x.",
        .params = &.{
            .{ .name = "x", .kind = .number },
            .{ .name = "y", .kind = .number },
            .{ .name = "rotation", .kind = .number, .doc = "radians; 0 (default) faces +x" },
        },
        .returns = &.{},
        .example =
        \\local px, py = actor.get_position(self)
        \\audio.set_listener(px, py, 0)  -- ears face +x
        ,
    },
    .{
        .name = "audio.solo_bus",
        .module = "audio",
        .signature = "audio.solo_bus(bus, solo)",
        .summary = "Solos or unsolos a bus. While any bus is soloed, every other bus except master is silent.",
        .params = &.{
            .{ .name = "bus", .kind = .any, .doc = "bus name or id" },
            .{ .name = "solo", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\audio.solo_bus("music", true)
        ,
    },
    .{
        .name = "audio.set_bus_send",
        .module = "audio",
        .signature = "audio.set_bus_send(bus, target, amount)",
        .summary = "Routes part of a bus into another bus's gain path (an aux/reverb send). A nil target clears it.",
        .params = &.{
            .{ .name = "bus", .kind = .any, .doc = "source bus name or id" },
            .{ .name = "target", .kind = .any, .doc = "destination bus name or id, or nil to clear" },
            .{ .name = "amount", .kind = .number, .doc = "fraction of the source signal, 0..4" },
        },
        .returns = &.{},
        .example =
        \\audio.set_bus_send("sfx", "reverb", 0.25)
        ,
    },
    .{
        .name = "audio.set_bus_eq",
        .module = "audio",
        .signature = "audio.set_bus_eq(bus, band, enabled, freq, q, gain_db)",
        .summary = "Sets one EQ band on a bus. Band 1 is a low shelf, 2 a peaking mid, 3 a high shelf.",
        .params = &.{
            .{ .name = "bus", .kind = .any, .doc = "bus name or id" },
            .{ .name = "band", .kind = .number, .doc = "1 low shelf, 2 mid peak, 3 high shelf" },
            .{ .name = "enabled", .kind = .boolean, .doc = "false designs a flat band" },
            .{ .name = "freq", .kind = .number, .doc = "corner/centre frequency in Hz, 20..20000" },
            .{ .name = "q", .kind = .number, .doc = "resonance, 0.5..4 (used by the mid band)" },
            .{ .name = "gain_db", .kind = .number, .doc = "cut/boost in dB, -18..18" },
        },
        .returns = &.{},
        .example =
        \\audio.set_bus_eq("music", 2, true, 1200, 1.0, -4.5)
        ,
    },
    .{
        .name = "audio.bus_eq",
        .module = "audio",
        .signature = "audio.bus_eq(bus, band) -> enabled, freq, q, gain_db",
        .summary = "Reads a bus EQ band as stored, before the coefficient design. Matches the mixer panel.",
        .params = &.{
            .{ .name = "bus", .kind = .any, .doc = "bus name or id" },
            .{ .name = "band", .kind = .number, .doc = "1 low shelf, 2 mid peak, 3 high shelf" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "whether the band is enabled" },
            .{ .kind = .number, .doc = "frequency in Hz" },
            .{ .kind = .number, .doc = "Q" },
            .{ .kind = .number, .doc = "gain in dB" },
        },
        .example =
        \\local on, hz, q, db = audio.bus_eq("music", 2)
        ,
    },
    .{
        .name = "audio.bus_gain",
        .module = "audio",
        .signature = "audio.bus_gain(bus) -> number",
        .summary = "A bus's current gain, by name or id. A missing name reads as 1.",
        .params = &.{.{ .name = "bus", .kind = .any, .doc = "bus name ('music') or id (number)" }},
        .returns = &.{.{ .kind = .number, .doc = "0 when muted, otherwise the gain" }},
        .example =
        \\log.info("music is at " .. audio.bus_gain("music"))
        ,
    },
    .{
        .name = "audio.set_bus_volume",
        .module = "audio",
        .signature = "audio.set_bus_volume(bus, gain)",
        .summary = "Sets a bus gain by name or id. What a mixer slider writes.",
        .params = &.{
            .{ .name = "bus", .kind = .any, .doc = "bus name or id" },
            .{ .name = "gain", .kind = .number, .doc = "1 is full" },
        },
        .returns = &.{},
        .example =
        \\audio.set_bus_volume("music", 0.4)
        ,
    },
    .{
        .name = "audio.mute_bus",
        .module = "audio",
        .signature = "audio.mute_bus(bus, muted)",
        .summary = "Mutes or unmutes a bus. Muted voices keep playing but are silent.",
        .params = &.{
            .{ .name = "bus", .kind = .any, .doc = "bus name or id" },
            .{ .name = "muted", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\audio.mute_bus("sfx", true)
        ,
    },
    .{
        .name = "audio.buses",
        .module = "audio",
        .signature = "audio.buses() -> table",
        .summary = "Every named bus as { name, id, gain, muted, solo, send_to, send_amount }, in bus order. What the mixer panel iterates.",
        .params = &.{},
        .returns = &.{.{ .kind = .table, .doc = "an array of bus records" }},
        .example =
        \\for _, bus in ipairs(audio.buses()) do panel:add(bus.name, bus.gain) end
        ,
    },
    .{
        .name = "audio.stats",
        .module = "audio",
        .signature = "audio.stats() -> table",
        .summary = "Engine counters: voices active/peak, xruns, latency, the negotiated rate, and the bank's bytes.",
        .params = &.{},
        .returns = &.{.{ .kind = .table, .doc = "voices_active, voices_peak, xruns, commands_dropped, latency_ms, period_frames, sample_rate, channels, bank_bytes, bank_budget" }},
        .example =
        \\local s = audio.stats()
        \\if s.xruns > 0 then log.warn("audio is glitching: " .. s.xruns) end
        ,
    },
    // ── sound (M8): the per-actor `SoundEmitter2D` surface ───────────────────
    .{
        .name = "sound.play",
        .module = "sound",
        .signature = "sound.play(self, path?, opts?) -> voice",
        .summary = "Plays this actor's emitter at its transform. Omitting `path` plays the slot the scene already resolved (the frame-safe form).",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "path", .kind = .string, .doc = "sound file to load, relative to the project root; omit to use the emitter's own bank slot" },
            .{ .name = "opts", .kind = .table, .doc = "{ bus, bus_name, volume, pitch, loop, max_distance, spread, priority }; absent fields keep the component's values" },
        },
        .returns = &.{
            .{ .kind = .any, .doc = "a voice handle, or nil when there was nothing to play" },
        },
        .example =
        \\function M:start()
        \\  -- author-time / preview: the path may decode
        \\  BOOM = sound.play(self, "sfx/boom.wav", { volume = 0.8, max_distance = 600 })
        \\end
        ,
    },
    .{
        .name = "sound.stop",
        .module = "sound",
        .signature = "sound.stop(self)",
        .summary = "Stops the voice this emitter started. A no-op when it already ended.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\sound.stop(self)
        ,
    },
    .{
        .name = "sound.set_volume",
        .module = "sound",
        .signature = "sound.set_volume(self, volume)",
        .summary = "Sets the emitter's gain and applies it to the voice already playing.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "volume", .kind = .number, .doc = "1 is full; >1 is allowed and soft-clipped" },
        },
        .returns = &.{},
        .example =
        \\sound.set_volume(self, 0.5)  -- the sound already playing gets quieter now
        ,
    },
    .{
        .name = "sound.set_pitch",
        .module = "sound",
        .signature = "sound.set_pitch(self, pitch)",
        .summary = "Sets the emitter's resample ratio and applies it to the voice already playing.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "pitch", .kind = .number, .doc = "1 is original; 2 is an octave up" },
        },
        .returns = &.{},
        .example =
        \\sound.set_pitch(self, 0.8)  -- lower and slower
        ,
    },
    .{
        .name = "sound.set_loop",
        .module = "sound",
        .signature = "sound.set_loop(self, on)",
        .summary = "Makes the emitter loop. Takes effect on the next play: a running voice keeps the flag it started with.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "on", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\sound.set_loop(self, true)
        \\sound.play(self, "ambience/cave.ogg")
        ,
    },
    .{
        .name = "sound.set_radius",
        .module = "sound",
        .signature = "sound.set_radius(self, max_distance)",
        .summary = "How far this sound carries. 0 means global: never attenuated, never panned (music, UI). Next play, not the running one.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "max_distance", .kind = .number, .doc = "world units; 0 = global" },
        },
        .returns = &.{},
        .example =
        \\sound.set_radius(self, 900)  -- audible across half the arena
        ,
    },
    .{
        .name = "sound.set_spread",
        .module = "sound",
        .signature = "sound.set_spread(self, units)",
        .summary = "How far off-centre the sound reaches hard left/right. Next play, not the running one.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "units", .kind = .number, .doc = "world units to full pan" },
        },
        .returns = &.{},
        .example =
        \\sound.set_spread(self, 400)  -- default: hard-pan a screen away
        ,
    },
    .{
        .name = "sound.is_playing",
        .module = "sound",
        .signature = "sound.is_playing(self) -> boolean",
        .summary = "Whether this emitter's voice is still audible. Asks the system, and clears a stale handle.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .boolean, .doc = "true while the sound is playing" }},
        .example =
        \\if not sound.is_playing(self) then sound.play(self) end
        ,
    },
    .{
        .name = "sound.describe",
        .module = "sound",
        .signature = "sound.describe(self) -> table",
        .summary = "Every readable field of this emitter: bank slot, its path, bus, volume, pitch, loop, radius, spread, autoplay, playing, tick.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .table, .doc = "an empty table when the actor has no emitter" }},
        .example =
        \\local d = sound.describe(self)
        \\log.info(d.path .. " on bus " .. d.bus .. " at " .. d.volume)
        ,
    },
    .{
        .name = "render.set_view",
        .module = "render",
        .signature = "render.set_view(cx, cy, half_w, half_h)",
        .summary = "What the camera can see. Turning this on makes the renderer cull.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "camera centre x" },
            .{ .name = "x", .kind = .number, .doc = "camera centre y" },
            .{ .name = "half_w", .kind = .number, .doc = "half the view width" },
            .{ .name = "half_h", .kind = .number, .doc = "half the view height" },
        },
        .returns = &.{
        },
        .example =
        \\\render.set_view(cam.px, cam.py, 480, 270)
        ,
    },
    .{
        .name = "render.stats",
        .module = "render",
        .signature = "render.stats() -> integer, integer, integer, integer",
        .summary = "Last frame's counters: entities, instances, culled, hidden.",
        .params = &.{
        },
        .returns = &.{
            .{ .kind = .integer, .doc = "entities visited" },
            .{ .kind = .integer, .doc = "instances drawn" },
            .{ .kind = .integer, .doc = "culled by the frustum" },
            .{ .kind = .integer, .doc = "hidden by the designer" },
        },
        .example =
        \\\local entities, drawn, culled, hidden = render.stats()
        ,
    },
    .{
        .name = "sprite.rect",
        .module = "sprite",
        .signature = "sprite.rect(self, w, h, r, g, b, a)",
        .summary = "A filled rectangle, no texture needed. The first thing a prototype draws.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "w", .kind = .number, .doc = "width" },
            .{ .name = "h", .kind = .number, .doc = "height" },
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
            .{ .name = "a", .kind = .number, .doc = "alpha 0..1" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.rect(self, 32, 32, 1, 0, 0, 1)
        ,
    },
    .{
        .name = "sprite.circle",
        .module = "sprite",
        .signature = "sprite.circle(self, diameter, r, g, b, a)",
        .summary = "A circle, no texture needed. One quad and one comparison in the shader.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "diameter", .kind = .number, .doc = "width and height" },
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
            .{ .name = "a", .kind = .number, .doc = "alpha 0..1" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.circle(self, 24, 1, 1, 1, 1)
        ,
    },
    .{
        .name = "sprite.texture",
        .module = "sprite",
        .signature = "sprite.texture(self, w, h, atlas_slot, u0, v0, u1, v1)",
        .summary = "The same shape, sampling a real atlas region. The 'now give it art' call.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "w", .kind = .number, .doc = "width" },
            .{ .name = "h", .kind = .number, .doc = "height" },
            .{ .name = "atlas_slot", .kind = .integer, .doc = "index into the texture table" },
            .{ .name = "u0", .kind = .number, .doc = "atlas u0" },
            .{ .name = "v0", .kind = .number, .doc = "atlas v0" },
            .{ .name = "u1", .kind = .number, .doc = "atlas u1" },
            .{ .name = "v1", .kind = .number, .doc = "atlas v1" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.texture(self, 32, 32, 2, 0, 0, 0.5, 0.5)
        ,
    },
    .{
        .name = "sprite.set_layer",
        .module = "sprite",
        .signature = "sprite.set_layer(self, layer)",
        .summary = "Draw order. Lower draws first; equal layers batch into one draw call.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "layer", .kind = .integer, .doc = "0 draws first" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.set_layer(self, 10)  -- above the floor
        ,
    },
    .{
        .name = "sprite.set_visible",
        .module = "sprite",
        .signature = "sprite.set_visible(self, visible)",
        .summary = "Draw nothing without despawning. The editor's eye toggle.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "visible", .kind = .boolean, .doc = "false to stop drawing it" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.set_visible(self, not editor.hidden)
        ,
    },
    .{
        .name = "actor.add_component",
        .module = "actor",
        .signature = "actor.add_component(self, name, values?) -> boolean",
        .summary = "Adds a component by name, WITH its values. False if it was already there or the name is unknown. The values are a table of the component's FIELDS, with the names and shapes the `.zson` format uses: a number, a bool, `{x,y}` for a Vec2, `{r,g,b,a}` for a colour, the NAME of an enum, and a table for a nested struct. A field the table does not mention keeps its default.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "name", .kind = .string, .doc = "Sprite, CollisionLayers, Name, SoundEmitter2D, Timer, Camera2D, Velocity, UiCanvas, Label, UiButton, UiPanel, UiProgressBar" },
            .{ .name = "values", .kind = .table, .doc = "optional: the component's fields" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when it was added" },
        },
        .example =
        \\\actor.add_component(self, "Sprite", { size = { x = 40, y = 32 }, layer = 3, blend = "additive" })
        ,
    },
    .{
        .name = "actor.has_component",
        .module = "actor",
        .signature = "actor.has_component(self, name) -> boolean",
        .summary = "Whether an actor carries a component.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "name", .kind = .string, .doc = "the component name" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when present" },
        },
        .example =
        \\\if actor.has_component(self, "Sprite") then end
        ,
    },
    .{
        .name = "actor.remove_component",
        .module = "actor",
        .signature = "actor.remove_component(self, name) -> boolean",
        .summary = "Removes a component. Refuses on Transform, which everything else assumes exists.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "name", .kind = .string, .doc = "the component name" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when removed" },
        },
        .example =
        \\\actor.remove_component(self, "Sprite")
        ,
    },
    .{
        .name = "sprite.set_size",
        .module = "sprite",
        .signature = "sprite.set_size(self, w, h)",
        .summary = "The sprite's size in world units.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "w", .kind = .number, .doc = "width" },
            .{ .name = "h", .kind = .number, .doc = "height" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.set_size(self, 64, 64)
        ,
    },
    .{
        .name = "sprite.set_tint",
        .module = "sprite",
        .signature = "sprite.set_tint(self, r, g, b, a)",
        .summary = "Colour, multiplied with the texel.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
            .{ .name = "a", .kind = .number, .doc = "alpha 0..1" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.set_tint(self, 1, 0.5, 0, 1)
        ,
    },
    .{
        .name = "sprite.set_uv",
        .module = "sprite",
        .signature = "sprite.set_uv(self, u0, v0, u1, v1)",
        .summary = "The atlas region to sample.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "u0", .kind = .number, .doc = "left" },
            .{ .name = "v0", .kind = .number, .doc = "top" },
            .{ .name = "u1", .kind = .number, .doc = "right" },
            .{ .name = "v1", .kind = .number, .doc = "bottom" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.set_uv(self, 0, 0, 0.5, 0.5)
        ,
    },
    .{
        .name = "sprite.set_atlas",
        .module = "sprite",
        .signature = "sprite.set_atlas(self, slot)",
        .summary = "Which texture in the table.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "slot", .kind = .integer, .doc = "index into the texture table; 0 is the white texture" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.set_atlas(self, 3)
        ,
    },
    .{
        .name = "sprite.set_shape",
        .module = "sprite",
        .signature = "sprite.set_shape(self, kind)",
        .summary = "How the quad is masked: 0 quad, 1 circle.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "kind", .kind = .integer, .doc = "0 quad, 1 circle" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.set_shape(self, 1)
        ,
    },
    .{
        .name = "sprite.set_pivot",
        .module = "sprite",
        .signature = "sprite.set_pivot(self, x, y)",
        .summary = "Which point of the sprite sits on the entity's Transform: 0,0 top-left, 1,1 bottom-right, 0.5,0.5 centred. Physics and occluders stay on the Transform.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number, .doc = "0..1 across the sprite" },
            .{ .name = "y", .kind = .number, .doc = "0..1 down the sprite" },
        },
        .returns = &.{},
        .example =
        \\sprite.set_pivot(self, 0.5, 1)  -- stand on the feet
        ,
    },
    .{
        .name = "sprite.get_pivot",
        .module = "sprite",
        .signature = "sprite.get_pivot(self) -> number, number",
        .summary = "The pivot this sprite draws around, as `x, y` in 0..1.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "0..1 across the sprite" },
            .{ .kind = .number, .doc = "0..1 down the sprite" },
        },
        .example =
        \\local px, py = sprite.get_pivot(self)
        ,
    },
    .{
        .name = "sprite.set_blend",
        .module = "sprite",
        .signature = "sprite.set_blend(self, kind)",
        .summary = "Blending mode: 0 solid, 1 alpha, 2 additive.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "kind", .kind = .integer, .doc = "0 solid, 1 alpha, 2 additive" },
        },
        .returns = &.{
        },
        .example =
        \\\sprite.set_blend(self, 2)  -- a glow
        ,
    },
    .{
        .name = "sprite.get_size",
        .module = "sprite",
        .signature = "sprite.get_size(self) -> number, number",
        .summary = "The sprite's size. The inspector reads as well as writes.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "width" },
            .{ .kind = .number, .doc = "height" },
        },
        .example =
        \\\local w, h = sprite.get_size(self)
        ,
    },
    .{
        .name = "sprite.get_tint",
        .module = "sprite",
        .signature = "sprite.get_tint(self) -> number, number, number, number",
        .summary = "The sprite's tint.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "red" },
            .{ .kind = .number, .doc = "green" },
            .{ .kind = .number, .doc = "blue" },
            .{ .kind = .number, .doc = "alpha" },
        },
        .example =
        \\\local r, g, b, a = sprite.get_tint(self)
        ,
    },
    .{
        .name = "render.set_resident",
        .module = "render",
        .signature = "render.set_resident(slot, loaded)",
        .summary = "Marks an atlas page as present or evicted. Evicted pages are skipped at collection time.",
        .params = &.{
            .{ .name = "slot", .kind = .integer, .doc = "index into the texture table" },
            .{ .name = "loaded", .kind = .boolean, .doc = "true when the page is resident" },
        },
        .returns = &.{
        },
        .example =
        \\\render.set_resident(3, false)  -- streamed out
        ,
    },
    .{
        .name = "render.all_resident",
        .module = "render",
        .signature = "render.all_resident()",
        .summary = "Marks every page resident. The default, and what a machine with no streaming wants.",
        .params = &.{
        },
        .returns = &.{
        },
        .example =
        \\\render.all_resident()
        ,
    },
    .{
        .name = "point.new",
        .module = "point",
        .signature = "point.new(self, radius)",
        .summary = "Adds a PointLight2D: a lamp, torch or candle. Falls off in every direction.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "radius", .kind = .number, .doc = "reach in world units" },
        },
        .returns = &.{
        },
        .example =
        \\point.new(self, 192)
        ,
    },
    .{
        .name = "point.set_radius",
        .module = "point",
        .signature = "point.set_radius(self, radius)",
        .summary = "How far the light reaches. Clamped to at least 1: a zero radius is a divide-by-zero in every falloff, not a hard edge.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "radius", .kind = .number, .doc = "reach" },
        },
        .returns = &.{
        },
        .example =
        \\point.set_radius(self, 256)
        ,
    },
    .{
        .name = "spot.new",
        .module = "spot",
        .signature = "spot.new(self, radius)",
        .summary = "Adds a SpotLight2D: a cone with a soft edge.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "radius", .kind = .number, .doc = "beam reach" },
        },
        .returns = &.{
        },
        .example =
        \\spot.new(self, 300)
        ,
    },
    .{
        .name = "spot.set_radius",
        .module = "spot",
        .signature = "spot.set_radius(self, radius)",
        .summary = "How far the beam reaches.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "radius", .kind = .number, .doc = "reach" },
        },
        .returns = &.{
        },
        .example =
        \\spot.set_radius(self, 300)
        ,
    },
    .{
        .name = "spot.set_cone",
        .module = "spot",
        .signature = "spot.set_cone(self, degrees, penumbra)",
        .summary = "The cone's opening and its soft edge. Two numbers in one call because nothing ever sets one without the other, and a spotlight whose opening moved but whose soft edge did not is a mis-configured light nobody can explain.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "degrees", .kind = .number, .doc = "full opening" },
            .{ .name = "penumbra", .kind = .number, .doc = "0..1 soft-edge fraction" },
        },
        .returns = &.{
        },
        .example =
        \\spot.set_cone(self, 45, 0.2)
        ,
    },
    .{
        .name = "spot.set_angle",
        .module = "spot",
        .signature = "spot.set_angle(self, radians)",
        .summary = "The direction the cone points.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "radians", .kind = .number, .doc = "angle" },
        },
        .returns = &.{
        },
        .example =
        \\spot.set_angle(self, 0.6)
        ,
    },
    .{
        .name = "directional.new",
        .module = "directional",
        .signature = "directional.new(self)",
        .summary = "Adds a DirectionalLight2D: the sun. No falloff at all, which is why it exists -- a point light at 4000 units is dark at the far end of the screen because its falloff is measured from where it IS, and a sun is not anywhere.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
        },
        .example =
        \\directional.new(self)
        ,
    },
    .{
        .name = "directional.set_angle",
        .module = "directional",
        .signature = "directional.set_angle(self, radians)",
        .summary = "The direction the light TRAVELS, not the direction it points. A sun at 0 shines to the right, which makes shadows run to the left of every object.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "radians", .kind = .number, .doc = "angle" },
        },
        .returns = &.{
        },
        .example =
        \\directional.set_angle(self, 0.4)
        ,
    },
    .{
        .name = "directional.set_height",
        .module = "directional",
        .signature = "directional.set_height(self, h)",
        .summary = "0..1. How high above the scene the light sits, which scales shadow LENGTH. A 2D scene needs a z coordinate for exactly this.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "h", .kind = .number, .doc = "0..1" },
        },
        .returns = &.{
        },
        .example =
        \\directional.set_height(self, 0.5)
        ,
    },
    .{
        .name = "ambient.new",
        .module = "ambient",
        .signature = "ambient.new(self)",
        .summary = "Adds an AmbientLight2D. Its own type rather than one number on the Environment, because a scene often wants TWO ambients -- a sky colour and a ground bounce.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
        },
        .example =
        \\ambient.new(self)
        ,
    },
    .{
        .name = "ambient.set_local",
        .module = "ambient",
        .signature = "ambient.set_local(self, distance)",
        .summary = "A local ambient. 0 restores the scene-wide kind. A lantern's pool of warm air differs from the night around it, and one number cannot hold both.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "distance", .kind = .number, .doc = "reach; 0 for scene-wide" },
        },
        .returns = &.{
        },
        .example =
        \\ambient.set_local(self, 0)
        ,
    },
    .{
        .name = "light.kind_of",
        .module = "light",
        .signature = "light.kind_of(self) -> string|nil",
        .summary = "Which light component this actor carries: point, spot, directional, ambient or legacy. nil when it carries none.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .any, .doc = "the kind's name as a string, or nil for no light" },
        },
        .example =
        \\\if light.kind_of(actor) == "spot" then panel = spot_panel end
        ,
    },
    .{
        .name = "light.describe",
        .module = "light",
        .signature = "light.describe(self) -> table",
        .summary = "Every readable field of whichever light component is present, as one flat string-keyed table. An empty table when there is no light.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .table, .doc = "field name to value" },
        },
        .example =
        \\\for field, value in pairs(light.describe(actor)) do panel:add(field, value) end
        ,
    },
    .{
        .name = "lighting.quality",
        .module = "lighting",
        .signature = "lighting.quality() -> number",
        .summary = "The lighting quality tier: 0 off, 1 low, 2 medium, 3 high. -1 when no lighting system is wired.",
        .params = &.{
        },
        .returns = &.{
            .{ .kind = .number, .doc = "the tier, or -1" },
        },
        .example =
        \\\if lighting.quality() < 2 then show("performance mode") end
        ,
    },
    .{
        .name = "lighting.set_quality",
        .module = "lighting",
        .signature = "lighting.set_quality(tier) -> bool",
        .summary = "Changes the lighting quality tier. False when it could not be taken, which is one case: a GI-on tier on a driver created with GI off declines, because the pyramid is a startup budget decision.",
        .params = &.{
            .{ .name = "tier", .kind = .number, .doc = "0 off, 1 low, 2 medium, 3 high" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "whether the tier was taken" },
        },
        .example =
        \\\if not lighting.set_quality(2) then print("no GI budget") end
        ,
    },
    .{
        .name = "lighting.stats",
        .module = "lighting",
        .signature = "lighting.stats() -> table",
        .summary = "What the lighting system cost this frame: light counts, shadow channels, sweep steps, occluder counts and the per-pass timings in nanoseconds. Empty when no system is wired.",
        .params = &.{
        },
        .returns = &.{
            .{ .kind = .table, .doc = "stat name to value" },
        },
        .example =
        \\local s = lighting.stats() print(s.lights, s.sweep_ns)
        ,
    },
    .{
        .name = "environment.new",
        .module = "environment",
        .signature = "environment.new(self)",
        .summary = "Adds an Environment to this actor. Without it the other environment.* functions are unreachable in a scene that has no actor carrying one.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
        },
        .example =
        \\\environment.new(actor)
        ,
    },
    .{
        .name = "environment.set_bloom",
        .module = "environment",
        .signature = "environment.set_bloom(self, intensity, threshold)",
        .summary = "How much bloom is added, and the luminance above which a pixel contributes to it. Zero intensity skips the four-pass chain entirely rather than running it with a zero multiplier.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "intensity", .kind = .number, .doc = "0..1; 0 disables the chain" },
            .{ .name = "threshold", .kind = .number, .doc = "0..1 luminance" },
        },
        .returns = &.{
        },
        .example =
        \\\environment.set_bloom(actor, 0.4, 0.85)
        ,
    },
    // NOTE: `environment.set_sky` / `set_gi` / `get_sky` were removed with GI
    // (commit 08fa448). Documenting them here after the bindings were deleted
    // advertised calls Lua did not have — the reverse gate now forbids exactly
    // that, so do not re-add them without a binding in `environment_regs`.
    // ── M9: scene transitions (the fade) ──────────────────────────────────────
    .{
        .name = "scene.fade_out",
        .module = "scene",
        .signature = "scene.fade_out(duration, r, g, b)",
        .summary = "Covers the screen with the given colour over `duration` real seconds. Zero duration is an instant cover. Restarting an existing fade replaces it.",
        .params = &.{
            .{ .name = "duration", .kind = .number, .doc = "seconds; 0 = instant" },
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
        },
        .returns = &.{},
        .example =
        \\scene.fade_out(1.0, 0, 0, 0)
        ,
    },
    .{
        .name = "scene.fade_in",
        .module = "scene",
        .signature = "scene.fade_in(duration)",
        .summary = "Uncovers from wherever the curtain currently is. Zero duration is an instant clear.",
        .params = &.{
            .{ .name = "duration", .kind = .number, .doc = "seconds; 0 = instant" },
        },
        .returns = &.{},
        .example =
        \\scene.fade_in(0.5)
        ,
    },
    .{
        .name = "scene.fade_covered",
        .module = "scene",
        .signature = "scene.fade_covered(r, g, b)",
        .summary = "Jumps straight to a fully covered screen (a loading screen's first frame).",
        .params = &.{
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
        },
        .returns = &.{},
        .example =
        \\scene.fade_covered(0, 0, 0)
        ,
    },
    .{
        .name = "scene.fade_clear",
        .module = "scene",
        .signature = "scene.fade_clear()",
        .summary = "Jumps straight back to a clear screen.",
        .params = &.{},
        .returns = &.{},
        .example =
        \\scene.fade_clear()
        ,
    },
    .{
        .name = "scene.fade_amount",
        .module = "scene",
        .signature = "scene.fade_amount() -> 0..1",
        .summary = "Current curtain coverage.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "coverage 0..1" },
        },
        .example =
        \\local a = scene.fade_amount()
        ,
    },
    .{
        .name = "scene.fading",
        .module = "scene",
        .signature = "scene.fading() -> boolean",
        .summary = "True while a transition is running.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .boolean, .doc = "true = fading" },
        },
        .example =
        \\if scene.fading() then return end
        ,
    },
    // ── M14: CanvasModulate (the full-screen tint) ────────────────────────────
    .{
        .name = "scene.tint",
        .module = "scene",
        .signature = "scene.tint(r, g, b, a)",
        .summary = "Lays a colour over the whole canvas (world and game UI). Multiply by default; `a` is the strength 0..1, and 0 is a no-op.",
        .params = &.{
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
            .{ .name = "a", .kind = .number, .doc = "strength 0..1; 0 turns the tint off" },
        },
        .returns = &.{},
        .example =
        \\-- a washed-out dusk, then a red damage flash
        \\scene.tint(0.6, 0.5, 0.75, 0.8)
        ,
    },
    .{
        .name = "scene.tint_mode",
        .module = "scene",
        .signature = "scene.tint_mode(name)",
        .summary = "Sets how the tint mixes: \"multiply\" (default), \"add\" (a flash), \"alpha\" (a flat veil) or \"off\". Unknown names are ignored.",
        .params = &.{
            .{ .name = "name", .kind = .string, .doc = "\"multiply\", \"add\", \"alpha\" or \"off\"" },
        },
        .returns = &.{},
        .example =
        \\scene.tint(1, 0.2, 0.2, 0.7)
        \\scene.tint_mode("add") -- a muzzle flash rather than a grade
        ,
    },
    .{
        .name = "scene.tint_clear",
        .module = "scene",
        .signature = "scene.tint_clear()",
        .summary = "Disables the tint and forgets its colour.",
        .params = &.{},
        .returns = &.{},
        .example =
        \\scene.tint_clear()
        ,
    },
    .{
        .name = "scene.tint_amount",
        .module = "scene",
        .signature = "scene.tint_amount() -> 0..1",
        .summary = "The tint's current strength. The value a script animates a flash back down to zero against.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "strength 0..1" },
        },
        .example =
        \\local a = scene.tint_amount()
        ,
    },
    // ── M9: particles (the CPU pool) ──────────────────────────────────────────
    .{
        .name = "particles.set_backend",
        .module = "particles",
        .signature = "particles.set_backend(self, backend) -> boolean",
        .summary = "Which simulator owns this emitter's particles: `\"cpu\"` (the main thread's pool) or `\"gpu\"` (the compute shader's). The two are the same recipe run in two places, so an emitter can move between them without changing how it looks. The switch takes effect on the next tick, and the particles that were alive are NOT carried over.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "backend", .kind = .string, .doc = "\"cpu\" or \"gpu\"" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when it was set" },
        },
        .example =
        \\\\particles.set_backend(self, "gpu")
        ,
    },
    .{
        .name = "particles.backend",
        .module = "particles",
        .signature = "particles.backend(self) -> string",
        .summary = "Which simulator owns this emitter's particles: `\"cpu\"` or `\"gpu\"`.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .string, .doc = "the backend's name" },
        },
        .example =
        \\\\if particles.backend(self) == "gpu" then ... end
        ,
    },
    .{
        .name = "particles.burst",
        .module = "particles",
        .signature = "particles.burst(self, count) -> emitted",
        .summary = "Emits `count` particles NOW from this actor's ParticleEmitter2D. Returns how many were actually emitted (may be less if the emitter's slab is full).",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "count", .kind = .integer, .doc = "how many to emit" },
        },
        .returns = &.{
            .{ .kind = .integer, .doc = "how many were emitted" },
        },
        .example =
        \\particles.burst(self, 32)
        ,
    },
    .{
        .name = "particles.stats",
        .module = "particles",
        .signature = "particles.stats() -> { simulated, live, spawned, drawn, culled, dropped_spawn, slab_denied, sim_ms, collect_ms }",
        .summary = "Per-frame particle counters. `dropped_spawn` or `slab_denied` > 0 means the pool was too small at load time.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .table, .doc = "counters" },
        },
        .example =
        \\local s = particles.stats()\nif s.dropped_spawn > 0 then log.warn("particle pool too small") end
        ,
    },
    .{
        .name = "material.new",
        .module = "material",
        .signature = "material.new(self, shader)",
        .summary = "Attaches a shader material to an actor. Shader 0 is the stock sprite shader.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "shader", .kind = .integer, .doc = "index into the shader table" },
        },
        .returns = &.{
        },
        .example =
        \\\material.new(self, 1)  -- a dissolve
        ,
    },
    .{
        .name = "material.set_params",
        .module = "material",
        .signature = "material.set_params(self, p0, p1, p2, p3)",
        .summary = "The material's four floats. Enough for a colour, a threshold, a time.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "p0", .kind = .number, .doc = "param 0" },
            .{ .name = "p1", .kind = .number, .doc = "param 1" },
            .{ .name = "p2", .kind = .number, .doc = "param 2" },
            .{ .name = "p3", .kind = .number, .doc = "param 3" },
        },
        .returns = &.{
        },
        .example =
        \\\material.set_params(self, 0.5, 0, time, 0)
        ,
    },
    .{
        .name = "material.get_params",
        .module = "material",
        .signature = "material.get_params(self) -> number, number, number, number",
        .summary = "The material's four floats. The inspector reads as well as writes.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "param 0" },
            .{ .kind = .number, .doc = "param 1" },
            .{ .kind = .number, .doc = "param 2" },
            .{ .kind = .number, .doc = "param 3" },
        },
        .example =
        \\\local a, b, c, d = material.get_params(self)
        ,
    },
    .{
        .name = "material.get_shader",
        .module = "material",
        .signature = "material.get_shader(self) -> number",
        .summary = "Which shader this material uses.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "shader index" },
        },
        .example =
        \\\local which = material.get_shader(self)
        ,
    },
    .{
        .name = "light.set_color",
        .module = "light",
        .signature = "light.set_color(self, r, g, b, a)",
        .summary = "Colour. Alpha is the light's opacity, so a light fades out by its alpha and not a separate field.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "r", .kind = .number, .doc = "red" },
            .{ .name = "g", .kind = .number, .doc = "green" },
            .{ .name = "b", .kind = .number, .doc = "blue" },
            .{ .name = "a", .kind = .number, .doc = "alpha" },
        },
        .returns = &.{
        },
        .example =
        \\light.set_color(self, 1.0, 0.69, 0.41, 0.8)
        ,
    },
    .{
        .name = "light.set_energy",
        .module = "light",
        .signature = "light.set_energy(self, e)",
        .summary = "Brightness multiplier.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "e", .kind = .number, .doc = "multiplier" },
        },
        .returns = &.{
        },
        .example =
        \\light.set_energy(self, 2.4)
        ,
    },
    .{
        .name = "light.set_cone",
        .module = "light",
        .signature = "light.set_cone(self, degrees, penumbra)",
        .summary = "A spot's opening and its soft edge. The penumbra is the fraction of the cone given over to a fade: 0.2 means full strength to 80% and a fade over the last 20%.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "degrees", .kind = .number, .doc = "full opening" },
            .{ .name = "penumbra", .kind = .number, .doc = "0..1 soft-edge fraction" },
        },
        .returns = &.{
        },
        .example =
        \\light.set_cone(self, 45, 0.2)
        ,
    },
    .{
        .name = "light.set_blend",
        .module = "light",
        .signature = "light.set_blend(self, kind)",
        .summary = "0 add, 1 subtract, 2 mix. `mix` is the energy-conserving one: a white surface under it stays white.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "kind", .kind = .integer, .doc = "0 add, 1 subtract, 2 mix" },
        },
        .returns = &.{
        },
        .example =
        \\light.set_blend(self, 2)
        ,
    },
    .{
        .name = "light.set_shadow",
        .module = "light",
        .signature = "light.set_shadow(self, enabled, filter, smoothness)",
        .summary = "Whether this light casts shadows, how the edge is filtered, and how wide the filter's taps are. Only four lights in a scene can get shadow channels, ranked by area.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "enabled", .kind = .boolean, .doc = "cast shadows" },
            .{ .name = "filter", .kind = .integer, .doc = "0 off, 1 one tap, 2 three, 3 five" },
            .{ .name = "smoothness", .kind = .number, .doc = "tap radius in mask texels" },
        },
        .returns = &.{
        },
        .example =
        \\light.set_shadow(self, true, 2, 2)
        ,
    },
    .{
        .name = "light.set_mask",
        .module = "light",
        .signature = "light.set_mask(self, bitmask)",
        .summary = "Which sprite layers this light affects, as a bitmask of `Sprite.layer`. A light on layer 2 lights only layer 2, which is how a scene gets a lamp that does not brighten its own interface.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "bitmask", .kind = .integer, .doc = "mask of layer bits" },
        },
        .returns = &.{
        },
        .example =
        \\light.set_mask(self, 0xFFFF)
        ,
    },
    .{
        .name = "light.get_energy",
        .module = "light",
        .signature = "light.get_energy(self) -> number",
        .summary = "The inspector reads as well as writes, and its field list is generated from this same registry.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "brightness multiplier" },
        },
        .example =
        \\local k = light.get_energy(self)
        ,
    },
    .{
        .name = "occluder.new",
        .module = "occluder",
        .signature = "occluder.new(self, mode)",
        .summary = "Adds a light occluder to an actor.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "mode", .kind = .integer, .doc = "0 auto from the sprite's alpha, 1 manual polygon, 2 none" },
        },
        .returns = &.{
        },
        .example =
        \\occluder.new(self, 1)
        ,
    },
    .{
        .name = "occluder.set_mode",
        .module = "occluder",
        .signature = "occluder.set_mode(self, mode)",
        .summary = "0 derives the shape from the sprite's alpha at `set_threshold`, 1 uses the polygon, 2 blocks nothing. Mode 2 is how a sprite that looks like it occludes says it must not.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "mode", .kind = .integer, .doc = "0 auto, 1 manual, 2 none" },
        },
        .returns = &.{
        },
        .example =
        \\occluder.set_mode(self, 2)  -- a fog card
        ,
    },
    .{
        .name = "occluder.set_threshold",
        .module = "occluder",
        .signature = "occluder.set_threshold(self, alpha)",
        .summary = "The alpha at which the automatic shape decides a texel is solid. Raising it is the fix for most 'my sprite has a fringe of shadow' reports.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "alpha", .kind = .number, .doc = "0..1" },
        },
        .returns = &.{
        },
        .example =
        \\occluder.set_threshold(self, 0.6)
        ,
    },
    .{
        .name = "occluder.set_mask",
        .module = "occluder",
        .signature = "occluder.set_mask(self, bitmask)",
        .summary = "Which lights this occluder blocks. 0 blocks everything, which is what a wall wants; a pane that blocks the sun but not the lamps sets it.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "bitmask", .kind = .integer, .doc = "0 for all lights" },
        },
        .returns = &.{
        },
        .example =
        \\occluder.set_mask(self, 0xFF)
        ,
    },
    .{
        .name = "occluder.set_polygon",
        .module = "occluder",
        .signature = "occluder.set_polygon(self, {x0, y0, x1, y1, ...})",
        .summary = "The manual shape, as a flat list of coordinates. Read from a table because eight positional arguments are unreadable and an editor dragging vertices produces a list anyway.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "points", .kind = .table, .doc = "flat x/y pairs" },
        },
        .returns = &.{
        },
        .example =
        \\occluder.set_polygon(self, {0, 0, 32, 0, 32, 48, 0, 48})
        ,
    },
    .{
        .name = "occluder.get_mode",
        .module = "occluder",
        .signature = "occluder.get_mode(self) -> integer",
        .summary = "The inspector reads as well as writes.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .integer, .doc = "0 auto, 1 manual, 2 none" },
        },
        .example =
        \\local mode = occluder.get_mode(self)
        ,
    },
    .{
        .name = "occluder.get_threshold",
        .module = "occluder",
        .signature = "occluder.get_threshold(self) -> number",
        .summary = "The automatic shape's alpha threshold.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "alpha 0..1" },
        },
        .example =
        \\local a = occluder.get_threshold(self)
        ,
    },
    .{
        .name = "occluder.get_mask",
        .module = "occluder",
        .signature = "occluder.get_mask(self) -> integer",
        .summary = "Which lights this occluder blocks.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .integer, .doc = "the mask" },
        },
        .example =
        \\local m = occluder.get_mask(self)
        ,
    },
    .{
        .name = "occluder.get_polygon",
        .module = "occluder",
        .signature = "occluder.get_polygon(self) -> table",
        .summary = "The manual shape as a flat list of coordinates. An editor that lets a user drag vertices reads this back to draw them.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .table, .doc = "flat x/y pairs" },
        },
        .example =
        \\local pts = occluder.get_polygon(self)
        ,
    },
    .{
        .name = "environment.set_ambient",
        .module = "environment",
        .signature = "environment.set_ambient(self, r, g, b, energy)",
        .summary = "What 'dark' means in this world. One per world, not per actor: a dungeon and a meadow differ in what their shadows are made of.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
            .{ .name = "energy", .kind = .number, .doc = "multiplier, 0 removes global light" },
        },
        .returns = &.{
        },
        .example =
        \\environment.set_ambient(self, 0.09, 0.10, 0.14, 1.0)
        ,
    },
    .{
        .name = "environment.set_clear",
        .module = "environment",
        .signature = "environment.set_clear(self, r, g, b)",
        .summary = "What nothing lights at all resolves to. Separate from the ambient colour: one is what the world does to what it touches, the other is the empty case.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "r", .kind = .number, .doc = "red" },
            .{ .name = "g", .kind = .number, .doc = "green" },
            .{ .name = "b", .kind = .number, .doc = "blue" },
        },
        .returns = &.{
        },
        .example =
        \\environment.set_clear(self, 0.02, 0.02, 0.03)
        ,
    },
    .{
        .name = "environment.set_tonemap",
        .module = "environment",
        .signature = "environment.set_tonemap(self, enabled)",
        .summary = "For HDR scenes, where a light at energy 3 otherwise clips to white and a colour ramp nobody chose.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "enabled", .kind = .boolean, .doc = "" },
        },
        .returns = &.{
        },
        .example =
        \\environment.set_tonemap(self, true)
        ,
    },
    .{
        .name = "environment.set_grade",
        .module = "environment",
        .signature = "environment.set_grade(self, vignette, grain, chromatic)",
        .summary = "Opt-in cinematic post grade: corner darkening, film grain and radial chromatic aberration. All zero by default and free when off.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "vignette", .kind = .number, .doc = "0..1" },
            .{ .name = "grain", .kind = .number, .doc = "0..1" },
            .{ .name = "chromatic", .kind = .number, .doc = "0..1" },
        },
        .returns = &.{
        },
        .example =
        \\environment.set_grade(self, 0.45, 0.03, 0.2)
        ,
    },
    .{
        .name = "environment.set_fog",
        .module = "environment",
        .signature = "environment.set_fog(self, near, far, r, g, b)",
        .summary = "The cheapest depth cue a 2D game has. `far <= near` disables it, and that is the documented way to remove it rather than a special zero case.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "near", .kind = .number, .doc = "start distance" },
            .{ .name = "far", .kind = .number, .doc = "end distance; 0 disables" },
            .{ .name = "r", .kind = .number, .doc = "red" },
            .{ .name = "g", .kind = .number, .doc = "green" },
            .{ .name = "b", .kind = .number, .doc = "blue" },
        },
        .returns = &.{
        },
        .example =
        \\environment.set_fog(self, 300, 900, 0.5, 0.5, 0.55)
        ,
    },
    .{
        .name = "environment.get_ambient",
        .module = "environment",
        .signature = "environment.get_ambient(self) -> number, number, number, number",
        .summary = "The ambient colour with the energy applied, for the inspector.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "red" },
            .{ .kind = .number, .doc = "green" },
            .{ .kind = .number, .doc = "blue" },
            .{ .kind = .number, .doc = "alpha" },
        },
        .example =
        \\local r, g, b, a = environment.get_ambient(self)
        ,
    },
    .{
        .name = "environment.get_clear",
        .module = "environment",
        .signature = "environment.get_clear(self) -> number, number, number, number",
        .summary = "The clear colour.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "red" },
            .{ .kind = .number, .doc = "green" },
            .{ .kind = .number, .doc = "blue" },
            .{ .kind = .number, .doc = "alpha" },
        },
        .example =
        \\environment.get_clear(self, 0.02, 0.02, 0.03)
        ,
    },
    .{
        .name = "environment.get_fog",
        .module = "environment",
        .signature = "environment.get_fog(self) -> number, number",
        .summary = "Fog's near and far.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "near" },
            .{ .kind = .number, .doc = "far" },
        },
        .example =
        \\local near, far = environment.get_fog(self)
        ,
    },
    .{
        .name = "environment.get_grade",
        .module = "environment",
        .signature = "environment.get_grade(self) -> number, number, number",
        .summary = "Reads back the vignette, grain and chromatic dials set by set_grade.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "vignette" },
            .{ .kind = .number, .doc = "grain" },
            .{ .kind = .number, .doc = "chromatic" },
        },
        .example =
        \\local v, g, c = environment.get_grade(self)
        ,
    },
    // ── M4.5: camera ────────────────────────────────────────────────────────
    // ── M7: the light set the acceptance test and the inspector use ─────────
    .{
        .name = "light.new",
        .module = "light",
        .signature = "light.new(self, kind, radius, r, g, b, energy)",
        .summary = "Adds a light of `kind` (0 point, 1 spot, 2 directional, 3 ambient) with its colour, radius and energy in one call.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "kind", .kind = .number, .doc = "0 point, 1 spot, 2 directional, 3 ambient" },
            .{ .name = "radius", .kind = .number, .doc = "reach; ignored by directional and ambient" },
            .{ .name = "r", .kind = .number, .doc = "red" },
            .{ .name = "g", .kind = .number, .doc = "green" },
            .{ .name = "b", .kind = .number, .doc = "blue" },
            .{ .name = "energy", .kind = .number, .doc = "brightness multiplier" },
        },
        .returns = &.{},
        .example =
        \\-- a warm torch
        \\light.new(self, 0, 192, 1.0, 0.69, 0.41, 1)
        ,
    },
    .{
        .name = "light.get_radius",
        .module = "light",
        .signature = "light.get_radius(self) -> number",
        .summary = "How far the light reaches. 0 for a directional or ambient light, which reach everywhere.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "radius in world units" },
        },
        .example =
        \\-- a torch that dims as it runs out
        \\light.set_energy(self, light.get_radius(self) / 192)
        ,
    },
    .{
        .name = "light.get_cone",
        .module = "light",
        .signature = "light.get_cone(self) -> number, number",
        .summary = "A spotlight's opening in degrees and its penumbra, for the inspector.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "opening in degrees" },
            .{ .kind = .number, .doc = "penumbra 0..1" },
        },
        .example =
        \\local degs, pen = light.get_cone(self)
        ,
    },
    .{
        .name = "light.get_shadow",
        .module = "light",
        .signature = "light.get_shadow(self) -> boolean, number, number",
        .summary = "Whether this light casts shadows, the filter step and its smoothness — in the order `light.set_shadow` takes them.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .boolean, .doc = "casts shadows" },
            .{ .kind = .number, .doc = "filter: 0 off, 1 pcf3, 2 pcf5, 3 soft" },
            .{ .kind = .number, .doc = "smoothness in texels" },
        },
        .example =
        \\local casts, filter, smooth = light.get_shadow(self)
        ,
    },
    // ── M4.5: camera ────────────────────────────────────────────────────────
    .{
        .name = "camera.new",
        .module = "camera",
        .signature = "camera.new(self)",
        .summary = "Adds a Camera2D to this actor. The FIRST enabled camera in the world is the one that renders, so a second one is a cut waiting to happen.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\camera.new(self)
        \\camera.follow(self, player)
        ,
    },
    .{
        .name = "camera.follow",
        .module = "camera",
        .signature = "camera.follow(self, other)",
        .summary = "Makes this camera follow another actor. Passing an actor rather than a position means it stays correct without being told again every frame.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "other", .kind = .actor, .doc = "the actor to follow" },
        },
        .returns = &.{},
        .example =
        \\function M:start()
        \\  camera.follow(self, actor.get_player(self))
        \\end
        ,
    },
    .{
        .name = "camera.zoom_to",
        .module = "camera",
        .signature = "camera.zoom_to(self, zoom)",
        .summary = "The zoom the camera eases toward. 2 shows half the world at twice the detail; it is reached through a spring, not snapped.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "zoom", .kind = .number, .doc = "target zoom, > 0" },
        },
        .returns = &.{},
        .example =
        \\-- a sniper scope: hold aim to zoom in
        \\if input.is_action_down("aim") then
        \\  camera.zoom_to(self, 3.0)
        \\end
        ,
    },
    .{
        .name = "camera.shake",
        .module = "camera",
        .signature = "camera.shake(self, trauma)",
        .summary = "Adds screen shake. Trauma accumulates and then decays, so repeated hits build on each other instead of restarting.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "trauma", .kind = .number, .doc = "0..1; 1 is a hard hit" },
        },
        .returns = &.{},
        .example =
        \\function M:on_signal(name)
        \\  if name == "explosion" then camera.shake(self, 0.6) end
        \\end
        ,
    },
    .{
        .name = "camera.set_limits",
        .module = "camera",
        .signature = "camera.set_limits(self, x, y, w, h)",
        .summary = "The rectangle the camera may not leave — how a level stops you from seeing past its own edges. A zero width or height disables the limits.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number, .doc = "left edge" },
            .{ .name = "y", .kind = .number, .doc = "top edge" },
            .{ .name = "w", .kind = .number, .doc = "width; 0 disables" },
            .{ .name = "h", .kind = .number, .doc = "height; 0 disables" },
        },
        .returns = &.{},
        .example =
        \\camera.set_limits(self, 0, 0, 4000, 2000)
        ,
    },
    .{
        .name = "camera.set_damping",
        .module = "camera",
        .signature = "camera.set_damping(self, damping)",
        .summary = "How lazily the camera chases its target. 0 welds it (a fixed-view platformer); higher trails behind.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "damping", .kind = .number, .doc = "0 = instant, ~8 = smooth" },
        },
        .returns = &.{},
        .example =
        \\camera.set_damping(self, 6)
        ,
    },
    .{
        .name = "camera.get_centre",
        .module = "camera",
        .signature = "camera.get_centre(self) -> number, number",
        .summary = "Where the camera is, in world units — the same number the renderer uses.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "centre x" },
            .{ .kind = .number, .doc = "centre y" },
        },
        .example =
        \\local cx, cy = camera.get_centre(self)
        \\-- spawn just off the right edge of the screen
        \\actor.set_position(self, cx + 700, cy)
        ,
    },
    // ── M4.5: timer ─────────────────────────────────────────────────────────
    .{
        .name = "timer.new",
        .module = "timer",
        .signature = "timer.new(self, seconds, kind)",
        .summary = "A timer as a COMPONENT: kind 0 once, 1 loop, 2 during. It declares signal names instead of a closure, so it survives save/load and hot-reload.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "seconds", .kind = .number, .doc = "cycle length" },
            .{ .name = "kind", .kind = .number, .doc = "0 once, 1 loop, 2 during" },
        },
        .returns = &.{},
        .example =
        \\timer.new(self, 1.5, 1)      -- every 1.5s, forever
        \\timer.set_signals(self, "", "spawn_wave")
        ,
    },
    .{
        .name = "timer.set_signals",
        .module = "timer",
        .signature = "timer.set_signals(self, on_tick, on_done)",
        .summary = "The signals this timer fires. `on_done` runs at the end of each cycle; `on_tick` runs every tick and only matters for kind 2 (during).",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "on_tick", .kind = .string, .doc = "empty fires nothing" },
            .{ .name = "on_done", .kind = .string, .doc = "empty fires nothing" },
        },
        .returns = &.{},
        .example =
        \\timer.set_signals(self, "", "respawn")
        \\function M:on_signal(name)
        \\  if name == "respawn" then actor.set_position(self, 0, 0) end
        \\end
        ,
    },
    .{
        .name = "timer.start",
        .module = "timer",
        .signature = "timer.start(self, loops)",
        .summary = "Starts the timer from zero. 0 loops means forever.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "loops", .kind = .number, .doc = "0 = infinite" },
        },
        .returns = &.{},
        .example =
        \\timer.start(self, 3)   -- three cycles, then stop
        ,
    },
    .{
        .name = "timer.stop",
        .module = "timer",
        .signature = "timer.stop(self)",
        .summary = "Pauses the timer WITHOUT losing its progress, so starting again resumes where it was. `timer.kill` ends it for good.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\-- pause the spawner while the player reads a menu
        \\timer.stop(self)
        ,
    },
    .{
        .name = "timer.kill",
        .module = "timer",
        .signature = "timer.kill(self)",
        .summary = "Finishes the timer: no more signals, ever.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\timer.kill(self)
        ,
    },
    .{
        .name = "timer.progress",
        .module = "timer",
        .signature = "timer.progress(self) -> number",
        .summary = "How far through the current cycle, 0..1 — what a cooldown bar draws.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "0 at the start, 1 at the end of the cycle" },
        },
        .example =
        \\sprite.set_size(self, 40 * timer.progress(self), 8)
        ,
    },
    .{
        .name = "timer.restart",
        .module = "timer",
        .signature = "timer.restart(self)",
        .summary = "Puts the timer back to zero and runs it again. The configuration survives — the duration, the kind, the loop count and the signals are all still there; only the progress is reset.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\timer.restart(self)   -- the wave spawns again
        ,
    },
    .{
        .name = "timer.set_duration",
        .module = "timer",
        .signature = "timer.set_duration(self, seconds)",
        .summary = "How long one cycle takes.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "seconds", .kind = .number, .doc = "the cycle length" },
        },
        .returns = &.{},
        .example =
        \\timer.set_duration(self, 2.5)
        ,
    },
    .{
        .name = "timer.get_duration",
        .module = "timer",
        .signature = "timer.get_duration(self) -> number",
        .summary = "How long one cycle takes, in seconds.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "the cycle length in seconds" },
        },
        .example =
        \\if timer.get_duration(self) > 5 then print("long timer") end
        ,
    },
    .{
        .name = "timer.get_elapsed",
        .module = "timer",
        .signature = "timer.get_elapsed(self) -> number",
        .summary = "How far into the current cycle the timer is, in seconds.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "seconds into the current cycle" },
        },
        .example =
        \\local left = timer.get_duration(self) - timer.get_elapsed(self)
        ,
    },
    .{
        .name = "timer.get_loops",
        .module = "timer",
        .signature = "timer.get_loops(self) -> count, current",
        .summary = "How many cycles the timer will run, and how many it has run. A count of 0 means it runs forever.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "the total cycle count (0 = forever)" },
            .{ .kind = .number, .doc = "the cycles completed so far" },
        },
        .example =
        \\local total, done = timer.get_loops(self)
        ,
    },
    .{
        .name = "timer.set_kind",
        .module = "timer",
        .signature = "timer.set_kind(self, kind)",
        .summary = "The kind of timer: 0 once, 1 loop, 2 during. Changing the kind does not restart the timer — the elapsed time and the cycle counter stay where they were.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "kind", .kind = .number, .doc = "0 once, 1 loop, 2 during" },
        },
        .returns = &.{},
        .example =
        \\timer.set_kind(self, 1)   -- make the one-shot a loop
        ,
    },
    .{
        .name = "timer.set_time_scale",
        .module = "timer",
        .signature = "timer.set_time_scale(self, scale)",
        .summary = "This timer's own speed. 1 is normal, 0.5 is half as fast, 0 stops the timer where it is. It multiplies with the GLOBAL scale (`time.scale`): a slow-motion game slows every timer, and a timer slower than the game is slower still.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "scale", .kind = .number, .doc = "0 stops the timer, 0.5 halves it, 2 doubles it" },
        },
        .returns = &.{},
        .example =
        \\timer.set_time_scale(self, 0.5)   -- a slow debuff timer
        ,
    },
    .{
        .name = "timer.is_finished",
        .module = "timer",
        .signature = "timer.is_finished(self) -> boolean",
        .summary = "True once the timer has done its job: a `once` that fired, or a `loop` that exhausted its cycle count.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the timer is done" },
        },
        .example =
        \\if timer.is_finished(self) then actor.set_visible(self, false) end
        ,
    },
    .{
        .name = "timer.is_paused",
        .module = "timer",
        .signature = "timer.is_paused(self) -> boolean",
        .summary = "True while the timer is stopped. A stopped timer keeps its elapsed time, so starting it again resumes where it was.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .boolean, .doc = "true while the timer is stopped" },
        },
        .example =
        \\if timer.is_paused(self) then timer.start(self, 3) end
        ,
    },
    .{
        .name = "timer.get_dropped",
        .module = "timer",
        .signature = "timer.get_dropped(self) -> number",
        .summary = "The cycles this timer could not run, because one tick asked for more than the engine runs at once. Zero in a healthy game; a number that grows says the timer is running late.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "the dropped cycle count" },
        },
        .example =
        \\if timer.get_dropped(self) > 0 then print("the timer is running late") end
        ,
    },
    .{
        .name = "time.delta",
        .module = "time",
        .signature = "time.delta() -> number",
        .summary = "The last frame's delta in seconds, scaled by the global time scale. It is the same number the simulation advanced by, so a script can never move at a different speed than the world it is in.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "seconds; 0 while the game is paused" },
        },
        .example =
        \\self.x = self.x + 100 * time.delta()
        ,
    },
    .{
        .name = "time.unscaled_delta",
        .module = "time",
        .signature = "time.unscaled_delta() -> number",
        .summary = "The last frame's REAL delta in seconds, unaffected by the time scale. A UI that has to keep moving while the game is paused reads this one.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "seconds of wall clock" },
        },
        .example =
        \\spinner.rotation = spinner.rotation + 3 * time.unscaled_delta()
        ,
    },
    .{
        .name = "time.elapsed",
        .module = "time",
        .signature = "time.elapsed() -> number",
        .summary = "Scaled game time since boot. It slows down with the game, so it counts PLAY time, not wall-clock time.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "seconds of game time" },
        },
        .example =
        \\if time.elapsed() > 60 then globals.get("game").over = true end
        ,
    },
    .{
        .name = "time.unscaled_elapsed",
        .module = "time",
        .signature = "time.unscaled_elapsed() -> number",
        .summary = "Real time since boot, unaffected by the time scale.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "seconds of wall clock" },
        },
        .example =
        \\local load = time.unscaled_elapsed() - started_at
        ,
    },
    .{
        .name = "time.frame",
        .module = "time",
        .signature = "time.frame() -> number",
        .summary = "The frame counter, incremented once per frame since boot.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "frames since boot" },
        },
        .example =
        \\if time.frame() % 30 == 0 then actor.emit(self, "tick") end
        ,
    },
    .{
        .name = "time.physics_delta",
        .module = "time",
        .signature = "time.physics_delta() -> number",
        .summary = "The fixed simulation step (1/60 s) — the step the solver uses. Integrate against this when the answer must not depend on the frame rate.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "the fixed step in seconds" },
        },
        .example =
        \\self.hp = self.hp - 10 * time.physics_delta()
        ,
    },
    .{
        .name = "time.scale",
        .module = "time",
        .signature = "time.scale() -> number",
        .summary = "The global time scale. 1 is normal, 0.5 is slow motion, 0 is paused.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "the global scale" },
        },
        .example =
        \\time.set_scale(0.5)   -- slow motion
        \\time.set_scale(1.0)   -- back to normal
        ,
    },
    .{
        .name = "time.set_scale",
        .module = "time",
        .signature = "time.set_scale(s)",
        .summary = "Sets the global time scale. It slows the simulation — physics, timers, animation, particles — and the delta the scripts are handed. Clamped to [0, 100]: a negative scale would run the world backwards.",
        .params = &.{
            .{ .name = "s", .kind = .number, .doc = "0 pauses, 0.5 is slow motion, 2 is double speed" },
        },
        .returns = &.{},
        .example =
        \\time.set_scale(0.25)   -- a dramatic slow-motion moment
        ,
    },
    .{
        .name = "time.pause",
        .module = "time",
        .signature = "time.pause()",
        .summary = "Pauses the simulation. The scale goes to 0 and the scale in force is remembered, so `resume` restores it. The frame loop keeps running: the UI and the input keep working.",
        .params = &.{},
        .returns = &.{},
        .example =
        \\time.pause()
        \\globals.get("game").state = "paused"
        ,
    },
    .{
        .name = "time.resume",
        .module = "time",
        .signature = "time.resume()",
        .summary = "Unpauses the simulation, restoring the scale that was in force before the pause. A no-op when the game is not paused: a scale set by hand while paused is not stomped by a resume the game did not need.",
        .params = &.{},
        .returns = &.{},
        .example =
        \\time.resume()
        ,
    },
    .{
        .name = "time.is_paused",
        .module = "time",
        .signature = "time.is_paused() -> boolean",
        .summary = "True while the game is paused.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .boolean, .doc = "true while the scale is 0" },
        },
        .example =
        \\if time.is_paused() then sprite.set_visible(self, false) end
        ,
    },
    .{
        .name = "math.ease",
        .module = "math",
        .signature = "math.ease(name, t) -> number",
        .summary = "An easing curve: the SHAPE of a movement over time. `t` goes from 0 to 1 and the result is how far along the movement is. The same curves the tween uses, so a value eased by hand and a value eased by a tween look the same.",
        .params = &.{
            .{ .name = "name", .kind = .string, .doc = "\"linear\", \"in_quad\", \"out_cubic\", \"in_out_back\", \"out_elastic\", \"out_bounce\"…" },
            .{ .name = "t", .kind = .number, .doc = "0 at the start, 1 at the end" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "the eased value; nil for an unknown curve" },
        },
        .example =
        \\local p = math.ease("out_back", 0.5)   -- past the halfway mark
        ,
    },
    .{
        .name = "math.easings",
        .module = "math",
        .signature = "math.easings() -> table",
        .summary = "Every easing name, so a script can discover what exists without the documentation being the only source.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .table, .doc = "the list of easing names" },
        },
        .example =
        \\for _, name in ipairs(math.easings()) do print(name) end
        ,
    },
    .{
        .name = "actor.async",
        .module = "actor",
        .signature = "actor.async(self, fn) -> boolean",
        .summary = "Starts `fn` as a coroutine on this actor. The function is called with the actor's `self` and may call `self:wait(seconds)` to pause; the engine resumes it on the fixed step, so a wait is a measure of GAME time. The engine injects this method into every behavior's `self` table — it is not a module function, and the name `async` is reserved.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "fn", .kind = .any, .doc = "the function to run as a coroutine" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the coroutine started" },
        },
        .example =
        \\self:async(function(self)
        \\  actor.set_position(self, 0, 0)
        \\  self:wait(1.0)              -- one second of game time
        \\  actor.set_position(self, 100, 0)
        \\end)
        ,
    },
    .{
        .name = "actor.wait",
        .module = "actor",
        .signature = "actor.wait(self, seconds)",
        .summary = "Pauses the current coroutine for `seconds` of game time. The wait is measured in the fixed step, so it slows down with the global time scale and replays identically. Only valid inside a coroutine; the global `wait(seconds)` is the same function.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "seconds", .kind = .number, .doc = "how long to pause, in game seconds" },
        },
        .returns = &.{},
        .example =
        \\self:async(function(self)
        \\  self:wait(0.5)
        \\  self:fire()
        \\end)
        ,
    },
    .{
        .name = "flow.add_state",
        .module = "flow",
        .signature = "flow.add_state(self, name, hooks) -> boolean",
        .summary = "Declares a state of the game's flow. The first call creates the flow and binds it to this global. The hooks are the same `{ enter, update, exit }` the per-entity state machine takes, and they receive this global's `self`.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
            .{ .name = "name", .kind = .string, .doc = "the state's name" },
            .{ .name = "hooks", .kind = .table, .doc = "optional: enter, update, exit" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the state was declared" },
        },
        .example =
        \\flow.add_state(self, "menu", { enter = function(self) scene.fade_in(0.2) end })
        ,
    },
    .{
        .name = "flow.add_transition",
        .module = "flow",
        .signature = "flow.add_transition(self, from, event, to) -> boolean",
        .summary = "A transition between the flow's states. It REPLACES the whole stack: the game's phase changed, not the layer on top of it.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
            .{ .name = "from", .kind = .string, .doc = "the state the transition leaves" },
            .{ .name = "event", .kind = .string, .doc = "the event that triggers it" },
            .{ .name = "to", .kind = .string, .doc = "the state the transition enters" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the transition was declared" },
        },
        .example =
        \\flow.add_transition(self, "menu", "start", "playing")
        ,
    },
    .{
        .name = "flow.set_initial",
        .module = "flow",
        .signature = "flow.set_initial(self, name) -> boolean",
        .summary = "The state the flow enters when it starts.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
            .{ .name = "name", .kind = .string, .doc = "the starting state" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the initial state was set" },
        },
        .example =
        \\flow.set_initial(self, "menu")
        ,
    },
    .{
        .name = "flow.fire",
        .module = "flow",
        .signature = "flow.fire(self, event)",
        .summary = "Requests a transition. It is applied at the TOP of the next tick, like `sm.fire`: a callback that fires cannot re-enter the flow.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
            .{ .name = "event", .kind = .string, .doc = "the event to fire" },
        },
        .returns = &.{},
        .example =
        \\flow.fire(self, "start")
        ,
    },
    .{
        .name = "flow.set_state",
        .module = "flow",
        .signature = "flow.set_state(self, name) -> boolean",
        .summary = "Jumps to a state NOW, replacing the whole stack. For a layered change use `flow.push`.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
            .{ .name = "name", .kind = .string, .doc = "the state to enter" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the state was entered" },
        },
        .example =
        \\flow.set_state(self, "game_over")
        ,
    },
    .{
        .name = "flow.push",
        .module = "flow",
        .signature = "flow.push(self, name) -> boolean",
        .summary = "Pushes a state on the flow's stack. The state below stays: `flow.pop` returns to it. This is how \"paused\" sits on top of \"playing\".",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
            .{ .name = "name", .kind = .string, .doc = "the state to push" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the state was pushed" },
        },
        .example =
        \\flow.push(self, "paused")
        ,
    },
    .{
        .name = "flow.pop",
        .module = "flow",
        .signature = "flow.pop(self) -> boolean",
        .summary = "Leaves the top of the flow's stack, returning to the one below. False when the stack has only the bottom state: the flow always has a phase.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when a state was left" },
        },
        .example =
        \\flow.pop(self)   -- back to "playing"
        ,
    },
    .{
        .name = "flow.state",
        .module = "flow",
        .signature = "flow.state(self) -> string",
        .summary = "The state on the top of the flow's stack.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
        },
        .returns = &.{
            .{ .kind = .string, .doc = "the current state's name" },
        },
        .example =
        \\if flow.state(self) == "playing" then ... end
        ,
    },
    .{
        .name = "flow.is_in",
        .module = "flow",
        .signature = "flow.is_in(self, name) -> boolean",
        .summary = "Whether the top of the flow's stack is `name`.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
            .{ .name = "name", .kind = .string, .doc = "the state's name" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the flow is in that state" },
        },
        .example =
        \\if flow.is_in(self, "paused") then time.pause() end
        ,
    },
    .{
        .name = "flow.stack",
        .module = "flow",
        .signature = "flow.stack(self) -> table",
        .summary = "The states on the flow's stack, bottom to top. The last one is the current state.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the global that owns the flow" },
        },
        .returns = &.{
            .{ .kind = .table, .doc = "the stack, as an array of names" },
        },
        .example =
        \\for _, name in ipairs(flow.stack(self)) do print(name) end
        ,
    },
    .{
        .name = "sprite.set_image",
        .module = "sprite",
        .signature = "sprite.set_image(self, path)",
        .summary = "Loads an image, packs it into the shared atlas, and sets the sprite's texture slot and UV. The path is relative to the project root. It is a LOAD-TIME call: it reads a file and packs pixels, so it does not belong in a frame loop.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "path", .kind = .string, .doc = "the image path, relative to the project root" },
        },
        .returns = &.{},
        .example =
        \\sprite.set_image(self, "assets/sprites/player.png")
        ,
    },
    .{
        .name = "actor.entity_bits",
        .module = "actor",
        .signature = "actor.entity_bits(self) -> number",
        .summary = "This actor's handle as a number. The handle is what a signal payload carries: the physics publishes the entities involved in a collision, and a script matches them against its own with this number.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "the actor's handle" },
        },
        .example =
        \\function M:start()
        \\  self.bits = actor.entity_bits(self)
        \\end
        \\function M:on_signal(name, payload)
        \\  if name == "collision" and payload.self == self.bits then
        \\    -- this contact is about ME
        \\  end
        \\end
        ,
    },
    .{
        .name = "actor.from_entity",
        .module = "actor",
        .signature = "actor.from_entity(bits) -> actor|nil",
        .summary = "The actor a handle names, built on demand. The inverse of `actor.entity_bits`: the result can be passed to every other `actor.*` function. Nil when the handle names no live entity.",
        .params = &.{
            .{ .name = "bits", .kind = .number, .doc = "an entity handle" },
        },
        .returns = &.{
            .{ .kind = .actor, .doc = "the actor, or nil when the handle is dead" },
        },
        .example =
        \\local other = actor.from_entity(payload.other)
        \\if other then log.info(actor.get_name(other)) end
        ,
    },
    .{
        .name = "actor.spawn",
        .module = "actor",
        .signature = "actor.spawn(x, y, opts?) -> actor",
        .summary = "Creates an actor at a position. The new actor carries a `Transform` there, and the options may give it a `name` (so `actor.find_by_name` can find it) and a `script` — the INDEX of a behavior in the project's `scripts { behavior \"...\" }` list, the same index a scene file's `Script {script: 2}` means. The behavior is attached and its `start` runs immediately, so a spawned actor is live on the same frame. It is a world operation and takes no `self`: a global script spawns actors too.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "the position x" },
            .{ .name = "y", .kind = .number, .doc = "the position y" },
            .{ .name = "opts", .kind = .table, .doc = "optional: name, script" },
        },
        .returns = &.{
            .{ .kind = .actor, .doc = "the new actor" },
        },
        .example =
        \\local coin = actor.spawn(100, 200, { name = "coin", script = 2 })
        ,
    },
    .{
        .name = "actor.spawn3d",
        .module = "actor",
        .signature = "actor.spawn3d(x, y, z, opts?) -> actor",
        .summary = "Creates an actor with a registered Transform3D at (x, y, z). `opts.camera` also attaches a Camera3D; `opts.name` and `opts.script` work as in `actor.spawn`. The component sets are reserved at boot so the frame never allocates.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "world x" },
            .{ .name = "y", .kind = .number, .doc = "world y" },
            .{ .name = "z", .kind = .number, .doc = "world z" },
            .{ .name = "opts", .kind = .table, .doc = "optional: name, camera, script" },
        },
        .returns = &.{.{ .kind = .actor, .doc = "the new actor" }},
        .example =
        \\local node = actor.spawn3d(10, 20, 30, { name = "camera3d", camera = true })
        \\local x, y, z = actor.get_position3d(node)
        ,
    },
    .{
        .name = "actor.set_velocity3d",
        .module = "actor",
        .signature = "actor.set_velocity3d(self, x, y, z)",
        .summary = "Sets the linear velocity of an actor with a registered Motion3D. The 3D physics system integrates it each fixed tick and resolves collisions.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number }, .{ .name = "y", .kind = .number }, .{ .name = "z", .kind = .number },
        },
        .example =
        \\self:set_velocity3d(3, 0, 0)
        ,
    },
    .{
        .name = "actor.get_velocity3d",
        .module = "actor",
        .signature = "actor.get_velocity3d(self) -> number, number, number",
        .summary = "Reads the live linear velocity of a Motion3D actor (after gravity and collision response).",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "x" }, .{ .kind = .number, .doc = "y" }, .{ .kind = .number, .doc = "z" },
        },
        .example =
        \\local vx, vy, vz = self:get_velocity3d()
        ,
    },
    .{
        .name = "actor.find_by_name",
        .module = "actor",
        .signature = "actor.find_by_name(name) -> actor|nil",
        .summary = "The actor with that name, or nil. A world query, so it takes no `self`. The names in a scene are unique — the loader uniquifies a duplicate — so there is exactly one answer.",
        .params = &.{
            .{ .name = "name", .kind = .string, .doc = "the actor's name" },
        },
        .returns = &.{
            .{ .kind = .actor, .doc = "the actor, or nil when there is none" },
        },
        .example =
        \\local player = actor.find_by_name("player")
        \\if player then actor.set_position(player, 0, 0) end
        ,
    },
    .{
        .name = "actor.destroy",
        .module = "actor",
        .signature = "actor.destroy(self) -> boolean",
        .summary = "Removes the actor from the world. The behavior's `on_destroy` runs FIRST, with the actor still alive, so a handler that reads its position sees the truth; then the solver body goes, then the entity. It takes an ACTOR, not only a `self`: a manager destroys the actors it owns.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "the actor to remove" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the actor was removed" },
        },
        .example =
        \\actor.destroy(coin)
        ,
    },
    .{
        .name = "sm.add_child_state",
        .module = "sm",
        .signature = "sm.add_child_state(self, parent, name, hooks?) -> boolean",
        .summary = "Declares a state as a CHILD of `parent`, which makes the parent COMPOUND: entering it enters the child's initial state, and the live state becomes a PATH — \"running/walk\". This is what turns sixteen flat states into three: \"idle\", \"moving\" (with \"walk\" and \"run\" under it) and \"dead\" are three states with a hierarchy, where flat they would be sixteen.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "parent", .kind = .string, .doc = "the state to nest under" },
            .{ .name = "name", .kind = .string, .doc = "the child state's name" },
            .{ .name = "hooks", .kind = .table, .doc = "optional: enter, update, exit" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the state was declared" },
        },
        .example =
        \\sm.add_state(self, "moving", { enter = function(self) end })
        \\sm.add_child_state(self, "moving", "walk", { enter = function(self) end })
        \\sm.add_child_state(self, "moving", "run", { enter = function(self) end })
        ,
    },
    .{
        .name = "sm.path",
        .module = "sm",
        .signature = "sm.path(self) -> string",
        .summary = "The live state path, joined with \"/\". \"running/walk\" for a compound state with an active child, and just \"idle\" for a flat one.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
        },
        .returns = &.{
            .{ .kind = .string, .doc = "the state path" },
        },
        .example =
        \\if sm.path(self) == "moving/run" then ... end
        ,
    },
    .{
        .name = "ai.pathfind",
        .module = "ai",
        .signature = "ai.pathfind(x1, y1, x2, y2) -> table",
        .summary = "A path across the level, as waypoints. The waypoints are the navigation grid's CELL CENTRES, so a walker that steers towards them stays on walkable ground. The path excludes the start and includes the goal; an empty table means \"no path\". The grid is a uniform one rastered from the level's colliders, so the path knows about walls — and not about ledges, or gaps narrower than a cell.",
        .params = &.{
            .{ .name = "x1", .kind = .number, .doc = "the start x" },
            .{ .name = "y1", .kind = .number, .doc = "the start y" },
            .{ .name = "x2", .kind = .number, .doc = "the goal x" },
            .{ .name = "y2", .kind = .number, .doc = "the goal y" },
        },
        .returns = &.{
            .{ .kind = .table, .doc = "the waypoints, each a table with x and y" },
        },
        .example =
        \\local path = ai.pathfind(x, y, 900, 300)
        \\if #path > 0 then self:walk_towards(path[1]) end
        ,
    },
    .{
        .name = "ai.is_walkable",
        .module = "ai",
        .signature = "ai.is_walkable(x, y) -> boolean",
        .summary = "Whether an actor can stand at that position, according to the navigation grid.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "the position x" },
            .{ .name = "y", .kind = .number, .doc = "the position y" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the cell is walkable" },
        },
        .example =
        \\if not ai.is_walkable(x + 32, y) then self:turn_around() end
        ,
    },
    .{
        .name = "ai.rebuild",
        .module = "ai",
        .signature = "ai.rebuild() -> boolean",
        .summary = "Rasterizes the navigation grid again. The grid is a snapshot of the level, so a level that changed — a door opened, a wall fell — needs a new one. It is a LOAD-TIME operation: it allocates, and the frame does not.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the grid was rebuilt" },
        },
        .example =
        \\ai.rebuild()   -- the door opened
        ,
    },
    .{
        .name = "ai.cell_size",
        .module = "ai",
        .signature = "ai.cell_size() -> number",
        .summary = "The navigation grid's cell size, in world units. A cell should be about the size of an actor: smaller and the grid gets huge, bigger and the paths get ragged.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "the cell size in world units" },
        },
        .example =
        \\local step = ai.cell_size()
        ,
    },
    .{
        .name = "save.save",
        .module = "save",
        .signature = "save.save(slot, opts?) -> boolean",
        .summary = "Saves the game. `opts.only` names the actors to save, `opts.exclude` the ones to leave out, and `opts.password` encrypts the file — the key is DERIVED from the password, because a save encrypted with a key stored next to it is not encrypted. With neither list, every actor is saved.",
        .params = &.{
            .{ .name = "slot", .kind = .string, .doc = "the slot's name" },
            .{ .name = "opts", .kind = .table, .doc = "optional: only, exclude, password" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the save was written" },
        },
        .example =
        \\save.save("slot1", { only = { "player", "coins" }, password = "hunter2" })
        ,
    },
    .{
        .name = "save.load",
        .module = "save",
        .signature = "save.load(slot, opts?) -> boolean",
        .summary = "Loads a slot into the world, REPLACING it — the same path a scene load takes, so everything wired to the world is re-established. With an encrypted save, `opts.password` is required.",
        .params = &.{
            .{ .name = "slot", .kind = .string, .doc = "the slot's name" },
            .{ .name = "opts", .kind = .table, .doc = "optional: password" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the save was loaded" },
        },
        .example =
        \\save.load("slot1", { password = "hunter2" })
        ,
    },
    .{
        .name = "save.list",
        .module = "save",
        .signature = "save.list() -> table",
        .summary = "The slots on disk, each a table with `name`, `encrypted` and `size`.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .table, .doc = "the slots" },
        },
        .example =
        \\for _, slot in ipairs(save.list()) do print(slot.name) end
        ,
    },
    .{
        .name = "save.delete",
        .module = "save",
        .signature = "save.delete(slot) -> boolean",
        .summary = "Removes a slot.",
        .params = &.{
            .{ .name = "slot", .kind = .string, .doc = "the slot's name" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the slot was removed" },
        },
        .example =
        \\save.delete("slot1")
        ,
    },
    .{
        .name = "save.exists",
        .module = "save",
        .signature = "save.exists(slot) -> boolean",
        .summary = "Whether a slot exists on disk.",
        .params = &.{
            .{ .name = "slot", .kind = .string, .doc = "the slot's name" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the slot is there" },
        },
        .example =
        \\if save.exists("slot1") then save.load("slot1") end
        ,
    },
    .{
        .name = "physics.debug_draw",
        .module = "physics",
        .signature = "physics.debug_draw(enabled?) -> boolean",
        .summary = "Whether the physics overlay is drawn. With no argument it TOGGLES. The overlay shows the bodies, the sensors and the contacts, which is the only way to see what the solver actually did.",
        .params = &.{
            .{ .name = "enabled", .kind = .boolean, .doc = "optional: true or false" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "whether it is on" },
        },
        .example =
        \\\\physics.debug_draw(true)
        ,
    },
    .{
        .name = "physics.debug_flags",
        .module = "physics",
        .signature = "physics.debug_flags() -> table",
        .summary = "The overlay's flags, by name: each one is true or false. The names are `solid_static`, `solid_kinematic`, `solid_dynamic`, `sensor_shapes`, `one_way_shapes`, `tilemap_shapes`, `shape_aabbs`, `contacts` and `center_of_mass`.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .table, .doc = "the flags" },
        },
        .example =
        \\\\for name, on in pairs(physics.debug_flags()) do print(name, on) end
        ,
    },
    .{
        .name = "physics.debug_set",
        .module = "physics",
        .signature = "physics.debug_set(name, on) -> boolean",
        .summary = "Turns one overlay flag on or off, by NAME. False when the name is not a flag. A script sets a flag by name and not by number: the numbers are a bitmask an implementation detail.",
        .params = &.{
            .{ .name = "name", .kind = .string, .doc = "the flag's name" },
            .{ .name = "on", .kind = .boolean, .doc = "true or false" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the flag exists" },
        },
        .example =
        \\\\physics.debug_set("contacts", true)
        ,
    },
    .{
        .name = "physics.debug_colors",
        .module = "physics",
        .signature = "physics.debug_colors(table?) -> table",
        .summary = "The overlay's colours, by name (0..255 per channel). With a table it SETS them; without one it returns them.",
        .params = &.{
            .{ .name = "table", .kind = .table, .doc = "optional: the colours to set" },
        },
        .returns = &.{
            .{ .kind = .table, .doc = "the colours" },
        },
        .example =
        \\\\physics.debug_colors({ contact = { r = 255, g = 0, b = 255, a = 255 } })
        ,
    },
    .{
        .name = "tilemap.set_tileset",
        .module = "tilemap",
        .signature = "tilemap.set_tileset(self, tileset_guid) -> nil",
        .summary = "Which TileSet this layer draws from. The GUID is the asset's identity as the registry prints it (`asset_0123456789abcdef`).",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "tileset_guid", .kind = .string, .doc = "the asset's GUID" },
        },
        .returns = &.{},
        .example =
        \\\\tilemap.set_tileset(self, "asset_0123456789abcdef")
        ,
    },
    .{
        .name = "tilemap.set_tile",
        .module = "tilemap",
        .signature = "tilemap.set_tile(self, tile_x, tile_y, atlas_index, flip_x?, flip_y?) -> nil",
        .summary = "Sets a single tile. The atlas index 0 is the EMPTY tile — setting it clears the tile.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "tile_x", .kind = .number, .doc = "the tile's column" },
            .{ .name = "tile_y", .kind = .number, .doc = "the tile's row" },
            .{ .name = "atlas_index", .kind = .number, .doc = "the tile's index in the atlas page" },
            .{ .name = "flip_x", .kind = .boolean, .doc = "optional: mirror it horizontally" },
            .{ .name = "flip_y", .kind = .boolean, .doc = "optional: mirror it vertically" },
        },
        .returns = &.{},
        .example =
        \\\\tilemap.set_tile(self, 3, 5, 12)
        ,
    },
    .{
        .name = "tilemap.get_tile",
        .module = "tilemap",
        .signature = "tilemap.get_tile(self, tile_x, tile_y) -> atlas_index, flip_x, flip_y",
        .summary = "The tile at a position, or NIL when there is none. An empty tile is no tile: a script that asks \"is there a tile here?\" should not have to compare the index with zero.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "tile_x", .kind = .number, .doc = "the tile's column" },
            .{ .name = "tile_y", .kind = .number, .doc = "the tile's row" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "the atlas index" },
            .{ .kind = .boolean, .doc = "flipped horizontally" },
            .{ .kind = .boolean, .doc = "flipped vertically" },
        },
        .example =
        \\\\local t = tilemap.get_tile(self, 3, 5)
        \\\\if t then print(t) end
        ,
    },
    .{
        .name = "tilemap.fill_rect",
        .module = "tilemap",
        .signature = "tilemap.fill_rect(self, x1, y1, x2, y2, atlas_index) -> nil",
        .summary = "Fills a rectangle of tiles, inclusive on both ends. The corners may be given in any order.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "x1", .kind = .number, .doc = "the first column" },
            .{ .name = "y1", .kind = .number, .doc = "the first row" },
            .{ .name = "x2", .kind = .number, .doc = "the last column" },
            .{ .name = "y2", .kind = .number, .doc = "the last row" },
            .{ .name = "atlas_index", .kind = .number, .doc = "the tile to fill with" },
        },
        .returns = &.{},
        .example =
        \\\\tilemap.fill_rect(self, 0, 10, 40, 12, 3)
        ,
    },
    .{
        .name = "tilemap.clear",
        .module = "tilemap",
        .signature = "tilemap.clear(self) -> nil",
        .summary = "Empties the layer. The chunks stay and their tiles go: the chunks are a pool, and a pool that frees on every clear is a pool that allocates on every clear.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
        },
        .returns = &.{},
        .example =
        \\\\tilemap.clear(self)
        ,
    },
    .{
        .name = "tilemap.set_layer",
        .module = "tilemap",
        .signature = "tilemap.set_layer(self, layer) -> nil",
        .summary = "The render layer — the draw order. Lower draws first.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "layer", .kind = .number, .doc = "the layer" },
        },
        .returns = &.{},
        .example =
        \\\\tilemap.set_layer(self, 1)
        ,
    },
    .{
        .name = "tilemap.set_tile_size",
        .module = "tilemap",
        .signature = "tilemap.set_tile_size(self, size) -> nil",
        .summary = "The tile's size in world units. It is a MEASUREMENT of the layer, and it is what the tiles are placed with: change it and the level moves.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "size", .kind = .number, .doc = "the size in world units" },
        },
        .returns = &.{},
        .example =
        \\\\tilemap.set_tile_size(self, 16)
        ,
    },
    .{
        .name = "tilemap.set_atlas",
        .module = "tilemap",
        .signature = "tilemap.set_atlas(self, slot, tiles_per_row, tile_count) -> nil",
        .summary = "The atlas page the tiles sample, and its grid. The UV of a tile is its index in that grid.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "slot", .kind = .number, .doc = "the atlas page" },
            .{ .name = "tiles_per_row", .kind = .number, .doc = "the tiles in one row of the page" },
            .{ .name = "tile_count", .kind = .number, .doc = "how many tiles the page has" },
        },
        .returns = &.{},
        .example =
        \\\\tilemap.set_atlas(self, 0, 8, 64)
        ,
    },
    .{
        .name = "tilemap.set_physics_enabled",
        .module = "tilemap",
        .signature = "tilemap.set_physics_enabled(self, enabled) -> nil",
        .summary = "Whether this layer collides. A layer that collides becomes a floor the actors stand on.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "enabled", .kind = .boolean, .doc = "true or false" },
        },
        .returns = &.{},
        .example =
        \\\\tilemap.set_physics_enabled(self, true)
        ,
    },
    .{
        .name = "tilemap.get_chunk_bounds",
        .module = "tilemap",
        .signature = "tilemap.get_chunk_bounds(self, cx, cy) -> min_x, min_y, max_x, max_y",
        .summary = "The world bounds of a chunk. A chunk is 16x16 tiles.",
        .params = &.{
            .{ .name = "self", .kind = .actor, .doc = "" },
            .{ .name = "cx", .kind = .number, .doc = "the chunk's column" },
            .{ .name = "cy", .kind = .number, .doc = "the chunk's row" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "the minimum x" },
            .{ .kind = .number, .doc = "the minimum y" },
            .{ .kind = .number, .doc = "the maximum x" },
            .{ .kind = .number, .doc = "the maximum y" },
        },
        .example =
        \\\\local x1, y1, x2, y2 = tilemap.get_chunk_bounds(self, 0, 0)
        ,
    },
    .{
        .name = "tween.to",
        .module = "tween",
        .signature = "tween.to(self, property, value, duration, opts) -> number",
        .summary = "Animates a component property of this actor towards a value. Returns a handle: a number that identifies the tween until it finishes. The property is a component field, optionally with a sub-field: \"position\", \"position.x\", \"rotation\", \"scale\", \"tint\", \"tint.a\", \"color\", \"energy\", \"radius\", \"value\", \"duration\".",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "property", .kind = .string, .doc = "the property to drive, e.g. \"position.x\"" },
            .{ .name = "value", .kind = .any, .doc = "the target: a number, or a table for a vector or a colour" },
            .{ .name = "duration", .kind = .number, .doc = "seconds" },
            .{ .name = "opts", .kind = .table, .doc = "optional: easing, delay, repeat, yoyo, hold, on_complete" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "the tween handle; 0 when it could not be created" },
        },
        .example =
        \\tween.to(self, "position.x", 100, 0.5, { easing = "out_back" })
        \\tween.to(self, "tint.a", 0, 0.3, { on_complete = function(self) actor.set_visible(self, false) end })
        ,
    },
    .{
        .name = "tween.chain",
        .module = "tween",
        .signature = "tween.chain(parent, child) -> boolean",
        .summary = "The child tween starts when the parent finishes. The child is parked and reset to its start value, so chain it before it runs (or create it with `hold = true`) to avoid a visible jump.",
        .params = &.{
            .{ .name = "parent", .kind = .number, .doc = "the tween handle that runs first" },
            .{ .name = "child", .kind = .number, .doc = "the tween handle that waits" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the chain was made" },
        },
        .example =
        \\local move = tween.to(self, "position.x", 100, 1.0)
        \\local fade = tween.to(self, "tint.a", 0, 0.5, { hold = true })
        \\tween.chain(move, fade)
        ,
    },
    .{
        .name = "tween.start",
        .module = "tween",
        .signature = "tween.start(handle) -> boolean",
        .summary = "Releases a parked tween: it starts now. A tween created with `hold = true` waits until it is released or chained.",
        .params = &.{
            .{ .name = "handle", .kind = .number, .doc = "the tween handle" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when the tween was released" },
        },
        .example =
        \\local h = tween.to(self, "alpha", 0, 0.5, { hold = true })
        \\tween.start(h)
        ,
    },
    .{
        .name = "tween.kill",
        .module = "tween",
        .signature = "tween.kill(handle) -> boolean",
        .summary = "Stops a tween where it is. The property keeps the value it had, and the completion callback does NOT run: a killed tween was cancelled, not finished.",
        .params = &.{
            .{ .name = "handle", .kind = .number, .doc = "the tween handle" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true when a tween was stopped" },
        },
        .example =
        \\tween.kill(self.tween_handle)
        ,
    },
    .{
        .name = "tween.kill_entity",
        .module = "tween",
        .signature = "tween.kill_entity(self) -> number",
        .summary = "Stops every tween driving this actor. The count of stopped tweens comes back.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "how many tweens were stopped" },
        },
        .example =
        \\tween.kill_entity(self)   -- the actor is being despawned
        ,
    },
    .{
        .name = "tween.kill_all",
        .module = "tween",
        .signature = "tween.kill_all() -> number",
        .summary = "Stops every tween in the game. The count of tweens still running comes back.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "how many tweens are still running" },
        },
        .example =
        \\tween.kill_all()   -- changing level
        ,
    },
    .{
        .name = "tween.is_alive",
        .module = "tween",
        .signature = "tween.is_alive(handle) -> boolean",
        .summary = "True while the tween is running. False once it finished, was killed, or never existed.",
        .params = &.{
            .{ .name = "handle", .kind = .number, .doc = "the tween handle" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "true while the tween runs" },
        },
        .example =
        \\if tween.is_alive(self.h) then tween.kill(self.h) end
        ,
    },
    .{
        .name = "tween.count",
        .module = "tween",
        .signature = "tween.count() -> number",
        .summary = "How many tweens are running right now.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "the number of live tweens" },
        },
        .example =
        \\if tween.count() > 50 then print("too many tweens") end
        ,
    },
    .{
        .name = "tween.time_scale",
        .module = "tween",
        .signature = "tween.time_scale() -> number",
        .summary = "The global tween speed. 1 is normal, 0 freezes every tween. It moves the ANIMATIONS, not the world: the world's speed is `time.scale`.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .number, .doc = "the global tween scale" },
        },
        .example =
        \\tween.set_time_scale(0.25)   -- everything animates in slow motion
        ,
    },
    .{
        .name = "tween.set_time_scale",
        .module = "tween",
        .signature = "tween.set_time_scale(s)",
        .summary = "Sets the global tween speed. Clamped to [0, 100]; a negative speed would run the animations backwards.",
        .params = &.{
            .{ .name = "s", .kind = .number, .doc = "0 freezes the tweens, 0.5 halves them, 2 doubles them" },
        },
        .returns = &.{},
        .example =
        \\tween.set_time_scale(0.5)
        ,
    },
    .{
        .name = "tween.properties",
        .module = "tween",
        .signature = "tween.properties() -> table",
        .summary = "Every property a tween can drive, as an array of names. The list is here so a script can discover what is tweenable without the documentation being the only source.",
        .params = &.{},
        .returns = &.{
            .{ .kind = .table, .doc = "the list of tweenable property names" },
        },
        .example =
        \\for _, name in ipairs(tween.properties()) do print(name) end
        ,
    },
    .{
        .name = "actor.set_linear_velocity",
        .module = "actor",
        .signature = "actor.set_linear_velocity(self, vx, vy)",
        .summary = "Sets the velocity outright. Leaves the angular velocity alone.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "vx", .kind = .number, .doc = "velocity x in units/second" },
            .{ .name = "vy", .kind = .number, .doc = "velocity y in units/second" },
        },
        .returns = &.{},
        .example =
        \\-- a conveyor belt, or a knockback
        \\actor.set_linear_velocity(self, 0, -120)
        ,
    },
    .{
        .name = "actor.get_physics",
        .module = "actor",
        .signature = "actor.get_physics(self) -> number, number, number, boolean, boolean",
        .summary = "Every live physics option of this actor in one call: gravity scale, linear damping, angular damping, fixed rotation, bullet.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "gravity scale" },
            .{ .kind = .number, .doc = "linear damping" },
            .{ .kind = .number, .doc = "angular damping" },
            .{ .kind = .boolean, .doc = "rotation locked" },
            .{ .kind = .boolean, .doc = "continuous collision" },
        },
        .example =
        \\local g, ld, ad, locked, bullet = actor.get_physics(self)
        ,
    },
    .{
        .name = "actor.set_gravity_scale",
        .module = "actor",
        .signature = "actor.set_gravity_scale(self, scale)",
        .summary = "Per-actor gravity. 0 floats, 1 is the world default, 2 falls twice as fast. Synced to the solver only when it changes, so a sleeping pile stays asleep.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "scale", .kind = .number, .doc = "0..10" },
        },
        .returns = &.{},
        .example =
        \\actor.set_gravity_scale(self, 0.4)  -- slow, floaty jump
        ,
    },
    .{
        .name = "actor.set_damping",
        .module = "actor",
        .signature = "actor.set_damping(self, linear, angular)",
        .summary = "Air/water drag and spin drag. Unlike creation-time-only fields, these reach a live body on the next physics sync.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "linear", .kind = .number, .doc = "0..100" },
            .{ .name = "angular", .kind = .number, .doc = "0..100" },
        },
        .returns = &.{},
        .example =
        \\actor.set_damping(self, 2.5, 8)  -- underwater feel
        ,
    },
    .{
        .name = "actor.set_fixed_rotation",
        .module = "actor",
        .signature = "actor.set_fixed_rotation(self, enabled)",
        .summary = "Lock or unlock this body's rotation at runtime — a character that must not tip over.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "enabled", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\actor.set_fixed_rotation(self, true)
        ,
    },
    .{
        .name = "actor.set_bullet",
        .module = "actor",
        .signature = "actor.set_bullet(self, enabled)",
        .summary = "Continuous collision for a fast actor, so it cannot tunnel through a thin wall.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "enabled", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\actor.set_bullet(self, true)  -- a projectile
        ,
    },
    .{
        .name = "actor.set_awake",
        .module = "actor",
        .signature = "actor.set_awake(self, awake)",
        .summary = "Wake or sleep a body. Sleep state lives in the solver, not in the component, so this is the one physics option that takes no component field.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "awake", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\actor.set_awake(self, true)  -- a sleeping enemy heard the player
        ,
    },
    .{
        .name = "actor.get_linear_velocity",
        .module = "actor",
        .signature = "actor.get_linear_velocity(self) -> number, number",
        .summary = "The velocity the solver has for this actor, as `vx, vy`.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "velocity x in units/second" },
            .{ .kind = .number, .doc = "velocity y in units/second" },
        },
        .example =
        \\local vx, vy = actor.get_linear_velocity(self)
        \\self.speed = math.sqrt(vx * vx + vy * vy)
        ,
    },
    .{
        .name = "actor.apply_impulse",
        .module = "actor",
        .signature = "actor.apply_impulse(self, ix, iy)",
        .summary = "An instantaneous push at the centre of mass. Wakes a sleeping actor.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "ix", .kind = .number, .doc = "impulse x (mass * units/second)" },
            .{ .name = "iy", .kind = .number, .doc = "impulse y (mass * units/second)" },
        },
        .returns = &.{},
        .example =
        \\if input.is_action_pressed("jump") and self.on_floor then
        \\  actor.apply_impulse(self, 0, -self.jump_impulse)
        \\end
        ,
    },
    .{
        .name = "actor.apply_impulse_at",
        .module = "actor",
        .signature = "actor.apply_impulse_at(self, ix, iy, px, py)",
        .summary = "An impulse at a world point: it can spin the actor as well as move it.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "ix", .kind = .number, .doc = "impulse x" },
            .{ .name = "iy", .kind = .number, .doc = "impulse y" },
            .{ .name = "px", .kind = .number, .doc = "world x of the point of application" },
            .{ .name = "py", .kind = .number, .doc = "world y of the point of application" },
        },
        .returns = &.{},
        .example =
        \\local px, py = actor.get_position(self)
        \\actor.apply_impulse_at(self, 0, -8, px + 4, py)
        ,
    },
    .{
        .name = "actor.apply_force",
        .module = "actor",
        .signature = "actor.apply_force(self, fx, fy)",
        .summary = "A force at the centre of mass for ONE fixed step; call every update for sustained thrust.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "fx", .kind = .number, .doc = "force x" },
            .{ .name = "fy", .kind = .number, .doc = "force y" },
        },
        .returns = &.{},
        .example =
        \\actor.apply_force(self, 0, -actor.get_mass(self) * 1200)
        ,
    },
    .{
        .name = "actor.apply_force_at",
        .module = "actor",
        .signature = "actor.apply_force_at(self, fx, fy, px, py)",
        .summary = "A force at a world point for ONE fixed step; off-centre forces produce torque.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "fx", .kind = .number, .doc = "force x" },
            .{ .name = "fy", .kind = .number, .doc = "force y" },
            .{ .name = "px", .kind = .number, .doc = "world x of the application point" },
            .{ .name = "py", .kind = .number, .doc = "world y of the application point" },
        },
        .returns = &.{},
        .example =
        \\local x, y = actor.get_position(self)
        \\actor.apply_force_at(self, 200, 0, x, y + 8)
        ,
    },
    .{
        .name = "actor.apply_torque",
        .module = "actor",
        .signature = "actor.apply_torque(self, torque)",
        .summary = "Applies torque for ONE fixed step; positive turns clockwise on screen.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "torque", .kind = .number, .doc = "torque about the centre of mass" },
        },
        .returns = &.{},
        .example =
        \\actor.apply_torque(self, self.spin * dt)
        ,
    },
    .{
        .name = "actor.get_angular_velocity",
        .module = "actor",
        .signature = "actor.get_angular_velocity(self) -> number",
        .summary = "Angular velocity in radians per second, read from the solver after the last step.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .number, .doc = "radians per second" }},
        .example =
        \\if math.abs(actor.get_angular_velocity(self)) < 0.01 then self.spinning = false end
        ,
    },
    .{
        .name = "actor.set_angular_velocity",
        .module = "actor",
        .signature = "actor.set_angular_velocity(self, radians)",
        .summary = "Sets angular velocity through the component, so the next step keeps it.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "radians", .kind = .number, .doc = "angular velocity in radians per second" },
        },
        .returns = &.{},
        .example =
        \\actor.set_angular_velocity(self, math.tau * 2)
        ,
    },
    .{
        .name = "actor.get_gravity_scale",
        .module = "actor",
        .signature = "actor.get_gravity_scale(self) -> number",
        .summary = "Reads the actor's gravity scale (0 floats, 1 is normal).",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .number, .doc = "gravity scale" }},
        .example =
        \\if actor.get_gravity_scale(self) == 0 then self.floating = true end
        ,
    },
    .{
        .name = "actor.get_mass",
        .module = "actor",
        .signature = "actor.get_mass(self) -> number",
        .summary = "The solver's mass, so a script can scale a force by the body it pushes.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .number, .doc = "mass in engine units" }},
        .example =
        \\local push = actor.get_mass(self) * 20
        \\actor.apply_force(self, push, 0)
        ,
    },
    .{
        .name = "actor.is_awake",
        .module = "actor",
        .signature = "actor.is_awake(self) -> boolean",
        .summary = "False once the body has stopped moving and the solver may put it to sleep.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .boolean, .doc = "true while the body is still moving" }},
        .example =
        \\-- an actor asleep on a ledge must still be able to jump
        \\if input.is_action_pressed("jump") and not actor.is_awake(self) then
        \\  actor.apply_impulse(self, 0, -self.jump_impulse)
        \\end
        ,
    },

    // ── math: the scalar set ───────────────────────────────────────────────
    .{
        .name = "math.clamp",
        .module = "math",
        .signature = "math.clamp(v, lo, hi) -> number",
        .summary = "Clamps `v` into the range `[lo, hi]`.",
        .params = &.{
            .{ .name = "v", .kind = .number, .doc = "value to clamp" },
            .{ .name = "lo", .kind = .number, .doc = "minimum allowed value" },
            .{ .name = "hi", .kind = .number, .doc = "maximum allowed value" },
        },
        .returns = &.{.{ .kind = .number, .doc = "`v` constrained to [lo, hi]" }},
        .example =
        \\self.hp = math.clamp(self.hp - damage, 0, self.max_hp)
        ,
    },
    .{
        .name = "math.min",
        .module = "math",
        .signature = "math.min(a, b) -> number",
        .summary = "The smaller of two numbers.",
        .params = &.{ .{ .name = "a", .kind = .number }, .{ .name = "b", .kind = .number } },
        .returns = &.{.{ .kind = .number, .doc = "the lesser of `a` and `b`" }},
        .example =
        \\local steps = math.min(self.queue_len, 4)
        ,
    },
    .{
        .name = "math.max",
        .module = "math",
        .signature = "math.max(a, b) -> number",
        .summary = "The larger of two numbers.",
        .params = &.{ .{ .name = "a", .kind = .number }, .{ .name = "b", .kind = .number } },
        .returns = &.{.{ .kind = .number, .doc = "the greater of `a` and `b`" }},
        .example =
        \\local scale = math.max(1, self.level * 0.5)
        ,
    },
    .{
        .name = "math.abs",
        .module = "math",
        .signature = "math.abs(v) -> number",
        .summary = "Absolute value: the distance from zero, always >= 0.",
        .params = &.{.{ .name = "v", .kind = .number, .doc = "any number; the sign is discarded" }},
        .returns = &.{.{ .kind = .number, .doc = "`v` without its sign" }},
        .example =
        \\local overshoot = math.abs(self.best - self.time)
        ,
    },
    .{
        .name = "math.sign",
        .module = "math",
        .signature = "math.sign(v) -> number",
        .summary = "The sign of `v`: -1, 0 or +1 (zero maps to 0, not +1).",
        .params = &.{.{ .name = "v", .kind = .number }},
        .returns = &.{.{ .kind = .number, .doc = "-1, 0 or +1" }},
        .example =
        \\actor.move_by(self, math.sign(self.vx) * 10, 0)
        ,
    },
    .{
        .name = "math.floor",
        .module = "math",
        .signature = "math.floor(v) -> number",
        .summary = "Largest integer not greater than `v`.",
        .params = &.{.{ .name = "v", .kind = .number }},
        .returns = &.{.{ .kind = .integer, .doc = "the integral float floor of `v`" }},
        .example =
        \\self.row = math.floor(self.index / self.cols)
        ,
    },
    .{
        .name = "math.ceil",
        .module = "math",
        .signature = "math.ceil(v) -> number",
        .summary = "Smallest integer not less than `v`.",
        .params = &.{.{ .name = "v", .kind = .number }},
        .returns = &.{.{ .kind = .integer, .doc = "the integral float ceil of `v`" }},
        .example =
        \\local pages = math.ceil(self.items / self.per_page)
        ,
    },
    .{
        .name = "math.round",
        .module = "math",
        .signature = "math.round(v) -> number",
        .summary = "Nearest integer, halves away from zero (not banker's rounding).",
        .params = &.{.{ .name = "v", .kind = .number, .doc = "any finite number" }},
        .returns = &.{.{ .kind = .integer, .doc = "nearest integral float; .5 rounds away from zero" }},
        .example =
        \\log.info("score: " .. math.round(self.score))
        ,
    },
    .{
        .name = "math.fract",
        .module = "math",
        .signature = "math.fract(v) -> number",
        .summary = "Fractional part of `v`, always in [0, 1) regardless of sign.",
        .params = &.{.{ .name = "v", .kind = .number, .doc = "any number; the integer part is discarded" }},
        .returns = &.{.{ .kind = .number, .doc = "fractional part in [0, 1)" }},
        .example =
        \\local pulse = math.fract(self.t)   -- 0..1 sawtooth
        ,
    },
    .{
        .name = "math.sqrt",
        .module = "math",
        .signature = "math.sqrt(v) -> number",
        .summary = "Square root.",
        .params = &.{.{ .name = "v", .kind = .number, .doc = "non-negative value" }},
        .returns = &.{.{ .kind = .number, .doc = "the non-negative square root" }},
        .example =
        \\local speed = math.sqrt(self.vx * self.vx + self.vy * self.vy)
        ,
    },
    .{
        .name = "math.pow",
        .module = "math",
        .signature = "math.pow(base, exp) -> number",
        .summary = "`base` raised to `exp`.",
        .params = &.{
            .{ .name = "base", .kind = .number, .doc = "the base" },
            .{ .name = "exp", .kind = .number, .doc = "the exponent" },
        },
        .returns = &.{.{ .kind = .number, .doc = "base^exp" }},
        .example =
        \\local damage = 10 * math.pow(2, self.combo)
        ,
    },
    .{
        .name = "math.sin",
        .module = "math",
        .signature = "math.sin(radians) -> number",
        .summary = "Sine of an angle in radians.",
        .params = &.{.{ .name = "radians", .kind = .number, .doc = "angle in radians" }},
        .returns = &.{.{ .kind = .number, .doc = "sine of the angle, in [-1, 1]" }},
        .example =
        \\local bob = math.sin(self.t * 2) * 8
        ,
    },
    .{
        .name = "math.cos",
        .module = "math",
        .signature = "math.cos(radians) -> number",
        .summary = "Cosine of an angle in radians.",
        .params = &.{.{ .name = "radians", .kind = .number, .doc = "angle in radians" }},
        .returns = &.{.{ .kind = .number, .doc = "cosine of the angle, in [-1, 1]" }},
        .example =
        \\local phase = math.cos(self.t * 2)
        ,
    },
    .{
        .name = "math.atan2",
        .module = "math",
        .signature = "math.atan2(y, x) -> number",
        .summary = "Two-argument arctangent: the angle of the point (x, y).",
        .params = &.{
            .{ .name = "y", .kind = .number, .doc = "y component" },
            .{ .name = "x", .kind = .number, .doc = "x component" },
        },
        .returns = &.{.{ .kind = .number, .doc = "angle in radians, in (-pi, pi]" }},
        .example =
        \\local heading = math.atan2(dy, dx)
        ,
    },
    .{
        .name = "math.lerp",
        .module = "math",
        .signature = "math.lerp(a, b, t) -> number",
        .summary = "Linear blend: `a` at t=0, `b` at t=1.",
        .params = &.{
            .{ .name = "a", .kind = .number, .doc = "value at t=0" },
            .{ .name = "b", .kind = .number, .doc = "value at t=1" },
            .{ .name = "t", .kind = .number, .doc = "blend factor, usually 0..1" },
        },
        .returns = &.{.{ .kind = .number, .doc = "a*(1-t) + b*t" }},
        .example =
        \\self.charge = math.lerp(self.charge, 1, 0.1)
        ,
    },
    .{
        .name = "math.inverse_lerp",
        .module = "math",
        .signature = "math.inverse_lerp(a, b, v) -> number",
        .summary = "Where `v` falls between `a` and `b`, as 0..1 (can leave the range).",
        .params = &.{
            .{ .name = "a", .kind = .number, .doc = "start of the range" },
            .{ .name = "b", .kind = .number, .doc = "end of the range" },
            .{ .name = "v", .kind = .number, .doc = "value to locate within the range" },
        },
        .returns = &.{.{ .kind = .number, .doc = "0 at a, 1 at b; may go outside 0..1" }},
        .example =
        \\local progress = math.inverse_lerp(self.from_x, self.to_x, self.x)
        ,
    },
    .{
        .name = "math.remap",
        .module = "math",
        .signature = "math.remap(v, in_lo, in_hi, out_lo, out_hi) -> number",
        .summary = "Maps `v` from one range to another.",
        .params = &.{
            .{ .name = "v", .kind = .number, .doc = "value to remap" },
            .{ .name = "in_lo", .kind = .number, .doc = "input range minimum" },
            .{ .name = "in_hi", .kind = .number, .doc = "input range maximum" },
            .{ .name = "out_lo", .kind = .number, .doc = "output range minimum" },
            .{ .name = "out_hi", .kind = .number, .doc = "output range maximum" },
        },
        .returns = &.{.{ .kind = .number, .doc = "`v` mapped to the output range" }},
        .example =
        \\-- health 0..100 -> a bar's 0..200 pixel width
        \\self.bar_w = math.remap(self.hp, 0, 100, 0, 200)
        ,
    },
    .{
        .name = "math.smoothstep",
        .module = "math",
        .signature = "math.smoothstep(edge0, edge1, v) -> number",
        .summary = "Hermite ease: 0 below `edge0`, 1 above `edge1`, smooth between.",
        .params = &.{
            .{ .name = "edge0", .kind = .number, .doc = "lower edge of the transition" },
            .{ .name = "edge1", .kind = .number, .doc = "upper edge of the transition" },
            .{ .name = "v", .kind = .number, .doc = "value to evaluate" },
        },
        .returns = &.{.{ .kind = .number, .doc = "smooth 0..1 blend based on where `v` sits" }},
        .example =
        \\local glow = math.smoothstep(100, 400, self.dist)
        ,
    },
    .{
        .name = "math.step",
        .module = "math",
        .signature = "math.step(edge, v) -> number",
        .summary = "Hard threshold: 0 below `edge`, 1 at or above it.",
        .params = &.{
            .{ .name = "edge", .kind = .number, .doc = "threshold value" },
            .{ .name = "v", .kind = .number, .doc = "value to test" },
        },
        .returns = &.{.{ .kind = .number, .doc = "0 if v < edge, 1 otherwise" }},
        .example =
        \\self.lit = math.step(0.5, self.darkness)
        ,
    },
    .{
        .name = "math.move_toward",
        .module = "math",
        .signature = "math.move_toward(current, target, max_delta) -> number",
        .summary = "Moves `current` toward `target` by at most `max_delta` (never overshoots).",
        .params = &.{
            .{ .name = "current", .kind = .number, .doc = "starting value" },
            .{ .name = "target", .kind = .number, .doc = "value to move toward" },
            .{ .name = "max_delta", .kind = .number, .doc = "maximum step per frame" },
        },
        .returns = &.{.{ .kind = .number, .doc = "`current` moved toward `target`, clamped to max_delta" }},
        .example =
        \\self.x = math.move_toward(self.x, self.target_x, 200 * dt)
        ,
    },
    .{
        .name = "math.damp",
        .module = "math",
        .signature = "math.damp(a, b, rate, dt) -> number",
        .summary = "Frame-rate independent smoothing toward `b`; prefer it over a raw lerp.",
        .params = &.{
            .{ .name = "a", .kind = .number, .doc = "current value" },
            .{ .name = "b", .kind = .number, .doc = "target value" },
            .{ .name = "rate", .kind = .number, .doc = "time constant; larger is slower" },
            .{ .name = "dt", .kind = .number, .doc = "delta time in seconds" },
        },
        .returns = &.{.{ .kind = .number, .doc = "smoothed value between `a` and `b`" }},
        .example =
        \\self.x = math.damp(self.x, self.target_x, 8, dt)
        ,
    },
    .{
        .name = "math.wrap",
        .module = "math",
        .signature = "math.wrap(v, lo, hi) -> number",
        .summary = "Wraps `v` into `[lo, hi)` (a modulo with a live floor).",
        .params = &.{
            .{ .name = "v", .kind = .number, .doc = "value to wrap" },
            .{ .name = "lo", .kind = .number, .doc = "lower bound (inclusive)" },
            .{ .name = "hi", .kind = .number, .doc = "upper bound (exclusive)" },
        },
        .returns = &.{.{ .kind = .number, .doc = "`v` wrapped into [lo, hi)" }},
        .example =
        \\self.lap = self.lap + 1
        \\self.t = math.wrap(self.t, 0, 1)
        ,
    },
    .{
        .name = "math.pingpong",
        .module = "math",
        .signature = "math.pingpong(v, length) -> number",
        .summary = "Triangle wave bouncing between 0 and `length` (period 2*length).",
        .params = &.{
            .{ .name = "v", .kind = .number, .doc = "time or phase value" },
            .{ .name = "length", .kind = .number, .doc = "maximum value before bouncing back" },
        },
        .returns = &.{.{ .kind = .number, .doc = "triangle wave between 0 and length" }},
        .example =
        \\local sway = math.pingpong(self.t, 40)   -- 0..40..0..40
        ,
    },
    .{
        .name = "math.deg_to_rad",
        .module = "math",
        .signature = "math.deg_to_rad(degrees) -> number",
        .summary = "Degrees to radians.",
        .params = &.{.{ .name = "degrees", .kind = .number, .doc = "angle in degrees" }},
        .returns = &.{.{ .kind = .number, .doc = "the same angle in radians" }},
        .example =
        \\actor.set_rotation(self, math.deg_to_rad(45))
        ,
    },
    .{
        .name = "math.rad_to_deg",
        .module = "math",
        .signature = "math.rad_to_deg(radians) -> number",
        .summary = "Radians to degrees.",
        .params = &.{.{ .name = "radians", .kind = .number, .doc = "angle in radians" }},
        .returns = &.{.{ .kind = .number, .doc = "the same angle in degrees" }},
        .example =
        \\log.info("heading: " .. math.rad_to_deg(actor.get_rotation(self)))
        ,
    },
    .{
        .name = "math.is_close",
        .module = "math",
        .signature = "math.is_close(a, b, tolerance) -> boolean",
        .summary = "True when `a` and `b` differ by at most `tolerance`.",
        .params = &.{
            .{ .name = "a", .kind = .number, .doc = "first value" },
            .{ .name = "b", .kind = .number, .doc = "second value" },
            .{ .name = "tolerance", .kind = .number, .doc = "maximum acceptable difference" },
        },
        .returns = &.{.{ .kind = .boolean, .doc = "true when |a-b| <= tolerance" }},
        .example =
        \\if math.is_close(self.x, self.target_x, 0.01) then self.x = self.target_x end
        ,
    },

    .{
        .name = "math.tan",
        .module = "math",
        .signature = "math.tan(radians) -> number",
        .summary = "Tangent of an angle in radians.",
        .params = &.{.{ .name = "radians", .kind = .number, .doc = "angle in radians" }},
        .returns = &.{.{ .kind = .number, .doc = "tan(radians)" }},
        .example =
        \\local slope = math.tan(actor.get_rotation(self))
        ,
    },
    .{
        .name = "math.asin",
        .module = "math",
        .signature = "math.asin(v) -> number",
        .summary = "Inverse sine in radians. Input is clamped to [-1, 1], so float drift never yields NaN.",
        .params = &.{.{ .name = "v", .kind = .number, .doc = "sine value, normally in [-1, 1]" }},
        .returns = &.{.{ .kind = .number, .doc = "angle in [-π/2, π/2]" }},
        .example =
        \\local angle = math.asin(math.clamp(dot, -1, 1))
        ,
    },
    .{
        .name = "math.acos",
        .module = "math",
        .signature = "math.acos(v) -> number",
        .summary = "Inverse cosine in radians. Input is clamped to [-1, 1].",
        .params = &.{.{ .name = "v", .kind = .number, .doc = "cosine value, normally in [-1, 1]" }},
        .returns = &.{.{ .kind = .number, .doc = "angle in [0, π]" }},
        .example =
        \\local angle = math.acos(vec2.dot(a, b) / (vec2.length(a) * vec2.length(b)))
        ,
    },
    .{
        .name = "math.atan",
        .module = "math",
        .signature = "math.atan(v) -> number",
        .summary = "Inverse tangent in radians. For a direction use `math.atan2(y, x)` instead.",
        .params = &.{.{ .name = "v", .kind = .number, .doc = "tangent value" }},
        .returns = &.{.{ .kind = .number, .doc = "angle in [-π/2, π/2]" }},
        .example =
        \\local lean = math.atan(self.vx / self.speed)
        ,
    },
    .{
        .name = "math.angle_delta",
        .module = "math",
        .signature = "math.angle_delta(from, to) -> number",
        .summary = "Signed shortest turn between two angles, in [-π, π). 359°→1° is +2°, not -358°.",
        .params = &.{
            .{ .name = "from", .kind = .number, .doc = "starting angle in radians" },
            .{ .name = "to", .kind = .number, .doc = "target angle in radians" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the shortest signed difference in radians" }},
        .example =
        \\local turn = math.angle_delta(actor.get_rotation(self), target_angle)
        ,
    },
    .{
        .name = "math.lerp_angle",
        .module = "math",
        .signature = "math.lerp_angle(from, to, t) -> number",
        .summary = "Interpolates angles along the shortest arc, normalised to [-π, π).",
        .params = &.{
            .{ .name = "from", .kind = .number, .doc = "starting angle in radians" },
            .{ .name = "to", .kind = .number, .doc = "target angle in radians" },
            .{ .name = "t", .kind = .number, .doc = "0..1 progress" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the interpolated angle" }},
        .example =
        \\actor.set_rotation(self, math.lerp_angle(actor.get_rotation(self), target, 0.1))
        ,
    },
    .{
        .name = "math.approach_angle",
        .module = "math",
        .signature = "math.approach_angle(from, to, max_delta) -> number",
        .summary = "Moves an angle toward another by at most `max_delta` radians, the angular `move_toward`.",
        .params = &.{
            .{ .name = "from", .kind = .number, .doc = "current angle in radians" },
            .{ .name = "to", .kind = .number, .doc = "target angle in radians" },
            .{ .name = "max_delta", .kind = .number, .doc = "largest turn in radians this step" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the new angle" }},
        .example =
        \\local r = math.approach_angle(actor.get_rotation(self), target, 4 * dt)
        ,
    },
    .{
        .name = "math.snap",
        .module = "math",
        .signature = "math.snap(v, step) -> number",
        .summary = "Rounds to the nearest multiple of `step`. A non-positive step is a no-op.",
        .params = &.{
            .{ .name = "v", .kind = .number, .doc = "value to snap" },
            .{ .name = "step", .kind = .number, .doc = "grid size" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the snapped value" }},
        .example =
        \\local gx = math.snap(x, 16)
        ,
    },
    .{
        .name = "math.inverse_smoothstep",
        .module = "math",
        .signature = "math.inverse_smoothstep(edge0, edge1, v) -> number",
        .summary = "Inverse of `smoothstep`: the `t` that produced an eased value.",
        .params = &.{
            .{ .name = "edge0", .kind = .number, .doc = "lower edge" },
            .{ .name = "edge1", .kind = .number, .doc = "upper edge" },
            .{ .name = "v", .kind = .number, .doc = "eased value in [0, 1]" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the original progress in [0, 1]" }},
        .example =
        \\local t = math.inverse_smoothstep(0, 1, self.eased)
        ,
    },
    .{
        .name = "math.remap_clamped",
        .module = "math",
        .signature = "math.remap_clamped(v, in_lo, in_hi, out_lo, out_hi) -> number",
        .summary = "`remap` with the result clamped to the output range — safe for bar fills and colour channels.",
        .params = &.{
            .{ .name = "v", .kind = .number, .doc = "value to map" },
            .{ .name = "in_lo", .kind = .number, .doc = "lower input bound" },
            .{ .name = "in_hi", .kind = .number, .doc = "upper input bound" },
            .{ .name = "out_lo", .kind = .number, .doc = "lower output bound" },
            .{ .name = "out_hi", .kind = .number, .doc = "upper output bound" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the mapped, clamped value" }},
        .example =
        \\local fill = math.remap_clamped(hp, 0, 100, 0, 1)
        ,
    },
    .{
        .name = "math.bezier3",
        .module = "math",
        .signature = "math.bezier3(p0, p1, p2, p3, t) -> number",
        .summary = "Cubic Bézier in one dimension, from p0 to p3 through control points p1 and p2.",
        .params = &.{
            .{ .name = "p0", .kind = .number, .doc = "start value" },
            .{ .name = "p1", .kind = .number, .doc = "first control point" },
            .{ .name = "p2", .kind = .number, .doc = "second control point" },
            .{ .name = "p3", .kind = .number, .doc = "end value" },
            .{ .name = "t", .kind = .number, .doc = "0..1 progress" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the value on the curve" }},
        .example =
        \\local y = math.bezier3(0, 0, 100, 100, self.t)
        ,
    },
    .{
        .name = "math.catmull_rom",
        .module = "math",
        .signature = "math.catmull_rom(p0, p1, p2, p3, t) -> number",
        .summary = "Catmull-Rom spline through p1 and p2, with p0/p3 supplying the tangents.",
        .params = &.{
            .{ .name = "p0", .kind = .number, .doc = "point before the segment" },
            .{ .name = "p1", .kind = .number, .doc = "segment start" },
            .{ .name = "p2", .kind = .number, .doc = "segment end" },
            .{ .name = "p3", .kind = .number, .doc = "point after the segment" },
            .{ .name = "t", .kind = .number, .doc = "0..1 progress between p1 and p2" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the interpolated value" }},
        .example =
        \\local cam_y = math.catmull_rom(p0, p1, p2, p3, self.t)
        ,
    },

    // ── actor: the registered 3D components ────────────────────────────────
    .{
        .name = "actor.get_position3d",
        .module = "actor",
        .signature = "actor.get_position3d(self) -> number, number, number",
        .summary = "World-space x, y, z of this actor's registered Transform3D; zero triple when it has none.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "x" }, .{ .kind = .number, .doc = "y" }, .{ .kind = .number, .doc = "z" },
        },
        .example =
        \\local x, y, z = self:get_position3d()
        ,
    },
    .{
        .name = "actor.set_position3d",
        .module = "actor",
        .signature = "actor.set_position3d(self, x, y, z)",
        .summary = "Writes x, y, z into this actor's Transform3D. No-op when the component is absent.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number }, .{ .name = "y", .kind = .number }, .{ .name = "z", .kind = .number },
        },
        .example =
        \\self:set_position3d(10, 20, 30)
        ,
    },
    .{
        .name = "actor.get_camera3d",
        .module = "actor",
        .signature = "actor.get_camera3d(self) -> number, number, number, number",
        .summary = "Reads fov, aspect, near and far from this actor's registered Camera3D.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "fov_y" }, .{ .kind = .number, .doc = "aspect" },
            .{ .kind = .number, .doc = "near" }, .{ .kind = .number, .doc = "far" },
        },
        .example =
        \\local fov, aspect, near, far = self:get_camera3d()
        ,
    },
    .{
        .name = "actor.set_camera3d",
        .module = "actor",
        .signature = "actor.set_camera3d(self, fov_y, aspect, near, far)",
        .summary = "Configures this actor's Camera3D as a perspective lens. No-op when the component is absent.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "fov_y", .kind = .number }, .{ .name = "aspect", .kind = .number },
            .{ .name = "near", .kind = .number }, .{ .name = "far", .kind = .number },
        },
        .example =
        \\self:set_camera3d(1.2, 16 / 9, 0.1, 500)
        ,
    },

    // ── vec2: the spatial set ──────────────────────────────────────────────
    .{
        .name = "vec2.new",
        .module = "vec2",
        .signature = "vec2.new(x, y) -> Vec2",
        .summary = "Builds a vector table. Allocates: use it for state, not inside a hot loop.",
        .params = &.{
            .{ .name = "x", .kind = .number, .default = "0" },
            .{ .name = "y", .kind = .number, .default = "0" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "a table with `x` and `y` fields" }},
        .example =
        \\self.target = vec2.new(100, 200)
        ,
    },
    .{
        .name = "vec2.to_vec",
        .module = "vec2",
        .signature = "vec2.to_vec(x, y) -> Vec2",
        .summary = "The width-explicit constructor: identical to `vec2.new`, spelled for clarity.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "x component" },
            .{ .name = "y", .kind = .number, .doc = "y component" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "a table with `x` and `y` fields" }},
        .example =
        \\local forward = vec2.to_vec(math.cos(a), math.sin(a))
        ,
    },
    .{
        .name = "vec2.dist",
        .module = "vec2",
        .signature = "vec2.dist(ax, ay, bx, by) -> number",
        .summary = "Distance between two points. Accepts either four numbers or two Vec2 tables.",
        .params = &.{
            .{ .name = "ax", .kind = .number, .doc = "first point x (or a Vec2 table)" },
            .{ .name = "ay", .kind = .number, .doc = "first point y (or a Vec2 table)" },
            .{ .name = "bx", .kind = .number, .doc = "second point x (or a Vec2 table)" },
            .{ .name = "by", .kind = .number, .doc = "second point y (or a Vec2 table)" },
        },
        .returns = &.{.{ .kind = .number, .doc = "distance" }},
        .example =
        \\local d = vec2.dist(self.x, self.y, other_x, other_y)
        \\-- or, with tables:
        \\local d2 = vec2.dist(self.pos, other.pos)
        ,
    },
    .{
        .name = "vec2.dist_sq",
        .module = "vec2",
        .signature = "vec2.dist_sq(ax, ay, bx, by) -> number",
        .summary = "Squared distance: the comparison form, no square root.",
        .params = &.{
            .{ .name = "ax", .kind = .number, .doc = "first point x (or a Vec2 table)" },
            .{ .name = "ay", .kind = .number, .doc = "first point y (or a Vec2 table)" },
            .{ .name = "bx", .kind = .number, .doc = "second point x (or a Vec2 table)" },
            .{ .name = "by", .kind = .number, .doc = "second point y (or a Vec2 table)" },
        },
        .returns = &.{.{ .kind = .number, .doc = "distance squared" }},
        .example =
        \\if vec2.dist_sq(self.x, self.y, px, py) <= r * r then end
        ,
    },
    .{
        .name = "vec2.length",
        .module = "vec2",
        .signature = "vec2.length(v) -> number",
        .summary = "Length of a vector (also accepts `x, y` as two numbers).",
        .params = &.{.{ .name = "v", .kind = .vec2, .doc = "a Vec2 table or x, y as two numbers" }},
        .returns = &.{.{ .kind = .number, .doc = "length; 0 for the zero vector" }},
        .example =
        \\local speed = vec2.length(self.vel)
        ,
    },
    .{
        .name = "vec2.length_sq",
        .module = "vec2",
        .signature = "vec2.length_sq(v) -> number",
        .summary = "Squared length: the comparison form, no square root.",
        .params = &.{.{ .name = "v", .kind = .vec2, .doc = "a Vec2 table" }},
        .returns = &.{.{ .kind = .number, .doc = "length squared" }},
        .example =
        \\if vec2.length_sq(self.vel) > self.max_speed * self.max_speed then end
        ,
    },
    .{
        .name = "vec2.normalized",
        .module = "vec2",
        .signature = "vec2.normalized(v) -> Vec2",
        .summary = "The vector scaled to length 1; the zero vector maps to zero (never NaN).",
        .params = &.{.{ .name = "v", .kind = .vec2, .doc = "a Vec2 table" }},
        .returns = &.{.{ .kind = .vec2, .doc = "a unit vector (length 1); zero maps to zero" }},
        .example =
        \\local dir = vec2.normalized(vec2.new(dx, dy))
        ,
    },
    .{
        .name = "vec2.direction",
        .module = "vec2",
        .signature = "vec2.direction(ax, ay, bx, by) -> Vec2",
        .summary = "Unit vector pointing from one point to another.",
        .params = &.{
            .{ .name = "ax", .kind = .number, .doc = "origin point x" },
            .{ .name = "ay", .kind = .number, .doc = "origin point y" },
            .{ .name = "bx", .kind = .number, .doc = "target point x" },
            .{ .name = "by", .kind = .number, .doc = "target point y" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "a unit vector; (0,0) when the points coincide" }},
        .example =
        \\local to_ball = vec2.direction(self.x, self.y, ball_x, ball_y)
        ,
    },
    .{
        .name = "vec2.lerp",
        .module = "vec2",
        .signature = "vec2.lerp(a, b, t) -> Vec2",
        .summary = "Blends two vectors: `a` at t=0, `b` at t=1.",
        .params = &.{
            .{ .name = "a", .kind = .vec2, .doc = "value at t=0" },
            .{ .name = "b", .kind = .vec2, .doc = "value at t=1" },
            .{ .name = "t", .kind = .number, .doc = "blend factor, usually 0..1" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the blended vector" }},
        .example =
        \\self.pos = vec2.lerp(self.pos, self.target, 0.1)
        ,
    },
    .{
        .name = "vec2.dot",
        .module = "vec2",
        .signature = "vec2.dot(a, b) -> number",
        .summary = "Dot product: how much two vectors point the same way.",
        .params = &.{
            .{ .name = "a", .kind = .vec2, .doc = "first vector" },
            .{ .name = "b", .kind = .vec2, .doc = "second vector" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the dot product" }},
        .example =
        \\if vec2.dot(self.dir, vec2.normalized(to_player)) > 0.9 then end  -- in the cone
        ,
    },
    .{
        .name = "vec2.cross",
        .module = "vec2",
        .signature = "vec2.cross(a, b) -> number",
        .summary = "2D cross product; the sign is the orientation test between the vectors.",
        .params = &.{
            .{ .name = "a", .kind = .vec2, .doc = "first vector" },
            .{ .name = "b", .kind = .vec2, .doc = "second vector" },
        },
        .returns = &.{.{ .kind = .number, .doc = "the scalar cross (z of the 3D cross); positive when b is clockwise from a" }},
        .example =
        \\local side = vec2.cross(self.dir, to_player)   -- + or -
        ,
    },
    .{
        .name = "vec2.angle",
        .module = "vec2",
        .signature = "vec2.angle(v) -> number",
        .summary = "Angle of a vector in radians, relative to +X.",
        .params = &.{.{ .name = "v", .kind = .vec2, .doc = "a Vec2 table" }},
        .returns = &.{.{ .kind = .number, .doc = "angle in radians" }},
        .example =
        \\local heading = vec2.angle(self.vel)
        ,
    },
    .{
        .name = "vec2.angle_between",
        .module = "vec2",
        .signature = "vec2.angle_between(a, b) -> number",
        .summary = "Signed angle from `a` to `b` in radians; positive is clockwise.",
        .params = &.{
            .{ .name = "a", .kind = .vec2, .doc = "first vector" },
            .{ .name = "b", .kind = .vec2, .doc = "second vector" },
        },
        .returns = &.{.{ .kind = .number, .doc = "signed angle in (-pi, pi]" }},
        .example =
        \\local turn = vec2.angle_between(self.dir, to_target)
        ,
    },
    .{
        .name = "vec2.rotate",
        .module = "vec2",
        .signature = "vec2.rotate(v, radians) -> Vec2",
        .summary = "Rotates a vector by an angle (positive is clockwise on screen).",
        .params = &.{
            .{ .name = "v", .kind = .vec2, .doc = "vector to rotate" },
            .{ .name = "radians", .kind = .number, .doc = "rotation angle in radians (positive = clockwise)" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the rotated vector" }},
        .example =
        \\local aim = vec2.rotate(vec2.new(1, 0), math.deg_to_rad(30))
        ,
    },
    .{
        .name = "vec2.perpendicular",
        .module = "vec2",
        .signature = "vec2.perpendicular(v) -> Vec2",
        .summary = "The 90-degree rotation of a vector: a wall normal from a direction.",
        .params = &.{.{ .name = "v", .kind = .vec2, .doc = "a Vec2 table" }},
        .returns = &.{.{ .kind = .vec2, .doc = "the perpendicular vector (90° clockwise rotation)" }},
        .example =
        \\local normal = vec2.perpendicular(vec2.normalized(self.edge))
        ,
    },
    .{
        .name = "vec2.clamp_length",
        .module = "vec2",
        .signature = "vec2.clamp_length(v, max_len) -> Vec2",
        .summary = "Caps the LENGTH of a vector (direction preserved).",
        .params = &.{
            .{ .name = "v", .kind = .vec2, .doc = "vector to clamp" },
            .{ .name = "max_len", .kind = .number, .doc = "maximum length" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the capped vector" }},
        .example =
        \\self.vel = vec2.clamp_length(self.vel, self.max_speed)
        ,
    },
    .{
        .name = "vec2.clamped",
        .module = "vec2",
        .signature = "vec2.clamped(v, max_len) -> Vec2",
        .summary = "Godot's spelling of `clamp_length`; identical behaviour.",
        .params = &.{
            .{ .name = "v", .kind = .vec2, .doc = "vector to clamp" },
            .{ .name = "max_len", .kind = .number, .doc = "maximum length" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the capped vector" }},
        .example =
        \\self.push = vec2.clamped(self.push, 5)
        ,
    },
    .{
        .name = "vec2.reflect",
        .module = "vec2",
        .signature = "vec2.reflect(d, n) -> Vec2",
        .summary = "Bounce: mirrors an incoming direction around a unit normal.",
        .params = &.{
            .{ .name = "d", .kind = .vec2, .doc = "incoming direction" },
            .{ .name = "n", .kind = .vec2, .doc = "unit normal of the surface" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the reflected direction" }},
        .example =
        \\-- the ball off a wall (normal points at the ball)
        \\self.vel = vec2.reflect(self.vel, vec2.new(1, 0))
        ,
    },
    .{
        .name = "vec2.from_angle",
        .module = "vec2",
        .signature = "vec2.from_angle(radians) -> Vec2",
        .summary = "Unit vector at an angle (Godot's `Vector2.from_angle`).",
        .params = &.{.{ .name = "radians", .kind = .number, .doc = "angle in radians" }},
        .returns = &.{.{ .kind = .vec2, .doc = "a unit vector pointing at the given angle" }},
        .example =
        \\local muzzle = vec2.from_angle(actor.get_rotation(self))
        ,
    },
    .{
        .name = "vec2.move_toward",
        .module = "vec2",
        .signature = "vec2.move_toward(from, to, max_delta) -> Vec2",
        .summary = "Moves one point toward another by at most `max_delta` along the straight line.",
        .params = &.{
            .{ .name = "from", .kind = .vec2, .doc = "current point" },
            .{ .name = "to", .kind = .vec2, .doc = "target point" },
            .{ .name = "max_delta", .kind = .number, .doc = "maximum distance this step" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the new point" }},
        .example =
        \\local p = vec2.move_toward(vec2.new(self.x, self.y), target, speed * dt)
        ,
    },
    .{
        .name = "vec2.damp",
        .module = "vec2",
        .signature = "vec2.damp(from, to, rate, dt) -> Vec2",
        .summary = "Frame-rate independent exponential approach, component by component.",
        .params = &.{
            .{ .name = "from", .kind = .vec2, .doc = "current value" },
            .{ .name = "to", .kind = .vec2, .doc = "target value" },
            .{ .name = "rate", .kind = .number, .doc = "smoothing rate; larger is faster" },
            .{ .name = "dt", .kind = .number, .doc = "delta time in seconds" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the smoothed value" }},
        .example =
        \\self.pos = vec2.damp(self.pos, target, 8, dt)
        ,
    },
    .{
        .name = "vec2.project",
        .module = "vec2",
        .signature = "vec2.project(v, axis) -> Vec2",
        .summary = "The part of `v` that lies along `axis`. A zero axis maps to the zero vector.",
        .params = &.{
            .{ .name = "v", .kind = .vec2, .doc = "vector to project" },
            .{ .name = "axis", .kind = .vec2, .doc = "direction to project onto" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the projected vector" }},
        .example =
        \\local ground_speed = vec2.project(self.vel, vec2.new(1, 0))
        ,
    },
    .{
        .name = "vec2.reject",
        .module = "vec2",
        .signature = "vec2.reject(v, axis) -> Vec2",
        .summary = "The part of `v` perpendicular to `axis`: `v - vec2.project(v, axis)`.",
        .params = &.{
            .{ .name = "v", .kind = .vec2, .doc = "vector to split" },
            .{ .name = "axis", .kind = .vec2, .doc = "direction to remove" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the perpendicular component" }},
        .example =
        \\local sideways = vec2.reject(self.vel, wall_normal)
        ,
    },
    .{
        .name = "vec2.snap",
        .module = "vec2",
        .signature = "vec2.snap(v, step) -> Vec2",
        .summary = "Snaps both components to the nearest multiple of `step`.",
        .params = &.{
            .{ .name = "v", .kind = .vec2, .doc = "point to snap" },
            .{ .name = "step", .kind = .number, .doc = "grid size" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the snapped point" }},
        .example =
        \\local cell = vec2.snap(actor.get_position(self), 16)
        ,
    },
    .{
        .name = "vec2.closest_point_on_segment",
        .module = "vec2",
        .signature = "vec2.closest_point_on_segment(p, a, b) -> Vec2",
        .summary = "Closest point to `p` on the segment a→b, including its endpoints.",
        .params = &.{
            .{ .name = "p", .kind = .vec2, .doc = "query point" },
            .{ .name = "a", .kind = .vec2, .doc = "segment start" },
            .{ .name = "b", .kind = .vec2, .doc = "segment end" },
        },
        .returns = &.{.{ .kind = .vec2, .doc = "the closest point on the segment" }},
        .example =
        \\local foot = vec2.closest_point_on_segment(player, ledge_a, ledge_b)
        ,
    },

    // ── vec3: the 3D-ready spatial set (core.math3d, no engine 3D yet) ──────
    // Numeric arguments, not tables, in the hot path: the same zero-allocation
    // contract `vec2.*` has, with a third component for future 3D gameplay.
    .{
        .name = "vec3.new",
        .module = "vec3",
        .signature = "vec3.new(x, y, z) -> Vec3",
        .summary = "Builds a vector table with x, y and z. Allocates: keep it in state, not in a hot loop.",
        .params = &.{
            .{ .name = "x", .kind = .number, .default = "0" },
            .{ .name = "y", .kind = .number, .default = "0" },
            .{ .name = "z", .kind = .number, .default = "0" },
        },
        .returns = &.{.{ .kind = .vec3, .doc = "a table with `x`, `y` and `z` fields" }},
        .example =
        \\local offset = vec3.new(0, 1, -2)
        \\self.spawn_offset = offset
        ,
    },
    .{
        .name = "vec3.length",
        .module = "vec3",
        .signature = "vec3.length(x, y, z) -> number",
        .summary = "Euclidean length of a 3D vector; the zero vector has length 0.",
        .params = &.{
            .{ .name = "x", .kind = .number },
            .{ .name = "y", .kind = .number },
            .{ .name = "z", .kind = .number },
        },
        .returns = &.{.{ .kind = .number, .doc = "length in world units" }},
        .example =
        \\local speed = vec3.length(vx, vy, vz)
        ,
    },
    .{
        .name = "vec3.normalized",
        .module = "vec3",
        .signature = "vec3.normalized(x, y, z) -> number, number, number",
        .summary = "Unit vector. A zero vector maps to zero, never to NaN.",
        .params = &.{
            .{ .name = "x", .kind = .number },
            .{ .name = "y", .kind = .number },
            .{ .name = "z", .kind = .number },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "x" },
            .{ .kind = .number, .doc = "y" },
            .{ .kind = .number, .doc = "z" },
        },
        .example =
        \\local nx, ny, nz = vec3.normalized(vx, vy, vz)
        ,
    },
    .{
        .name = "vec3.dot",
        .module = "vec3",
        .signature = "vec3.dot(ax, ay, az, bx, by, bz) -> number",
        .summary = "Dot product of two 3D vectors.",
        .params = &.{
            .{ .name = "ax", .kind = .number }, .{ .name = "ay", .kind = .number }, .{ .name = "az", .kind = .number },
            .{ .name = "bx", .kind = .number }, .{ .name = "by", .kind = .number }, .{ .name = "bz", .kind = .number },
        },
        .returns = &.{.{ .kind = .number, .doc = "the scalar dot product" }},
        .example =
        \\local facing = vec3.dot(fx, fy, fz, tx, ty, tz)
        ,
    },
    .{
        .name = "vec3.cross",
        .module = "vec3",
        .signature = "vec3.cross(ax, ay, az, bx, by, bz) -> number, number, number",
        .summary = "Right-handed 3D cross product (perpendicular to both inputs).",
        .params = &.{
            .{ .name = "ax", .kind = .number }, .{ .name = "ay", .kind = .number }, .{ .name = "az", .kind = .number },
            .{ .name = "bx", .kind = .number }, .{ .name = "by", .kind = .number }, .{ .name = "bz", .kind = .number },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "x" },
            .{ .kind = .number, .doc = "y" },
            .{ .kind = .number, .doc = "z" },
        },
        .example =
        \\local nx, ny, nz = vec3.cross(1, 0, 0, 0, 1, 0)
        ,
    },
    .{
        .name = "vec3.distance",
        .module = "vec3",
        .signature = "vec3.distance(ax, ay, az, bx, by, bz) -> number",
        .summary = "Distance between two 3D points.",
        .params = &.{
            .{ .name = "ax", .kind = .number }, .{ .name = "ay", .kind = .number }, .{ .name = "az", .kind = .number },
            .{ .name = "bx", .kind = .number }, .{ .name = "by", .kind = .number }, .{ .name = "bz", .kind = .number },
        },
        .returns = &.{.{ .kind = .number, .doc = "distance" }},
        .example =
        \\if vec3.distance(px, py, pz, tx, ty, tz) < 2 then self.alive = false end
        ,
    },
    .{
        .name = "vec3.direction",
        .module = "vec3",
        .signature = "vec3.direction(ax, ay, az, bx, by, bz) -> number, number, number",
        .summary = "Unit vector from point a to point b; coincident points give zero.",
        .params = &.{
            .{ .name = "ax", .kind = .number }, .{ .name = "ay", .kind = .number }, .{ .name = "az", .kind = .number },
            .{ .name = "bx", .kind = .number }, .{ .name = "by", .kind = .number }, .{ .name = "bz", .kind = .number },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "x" },
            .{ .kind = .number, .doc = "y" },
            .{ .kind = .number, .doc = "z" },
        },
        .example =
        \\local dx, dy, dz = vec3.direction(self.x, self.y, self.z, tx, ty, tz)
        ,
    },
    .{
        .name = "vec3.lerp",
        .module = "vec3",
        .signature = "vec3.lerp(ax, ay, az, bx, by, bz, t) -> number, number, number",
        .summary = "Linear interpolation between two 3D points.",
        .params = &.{
            .{ .name = "ax", .kind = .number }, .{ .name = "ay", .kind = .number }, .{ .name = "az", .kind = .number },
            .{ .name = "bx", .kind = .number }, .{ .name = "by", .kind = .number }, .{ .name = "bz", .kind = .number },
            .{ .name = "t", .kind = .number, .doc = "0 = a, 1 = b" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "x" },
            .{ .kind = .number, .doc = "y" },
            .{ .kind = .number, .doc = "z" },
        },
        .example =
        \\local x, y, z = vec3.lerp(from.x, from.y, from.z, to.x, to.y, to.z, self.t)
        ,
    },

    // ── rand: deterministic randomness (M4.5) ─────────────────────────────
    // One sequence per runtime, restarted by `rand.seed`. Same seed, same draws,
    // every run — that is the engine's determinism contract (spec §6) reaching
    // gameplay code, and it is what makes a bug report replayable.
    .{
        .name = "rand.seed",
        .module = "rand",
        .signature = "rand.seed(n)",
        .summary = "Restarts the random sequence so the same seed replays the same draws.",
        .params = &.{.{ .name = "n", .kind = .integer, .doc = "seed value; any integer" }},
        .returns = &.{},
        .example =
        \\rand.seed(1234)          -- from here on, everything is reproducible
        \\local d1 = rand.float(0, 100)
        \\rand.seed(1234)
        \\local d2 = rand.float(0, 100)   -- d1 == d2, every time
        ,
    },
    .{
        .name = "rand.float",
        .module = "rand",
        .signature = "rand.float(lo, hi) -> number",
        .summary = "A uniform float in `[lo, hi)`.",
        .params = &.{
            .{ .name = "lo", .kind = .number, .doc = "inclusive lower bound" },
            .{ .name = "hi", .kind = .number, .doc = "exclusive upper bound" },
        },
        .returns = &.{.{ .kind = .number, .doc = "a random number in [lo, hi)" }},
        .example =
        \\local jitter = rand.float(-10, 10)   -- spread an object a little
        ,
    },
    .{
        .name = "rand.range",
        .module = "rand",
        .signature = "rand.range(lo, hi) -> number",
        .summary = "The Godot/Unity spelling of `rand.float`; identical behaviour.",
        .params = &.{
            .{ .name = "lo", .kind = .number, .doc = "inclusive lower bound" },
            .{ .name = "hi", .kind = .number, .doc = "exclusive upper bound" },
        },
        .returns = &.{.{ .kind = .number, .doc = "a random number in [lo, hi)" }},
        .example =
        \\local damage = rand.range(8, 14)   -- 8..13.99
        ,
    },
    .{
        .name = "rand.int",
        .module = "rand",
        .signature = "rand.int(lo, hi) -> integer",
        .summary = "A uniform integer in `[lo, hi]`, both ends inclusive.",
        .params = &.{
            .{ .name = "lo", .kind = .integer, .doc = "inclusive lower bound" },
            .{ .name = "hi", .kind = .integer, .doc = "inclusive upper bound" },
        },
        .returns = &.{.{ .kind = .integer, .doc = "a random integer in [lo, hi]" }},
        .example =
        \\local roll = rand.int(1, 6)   -- a d6; 1 and 6 are both reachable
        ,
    },
    .{
        .name = "rand.chance",
        .module = "rand",
        .signature = "rand.chance(p) -> boolean",
        .summary = "True with probability `p`. `p <= 0` never fires, `p >= 1` always does.",
        .params = &.{.{ .name = "p", .kind = .number, .doc = "probability, 0..1" }},
        .returns = &.{.{ .kind = .boolean, .doc = "true about p of the time" }},
        .example =
        \\if rand.chance(0.25) then   -- a 25% critical hit
        \\  self.damage = self.damage * 2
        \\end
        ,
    },
    .{
        .name = "rand.sign",
        .module = "rand",
        .signature = "rand.sign() -> number",
        .summary = "Returns -1 or +1 with equal probability.",
        .params = &.{},
        .returns = &.{.{ .kind = .number, .doc = "-1 or +1" }},
        .example =
        \\actor.move_by(self, rand.sign() * 100 * dt, 0)   -- coin-flip drift
        ,
    },
    .{
        .name = "rand.gauss",
        .module = "rand",
        .signature = "rand.gauss(mu, sigma) -> number",
        .summary = "A normal-distributed sample; most values land near `mu`.",
        .params = &.{
            .{ .name = "mu", .kind = .number, .doc = "mean (centre of the bell)" },
            .{ .name = "sigma", .kind = .number, .doc = "standard deviation (spread)" },
        },
        .returns = &.{.{ .kind = .number, .doc = "a sample from N(mu, sigma^2)" }},
        .example =
        \\-- enemy accuracy: mostly on target, occasionally off by a lot
        \\local spread = rand.gauss(0.0, 3.0)
        ,
    },
    .{
        .name = "rand.choice",
        .module = "rand",
        .signature = "rand.choice(table) -> any",
        .summary = "Picks one element of an array table at random; nil when it is empty.",
        .params = &.{
            .{ .name = "table", .kind = .any, .doc = "array-like Lua table" },
        },
        .returns = &.{.{ .kind = .any, .doc = "one element of the table, or nil if empty" }},
        .example =
        \\local drops = { "coin", "gem", "potion" }
        \\local drop = rand.choice(drops)
        ,
    },
    .{
        .name = "rand.shuffle",
        .module = "rand",
        .signature = "rand.shuffle(table) -> table",
        .summary = "Shuffles an array table in place (Fisher-Yates) and returns it.",
        .params = &.{
            .{ .name = "table", .kind = .any, .doc = "array-like Lua table" },
        },
        .returns = &.{.{ .kind = .any, .doc = "the same table, shuffled" }},
        .example =
        \\local deck = rand.shuffle({ 1, 2, 3, 4, 5 })
        \\local top = deck[1]
        ,
    },
    .{
        .name = "rand.stream",
        .module = "rand",
        .signature = "rand.stream(seed) -> integer",
        .summary = "Creates an independent seeded PRNG and returns its handle (1..16). It does not touch the global `rand.*` sequence.",
        .params = &.{.{ .name = "seed", .kind = .integer, .doc = "seed for this independent stream" }},
        .returns = &.{.{ .kind = .integer, .doc = "stream handle, or 0 when none could be created" }},
        .example =
        \\self.loot_rng = rand.stream(1234)
        ,
    },
    .{
        .name = "rand.stream_next",
        .module = "rand",
        .signature = "rand.stream_next(stream) -> number",
        .summary = "Draws the next float in [0, 1) from an independent stream.",
        .params = &.{.{ .name = "stream", .kind = .integer, .doc = "handle returned by rand.stream" }},
        .returns = &.{.{ .kind = .number, .doc = "a float in [0, 1); 0 for an invalid handle" }},
        .example =
        \\local roll = rand.stream_next(self.loot_rng)
        ,
    },
    .{
        .name = "rand.stream_int",
        .module = "rand",
        .signature = "rand.stream_int(stream, lo, hi) -> integer",
        .summary = "Draws an inclusive integer from an independent stream.",
        .params = &.{
            .{ .name = "stream", .kind = .integer, .doc = "handle returned by rand.stream" },
            .{ .name = "lo", .kind = .integer, .doc = "inclusive lower bound" },
            .{ .name = "hi", .kind = .integer, .doc = "inclusive upper bound" },
        },
        .returns = &.{.{ .kind = .integer, .doc = "a uniformly drawn integer in [lo, hi]" }},
        .example =
        \\local damage = rand.stream_int(self.loot_rng, 5, 12)
        ,
    },

    // ── noise: procedural noise (M4.5) ────────────────────────────────────
    // Stateless per call: the seed is an argument, so terrain height and cloud
    // drift can use different fields at the same time without interfering.
    .{
        .name = "noise.seed",
        .module = "noise",
        .signature = "noise.seed(n)",
        .summary = "Sets the default seed every later `noise.*` call uses.",
        .params = &.{.{ .name = "n", .kind = .integer, .doc = "seed value" }},
        .returns = &.{},
        .example =
        \\noise.seed(7)   -- the same seed regenerates the same world every run
        ,
    },
    .{
        .name = "noise.value",
        .module = "noise",
        .signature = "noise.value(x, y) -> number",
        .summary = "2D value noise in [-1, 1]. Cheap; shows a faint grid when sampled far apart.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
        },
        .returns = &.{.{ .kind = .number, .doc = "noise sample in [-1, 1]" }},
        .example =
        \\local h = noise.value(px * 0.05, py * 0.05)   -- terrain height
        ,
    },
    .{
        .name = "noise.perlin",
        .module = "noise",
        .signature = "noise.perlin(x, y) -> number",
        .summary = "2D Perlin gradient noise in [-1, 1]. The smooth default for terrain.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
        },
        .returns = &.{.{ .kind = .number, .doc = "noise sample in [-1, 1]" }},
        .example =
        \\local h = noise.perlin(px * 0.02, py * 0.02)
        ,
    },
    .{
        .name = "noise.simplex",
        .module = "noise",
        .signature = "noise.simplex(x, y) -> number",
        .summary = "2D simplex noise in [-1, 1]. No axis bias, so it stays even along circles.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
        },
        .returns = &.{.{ .kind = .number, .doc = "noise sample in [-1, 1]" }},
        .example =
        \\-- a wander angle that stays isotropic instead of biasing along the axes
        \\self.heading = noise.simplex(self.t * 0.1, self.seed) * math.tau
        ,
    },
    .{
        .name = "noise.fbm",
        .module = "noise",
        .signature = "noise.fbm(x, y, octaves, basis) -> number",
        .summary = "Fractal Brownian motion: several octaves of a base noise, each finer and weaker.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
            .{ .name = "octaves", .kind = .integer, .default = "4", .doc = "how many layers; clamped to 12" },
            .{ .name = "basis", .kind = .string, .default = "\"perlin\"", .doc = "\"value\", \"perlin\" or \"simplex\"" },
        },
        .returns = &.{.{ .kind = .number, .doc = "combined noise in [-1, 1]" }},
        .example =
        \\-- rolling hills: detail at several scales, not one
        \\local h = noise.fbm(px * 0.01, py * 0.01, 5)
        ,
    },
    .{
        .name = "noise.ridged",
        .module = "noise",
        .signature = "noise.ridged(x, y, octaves, basis) -> number",
        .summary = "Ridged multifractal in [0, 1]: sharp crests where the noise crosses zero.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
            .{ .name = "octaves", .kind = .integer, .default = "4", .doc = "how many layers; clamped to 12" },
            .{ .name = "basis", .kind = .string, .default = "\"perlin\"", .doc = "\"value\", \"perlin\" or \"simplex\"" },
        },
        .returns = &.{.{ .kind = .number, .doc = "ridge height in [0, 1]" }},
        .example =
        \\-- mountain silhouettes instead of rolling noise
        \\local ridge = noise.ridged(px * 0.01, py * 0.01, 6)
        ,
    },
    .{
        .name = "noise.value_1d",
        .module = "noise",
        .signature = "noise.value_1d(x, seed?) -> number",
        .summary = "1D value noise in [-1, 1], for a value that varies along one axis.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample position" },
            .{ .name = "seed", .kind = .integer, .default = "nil", .doc = "optional per-call seed; defaults to the field's seed" },
        },
        .returns = &.{.{ .kind = .number, .doc = "noise in [-1, 1]" }},
        .example =
        \\local water = noise.value_1d(self.t * 0.5) * 8
        ,
    },
    .{
        .name = "noise.cellular",
        .module = "noise",
        .signature = "noise.cellular(x, y, seed?) -> number",
        .summary = "Worley/cellular noise: normalised distance to the nearest feature point, in [0, 1].",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
            .{ .name = "seed", .kind = .integer, .default = "nil", .doc = "optional per-call seed" },
        },
        .returns = &.{.{ .kind = .number, .doc = "distance in [0, 1]; 1 - it gives cracked-cell edges" }},
        .example =
        \\local cells = 1 - noise.cellular(px * 0.05, py * 0.05)
        ,
    },
    .{
        .name = "noise.turbulence",
        .module = "noise",
        .signature = "noise.turbulence(x, y, octaves, basis, seed?) -> number",
        .summary = "Turbulence: folded absolute octaves, billowier than fbm, returned in [-1, 1].",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
            .{ .name = "octaves", .kind = .integer, .default = "4", .doc = "how many layers; clamped to 12" },
            .{ .name = "basis", .kind = .string, .default = "\"perlin\"", .doc = "\"value\", \"perlin\" or \"simplex\"" },
            .{ .name = "seed", .kind = .integer, .default = "nil", .doc = "optional per-call seed" },
        },
        .returns = &.{.{ .kind = .number, .doc = "turbulence in [-1, 1]" }},
        .example =
        \\local smoke = noise.turbulence(px * 0.01, py * 0.01, 5, "simplex")
        ,
    },
    .{
        .name = "noise.domain_warp",
        .module = "noise",
        .signature = "noise.domain_warp(x, y, strength, basis, seed?) -> number",
        .summary = "Samples `basis` after displacing the position by another noise field (domain warping).",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
            .{ .name = "strength", .kind = .number, .doc = "how far the field bends the sample position" },
            .{ .name = "basis", .kind = .string, .default = "\"perlin\"", .doc = "base noise to sample" },
            .{ .name = "seed", .kind = .integer, .default = "nil", .doc = "optional per-call seed" },
        },
        .returns = &.{.{ .kind = .number, .doc = "warped noise in [-1, 1]" }},
        .example =
        \\local river = noise.domain_warp(px * 0.01, py * 0.01, 3.0, "simplex")
        ,
    },
    .{
        .name = "noise.fbm_tuned",
        .module = "noise",
        .signature = "noise.fbm_tuned(x, y, octaves, basis, lacunarity, gain, seed?) -> number",
        .summary = "`fbm` with explicit lacunarity and gain; both are clamped to sane ranges.",
        .params = &.{
            .{ .name = "x", .kind = .number, .doc = "sample x" },
            .{ .name = "y", .kind = .number, .doc = "sample y" },
            .{ .name = "octaves", .kind = .integer, .default = "4", .doc = "layer count, clamped to 12" },
            .{ .name = "basis", .kind = .string, .default = "\"perlin\"", .doc = "base noise" },
            .{ .name = "lacunarity", .kind = .number, .default = "2.0", .doc = "frequency multiplier per octave, clamped to [1, 4]" },
            .{ .name = "gain", .kind = .number, .default = "0.5", .doc = "amplitude multiplier per octave, clamped to [0, 1]" },
            .{ .name = "seed", .kind = .integer, .default = "nil", .doc = "optional per-call seed" },
        },
        .returns = &.{.{ .kind = .number, .doc = "fbm in [-1, 1]" }},
        .example =
        \\local fine = noise.fbm_tuned(px * 0.01, py * 0.01, 6, "perlin", 2.4, 0.4)
        ,
    },
    .{
        .name = "noise.range01",
        .module = "noise",
        .signature = "noise.range01(v) -> number",
        .summary = "Maps a noise sample from [-1, 1] to [0, 1] for a blend, height or colour channel.",
        .params = &.{.{ .name = "v", .kind = .number, .doc = "noise sample" }},
        .returns = &.{.{ .kind = .number, .doc = "value in [0, 1]" }},
        .example =
        \\local height01 = noise.range01(noise.fbm(x, y, 4))
        ,
    },

    // ── sm: declarative state machines (M4.5) ───────────────────────────────
    // ONE mechanism, every case. The same seven calls declare an enemy's AI, the
    // player's own states (idle/run/jump/dash), a spawner, a UI screen and the
    // game flow — only the declaring script differs, which is the point of
    // making it a component rather than an AI-specific system.
    .{
        .name = "sm.add_state",
        .module = "sm",
        .signature = "sm.add_state(name, hooks) -> boolean",
        .summary = "Declares a state with optional `enter`/`update`/`exit` callbacks.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "name", .kind = .string, .doc = "state name, unique within the machine" },
            .{ .name = "hooks", .kind = .any, .default = "{}", .doc = "table with optional enter/update/exit functions" },
        },
        .returns = &.{.{ .kind = .boolean, .doc = "true when the state was declared" }},
        .example =
        \\self:sm_add_state("idle", {
        \\  enter = function(self) self.wait = 1.0 end,
        \\  update = function(self, dt) self.wait = self.wait - dt end,
        \\  exit  = function(self) log.info("leaving idle") end,
        \\})
        ,
    },
    .{
        .name = "sm.add_transition",
        .module = "sm",
        .signature = "sm.add_transition(from, event, to)",
        .summary = "Moves from one state to another when an event is fired.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "from", .kind = .string, .doc = "state the transition starts in" },
            .{ .name = "event", .kind = .string, .doc = "event name that triggers it" },
            .{ .name = "to", .kind = .string, .doc = "state to enter" },
        },
        .returns = &.{},
        .example =
        \\self:sm_add_transition("idle", "see_player", "chase")
        \\self:sm_add_transition("chase", "in_range", "attack")
        ,
    },
    .{
        .name = "sm.set_initial",
        .module = "sm",
        .signature = "sm.set_initial(name)",
        .summary = "Sets the state entered when the machine starts.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "name", .kind = .string, .doc = "state to start in" },
        },
        .returns = &.{},
        .example =
        \\self:sm_set_initial("idle")   -- optional: the first declared state is the default
        ,
    },
    .{
        .name = "sm.fire",
        .module = "sm",
        .signature = "sm.fire(event)",
        .summary = "Requests a transition; applied before the next update.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "event", .kind = .string, .doc = "event name" },
        },
        .returns = &.{},
        .example =
        \\if actor.distance_to(self, player) < 300 then
        \\  self:sm_fire("see_player")   -- takes effect next tick
        \\end
        ,
    },
    .{
        .name = "sm.set_state",
        .module = "sm",
        .signature = "sm.set_state(name)",
        .summary = "Jumps to a state immediately, running exit then enter.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "name", .kind = .string, .doc = "state to enter now" },
        },
        .returns = &.{},
        .example =
        \\self:sm_set_state("attack")   -- from inside a callback: no one-frame gap
        ,
    },
    .{
        .name = "sm.state",
        .module = "sm",
        .signature = "sm.state() -> string",
        .summary = "The active state's name; empty before the first update.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .string, .doc = "the current state name" }},
        .example =
        \\log.info("enemy is: " .. self:sm_state())
        ,
    },
    .{
        .name = "sm.is_in",
        .module = "sm",
        .signature = "sm.is_in(name) -> boolean",
        .summary = "True when the machine is currently in that state.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "name", .kind = .string, .doc = "state name to test" },
        },
        .returns = &.{.{ .kind = .boolean, .doc = "true when the active state is `name`" }},
        .example =
        \\if self:sm_is_in("attack") then self.hitbox_on = true end
        ,
    },

    // ── world: spatial queries (M4.5) ─────────────────────────────────────
    // One primitive, not one per AI behaviour. Flocking, obstacle avoidance,
    // "the closest threat", area triggers and squad cohesion are the same
    // question with different consumers, so the engine answers it once.
    .{
        .name = "world.nearby",
        .module = "world",
        .signature = "world.nearby(self, x, y, radius, fn)",
        .summary = "Calls `fn(other_self)` for every actor within `radius`, excluding the caller.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number, .doc = "centre x in world units" },
            .{ .name = "y", .kind = .number, .doc = "centre y in world units" },
            .{ .name = "radius", .kind = .number, .doc = "search radius in world units" },
            .{ .name = "fn", .kind = .any, .doc = "visitor called as fn(other_self)" },
        },
        .returns = &.{},
        .example =
        \\-- "who is close enough to push me?"
        \\world.nearby(self, self.px, self.py, 80, function(other)
        \\  self.push = self.push + (other.px - self.px) * 0.01
        \\end)
        ,
    },

    // ── physics (M4) ───────────────────────────────────────────────────────

    .{
        .name = "physics.cast_ray",
        .module = "physics",
        .signature = "physics.cast_ray(x1, y1, x2, y2) -> boolean, number, number, number, number, number",
        .summary = "Casts a segment and reports what it hit: `hit, t, px, py, nx, ny`.",
        .params = &.{
            .{ .name = "x1", .kind = .number, .doc = "segment start x" },
            .{ .name = "y1", .kind = .number, .doc = "segment start y" },
            .{ .name = "x2", .kind = .number, .doc = "segment end x" },
            .{ .name = "y2", .kind = .number, .doc = "segment end y" },
        },
        .returns = &.{
            .{ .kind = .boolean, .doc = "false when nothing blocks the segment" },
            .{ .kind = .number, .doc = "how far along the segment the hit is, 0 at the start and 1 at the end" },
            .{ .kind = .number, .doc = "hit point x" },
            .{ .kind = .number, .doc = "hit point y" },
            .{ .kind = .number, .doc = "surface normal x (points away from the surface)" },
            .{ .kind = .number, .doc = "surface normal y" },
        },
        .example =
        \\-- place a bullet impact where the shot lands
        \\local hit, t, px, py = physics.cast_ray(self.px, self.py, tx, ty)
        \\if hit then
        \\  effects.spawn("impact", px, py)
        \\  target.take_damage(10)
        \\end
        ,
    },
    .{
        .name = "physics.cast_ray_all",
        .module = "physics",
        .signature = "physics.cast_ray_all(x1, y1, x2, y2) -> integer, table...",
        .summary = "Every shape along a segment, as `{t, x, y, nx, ny}` tables. Capped at 64 hits; the count says whether it was truncated. Allocates one table per hit — use `cast_ray` in a frame loop.",
        .params = &.{
            .{ .name = "x1", .kind = .number, .doc = "segment start x" },
            .{ .name = "y1", .kind = .number, .doc = "segment start y" },
            .{ .name = "x2", .kind = .number, .doc = "segment end x" },
            .{ .name = "y2", .kind = .number, .doc = "segment end y" },
        },
        .returns = &.{
            .{ .kind = .integer, .doc = "how many hits were returned" },
            .{ .kind = .any, .doc = "one table per hit, with t, x, y, nx, ny fields" },
        },
        .example =
        \\local n, first = physics.cast_ray_all(px, py, tx, ty)
        \\if n > 0 then log.info("first hit at t=" .. first.t) end
        ,
    },
    .{
        .name = "physics.line_of_sight",
        .module = "physics",
        .signature = "physics.line_of_sight(x1, y1, x2, y2) -> boolean",
        .summary = "True when nothing solid blocks the segment between the two points.",
        .params = &.{
            .{ .name = "x1", .kind = .number, .doc = "segment start x" },
            .{ .name = "y1", .kind = .number, .doc = "segment start y" },
            .{ .name = "x2", .kind = .number, .doc = "segment end x" },
            .{ .name = "y2", .kind = .number, .doc = "segment end y" },
        },
        .returns = &.{.{ .kind = .boolean, .doc = "true when the target is visible" }},
        .example =
        \\-- a turret that only fires what it can see
        \\if physics.line_of_sight(self.px, self.py, player.px, player.py) then
        \\  self.fire()
        \\end
        ,
    },

    // ── input/log ──────────────────────────────────────────────────────────
    .{
        .name = "input.is_action_pressed",
        .module = "input",
        .signature = "input.is_action_pressed(name) -> boolean",
        .summary = "True on the frame an action went down.",
        .params = &.{.{ .name = "name", .kind = .string, .doc = "input action name (e.g. \"jump\")" }},
        .returns = &.{.{ .kind = .boolean, .doc = "true on the frame the action was pressed" }},
        .example =
        \\if input.is_action_pressed("jump") then self.can_jump = true end
        ,
    },
    .{
        .name = "input.is_action_down",
        .module = "input",
        .signature = "input.is_action_down(name) -> boolean",
        .summary = "True while an action is held.",
        .params = &.{.{ .name = "name", .kind = .string, .doc = "input action name (e.g. \"move_right\")" }},
        .returns = &.{.{ .kind = .boolean, .doc = "true while the action is held" }},
        .example =
        \\if input.is_action_down("move_right") then actor.move_by(self, 200 * dt, 0) end
        ,
    },
    .{
        .name = "input.get_axis",
        .module = "input",
        .signature = "input.get_axis(negative, positive) -> number",
        .summary = "Axis value in [-1, 1] from two opposing actions.",
        .params = &.{
            .{ .name = "negative", .kind = .string, .doc = "action for the negative direction (e.g. \"move_left\")" },
            .{ .name = "positive", .kind = .string, .doc = "action for the positive direction (e.g. \"move_right\")" },
        },
        .returns = &.{.{ .kind = .number, .doc = "-1, 0 or +1 (fractional once more devices are mapped)" }},
        .example =
        \\local move = input.get_axis("move_left", "move_right")
        ,
    },
    .{
        .name = "input.pointer_over_ui",
        .module = "input",
        .signature = "input.pointer_over_ui() -> boolean",
        .summary = "True while the pointer is over an interactive game-UI widget, so a click on a button is not also a world action.",
        .params = &.{},
        .returns = &.{.{ .kind = .boolean, .doc = "true when an interactive UI widget captures the pointer this frame" }},
        .example =
        \\if input.is_action_pressed("jump") and not input.pointer_over_ui() then
        \\  actor.set_linear_velocity(self, 0, -400)
        \\end
        ,
    },
    .{
        .name = "log.info",
        .module = "log",
        .signature = "log.info(message)",
        .summary = "Logs an informational line. Strings are concatenated with `..`.",
        .params = &.{.{ .name = "message", .kind = .string, .doc = "message to log" }},
        .returns = &.{},
        .example =
        \\log.info("hp: " .. self.hp)
        ,
    },
    .{
        .name = "log.warn",
        .module = "log",
        .signature = "log.warn(message)",
        .summary = "Logs a warning line.",
        .params = &.{.{ .name = "message", .kind = .string, .doc = "warning message" }},
        .returns = &.{},
        .example =
        \\log.warn("out of ammo")
        ,
    },

    // ── globals: the mounted global scripts (singleton access) ────────────
    .{
        .name = "globals.get",
        .module = "globals",
        .signature = "globals.get(name) -> Actor",
        .summary = "The mounted global script's `self` table, or nil.",
        .params = &.{.{ .name = "name", .kind = .string, .doc = "the global script's cache name (e.g. \"game\")" }},
        .returns = &.{
            .{ .kind = .actor, .doc = "the global's `self` table — call its methods (game:pause()) or read/write its fields; nil when no global by that name is mounted" },
        },
        .example =
        \\local game = globals.get("game")
        \\if game then game.score = game.score + 100 end
        ,
    },
    .{
        .name = "globals.exists",
        .module = "globals",
        .signature = "globals.exists(name) -> boolean",
        .summary = "True when a global script with this name is mounted.",
        .params = &.{.{ .name = "name", .kind = .string, .doc = "the global script's cache name (e.g. \"flow\")" }},
        .returns = &.{.{ .kind = .boolean, .doc = "true while the global is mounted (a detached global returns false the moment it is gone)" }},
        .example =
        \\if globals.exists("flow") then globals.get("flow"):resume() end
        ,
    },
    // ── M15: TileMap, continued ───────────────────────────────────────────────
    // The core paint/setter entries live in the tilemap block above. These three
    // used to be documented but had no binding (the reverse gate now catches
    // that): erase_rect, set_default_flip and describe are real C bindings too.
    .{
        .name = "tilemap.erase_rect",
        .module = "tilemap",
        .signature = "tilemap.erase_rect(self, x1, y1, x2, y2)",
        .summary = "Erases a rectangle (sets tiles to empty). Order of corners does not matter.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x1", .kind = .integer, .doc = "first corner tile X" },
            .{ .name = "y1", .kind = .integer, .doc = "first corner tile Y" },
            .{ .name = "x2", .kind = .integer, .doc = "opposite corner tile X" },
            .{ .name = "y2", .kind = .integer, .doc = "opposite corner tile Y" },
        },
        .returns = &.{},
        .example =
        \\-- clear a 10x10 area
        \\tilemap.erase_rect(self, 0, 0, 9, 9)
        ,
    },
    .{
        .name = "tilemap.set_default_flip",
        .module = "tilemap",
        .signature = "tilemap.set_default_flip(self, flip_x, flip_y)",
        .summary = "Sets default flip flags for newly placed tiles via set_tile/fill_rect. Explicit flip arguments still win; omitting them uses these defaults.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "flip_x", .kind = .boolean, .doc = "mirror horizontally by default" },
            .{ .name = "flip_y", .kind = .boolean, .doc = "mirror vertically by default" },
        },
        .returns = &.{},
        .example =
        \\tilemap.set_default_flip(self, true, false) -- flip horizontally by default
        ,
    },
    .{
        .name = "tilemap.describe",
        .module = "tilemap",
        .signature = "tilemap.describe(self) -> table",
        .summary = "Returns a table with debug info about this tilemap layer.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .table, .doc = "fields: tileset_guid, layer, z_offset, physics_enabled, tile_size_override, default_flip_x, default_flip_y" },
        },
        .example =
        \\local info = tilemap.describe(self)
        \\log.info("tileset: " .. info.tileset_guid)
        ,
    },
    // ── M13: Animation (per-actor AnimationPlayer surface) ─────────────────
    .{
        .name = "anim.new",
        .module = "anim",
        .signature = "anim.new(self)",
        .summary = "Adds an AnimationPlayer to this actor when it does not already have one.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\anim.new(self)
        ,
    },
    .{
        .name = "anim.load",
        .module = "anim",
        .signature = "anim.load(path) -> integer",
        .summary = "Decodes a .anim clip file and registers it, returning the clip id for anim.play. Calling it again for the same path hot-reloads the clip under the same id, so playback position is kept.",
        .params = &.{
            .{ .name = "path", .kind = .string, .doc = "path to a .anim clip file" },
        },
        .returns = &.{.{ .kind = .integer, .doc = "clip id, or nil on failure" }},
        .example =
        \\local run = anim.load("assets/player_run.anim")
        \\anim.play(self, run, 0.2)
        ,
    },
    .{
        .name = "anim.play",
        .module = "anim",
        .signature = "anim.play(self, clip_id?, blend?)",
        .summary = "Plays a clip. A positive blend crossfades over that many seconds instead of cutting.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "clip_id", .kind = .integer, .default = "current", .doc = "clip handle to play (0 = nothing)" },
            .{ .name = "blend", .kind = .number, .default = "0", .doc = "crossfade seconds; 0 cuts" },
        },
        .returns = &.{},
        .example =
        \\anim.play(self, 3, 0.2) -- walk -> run over 0.2 s
        ,
    },
    .{
        .name = "anim.stop",
        .module = "anim",
        .signature = "anim.stop(self)",
        .summary = "Stops playback and clears the current clip.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\anim.stop(self)
        ,
    },
    .{
        .name = "anim.pause",
        .module = "anim",
        .signature = "anim.pause(self)",
        .summary = "Pauses playback by setting speed to 0; the clip and time are kept.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\anim.pause(self)
        ,
    },
    .{
        .name = "anim.resume",
        .module = "anim",
        .signature = "anim.resume(self)",
        .summary = "Resumes a paused player by restoring speed 1; a no-op otherwise.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{},
        .example =
        \\anim.resume(self)
        ,
    },
    .{
        .name = "anim.seek",
        .module = "anim",
        .signature = "anim.seek(self, time)",
        .summary = "Jumps to a time in seconds inside the current clip.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "time", .kind = .number, .doc = "seconds from the clip start" },
        },
        .returns = &.{},
        .example =
        \\anim.seek(self, 0.5)
        ,
    },
    .{
        .name = "anim.set_speed",
        .module = "anim",
        .signature = "anim.set_speed(self, speed)",
        .summary = "Sets the playback rate: 1 is normal, negative plays in reverse.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "speed", .kind = .number, .doc = "time multiplier" },
        },
        .returns = &.{},
        .example =
        \\anim.set_speed(self, 2.0) -- double speed
        ,
    },
    .{
        .name = "anim.queue",
        .module = "anim",
        .signature = "anim.queue(self, clip_id)",
        .summary = "Queues a clip to start when the current one finishes (up to four).",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "clip_id", .kind = .integer, .doc = "clip handle to queue" },
        },
        .returns = &.{},
        .example =
        \\anim.queue(self, 4) -- attack, then go back to idle
        ,
    },
    .{
        .name = "anim.set_param",
        .module = "anim",
        .signature = "anim.set_param(self, name, value)",
        .summary = "Sets one playback parameter by name: speed, time, clip, blend or state. Unknown names are ignored.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "name", .kind = .string, .doc = "'speed' | 'time' | 'clip' | 'blend' | 'state'" },
            .{ .name = "value", .kind = .number, .doc = "new value for the parameter" },
        },
        .returns = &.{},
        .example =
        \\anim.set_param(self, "speed", 1.5)
        ,
    },
    .{
        .name = "anim.state",
        .module = "anim",
        .signature = "anim.state(self) -> integer",
        .summary = "Current playback state (0 idle, 1 playing, 2 paused, 3 finished).",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .integer, .doc = "playback state" }},
        .example =
        \\if anim.state(self) == 3 then log.info("clip finished") end
        ,
    },
    .{
        .name = "anim.time",
        .module = "anim",
        .signature = "anim.time(self) -> number",
        .summary = "Current time in seconds inside the playing clip.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .number, .doc = "seconds from the clip start" }},
        .example =
        \\local t = anim.time(self)
        ,
    },
    .{
        .name = "anim.length",
        .module = "anim",
        .signature = "anim.length(self) -> number",
        .summary = "Duration in seconds of the current clip; 0 when the clip is unknown.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .number, .doc = "clip duration in seconds" }},
        .example =
        \\local total = anim.length(self)
        ,
    },
    .{
        .name = "anim.is_playing",
        .module = "anim",
        .signature = "anim.is_playing(self) -> boolean",
        .summary = "True while the player is in the playing state.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .boolean, .doc = "true when playing" }},
        .example =
        \\if anim.is_playing(self) then anim.play(self, 2) end
        ,
    },

    // ── ui: the game UI (M14). The setter half styles an actor's widget
    // component; the query half reads the runtime's font cache and the frame's
    // resolved hover/press state. ─────────────────────────────────────────────
    .{
        .name = "ui.set_anchor",
        .module = "ui",
        .signature = "ui.set_anchor(self, anchor)",
        .summary = "Places the widget at an anchor preset: top_left … bottom_right, stretch_h, stretch_v or full_rect.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "anchor", .kind = .string, .doc = "\"top_left\" | \"top_center\" | \"top_right\" | \"middle_left\" | \"center\" | \"middle_right\" | \"bottom_left\" | \"bottom_center\" | \"bottom_right\" | \"stretch_h\" | \"stretch_v\" | \"full_rect\"" },
        },
        .returns = &.{},
        .example =
        \\ui.set_anchor(self, "bottom_right")
        ,
    },
    .{
        .name = "ui.set_offset",
        .module = "ui",
        .signature = "ui.set_offset(self, x, y)",
        .summary = "Displacement from the resolved anchor point, in canvas pixels.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number, .doc = "horizontal offset" },
            .{ .name = "y", .kind = .number, .doc = "vertical offset, positive down" },
        },
        .returns = &.{},
        .example =
        \\ui.set_offset(self, -16, -16)  -- 16px in from the corner
        ,
    },
    .{
        .name = "ui.set_size",
        .module = "ui",
        .signature = "ui.set_size(self, w, h)",
        .summary = "Widget size in canvas pixels (ignored by `full_rect` and by the axis a stretch preset fills).",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "w", .kind = .number, .doc = "width in canvas pixels" },
            .{ .name = "h", .kind = .number, .doc = "height in canvas pixels" },
        },
        .returns = &.{},
        .example =
        \\ui.set_size(self, 220, 48)
        ,
    },
    .{
        .name = "ui.set_pivot",
        .module = "ui",
        .signature = "ui.set_pivot(self, x, y)",
        .summary = "Where the anchor point sits on the widget: 0,0 is its top-left, 0.5,0.5 centres it.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "x", .kind = .number, .doc = "0..1 across the width" },
            .{ .name = "y", .kind = .number, .doc = "0..1 down the height" },
        },
        .returns = &.{},
        .example =
        \\ui.set_pivot(self, 0.5, 0.5)  -- centre the box on its anchor
        ,
    },
    .{
        .name = "ui.set_margin",
        .module = "ui",
        .signature = "ui.set_margin(self, top, right, bottom, left)",
        .summary = "The insets the stretch presets use. Ignored by the nine point anchors.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "top", .kind = .number },
            .{ .name = "right", .kind = .number },
            .{ .name = "bottom", .kind = .number },
            .{ .name = "left", .kind = .number },
        },
        .returns = &.{},
        .example =
        \\ui.set_anchor(self, "full_rect")
        \\ui.set_margin(self, 8, 8, 8, 8)  -- 8px border around the whole canvas
        ,
    },
    .{
        .name = "ui.set_order",
        .module = "ui",
        .signature = "ui.set_order(self, order)",
        .summary = "Paint and hit-test tie-break: a higher order draws later and wins a click. Equal orders fall back to spawn order.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "order", .kind = .integer, .doc = "any integer; additive across widgets" },
        },
        .returns = &.{},
        .example =
        \\ui.set_order(self, 10)  -- a pause menu over the HUD
        ,
    },
    .{
        .name = "ui.set_visible",
        .module = "ui",
        .signature = "ui.set_visible(self, visible)",
        .summary = "Whether the widget is drawn this frame.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "visible", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\ui.set_visible(self, game.paused)
        ,
    },
    .{
        .name = "ui.set_interactive",
        .module = "ui",
        .signature = "ui.set_interactive(self, interactive)",
        .summary = "Whether the widget blocks world input and can be hovered/clicked. Labels and bars never capture regardless.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "interactive", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\ui.set_interactive(self, false)  -- a decorative panel, click-through
        ,
    },
    .{
        .name = "ui.set_text",
        .module = "ui",
        .signature = "ui.set_text(self, text)",
        .summary = "The widget's string: a label's body, a button's caption or a bar's text. Truncated at 128 bytes.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "text", .kind = .string, .doc = "the text to draw (max 128 bytes, silently truncated)" },
        },
        .returns = &.{},
        .example =
        \\ui.set_text(self, "Score: " .. game.score)
        ,
    },
    .{
        .name = "ui.set_font",
        .module = "ui",
        .signature = "ui.set_font(self, id)",
        .summary = "Which font the text uses: 0 is the engine default, any other id comes from `ui.font_load`.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "id", .kind = .integer, .doc = "font id from ui.font_load, or 0 for the default" },
        },
        .returns = &.{},
        .example =
        \\local title = ui.font_load("assets/fonts/Title.ttf", 48)
        \\ui.set_font(self, title)
        ,
    },
    .{
        .name = "ui.set_color",
        .module = "ui",
        .signature = "ui.set_color(self, r, g, b, a)",
        .summary = "The widget's primary colour: a label's text, a panel's fill, a button's caption or a bar's fill.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
            .{ .name = "a", .kind = .number, .doc = "alpha 0..1" },
        },
        .returns = &.{},
        .example =
        \\ui.set_color(self, 1, 0.85, 0.2, 1)  -- HUD gold
        ,
    },
    .{
        .name = "ui.set_colors",
        .module = "ui",
        .signature = "ui.set_colors(self, normal, hover, pressed, text)",
        .summary = "A button's four colours, each a `{ r, g, b, a }` array (alpha optional). A nil table leaves that colour unchanged.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "normal", .kind = .table, .doc = "{ r, g, b, a } when idle" },
            .{ .name = "hover", .kind = .table, .doc = "{ r, g, b, a } under the pointer" },
            .{ .name = "pressed", .kind = .table, .doc = "{ r, g, b, a } while held" },
            .{ .name = "text", .kind = .table, .doc = "{ r, g, b, a } for the caption" },
        },
        .returns = &.{},
        .example =
        \\ui.set_colors(self,
        \\  { 0.2, 0.2, 0.25, 1 },
        \\  { 0.3, 0.3, 0.38, 1 },
        \\  { 0.1, 0.1, 0.15, 1 },
        \\  { 1, 1, 1, 1 })
        ,
    },
    .{
        .name = "ui.set_border",
        .module = "ui",
        .signature = "ui.set_border(self, r, g, b, a, width)",
        .summary = "A panel's outline. Zero width or zero alpha draws none.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "r", .kind = .number, .doc = "red 0..1" },
            .{ .name = "g", .kind = .number, .doc = "green 0..1" },
            .{ .name = "b", .kind = .number, .doc = "blue 0..1" },
            .{ .name = "a", .kind = .number, .doc = "alpha 0..1" },
            .{ .name = "width", .kind = .number, .doc = "border thickness in pixels" },
        },
        .returns = &.{},
        .example =
        \\ui.set_border(self, 1, 1, 1, 0.6, 2)
        ,
    },
    .{
        .name = "ui.set_show_text",
        .module = "ui",
        .signature = "ui.set_show_text(self, show)",
        .summary = "Whether a progress bar draws its text (e.g. \"7 / 10\") over the fill.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "show", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\ui.set_show_text(self, true)
        ,
    },
    .{
        .name = "ui.set_value",
        .module = "ui",
        .signature = "ui.set_value(self, value)",
        .summary = "A progress bar's fill, clamped to 0..1.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "value", .kind = .number, .doc = "0..1 fraction filled" },
        },
        .returns = &.{},
        .example =
        \\ui.set_value(self, self.hp / self.max_hp)
        ,
    },
    .{
        .name = "ui.set_align",
        .module = "ui",
        .signature = "ui.set_align(self, align)",
        .summary = "A label's horizontal alignment inside its rect: \"left\", \"center\" or \"right\".",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "align", .kind = .string, .doc = "\"left\" | \"center\" | \"right\"" },
        },
        .returns = &.{},
        .example =
        \\ui.set_align(self, "center")
        ,
    },
    .{
        .name = "ui.set_enabled",
        .module = "ui",
        .signature = "ui.set_enabled(self, enabled)",
        .summary = "A button's enabled flag. A disabled button is inert: no hover, no click, no pointer capture.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "enabled", .kind = .boolean },
        },
        .returns = &.{},
        .example =
        \\ui.set_enabled(self, game.can_resume)
        ,
    },
    .{
        .name = "ui.measure",
        .module = "ui",
        .signature = "ui.measure(self, text) -> number, number",
        .summary = "The pixel size `text` would occupy in this widget's font. Nil when no UI system is wired.",
        .params = &.{
            .{ .name = "self", .kind = .actor },
            .{ .name = "text", .kind = .string, .doc = "the string to measure" },
        },
        .returns = &.{
            .{ .kind = .number, .doc = "width in pixels" },
            .{ .kind = .number, .doc = "height in pixels (the line box)" },
        },
        .example =
        \\local w, h = ui.measure(self, "Game Over")
        ,
    },
    .{
        .name = "ui.rect",
        .module = "ui",
        .signature = "ui.rect(self) -> number, number, number, number",
        .summary = "The screen-pixel rect the UI system resolved this frame: x, y, width, height.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{
            .{ .kind = .number, .doc = "x of the top-left corner" },
            .{ .kind = .number, .doc = "y of the top-left corner" },
            .{ .kind = .number, .doc = "width in pixels" },
            .{ .kind = .number, .doc = "height in pixels" },
        },
        .example =
        \\local x, y, w, h = ui.rect(self)
        ,
    },
    .{
        .name = "ui.hovered",
        .module = "ui",
        .signature = "ui.hovered(self) -> boolean",
        .summary = "True while the pointer is over this widget.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .boolean, .doc = "true when the pointer is over the widget" }},
        .example =
        \\if ui.hovered(self) then ui.set_color(self, 1, 1, 1, 1) end
        ,
    },
    .{
        .name = "ui.pressed",
        .module = "ui",
        .signature = "ui.pressed(self) -> boolean",
        .summary = "True while this button is being held down.",
        .params = &.{.{ .name = "self", .kind = .actor }},
        .returns = &.{.{ .kind = .boolean, .doc = "true while held" }},
        .example =
        \\if ui.pressed(self) then log.info("charging") end
        ,
    },
    .{
        .name = "ui.font_load",
        .module = "ui",
        .signature = "ui.font_load(path, px) -> integer",
        .summary = "Loads (or returns a cached) TTF at `px` pixels and returns its id for `ui.set_font`. 0 when unreadable.",
        .params = &.{
            .{ .name = "path", .kind = .string, .doc = "TTF path, relative to the project root" },
            .{ .name = "px", .kind = .number, .doc = "pixel height to rasterize at" },
        },
        .returns = &.{.{ .kind = .integer, .doc = "font id for ui.set_font; 0 when the file could not be read" }},
        .example =
        \\self.title_font = ui.font_load("assets/fonts/Title.ttf", 48)
        ,
    },
    .{
        .name = "ui.rml_load",
        .module = "ui",
        .signature = "ui.rml_load(path) -> boolean",
        .summary = "Loads and shows an .rml document in the GameContext. Native ember.ui facade; false when no context exists.",
        .params = &.{.{ .name = "path", .kind = .string, .doc = ".rml path relative to the project" }},
        .returns = &.{.{ .kind = .boolean, .doc = "true when the document was loaded" }},
        .example =
        \\ui.rml_load("hud.rml")
        ,
    },
    .{
        .name = "ui.rml_text",
        .module = "ui",
        .signature = "ui.rml_text(id, text)",
        .summary = "Sets an element's inner RML by stable id in the game document.",
        .params = &.{
            .{ .name = "id", .kind = .string, .doc = "element id" },
            .{ .name = "text", .kind = .string, .doc = "replacement markup/text" },
        },
        .returns = &.{},
        .example =
        \\ui.rml_text("score", "SCORE 42")
        ,
    },
    .{
        .name = "ui.rml_value",
        .module = "ui",
        .signature = "ui.rml_value(id, value)",
        .summary = "Writes the value of a form control in the game document.",
        .params = &.{
            .{ .name = "id", .kind = .string, .doc = "element id" },
            .{ .name = "value", .kind = .string, .doc = "new value" },
        },
        .returns = &.{},
        .example =
        \\ui.rml_value("name", player_name)
        ,
    },
    .{
        .name = "ui.rml_style",
        .module = "ui",
        .signature = "ui.rml_style(id, property, value)",
        .summary = "Sets one RCSS property on a game-document element.",
        .params = &.{
            .{ .name = "id", .kind = .string, .doc = "element id" },
            .{ .name = "property", .kind = .string, .doc = "RCSS property name" },
            .{ .name = "value", .kind = .string, .doc = "RCSS value" },
        },
        .returns = &.{},
        .example =
        \\ui.rml_style("health_fill", "width", "180px")
        ,
    },
    .{
        .name = "ui.rml_class",
        .module = "ui",
        .signature = "ui.rml_class(id, class, on)",
        .summary = "Sets or clears a class on a game-document element.",
        .params = &.{
            .{ .name = "id", .kind = .string, .doc = "element id" },
            .{ .name = "class", .kind = .string, .doc = "class name" },
            .{ .name = "on", .kind = .boolean, .doc = "true to set, false to clear" },
        },
        .returns = &.{},
        .example =
        \\ui.rml_class("banner", "warning", hp < 20)
        ,
    },
    .{
        .name = "ui.rml_click",
        .module = "ui",
        .signature = "ui.rml_click(id) -> boolean",
        .summary = "Consumes one queued click for this element. Use it in update; no Lua callback or allocation is kept.",
        .params = &.{.{ .name = "id", .kind = .string, .doc = "element id" }},
        .returns = &.{.{ .kind = .boolean, .doc = "true when a click was waiting" }},
        .example =
        \\if ui.rml_click("buy") then buy_item() end
        ,
    },
    .{
        .name = "ui.rml_pointer",
        .module = "ui",
        .signature = "ui.rml_pointer() -> boolean",
        .summary = "True while the pointer is over an interactive element of the game document.",
        .params = &.{},
        .returns = &.{.{ .kind = .boolean, .doc = "true when the HUD owns the pointer" }},
        .example =
        \\if ui.rml_pointer() then return end  -- do not attack while clicking the HUD
        ,
    },
};

// ── Numeric constants ──────────────────────────────────────────────────────
//
// The engine's `math` table SHADOWS Lua's own `math`. Lua 5.1 does have
// `math.pi`, but the shadow has no such field, so a script that asks for pi
// gets `nil` and a silent NaN. These two are the constants every 2D game
// needs; adding one means three things, just like a binding: the registry
// entry, the field installed on the module table, and the generated stub.

pub const constants = [_]Constant{
    .{
        .name = "math.pi",
        .module = "math",
        .literal = "3.141592653589793",
        .value = std.math.pi,
        .summary = "The circle constant (π). The engine's `math` table shadows Lua's, which has no pi of its own.",
        .example =
        \\local circumference = math.tau * radius
        \\local half_turn = math.pi
        ,
    },
    .{
        .name = "math.tau",
        .module = "math",
        .literal = "6.283185307179586",
        .value = std.math.tau,
        .summary = "One full turn in radians (2π). Prefer it over `2 * math.pi` for angles.",
        .example =
        \\actor.set_rotation(self, math.tau * 0.25)
        ,
    },
};

// ── Lookup and the registration gate ────────────────────────────────────────

/// Finds a binding's metadata by its fully-qualified Lua name, or null.
pub fn find(name: []const u8) ?Binding {
    for (bindings) |b| {
        if (std.mem.eql(u8, b.name, name)) return b;
    }
    return null;
}

/// True when `name` is documented (used by the stub generator's sanity check).
pub fn isDocumented(name: []const u8) bool {
    return find(name) != null;
}

/// Finds a constant by its fully-qualified Lua name.
pub fn findConstant(name: []const u8) ?Constant {
    for (constants) |c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
}

/// The constant counterpart of `assertAllDocumented`, in both directions:
/// a field installed in Lua but not described here is an invisible API, and
/// a described field that nobody installs teaches a `nil` to every script.
pub fn assertConstantsRegistered(comptime registered: []const []const u8) void {
    inline for (registered) |name| {
        const c = comptime findConstant(name) orelse
            @compileError("constant '" ++ name ++ "' is registered but has no metadata entry");
        comptime {
            if (c.summary.len == 0 or c.example.len == 0 or c.literal.len == 0)
                @compileError("constant '" ++ name ++ "' has empty metadata");
        }
    }
    inline for (constants) |c| {
        const registered_c = comptime blk: {
            for (registered) |name| {
                if (std.mem.eql(u8, c.name, name)) break :blk true;
            }
            break :blk false;
        };
        if (!registered_c)
            @compileError("constant '" ++ c.name ++ "' has metadata but is not installed in Lua");
    }
}

/// The "no metadata → the binding does not merge" rule, mechanically.
///
/// Two directions, both compile errors:
///   1. a registered name with no entry here → a binding shipped undocumented;
///   2. an entry here that is never registered → documentation for something
///      that does not exist (a stale doc is worse than none: it teaches a call
///      that will fail at runtime).
/// Plus a completeness check on each entry, so a half-filled Binding cannot
/// pass by accident.
pub fn assertAllDocumented(comptime registered: []const []const u8) void {
    // The quota is the SIZE of the registry, squared: `find` is a linear scan
    // and the gate calls it once per registered name. At 100 000 branches the
    // gate stopped compiling at 317 bindings — the build failed with an
    // evaluation error about a stub generator, on a change that had nothing to
    // do with it. The quota is raised with the registry, not by hand: a
    // binding added later must not need a second trip to this file.
    @setEvalBranchQuota(2_000_000);
    // Direction 1: every registered name must have an entry.
    inline for (registered) |name| {
        const b = comptime find(name) orelse
            @compileError("binding '" ++ name ++ "' is registered but has no metadata entry (add it to metadata.bindings)");
        comptime {
            if (b.summary.len == 0 or b.example.len == 0 or b.signature.len == 0)
                @compileError("binding '" ++ name ++ "' has empty metadata: signature, summary and example are all mandatory");
        }
    }
    // Direction 2: every entry here must be REGISTERED. This is the gate the
    // phantom functions slipped through: `environment.set_sky` and the three
    // tilemap helpers were documented (and emitted into the stubs) long after
    // their C functions were gone, and direction 1 alone could not see it — it
    // only asks whether the names Lua HAS are described, never whether the
    // names we DESCRIBE exist. `registered` arrives here at comptime from
    // `bindings.zig`, so the whole check is compile-time too: a stale entry is
    // a compile error, not a stub that teaches a call which fails at runtime.
    inline for (bindings) |b| {
        // `comptime blk` matters: a plain `var` would make the flag runtime in a
        // non-`comptime` call (as in the identity test below), and the
        // `@compileError` would then fire for EVERY binding whether registered
        // or not. The block keeps the whole comparison on Zig's compile stack.
        const registered_b = comptime blk: {
            for (registered) |name| {
                if (std.mem.eql(u8, b.name, name)) break :blk true;
            }
            break :blk false;
        };
        if (!registered_b)
            @compileError("binding '" ++ b.name ++ "' has metadata but is not registered (remove the metadata entry or add it to registered_names)");
    }
}

test "every binding has a summary and an example" {
    // The comptime block above already guarantees this at compile time; the
    // test makes the invariant explicit and fails loudly if it ever regresses.
    for (bindings) |b| {
        try std.testing.expect(b.summary.len > 0);
        try std.testing.expect(b.example.len > 0);
        try std.testing.expect(b.signature.len > 0);
    }
}

test "find resolves a fully-qualified name" {
    const b = find("actor.get_position").?;
    try std.testing.expectEqualStrings("actor", b.module);
    try std.testing.expectEqual(@as(usize, 1), b.params.len);
    try std.testing.expectEqualStrings("self", b.params[0].name);
    try std.testing.expect(find("nope.nope") == null);
}

test "the math and vec2 modules are documented" {
    // The M3 criterion is "every API exposed to Lua has metadata + example";
    // these two modules are the ones the roadmap names explicitly.
    try std.testing.expect(find("math.clamp") != null);
    try std.testing.expect(find("math.move_toward") != null);
    try std.testing.expect(find("math.remap") != null);
    try std.testing.expect(find("vec2.dist") != null);
    try std.testing.expect(find("vec2.reflect") != null);
    try std.testing.expect(find("actor.is_within_radius") != null);
}

test "assertAllDocumented accepts the exact registry" {
    // Build the name list at comptime from the registry (the identity case the
    // real registration uses): it must pass, proving the gate accepts a registry
    // that matches itself.
    const names = comptime blk: {
        var arr: [bindings.len][]const u8 = undefined;
        for (bindings, &arr) |b, *n| n.* = b.name;
        break :blk arr;
    };
    assertAllDocumented(&names);
}

test "the math constants are documented with a literal and an example" {
    try std.testing.expect(findConstant("math.pi") != null);
    try std.testing.expect(findConstant("math.tau") != null);
    try std.testing.expect(findConstant("math.e") == null);
    const names = comptime blk: {
        var arr: [constants.len][]const u8 = undefined;
        for (constants, &arr) |c, *n| n.* = c.name;
        break :blk arr;
    };
    assertConstantsRegistered(&names);
}
