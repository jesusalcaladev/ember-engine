//! Lifecycle observers: callbacks the World fires when an entity's component
//! set changes — a component added (`on_add`), removed (`on_remove`),
//! overwritten through `World.add` (`on_set`), or the entity despawned
//! (`on_despawn`). This is the Flecs-style observer surface: systems that need
//! to react to structure (indexes, physics bodies, editor dirty flags) hook
//! here instead of diffing the world every frame.
//!
//! Contract:
//! - Registration is load-time (`World.observe` refuses during a locked
//!   frame, like every other growth path) and dispatch is in registration
//!   order, synchronously, inside the structural operation that caused it.
//! - `on_add` fires AFTER the value is written (readable via `World.get`);
//!   `on_remove` fires BEFORE the row moves (the value is still readable);
//!   `on_set` fires after an overwrite; `on_despawn` fires first, while the
//!   entity is still fully readable.
//! - Callbacks must not change structure: `spawn`/`add`/`remove`/`despawn`
//!   panic if called from inside a callback (defer the work). Reading is free.
//! - Scene loading (`createRow`, the zson path) does not fire observers: it
//!   builds tens of thousands of rows in one pass, and observers are a
//!   live-simulation surface. Register after load, or rebuild from the world.
//! - With no observers registered (the common case) the dispatch cost is one
//!   length check per structural operation.

const world_mod = @import("world.zig");
const entity = @import("entity.zig");
const components = @import("components.zig");

pub const World = world_mod.World;
pub const Entity = entity.Entity;
pub const ComponentId = components.ComponentId;

/// One lifecycle listener. Every callback is optional; an observer that only
/// cares about despawns sets only `on_despawn`. `ctx` is the listener's own
/// state pointer, threaded through untouched.
pub const Observer = struct {
    ctx: ?*anyopaque = null,
    /// A component joined an entity (spawn with values, or `World.add` of a
    /// component it did not have). The value is already written.
    on_add: ?*const fn (ctx: ?*anyopaque, world: *World, e: Entity, id: ComponentId) void = null,
    /// A component is leaving an entity (`World.remove`). The value is still
    /// readable; this callback runs before the row moves.
    on_remove: ?*const fn (ctx: ?*anyopaque, world: *World, e: Entity, id: ComponentId) void = null,
    /// `World.add` overwrote a component the entity already had. No row moved.
    on_set: ?*const fn (ctx: ?*anyopaque, world: *World, e: Entity, id: ComponentId) void = null,
    /// The entity is being despawned. Runs once, before anything is removed.
    on_despawn: ?*const fn (ctx: ?*anyopaque, world: *World, e: Entity) void = null,
};
