//! Physics port — the backend-agnostic contract (ROADMAP M4).
//!
//! This file is the same shape as `render/render.zig`: a `VTable` that a backend
//! fulfills, plus thin forwarding methods. That is deliberate, not decoration —
//! it is what makes the engine replaceable. Box2D today, PhysX or a custom
//! solver later: a backend implements this table, and nothing above it (the ECS
//! components, the fixed-step driver, the Lua bindings) changes. Swapping
//! engines is writing one file, not auditing the engine.
//!
//! ## Why the world is opaque
//!
//! Every handle here (`BodyId`, `ShapeId`) is engine-local. No caller stores a
//! `b2Body*`, and nothing above this file can: a Box2D world pointer would leak
//! the backend into the ECS, into save files and into the public API, which is
//! exactly the coupling `render.zig` exists to prevent.
//!
//! ## The values that DO cross the boundary
//!
//! Plain scalars and two-vectors, all trivially serializable. Save/load
//! (spec §6) writes these, never a vendor handle.

const std = @import("std");
const core_math = @import("core").math;

pub const Vec2 = core_math.Vec2;

/// spec §6: physics runs at a fixed 60 Hz. Not a default — the constant the
/// determinism contract is defined against.
pub const fixed_hz: f32 = 60.0;
pub const fixed_dt: f32 = 1.0 / fixed_hz;

/// spec §3.3: at most one catch-up step per frame. A slow frame must never
/// trigger a death spiral of accumulated simulation.
pub const max_catch_up_steps: u32 = 1;

/// How a body moves. Named after the concept, not after Box2D's typedef, so a
/// different backend maps onto it without the vocabulary leaking.
pub const BodyType = enum {
    /// Never moves. Walls, terrain, static platforms.
    fixed,
    /// Moved by the game, not by forces. Players on rails, moving platforms.
    kinematic,
    /// Moved by forces and collisions. The things that fall.
    dynamic,

    pub fn isMovable(self: BodyType) bool {
        return self != .fixed;
    }
};

/// An opaque body handle. `index` locates it in the backend; `generation`
/// invalidates stale handles so a recycled slot is not mistaken for the body
/// that used to live there (the same scheme the ECS uses for `Entity`).
pub const BodyId = struct {
    index: u32 = invalid_index,
    generation: u32 = 0,

    pub const invalid_index = std.math.maxInt(u32);
    pub const none = BodyId{};

    pub fn isNone(self: BodyId) bool {
        return self.index == invalid_index;
    }
};

pub const ShapeId = struct {
    index: u32 = invalid_index,
    generation: u32 = 0,

    pub const invalid_index = std.math.maxInt(u32);
    pub const none = ShapeId{};

    pub fn isNone(self: ShapeId) bool {
        return self.index == invalid_index;
    }
};

/// The shapes M4 supports. A polygon is carried as a fixed-size vertex buffer
/// so the struct stays plain data (no slices) and can live in a component.
pub const max_polygon_vertices = 8;

pub const ShapeKind = enum {
    box,
    circle,
    capsule,
    /// A circle swept along the y axis: half-width `half_extents.x`, half-height
    /// `half_extents.y`. Distinct from `capsule` in that it is FLAT on the ends,
    /// which matters for stacking and for a barrel that must not roll.
    cylinder,
    polygon,
};

/// How many sides a cylinder is approximated with.
///
/// Box2D has no cylinder, so one is built as a regular polygon. Six is the
/// smallest that reads as round at gameplay scale and is enough for a collider;
/// more sides buy accuracy nobody can see and cost contact tests on every
/// touching body. Exposed as a constant because "why is my barrel not round" is
/// a question with a number as its answer.
pub const cylinder_sides: usize = 8;

pub const Shape = struct {
    kind: ShapeKind = .box,
    filter: Filter = Filter.pass_all,
    /// Half-extents for `box` (width/2, height/2).
    half_extents: Vec2 = .{ .x = 0.5, .y = 0.5 },
    /// Radius for `circle`; x also used as the radius for `capsule`, y as the
    /// half-height between the cap centres. For `cylinder`, both components are
    /// the half-extents and `radius` is derived from them by the adapter.
    radius: f32 = 0.5,
    /// Local offset from the body's transform. Lets one body carry several
    /// shapes in different places (a character's head and torso).
    offset: Vec2 = .{},
    /// Polygon vertices, local space, only for `kind == .polygon`.
    polygon: [max_polygon_vertices]Vec2 = @splat(Vec2{}),
    polygon_count: u8 = 0,
    /// True for a sensor: reports overlaps but generates no contact response.
    is_sensor: bool = false,
};

/// Surface response. Kept separate from `Shape` because two shapes on the same
/// body routinely want different materials (a bouncy ball, a grippy foot).
pub const Material = struct {
    density: f32 = 1.0,
    friction: f32 = 0.3,
    restitution: f32 = 0.0,
};

pub const Gravity = struct {
    x: f32 = 0.0,
    /// +Y is DOWN in this engine's world space (screen coordinates), so
    /// "down" is positive. Stating it here rather than assuming it is what
    /// keeps the next backend from guessing wrong.
    y: f32 = 9.8,
};

pub const BodyDesc = struct {
    body_type: BodyType = .dynamic,
    position: Vec2 = .{},
    rotation: f32 = 0.0,
    /// Velocity in units/second.
    linear_velocity: Vec2 = .{},
    /// Angular velocity in radians/second, positive clockwise on screen.
    angular_velocity: f32 = 0.0,
    linear_damping: f32 = 0.0,
    angular_damping: f32 = 0.0,
    /// Multiplies world gravity for this body. 0 is "unaffected" — how a
    /// flying enemy or a hovering platform is expressed, without the game
    /// having to fight the gravity vector each frame.
    gravity_scale: f32 = 1.0,
    /// A dynamic body with rotation locked: the default for a character or a
    /// platform that must not tip over. Cheaper than pinning the angular
    /// velocity every frame, and it does not fight the solver.
    fixed_rotation: bool = false,
    /// Starts asleep, so a scene of settled bodies costs nothing until touched.
    is_bullet: bool = false,
    allow_sleep: bool = true,
    awake: bool = true,
};

/// What a body looks like after a step. The ECS writes this into `Transform`.
pub const Transform = struct {
    position: Vec2 = .{},
    rotation: f32 = 0.0,
};

pub const Velocity = struct {
    linear: Vec2 = .{},
    angular: f32 = 0.0,
};

/// A ray hit, in the port's own vocabulary (no `b2CastResult` crosses).
pub const RayHit = struct {
    /// 0..1 along the ray, where 0 is `p1`.
    fraction: f32 = 0,
    point: Vec2 = .{},
    normal: Vec2 = .{},
    body: BodyId = .none,
    shape: ShapeId = .none,
};

/// Per-step counters, mirroring `render.FrameStats`: a CI run without a GPU (or
/// without a real solver) still measures the frame structure.
pub const StepStats = struct {
    bodies: u32 = 0,
    shapes: u32 = 0,
    contacts: u32 = 0,
    islands: u32 = 0,
    /// Bodies the solver has put to sleep.
    ///
    /// This is the number that decides whether an open world is affordable. A
    /// sleeping body costs nothing to step, so the cost of a scene is its
    /// AWAKE bodies, not its total. Watching this catch up to `bodies` is how
    /// you know a settled level has actually stopped costing money.
    sleeping: u32 = 0,
    /// Simulation time spent inside `step`, measured by the driver.
    step_ms: f32 = 0,

    // ── Broadphase ───────────────────────────────────────────────────────────
    //
    // Box2D keeps a dynamic AABB tree over every moving shape and a second one
    // over the static ones, and a contact only exists between pairs the tree
    // says are close. That is the whole reason 2 000 bodies do not cost
    // 2 000-squared: the tree turns "who could possibly touch" into a handful of
    // candidate pairs.
    //
    // These are exposed because the broadphase is the one part of a solver that
    // can fail SILENTLY and still look fine -- a broadphase that stopped
    // rejecting pairs would not crash, it would just get slower, and the only
    // way to notice is to watch the numbers.
    //
    // `pairs_per_step` is the one that matters: it is how many pairs the solver
    // actually solved. Divide it by the body count and a healthy world is a
    // small number; a number climbing toward N means the tree is no longer
    // helping, which is what a badly scaled world looks like before it becomes
    // a stutter.
    broadphase_pairs: u32 = 0,
    /// Height of the moving-body tree. Flat is good; logarithmic is expected.
    broadphase_height: u32 = 0,
    /// Height of the static tree. Static bodies never move, so this one should
    /// settle and stay put.
    broadphase_static_height: u32 = 0,
    /// Bytes the solver is holding for this world. The number that decides
    /// whether a large level fits in memory at all.
    solver_bytes: u32 = 0,

    /// Candidate pairs per simulated body, 0 when nothing is simulated.
    ///
    /// The single health number for a broadphase. Below ~4 a tree is doing its
    /// job; approaching the body count means it is not.
    pub fn pairsPerBody(self: StepStats) f64 {
        if (self.bodies == 0) return 0.0;
        return @as(f64, @floatFromInt(self.broadphase_pairs)) / @as(f64, @floatFromInt(self.bodies));
    }
};

/// The contract. One row per capability; a backend that cannot do something
/// must say so in its own file rather than silently no-op.
/// Which shapes a body may interact with, as raw bits.
///
/// Carried on the shape rather than the body because one body routinely has
/// several shapes that answer to different things — a character's head stops
/// projectiles, its feet stop the floor, and its pickup sensor stops nothing.
/// A body-wide filter cannot express that and would force three bodies.
/// The `cylinder` primitive, as the convex polygon Box2D will actually build.
///
/// Kept here rather than in the adapter so the approximation is part of the
/// PORT's definition and not a property of this backend: a different solver
/// would get the same shape, and a saved scene means the same thing everywhere.
pub fn cylinderHull(radius_x: f32, radius_y: f32) [cylinder_sides]Vec2 {
    var out: [cylinder_sides]Vec2 = undefined;
    const n: f32 = @floatFromInt(cylinder_sides);
    var i: usize = 0;
    while (i < cylinder_sides) : (i += 1) {
        // Start at -90 degrees so the polygon has a FLAT top and bottom, which
        // is what makes a stacked column of barrels stable. A cylinder rotated
        // by half a step has a vertex at the top, and a barrel on another barrel
        // then balances on that vertex and rolls.
        const a = -std.math.pi / 2.0 + @as(f32, @floatFromInt(i)) * 2.0 * std.math.pi / n;
        out[i] = .{ .x = @cos(a) * radius_x, .y = @sin(a) * radius_y };
    }
    return out;
}

pub const Filter = struct {
    /// The bit(s) this shape is on.
    category_bits: u64 = ~@as(u64, 0),
    /// The bit(s) this shape is willing to interact with.
    mask_bits: u64 = ~@as(u64, 0),

    /// The permissive default, so a project that never sets a layer behaves
    /// exactly like a project that has no layers at all.
    pub const pass_all = Filter{};
};

/// One contact transition, in the port's vocabulary.
///
/// `began` distinguishes a touch starting from one persisting, which is the
/// difference between "a foot touched the ground" (an event) and "a foot is on
/// the ground" (a state). Collapsing the two is how jump logic ends up firing
/// every frame.
pub const Contact = struct {
    a: BodyId,
    b: BodyId,
    began: bool,
    ended: bool,
    /// Closing speed in units/second at the moment of the transition, so a
    /// landing can be told from a brush against a wall.
    approach_speed: f32,
    /// World-space impact point and the normal pointing from body `a` to
    /// body `b`. Box2D only publishes these on HIT events; begin/end events
    /// carry shape ids alone, so a transition reports (0, 0) and gameplay
    /// that needs the geometry asks `physics.contact_geometry` instead.
    point_x: f32 = 0,
    point_y: f32 = 0,
    normal_x: f32 = 0,
    normal_y: f32 = 0,
};

/// An axis-aligned box in world units, for volume queries.
pub const Aabb = struct {
    min_x: f32,
    min_y: f32,
    max_x: f32,
    max_y: f32,

    pub fn centred(x: f32, y: f32, half_w: f32, half_h: f32) Aabb {
        return .{ .min_x = x - half_w, .min_y = y - half_h, .max_x = x + half_w, .max_y = y + half_h };
    }
};

pub const VTable = struct {
    const Self = @This();

    createWorld: *const fn (gravity: Gravity) ?*anyopaque,
    destroyWorld: *const fn (ctx: *anyopaque) void,

    /// World-level settings. These are the knobs `project.config [physics]`
    /// owns. They live on the VTABLE, not on individual bodies: setting every
    /// body's `gravity_scale` is NOT the same as changing the world's gravity —
    /// a body created tomorrow would still get the old value. Both setters must
    /// be safe to call on a live world, because a config reload does exactly
    /// that, with bodies already asleep in it.
    setGravity: *const fn (ctx: *anyopaque, gravity: Gravity) void,
    getGravity: *const fn (ctx: *anyopaque) Gravity,
    /// Box2D v3 calls this the sub-step count. 1..16; the backend clamps, so a
    /// malformed config cannot turn a step into a zero-iteration no-op.
    setSolverIterations: *const fn (ctx: *anyopaque, iterations: u32) void,
    getSolverIterations: *const fn (ctx: *anyopaque) u32,

    createBody: *const fn (ctx: *anyopaque, desc: BodyDesc) ?BodyId,
    destroyBody: *const fn (ctx: *anyopaque, body: BodyId) void,
    setBodyType: *const fn (ctx: *anyopaque, body: BodyId, t: BodyType) void,
    setTransform: *const fn (ctx: *anyopaque, body: BodyId, xf: Transform) void,
    getTransform: *const fn (ctx: *anyopaque, body: BodyId) Transform,
    setVelocity: *const fn (ctx: *anyopaque, body: BodyId, v: Velocity) void,
    getVelocity: *const fn (ctx: *anyopaque, body: BodyId) Velocity,
    setGravityScale: *const fn (ctx: *anyopaque, body: BodyId, scale: f32) void,
    getGravityScale: *const fn (ctx: *anyopaque, body: BodyId) f32,
    // Body options that gameplay/editor can change AFTER creation. Each has a
    // getter because the sync compares before writing: these setters must not
    // be called blindly on a sleeping body, or nothing in the world is ever
    // allowed to stay asleep. A backend that cannot change one still has to
    // fill the slot (no-ops and defaults are fine) so the port stays whole.
    setLinearDamping: *const fn (ctx: *anyopaque, body: BodyId, damping: f32) void,
    getLinearDamping: *const fn (ctx: *anyopaque, body: BodyId) f32,
    setAngularDamping: *const fn (ctx: *anyopaque, body: BodyId, damping: f32) void,
    getAngularDamping: *const fn (ctx: *anyopaque, body: BodyId) f32,
    setFixedRotation: *const fn (ctx: *anyopaque, body: BodyId, fixed: bool) void,
    isFixedRotation: *const fn (ctx: *anyopaque, body: BodyId) bool,
    setBullet: *const fn (ctx: *anyopaque, body: BodyId, bullet: bool) void,
    isBullet: *const fn (ctx: *anyopaque, body: BodyId) bool,
    setAwake: *const fn (ctx: *anyopaque, body: BodyId, awake: bool) void,
    /// Takes a body out of the simulation AND out of every spatial query.
    ///
    /// This is the single primitive the whole activity system rests on: a
    /// disabled body is not stepped and does not appear in the broadphase, so
    /// it costs nothing at all — not "a little", nothing. It is stronger than
    /// sleeping (which still occupies a slot and keeps its contacts) and much
    /// cheaper than destroying and rebuilding the body.
    setEnabled: *const fn (ctx: *anyopaque, body: BodyId, enabled: bool) void,
    /// An instantaneous change in momentum, applied at the body's centre of mass
    /// so it cannot spin the body — `applyImpulse` at the centre is the "jump"
    /// primitive, and a point impulse belongs in a separate call because the two
    /// answer different questions and conflating them makes jumps unpredictable.
    applyImpulse: *const fn (ctx: *anyopaque, body: BodyId, impulse: Vec2, wake: bool) void,
    /// The same impulse away from the centre, so it can spin the body.
    applyImpulseAt: *const fn (ctx: *anyopaque, body: BodyId, impulse: Vec2, point: Vec2, wake: bool) void,
    /// A force applied at the centre of mass, for ONE step. Box2D clears
    /// forces after each step, so a script that wants sustained thrust must
    /// call this every update — the same contract as Godot's `apply_force`.
    applyForce: *const fn (ctx: *anyopaque, body: BodyId, force: Vec2, wake: bool) void,
    /// A force at a world point: the same force can spin the body when it is
    /// applied away from the centre of mass.
    applyForceAt: *const fn (ctx: *anyopaque, body: BodyId, force: Vec2, point: Vec2, wake: bool) void,
    applyTorque: *const fn (ctx: *anyopaque, body: BodyId, torque: f32, wake: bool) void,
    applyAngularImpulse: *const fn (ctx: *anyopaque, body: BodyId, impulse: f32, wake: bool) void,
    /// Inertia-aware conversion from a desired velocity change to an impulse.
    getMass: *const fn (ctx: *anyopaque, body: BodyId) f32,

    createShape: *const fn (ctx: *anyopaque, body: BodyId, shape: Shape, mat: Material) ?ShapeId,
    destroyShape: *const fn (ctx: *anyopaque, shape: ShapeId) void,

    /// One fixed step. Never called with a variable dt (spec §6): the driver
    /// owns the accumulator and this only ever sees `fixed_dt`.
    step: *const fn (ctx: *anyopaque, dt: f32) void,

    castRay: *const fn (ctx: *anyopaque, p1: Vec2, p2: Vec2, filter: Filter) ?RayHit,

    /// Every shape along the segment, in solver order. A visitor so the
    /// caller can bound the result list without the solver allocating.
    castRayAll: *const fn (
        ctx: *anyopaque,
        p1: Vec2,
        p2: Vec2,
        filter: Filter,
        visit: *const fn (user: *anyopaque, hit: RayHit) void,
        user: *anyopaque,
    ) void,

    /// Every shape whose bounds overlap `box`, under the same filter rules a
    /// contact would obey.
    ///
    /// This is the primitive an editor SELECTS with, and it is why it takes a
    /// filter rather than hitting everything: a selection box dragged across a
    /// level must not pick up the sensors, the triggers and the water, or every
    /// click selects the whole scene.
    ///
    /// A visitor, like `pollContacts`, so the caller never holds a pointer into
    /// the solver's memory.
    overlapBox: *const fn (
        ctx: *anyopaque,
        box: Aabb,
        filter: Filter,
        visit: *const fn (user: *anyopaque, shape: ShapeId) void,
        user: *anyopaque,
    ) void,

    /// Exact circle overlap through the solver's shape proxy. Unlike the
    /// ray-grid `overlapBox`, a small circle cannot miss a shape between rays.
    overlapCircle: *const fn (
        ctx: *anyopaque,
        centre: Vec2,
        radius: f32,
        filter: Filter,
        visit: *const fn (user: *anyopaque, shape: ShapeId) void,
        user: *anyopaque,
    ) void,

    stats: *const fn (ctx: *anyopaque) StepStats,

    /// Drains the contacts queued since the last step.
    ///
    /// A VISITOR rather than a returned slice: the queue lives in the solver's
    /// memory and the engine must not copy or free it, and a callback keeps the
    /// borrow honest — there is no way for a caller to hold the pointer past the
    /// next step without the type system complaining.
    ///
    /// Draining is destructive, which is the point: a contact that began last
    /// step and still holds must not be reported again this step.
    pollContacts: *const fn (
        ctx: *anyopaque,
        visit: *const fn (user: *anyopaque, c: Contact) void,
        user: *anyopaque,
    ) void,
};

/// Reported alongside errors so a bug report says "box2d", not "physics".
pub const BackendName = []const u8;

pub const World = struct {
    vtable: *const VTable,
    ctx: *anyopaque,
    name: BackendName = "unknown",

    pub fn step(self: World, dt: f32) void {
        self.vtable.step(self.ctx, dt);
    }
    pub fn stats(self: World) StepStats {
        return self.vtable.stats(self.ctx);
    }

    /// The world's gravity, changeable while bodies are already in it.
    pub fn setGravity(self: World, gravity: Gravity) void {
        self.vtable.setGravity(self.ctx, gravity);
    }
    pub fn getGravity(self: World) Gravity {
        return self.vtable.getGravity(self.ctx);
    }
    /// Solver sub-steps per fixed step. Higher is more accurate and slower.
    pub fn setSolverIterations(self: World, iterations: u32) void {
        self.vtable.setSolverIterations(self.ctx, iterations);
    }
    pub fn getSolverIterations(self: World) u32 {
        return self.vtable.getSolverIterations(self.ctx);
    }
    /// Casts a segment against whatever the filter allows.
    ///
    /// A `Filter`, not a body type, because a line-of-sight test is a QUERY and
    /// a query has to obey the same collision layers the solver does. Testing
    /// "is anything between here and there" against a preset that ignores
    /// layers means a trigger volume on a non-colliding layer still blocks
    /// sight, which is the single most confusing thing a 2D game can ship.
    pub fn castRay(self: World, p1: Vec2, p2: Vec2, filter: Filter) ?RayHit {
        return self.vtable.castRay(self.ctx, p1, p2, filter);
    }

    pub fn castRayAll(
        self: World,
        p1: Vec2,
        p2: Vec2,
        filter: Filter,
        visit: *const fn (user: *anyopaque, hit: RayHit) void,
        user: *anyopaque,
    ) void {
        self.vtable.castRayAll(self.ctx, p1, p2, filter, visit, user);
    }
    pub fn createBody(self: World, desc: BodyDesc) ?BodyId {
        return self.vtable.createBody(self.ctx, desc);
    }
    pub fn destroyBody(self: World, body: BodyId) void {
        self.vtable.destroyBody(self.ctx, body);
    }
    pub fn setBodyType(self: World, body: BodyId, t: BodyType) void {
        self.vtable.setBodyType(self.ctx, body, t);
    }
    pub fn setTransform(self: World, body: BodyId, xf: Transform) void {
        self.vtable.setTransform(self.ctx, body, xf);
    }
    pub fn getTransform(self: World, body: BodyId) Transform {
        return self.vtable.getTransform(self.ctx, body);
    }
    pub fn setVelocity(self: World, body: BodyId, v: Velocity) void {
        self.vtable.setVelocity(self.ctx, body, v);
    }
    pub fn getVelocity(self: World, body: BodyId) Velocity {
        return self.vtable.getVelocity(self.ctx, body);
    }
    pub fn setGravityScale(self: World, body: BodyId, scale: f32) void {
        self.vtable.setGravityScale(self.ctx, body, scale);
    }
    pub fn getGravityScale(self: World, body: BodyId) f32 {
        return self.vtable.getGravityScale(self.ctx, body);
    }
    /// Runtime body options. Routed through the port like every other solver
    /// capability so nothing above this file has to know which backend is live.
    pub fn setLinearDamping(self: World, body: BodyId, damping: f32) void {
        self.vtable.setLinearDamping(self.ctx, body, damping);
    }
    pub fn getLinearDamping(self: World, body: BodyId) f32 {
        return self.vtable.getLinearDamping(self.ctx, body);
    }
    pub fn setAngularDamping(self: World, body: BodyId, damping: f32) void {
        self.vtable.setAngularDamping(self.ctx, body, damping);
    }
    pub fn getAngularDamping(self: World, body: BodyId) f32 {
        return self.vtable.getAngularDamping(self.ctx, body);
    }
    pub fn setFixedRotation(self: World, body: BodyId, fixed: bool) void {
        self.vtable.setFixedRotation(self.ctx, body, fixed);
    }
    pub fn isFixedRotation(self: World, body: BodyId) bool {
        return self.vtable.isFixedRotation(self.ctx, body);
    }
    pub fn setBullet(self: World, body: BodyId, bullet: bool) void {
        self.vtable.setBullet(self.ctx, body, bullet);
    }
    pub fn isBullet(self: World, body: BodyId) bool {
        return self.vtable.isBullet(self.ctx, body);
    }
    pub fn setAwake(self: World, body: BodyId, awake: bool) void {
        self.vtable.setAwake(self.ctx, body, awake);
    }
    /// Enable/disable participation in the simulation.
    pub fn setEnabled(self: World, body: BodyId, enabled: bool) void {
        self.vtable.setEnabled(self.ctx, body, enabled);
    }
    /// Impulse at the centre of mass. `wake` is a separate argument because the
    /// two questions are separate: "make it move" and "make it move EVEN IF it
    /// is asleep" are different requests, and a sleeping body is usually an
    /// optimization the caller does not know about.
    pub fn applyImpulse(self: World, body: BodyId, impulse: Vec2, wake: bool) void {
        self.vtable.applyImpulse(self.ctx, body, impulse, wake);
    }

    pub fn applyImpulseAt(self: World, body: BodyId, impulse: Vec2, point: Vec2, wake: bool) void {
        self.vtable.applyImpulseAt(self.ctx, body, impulse, point, wake);
    }

    pub fn applyForce(self: World, body: BodyId, force: Vec2, wake: bool) void {
        self.vtable.applyForce(self.ctx, body, force, wake);
    }

    pub fn applyForceAt(self: World, body: BodyId, force: Vec2, point: Vec2, wake: bool) void {
        self.vtable.applyForceAt(self.ctx, body, force, point, wake);
    }

    pub fn applyTorque(self: World, body: BodyId, torque: f32, wake: bool) void {
        self.vtable.applyTorque(self.ctx, body, torque, wake);
    }

    pub fn applyAngularImpulse(self: World, body: BodyId, impulse: f32, wake: bool) void {
        self.vtable.applyAngularImpulse(self.ctx, body, impulse, wake);
    }

    pub fn getMass(self: World, body: BodyId) f32 {
        return self.vtable.getMass(self.ctx, body);
    }
    /// Every shape overlapping `box`. The editor's selection primitive.
    pub fn overlapBox(
        self: World,
        box: Aabb,
        filter: Filter,
        visit: *const fn (user: *anyopaque, shape: ShapeId) void,
        user: *anyopaque,
    ) void {
        self.vtable.overlapBox(self.ctx, box, filter, visit, user);
    }

    pub fn overlapCircle(
        self: World,
        centre: Vec2,
        radius: f32,
        filter: Filter,
        visit: *const fn (user: *anyopaque, shape: ShapeId) void,
        user: *anyopaque,
    ) void {
        self.vtable.overlapCircle(self.ctx, centre, radius, filter, visit, user);
    }

    /// Drains the contacts queued by the last `step`.
    pub fn pollContacts(
        self: World,
        visit: *const fn (user: *anyopaque, c: Contact) void,
        user: *anyopaque,
    ) void {
        self.vtable.pollContacts(self.ctx, visit, user);
    }
    pub fn createShape(self: World, body: BodyId, shape: Shape, mat: Material) ?ShapeId {
        return self.vtable.createShape(self.ctx, body, shape, mat);
    }
    pub fn destroyShape(self: World, shape: ShapeId) void {
        self.vtable.destroyShape(self.ctx, shape);
    }
    pub fn deinit(self: World) void {
        self.vtable.destroyWorld(self.ctx);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "handles round-trip and report their emptiness" {
    const none = BodyId{};
    try testing.expect(none.isNone());

    const real = BodyId{ .index = 7, .generation = 3 };
    try testing.expect(!real.isNone());
    try testing.expectEqual(@as(u32, 7), real.index);
    try testing.expectEqual(@as(u32, 3), real.generation);

    try testing.expect(ShapeId.none.isNone());
    try testing.expect(BodyType.dynamic.isMovable());
    try testing.expect(BodyType.kinematic.isMovable());
    try testing.expect(!BodyType.fixed.isMovable());
}

test "the fixed step is the one the determinism contract names" {
    // 60 Hz exactly: spec §6 defines determinism against this, and a change
    // here invalidates every recorded replay.
    try testing.expectEqual(@as(f32, 60.0), fixed_hz);
    try testing.expectApproxEqAbs(fixed_dt, 1.0 / 60.0, 1e-9);
    try testing.expectEqual(@as(u32, 1), max_catch_up_steps);
}

test "the default shape and material are sane" {
    const s = Shape{};
    try testing.expectEqual(ShapeKind.box, s.kind);
    try testing.expect(!s.is_sensor);
    try testing.expectEqual(@as(u8, 0), s.polygon_count);

    const m = Material{};
    try testing.expect(m.density > 0.0);
    try testing.expect(m.friction >= 0.0);
    try testing.expectEqual(@as(f32, 0.0), m.restitution);
}

test "gravity defaults to screen-space down" {
    // +Y grows downward here, so "down" is positive. A backend that assumes the
    // opposite silently launches every body off the top of the screen.
    const g = Gravity{};
    try testing.expectEqual(@as(f32, 0.0), g.x);
    try testing.expect(g.y > 0.0);
}
