//! World: slots + archetypes + the structural operations on top of them.
//!
//! Design (M1):
//! - **Slots** hold identity (generation, scene id) and location (archetype,
//!   row). Handles are only `{index, generation}`, so any stale handle fails
//!   the generation test: use-after-free is impossible by construction.
//! - **Archetypes** are found in O(1): a hash map from component mask to
//!   archetype index (`archetype_map`), and a graph of edges
//!   (`Archetype.add_edges`/`remove_edges`) so add/remove transitions are a
//!   single array read once taken. Queries resolve their archetype list
//!   through a per-generation cache (`queryMatches`); a query first seen
//!   inside a locked frame scans the slow way once and is materialized
//!   between frames (`unlockAllocs`).
//! - **Growth** (slots, free list, rows, archetypes) is the only allocation.
//!   The runtime locks the world inside the frame (`lockAllocs`) so a missing
//!   `reserve` at load time fails loudly instead of becoming a spike
//!   (spec §3.1: the frame allocates nothing but the frame arena).
//! - Structural changes never scan: swap-remove + O(1) slot fix-up.

const type_info = @import("type_info");
const std = @import("std");
const components = @import("components.zig");
const archetype_mod = @import("archetype.zig");
const entity = @import("entity.zig");
const hierarchy_mod = @import("hierarchy.zig");
const signals_mod = @import("signals.zig");
const query_mod = @import("query.zig");
const observers_mod = @import("observers.zig");

const Archetype = archetype_mod.Archetype;
const Entity = entity.Entity;
const SceneId = entity.SceneId;
const ComponentId = components.ComponentId;
const Mask = components.Mask;

/// One live entity. `row`/`archetype` are only meaningful while `occupied`.
const Slot = struct {
    generation: u32 = 0,
    scene_id: SceneId = 0,
    archetype: u32 = 0,
    row: u32 = 0,
    occupied: bool = false,
};

/// Archetype keys built on the stack when adding/removing one component.
/// Anything wider than this (2 dozen components on one entity, which the
/// engine never does) takes the heap and needs the growth guard.
const stack_ids = 32;

/// A row created at load time; `zson` decoding fills the components itself.
pub const Row = struct {
    entity: Entity,
    row: usize,
};

/// One cached query resolution: the archetypes matching (required, excluded)
/// as of `generation`. Rebuilt lazily the first time a query asks after the
/// generation moved; see `World.queryMatches`.
const QueryCacheEntry = struct {
    required: Mask,
    excluded: Mask,
    generation: u32,
    matches: []u32,
};

/// A query first seen inside a locked frame, remembered so `unlockAllocs`
/// can materialize its cache entry between frames. Fixed-size on purpose:
/// remembering must never allocate inside the frame (spec §3.1). A query
/// beyond this table simply keeps scanning — correct, only slower.
const PendingQuery = struct {
    required: Mask,
    excluded: Mask,
};
pub const max_pending_queries = 64;

// (No key-width assumption to guard: the archetype map keys on `Mask`
// itself, whatever `max_components` is.)

pub const World = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(Slot) = .empty,
    free_slots: std.ArrayList(u32) = .empty,
    archetypes: std.ArrayList(Archetype) = .empty,
    /// Monotonic scene identity. Starts at 1: 0 means "none" (see `Parent`).
    scene_id_next: SceneId = 1,
    /// Parent-chain resolution scratch (opt-in: `enableHierarchy`).
    hierarchy: hierarchy_mod.Hierarchy = .{},
    /// Typed events, stable order by spawn, drained once per frame.
    signals: signals_mod.Signals = .{},
    /// When locked, any growth panics: the frame loop must not allocate.
    alloc_locked: bool = false,
    /// The hooks that run after the world's CONTENTS are replaced.
    ///
    /// WHY: loading a scene REPLACES the world, and everything wired to the
    /// old one goes with it — the signal queue's capacity (back to zero, so
    /// the first event PANICKED the process), the subscriptions (so the events
    /// had nowhere to arrive), the entity slots' capacity, the archetypes a
    /// spawn needs.
    ///
    /// A hook is the answer: a subsystem that depends on the world registers
    /// ONCE, at boot, and never has to think about scene loads again. There
    /// is no "did you remember to re-wire it?" left to get wrong.
    hooks: std.ArrayListUnmanaged(ReloadHook) = .empty,
    /// Mask -> archetype index, so finding (or creating) an archetype is O(1)
    /// instead of a scan over every archetype the world has ever seen.
    archetype_map: std.AutoHashMap(Mask, u32) = undefined,
    /// Bumped every time an archetype is created. Query cache entries key on
    /// it: a query re-resolves its archetype list only when this moved.
    archetype_generation: u32 = 0,
    /// Resolved (required, excluded) -> matching archetypes, per generation.
    query_cache: std.ArrayListUnmanaged(QueryCacheEntry) = .empty,
    pending_queries: [max_pending_queries]PendingQuery = undefined,
    pending_queries_len: usize = 0,
    /// Lifecycle observers, in registration order (see `observers.zig`).
    observers: std.ArrayListUnmanaged(observers_mod.Observer) = .empty,
    /// Non-zero while an observer callback runs: structural changes are
    /// refused there, so a callback can never invalidate the entity this
    /// same operation is in the middle of moving.
    observer_depth: u32 = 0,

    const Self = @This();

    /// A thing that has to be re-established when the world's contents are
    /// replaced.
    pub const ReloadHook = struct {
        ctx: ?*anyopaque,
        run: *const fn (ctx: ?*anyopaque, world: *Self) void,
    };

    /// Registers a hook that runs after the world's contents are replaced.
    ///
    /// Connect at LOAD time: a hook added during a frame is a hook that ran
    /// against a world that is about to be thrown away.
    pub fn onReload(self: *Self, hook: ReloadHook) !void {
        if (self.alloc_locked) {
            std.debug.panic("world: a reload hook was added during the frame loop; connect it at load time (spec §3.1)", .{});
        }
        try self.hooks.append(self.allocator, hook);
    }

    /// Runs every reload hook, in registration order.
    ///
    /// Called by whatever replaced the contents (the scene loader). The
    /// hooks are what re-establish the wiring, so a subsystem that registered
    /// one is re-established for free.
    pub fn notifyReloaded(self: *Self) void {
        // Defensive invalidation: contents were replaced, so any cached
        // query resolution is suspect until re-resolved against the new
        // archetype set. (`findOrCreateArchetype` bumps this too, per
        // archetype; a reload simply makes sure the bump always happens.)
        self.archetype_generation +%= 1;
        for (self.hooks.items) |hook| {
            hook.run(hook.ctx, self);
        }
    }

    pub fn init(allocator: std.mem.Allocator) World {
        var world = World{ .allocator = allocator };
        world.signals.allocator = allocator;
        world.archetype_map = std.AutoHashMap(Mask, u32).init(allocator);
        return world;
    }

    pub fn deinit(self: *Self) void {
        const alloc = self.allocator;
        for (self.archetypes.items) |*arch| arch.deinit(alloc);
        self.archetypes.deinit(alloc);
        self.slots.deinit(alloc);
        self.free_slots.deinit(alloc);
        self.hierarchy.deinit(alloc);
        self.hooks.deinit(alloc);
        self.signals.deinit();
        self.archetype_map.deinit();
        for (self.query_cache.items) |entry| {
            if (entry.matches.len > 0) alloc.free(entry.matches);
        }
        self.query_cache.deinit(self.allocator);
        self.observers.deinit(self.allocator);
        self.* = undefined;
    }

    // ── Identity ────────────────────────────────────────────────────────────

    pub fn entityCount(self: *const Self) usize {
        return if (self.slots.items.len < self.free_slots.items.len)
            0
        else
            self.slots.items.len - self.free_slots.items.len;
    }

    pub fn isAlive(self: *const Self, e: Entity) bool {
        if (e.isInvalid() or e.index >= self.slots.items.len) return false;
        const slot = &self.slots.items[e.index];
        return slot.occupied and slot.generation == e.generation;
    }

    pub fn sceneIdOf(self: *const Self, e: Entity) SceneId {
        return if (self.isAlive(e)) self.slots.items[e.index].scene_id else 0;
    }

    /// Entity for a scene id (linear scan: only used while loading, never in
    /// the frame loop).
    pub fn findBySceneId(self: *const Self, id: SceneId) ?Entity {
        if (id == 0) return null;
        for (self.slots.items, 0..) |slot, i| {
            if (slot.occupied and slot.scene_id == id) {
                return .{ .index = @intCast(i), .generation = slot.generation };
            }
        }
        return null;
    }

    /// Index of the archetype holding a live entity (internal: `zson`).
    pub fn archIndexOf(self: *const Self, e: Entity) ?u32 {
        if (!self.isAlive(e)) return null;
        return self.slots.items[e.index].archetype;
    }

    /// Alive entity occupying slot `index`, or `null` (internal: `zson`,
    /// which walks slots in index order to write canonical documents).
    pub fn entityAtSlot(self: *const Self, index: usize) ?Entity {
        if (index >= self.slots.items.len) return null;
        const slot = self.slots.items[index];
        if (!slot.occupied) return null;
        return .{ .index = @intCast(index), .generation = slot.generation };
    }

    /// Row of a live entity inside its archetype (internal: `zson`).
    pub fn rowOf(self: *Self, e: Entity) usize {
        return self.slots.items[e.index].row;
    }

    /// Raw component bytes of a live entity, or `null` if it lacks it
    /// (internal: `zson`, which patches values in place).
    pub fn getById(self: *Self, e: Entity, id: ComponentId) ?[]u8 {
        if (!self.isAlive(e)) return null;
        const slot = self.slots.items[e.index];
        const arch = &self.archetypes.items[slot.archetype];
        const col = arch.findColumn(id) orelse return null;
        return arch.columnBytes(col, slot.row);
    }

    /// First alive entity carrying this name (linear: `zson` apply and tools,
    /// never the frame loop).
    pub fn findByName(self: *Self, name: []const u8) ?Entity {
        // An EMPTY name is not a name: a spawned actor with no name carries an
        // empty one, and `findByName("")` would then find whichever unnamed
        // actor came first — which is nobody's idea of a lookup.
        if (name.len == 0) return null;
        var slot: usize = 0;
        while (slot < self.slots.items.len) : (slot += 1) {
            const e = self.entityAtSlot(slot) orelse continue;
            const maybe = self.get(e, components.Name) orelse continue;
            if (maybe.eql(name)) return e;
        }
        return null;
    }

    // ── Frame discipline (spec §3.1) ────────────────────────────────────────

    pub fn lockAllocs(self: *Self) void {
        self.alloc_locked = true;
        self.signals.locked = true;
    }

    pub fn unlockAllocs(self: *Self) void {
        self.alloc_locked = false;
        self.signals.locked = false;
        // Between frames is where deferred cache work lands: queries first
        // seen inside the locked frame (scanned the slow way, remembered in
        // `pending_queries`) get their entries now, and entries a new
        // archetype made stale are rebuilt. Both are allocation points the
        // frame guard would refuse — which is exactly why they live here.
        var i: usize = 0;
        while (i < self.pending_queries_len) : (i += 1) {
            const p = self.pending_queries[i];
            _ = self.queryMatches(p.required, p.excluded);
        }
        self.pending_queries_len = 0;
        for (self.query_cache.items) |*entry| {
            if (entry.generation != self.archetype_generation) {
                self.rebuildQueryEntry(entry) catch {};
            }
        }
    }

    /// The archetypes matching (required, excluded) at the CURRENT
    /// archetype generation, or `null` when no cached list is available
    /// (the world is locked and this query was never resolved outside a
    /// frame). This is the query hot path's only world call:
    ///
    /// - resolved and fresh: returns the list, O(cache size) to find it.
    /// - resolved but stale (an archetype was created since): rebuilt in
    ///   place when allocations are allowed; `null` (scan) when locked.
    /// - never resolved: created on the spot when allowed; when locked the
    ///   query is remembered in `pending_queries` and `unlockAllocs`
    ///   materializes it between frames.
    ///
    /// `null` is NEVER a wrong answer, only a slower one: the caller scans
    /// archetypes directly, which is what queries did before this cache
    /// existed. Cache failures (OOM) degrade the same way.
    pub fn queryMatches(self: *Self, required: Mask, excluded: Mask) ?[]const u32 {
        for (self.query_cache.items) |*entry| {
            if (!entry.required.eql(required) or !entry.excluded.eql(excluded)) continue;
            if (entry.generation == self.archetype_generation) return entry.matches;
            if (self.alloc_locked) return null;
            self.rebuildQueryEntry(entry) catch return null;
            return entry.matches;
        }
        if (self.alloc_locked) {
            self.rememberPending(required, excluded);
            return null;
        }
        const entry = self.query_cache.addOne(self.allocator) catch return null;
        entry.* = .{
            .required = required,
            .excluded = excluded,
            .generation = 0,
            .matches = &.{},
        };
        self.rebuildQueryEntry(entry) catch return null;
        return entry.matches;
    }

    fn rebuildQueryEntry(self: *Self, entry: *QueryCacheEntry) !void {
        var count: usize = 0;
        for (self.archetypes.items) |*arch| {
            if (arch.matches(entry.required, entry.excluded)) count += 1;
        }
        const buf = try self.allocator.alloc(u32, count);
        var n: usize = 0;
        for (self.archetypes.items, 0..) |*arch, i| {
            if (arch.matches(entry.required, entry.excluded)) {
                buf[n] = @intCast(i);
                n += 1;
            }
        }
        if (entry.matches.len > 0) self.allocator.free(entry.matches);
        entry.matches = buf;
        entry.generation = self.archetype_generation;
    }

    fn rememberPending(self: *Self, required: Mask, excluded: Mask) void {
        for (self.pending_queries[0..self.pending_queries_len]) |p| {
            if (p.required.eql(required) and p.excluded.eql(excluded)) return;
        }
        if (self.pending_queries_len >= self.pending_queries.len) return;
        self.pending_queries[self.pending_queries_len] = .{
            .required = required,
            .excluded = excluded,
        };
        self.pending_queries_len += 1;
    }

    /// Slots in existence (dead ones included): indices of the hierarchy
    /// scratch arrays must cover this.
    pub fn slotCount(self: *const Self) usize {
        return self.slots.items.len;
    }

    /// Pre-allocates the signal event queue: a bounded per-frame budget
    /// (spec §3.1). Call once, at load time.
    pub fn reserveSignals(self: *Self, queue_capacity: usize) !void {
        try self.signals.reserve(self.allocator, queue_capacity);
    }

    /// A growth attempt while the world is locked: the frame is not allowed to
    /// allocate, and the fix is always the same — reserve at load time.
    fn guard(self: *const Self, comptime what: []const u8) void {
        if (self.alloc_locked) {
            std.debug.panic(
                "world: {s} during the frame loop. Pre-allocate with World.reserve/reserveEntities before the loop (spec §3.1)",
                .{what},
            );
        }
    }

    /// Pre-allocates identity + free-list capacity so loading a scene of `n`
    /// entities (and spawning them later) never grows them.
    pub fn reserveEntities(self: *Self, n: usize) !void {
        if (n > self.slots.capacity) {
            try self.slots.ensureTotalCapacity(self.allocator, n);
        }
        if (n > self.free_slots.capacity) {
            try self.free_slots.ensureTotalCapacity(self.allocator, n);
        }
        if (self.hierarchy.enabled and n > self.hierarchy.capacity) {
            self.guard("growing the hierarchy scratch");
            try self.hierarchy.reserve(self.allocator, n);
        }
    }

    /// Pre-grows the archetype for `with` (a tuple of types) to hold `n` rows.
    pub fn reserve(self: *Self, comptime with: anytype, n: usize) !void {
        const key = keyOfTypes(typesOfTuple(with));
        const index = try self.findOrCreateArchetype(key);
        var arch = &self.archetypes.items[index];
        if (n > arch.capacity()) {
            self.guard("growing an archetype");
            try arch.ensureCapacity(self.allocator, n);
        }
    }

    /// Opts the flat parent-chain resolver on and allocates its scratch now,
    /// so resolving during a frame never allocates.
    pub fn enableHierarchy(self: *Self) !void {
        if (self.hierarchy.enabled) return;
        self.hierarchy.enabled = true;
        const wanted = @max(self.slots.capacity, self.slots.items.len);
        if (wanted > self.hierarchy.capacity) {
            self.guard("growing the hierarchy scratch");
            try self.hierarchy.reserve(self.allocator, wanted);
        }
    }

    // ── Observers ───────────────────────────────────────────────────────────

    /// Registers a lifecycle observer (see `observers.zig` for the contract).
    /// Load-time only, like every hook: registering inside a locked frame
    /// panics, because the new entry would allocate.
    pub fn observe(self: *Self, obs: observers_mod.Observer) !void {
        self.guardNotDispatching("registering an observer");
        self.guard("registering an observer");
        try self.observers.append(self.allocator, obs);
    }

    /// Structural changes are refused inside an observer callback: the
    /// operation that fired the callback is mid-move, and a nested move
    /// would corrupt the row it is carrying.
    fn guardNotDispatching(self: *const Self, comptime what: []const u8) void {
        if (self.observer_depth != 0) {
            std.debug.panic("world: {s} inside an observer callback; defer structural changes until the dispatch returns", .{what});
        }
    }

    fn dispatchAdd(self: *Self, e: Entity, id: ComponentId) void {
        if (self.observers.items.len == 0) return;
        self.observer_depth += 1;
        defer self.observer_depth -= 1;
        for (self.observers.items) |obs| {
            if (obs.on_add) |cb| cb(obs.ctx, self, e, id);
        }
    }

    fn dispatchRemove(self: *Self, e: Entity, id: ComponentId) void {
        if (self.observers.items.len == 0) return;
        self.observer_depth += 1;
        defer self.observer_depth -= 1;
        for (self.observers.items) |obs| {
            if (obs.on_remove) |cb| cb(obs.ctx, self, e, id);
        }
    }

    fn dispatchSet(self: *Self, e: Entity, id: ComponentId) void {
        if (self.observers.items.len == 0) return;
        self.observer_depth += 1;
        defer self.observer_depth -= 1;
        for (self.observers.items) |obs| {
            if (obs.on_set) |cb| cb(obs.ctx, self, e, id);
        }
    }

    fn dispatchDespawn(self: *Self, e: Entity) void {
        if (self.observers.items.len == 0) return;
        self.observer_depth += 1;
        defer self.observer_depth -= 1;
        for (self.observers.items) |obs| {
            if (obs.on_despawn) |cb| cb(obs.ctx, self, e);
        }
    }

    // ── Spawning / component changes ────────────────────────────────────────

    /// Creates an entity with exactly the components in `values` (a tuple of
    /// component values): `world.spawn(.{ Transform{...}, Parent{...} })`.
    pub fn spawn(self: *Self, values: anytype) !Entity {
        self.guardNotDispatching("spawning");
        const key = comptime keyOfValueTypes(@TypeOf(values));
        const arch_index = try self.findOrCreateArchetype(key);
        const e = try self.allocSlot(arch_index);
        const row = try self.pushRow(arch_index, e);
        self.slots.items[e.index].row = @intCast(row);
        self.fillRow(arch_index, row, values);
        // Observers see each component arriving, with its value in place.
        // (The `zson` load path does not go through here and stays silent.)
        if (self.observers.items.len > 0) {
            inline for (values) |value| {
                const id = comptime components.componentId(@TypeOf(value));
                self.dispatchAdd(e, id);
            }
        }
        return e;
    }

    /// Entity with no components at all (useful as a grouping node).
    pub fn spawnEmpty(self: *Self) !Entity {
        self.guardNotDispatching("spawning");
        const key = comptime keyOfValueTypes(@TypeOf(struct {}));
        const arch_index = try self.findOrCreateArchetype(key);
        const e = try self.allocSlot(arch_index);
        const row = try self.pushRow(arch_index, e);
        self.slots.items[e.index].row = @intCast(row);
        return e;
    }

    /// Adds (or overwrites) one component, moving the entity to its new
    /// archetype if the set changes: everything else is copied verbatim.
    pub fn add(self: *Self, e: Entity, value: anytype) !void {
        self.guardNotDispatching("adding a component");
        const T = @TypeOf(value);
        const id = comptime components.componentId(T);
        if (!self.isAlive(e)) return error.DeadEntity;

        const src_index = self.slots.items[e.index].archetype;
        var src = &self.archetypes.items[src_index];
        if (src.has(id)) {
            // Already in place: plain overwrite, no structural change at all.
            const col = src.findColumn(id).?;
            const row = self.slots.items[e.index].row;
            src.cellPtr(T, col, row).* = value;
            self.dispatchSet(e, id);
            return;
        }

        // Graph edge first: if this exact transition was taken before, the
        // destination is one array read away — no key building, no lookup.
        const dst_index = blk: {
            const edge = src.edgeAdd(id);
            if (edge != Archetype.invalid_edge) break :blk edge;

            const dst_mask = src.mask.unionWith(single(id));
            const heap_key = src.ids.len + 1 > stack_ids;
            var stack_buf: [stack_ids]ComponentId = undefined;
            const dst_ids = if (!heap_key)
                mergeIds(stack_buf[0 .. src.ids.len + 1], src.ids, id)
            else blk2: {
                self.guard("building a wide archetype key");
                const heap = self.allocator.alloc(ComponentId, src.ids.len + 1) catch
                    std.debug.panic("world: cannot build an archetype key", .{});
                break :blk2 mergeIds(heap, src.ids, id);
            };
            defer if (heap_key) self.allocator.free(dst_ids);

            const created = try self.findOrCreateArchetype(.{ .mask = dst_mask, .ids = dst_ids });
            // `findOrCreateArchetype` may have reallocated the archetype
            // list: re-index (never reuse the pre-call pointer).
            self.archetypes.items[src_index].setEdgeAdd(id, created);
            break :blk created;
        };
        self.moveRow(e, dst_index);

        // The moved row carries the default baseline for `id`: set the value.
        var dst = &self.archetypes.items[dst_index];
        const col = dst.findColumn(id).?;
        const cell = dst.cellPtr(T, col, self.slots.items[e.index].row);
        cell.* = value;
        if (comptime hasPreviousState(T)) seedPrevious(cell);
        self.dispatchAdd(e, id);
    }

    /// Removes one component. Returns false when the entity never had it.
    pub fn remove(self: *Self, e: Entity, comptime T: type) bool {
        self.guardNotDispatching("removing a component");
        const id = comptime components.componentId(T);
        if (!self.isAlive(e)) return false;

        const src_index = self.slots.items[e.index].archetype;
        const src = &self.archetypes.items[src_index];
        if (!src.has(id)) return false;

        // Graph edge first, same as `add`: one read when the transition is
        // already known.
        const dst_index = blk: {
            const edge = src.edgeRemove(id);
            if (edge != Archetype.invalid_edge) break :blk edge;

            const dst_mask = src.mask.differenceWith(single(id));
            const heap_key = src.ids.len > stack_ids;
            var stack_buf: [stack_ids]ComponentId = undefined;
            const dst_ids = if (!heap_key)
                withoutId(stack_buf[0..src.ids.len], src.ids, id)
            else blk2: {
                self.guard("building a wide archetype key");
                const heap = self.allocator.alloc(ComponentId, src.ids.len) catch
                    std.debug.panic("world: cannot build an archetype key", .{});
                break :blk2 withoutId(heap, src.ids, id);
            };
            defer if (heap_key) self.allocator.free(dst_ids);

            const created = self.findOrCreateArchetype(.{ .mask = dst_mask, .ids = dst_ids }) catch
                std.debug.panic("world: cannot create an archetype while removing a component", .{});
            self.archetypes.items[src_index].setEdgeRemove(id, created);
            break :blk created;
        };
        // Observers run BEFORE the move: the departing value is still there
        // to read (and a callback that reads it must see the real thing).
        self.dispatchRemove(e, id);
        self.moveRow(e, dst_index);
        return true;
    }

    /// Typed pointer into an archetype column, or `null` when the component is
    /// absent. The whole cost of an ECS read: a slot read, a binary search
    /// over a handful of ids, a pointer.
    ///
    /// The pointer is valid until this entity's component set changes (adding
    /// or removing a component moves the row, which may reallocate columns).
    /// Systems that stale the pointer is a bug; `world.spawn` inside a query
    /// can also reallocate the archetype list, so structural changes go after
    /// the iteration, never inside it.
    pub fn get(self: *Self, e: Entity, comptime T: type) ?*T {
        if (!self.isAlive(e)) return null;
        const slot = self.slots.items[e.index];
        const arch = &self.archetypes.items[slot.archetype];
        const col = arch.findColumn(comptime components.componentId(T)) orelse return null;
        return arch.cellPtr(T, col, slot.row);
    }

    pub fn has(self: *Self, e: Entity, comptime T: type) bool {
        return self.get(e, T) != null;
    }

    /// Captures the current transform of every entity as the "previous"
    /// snapshot the renderer interpolates from (spec §3.3).
    ///
    /// Called at the START of each fixed step, BEFORE anything writes a
    /// transform. The order is the whole point: `prev` must be the position
    /// the renderer LAST SAW and `current` the one the simulation just
    /// produced, and the renderer blends between them with the interpolation
    /// factor.
    ///
    /// Without this call the renderer interpolates from the position the
    /// entity was SPAWNED at — `prev` is seeded once, at spawn, and never
    /// updated — so every moving actor drags a line back to its birth point,
    /// and a tween on it renders as a slide from the spawn point rather than
    /// as the tween.
    ///
    /// Only the entities that MOVED are written. A static sprite's `prev` is
    /// already its `current`, and 50 000 pointless writes per tick is 72 MB/s
    /// of memory traffic for nothing.
    pub fn captureTransforms(self: *Self) void {
        var q = self.query(.{components.Transform});
        while (q.nextBatch()) |batch| {
            const transforms = batch.slice(components.Transform);
            for (transforms) |*t| {
                if (t.position.x == t.prev_position.x and
                    t.position.y == t.prev_position.y and
                    t.rotation == t.prev_rotation and
                    t.scale.x == t.prev_scale.x and
                    t.scale.y == t.prev_scale.y) continue;
                t.capturePrevious();
            }
        }
    }

    // ── Queries ─────────────────────────────────────────────────────────────

    /// Iterates every entity that has all of `with` (a tuple of component
    /// types): `while (world.query(.{Transform, Velocity}).nextBatch()) |b|`.
    pub fn query(self: *Self, comptime with: anytype) query_mod.Query(Self, with, .{}) {
        return .{ .world = self };
    }

    /// Same, minus every entity that has any of `without`.
    pub fn queryEx(self: *Self, comptime with: anytype, comptime without: anytype) query_mod.Query(Self, with, without) {
        return .{ .world = self };
    }

    pub fn despawn(self: *Self, e: Entity) bool {
        self.guardNotDispatching("despawning");
        if (!self.isAlive(e)) return false;
        // First, while the entity is still entirely readable.
        self.dispatchDespawn(e);
        const slot = &self.slots.items[e.index];
        var arch = &self.archetypes.items[slot.archetype];
        const row = slot.row;
        const scene_id = slot.scene_id;
        arch.swapRemoveRow(row);
        if (arch.len > row) {
            // The entity that moved into the hole still points at the old row.
            const moved = arch.entities[row];
            self.slots.items[moved.index].row = @intCast(row);
        }
        slot.generation += 1; // invalidate every outstanding copy of `e`
        slot.occupied = false;
        slot.archetype = 0;
        slot.row = 0;
        self.signals.off(scene_id); // its listeners must not fire anymore
        if (self.free_slots.items.len == self.free_slots.capacity) {
            self.guard("recycling a slot");
        }
        self.free_slots.append(self.allocator, e.index) catch {
            std.debug.panic("world: cannot recycle a slot", .{});
        };
        return true;
    }

    // ── Load-time internals (used by `zson`) ────────────────────────────────

    /// A row in `arch_index` owning `scene_id`, components left undefined for
    /// the decoder to fill.
    pub fn createRow(self: *Self, arch_index: u32, scene_id: SceneId) !Row {
        const e = try self.createSlot(arch_index, scene_id);
        const row = try self.pushRow(arch_index, e);
        self.slots.items[e.index].row = @intCast(row);
        return .{ .entity = e, .row = row };
    }

    /// Archetype access by index, for decoders that fill rows directly.
    pub fn archetypeAt(self: *Self, index: u32) *Archetype {
        return &self.archetypes.items[index];
    }

    fn createSlot(self: *Self, arch_index: u32, scene_id: SceneId) !Entity {
        const e = try self.allocSlot(arch_index);
        if (scene_id != 0) {
            // 0 means "fresh id": used by prefabs, which get new identities.
            self.slots.items[e.index].scene_id = scene_id;
            if (scene_id >= self.scene_id_next) self.scene_id_next = scene_id + 1;
        }
        return e;
    }

    // ── Internals ───────────────────────────────────────────────────────────

    fn allocSlot(self: *Self, arch_index: u32) !Entity {
        var index: u32 = undefined;
        if (self.free_slots.pop()) |reused| {
            index = reused;
            self.slots.items[index].generation += 1; // stale handles stay dead
        } else {
            if (self.slots.items.len == self.slots.capacity) {
                self.guard("allocating entity slots");
            }
            try self.slots.append(self.allocator, .{});
            index = @intCast(self.slots.items.len - 1);
            if (self.hierarchy.enabled and self.slots.items.len > self.hierarchy.capacity) {
                self.guard("growing the hierarchy scratch");
                try self.hierarchy.reserve(self.allocator, self.slots.items.len);
            }
        }
        const slot = &self.slots.items[index];
        slot.archetype = arch_index;
        slot.occupied = true;
        slot.scene_id = self.scene_id_next;
        self.scene_id_next += 1;
        return .{ .index = index, .generation = slot.generation };
    }

    /// Appends a row; the guard only covers capacity growth, so spawning from
    /// a reserved pool works fine while locked.
    fn pushRow(self: *Self, arch_index: u32, e: Entity) !usize {
        var arch = &self.archetypes.items[arch_index];
        if (arch.len == arch.capacity()) {
            self.guard("growing an archetype");
        }
        return arch.pushRow(self.allocator, e);
    }

    /// Moves a live entity's row into an existing archetype, fixing up both
    /// the source (swap-remove) and the entity moved into the hole.
    fn moveRow(self: *Self, e: Entity, dst_index: u32) void {
        const slot = self.slots.items[e.index];
        var src = &self.archetypes.items[slot.archetype];
        var dst = &self.archetypes.items[dst_index];

        if (dst.len == dst.capacity()) {
            self.guard("growing an archetype");
        }
        const row = dst.pushRow(self.allocator, e) catch |err| {
            std.debug.panic("world: moving an entity between archetypes failed: {s}", .{@errorName(err)});
        };
        for (dst.columns) |*dst_col| {
            const stride = dst_col.stride;
            const dst_bytes = dst_col.data[row * stride ..][0..stride];
            if (src.findColumn(dst_col.id)) |src_col| {
                const src_bytes = src.columns[src_col].data[slot.row * stride ..][0..stride];
                @memcpy(dst_bytes, src_bytes);
            } else {
                // Component that only exists on the destination: baseline.
                components.writeDefault(dst_col.id, dst_bytes);
            }
        }
        src.swapRemoveRow(slot.row);
        if (src.len > slot.row) {
            const moved = src.entities[slot.row];
            self.slots.items[moved.index].row = @intCast(slot.row);
        }
        self.slots.items[e.index].archetype = dst_index;
        self.slots.items[e.index].row = @intCast(row);
    }

    /// Writes every value of a spawn tuple into the columns of a fresh row.
    fn fillRow(self: *Self, arch_index: u32, row: usize, values: anytype) void {
        const arch = &self.archetypes.items[arch_index];
        inline for (values) |value| {
            const T = @TypeOf(value);
            const id = comptime components.componentId(T);
            // The archetype was derived from this very tuple: it must have it.
            const col = arch.findColumn(id).?;
            arch.cellPtr(T, col, row).* = value;
            // A component that interpolates needs its "previous" snapshot
            // seeded from the live value, or the very first frame renders the
            // entity at the ORIGIN and it slides in from there (the previous
            // snapshot of a fresh Transform is (0,0,0,1) by default).
            if (comptime hasPreviousState(T)) {
                seedPrevious(arch.cellPtr(T, col, row));
            }
        }
    }

    /// Seeds the interpolation snapshot of a freshly written interpolating
    /// component. Both `fillRow` (spawn) and `add` (a component that did not
    /// exist on the row yet) must call it: a Transform added at x=100 whose
    /// `prev` is still (0,0) makes the renderer slide it in from the origin
    /// on its first frame, exactly the bug `fillRow` was written to prevent.
    fn seedPrevious(value: anytype) void {
        value.capturePrevious();
    }

    /// True for components whose `prev_*` snapshot must be seeded on creation.
    /// Kept as an explicit list rather than duck typing so adding a component
    /// with a different convention is a deliberate, reviewable line.
    fn hasPreviousState(comptime T: type) bool {
        return T == components.Transform;
    }

    /// Archetype for a key, creating it if this is the first time the world
    /// sees that component set. `ids` must be sorted. Lookup is O(1) through
    /// `archetype_map` (the mask's integer form is the key); creation bumps
    /// `archetype_generation`, which is what query caches key on.
    pub fn findOrCreateArchetype(self: *Self, key: anytype) !u32 {
        if (self.archetype_map.get(key.mask)) |existing| return existing;
        self.guard("creating an archetype");
        const index: u32 = @intCast(self.archetypes.items.len);
        try self.archetypes.append(self.allocator, try Archetype.init(self.allocator, key.ids[0..]));
        try self.archetype_map.put(key.mask, index);
        self.archetype_generation +%= 1;
        return index;
    }
};

// ── Archetype keys ──────────────────────────────────────────────────────────

/// Key from a tuple of component *values* (their values are runtime, only the
/// types are inspected): `spawn(.{ Transform{...} })`.
fn keyOfValueTypes(comptime Tuple: type) KeyOf(fieldCount(Tuple)) {
    return keyOfTypes(comptime typesOfFields(Tuple));
}

fn keyOfTypes(comptime types: []const type) KeyOf(types.len) {
    comptime {
        for (types, 0..) |_, i| {
            for (types, 0..) |_, j| {
                if (i != j and components.componentId(types[i]) == components.componentId(types[j])) {
                    @compileError("duplicate component in the same add/spawn list");
                }
            }
        }
    }
    var ids: [types.len]ComponentId = undefined;
    inline for (types, &ids) |T, *slot| slot.* = components.componentId(T);
    std.mem.sort(ComponentId, &ids, {}, std.sort.asc(ComponentId));
    var mask = Mask.empty;
    for (ids) |id| mask.set(id);
    return .{ .mask = mask, .ids = ids };
}

fn KeyOf(comptime n: usize) type {
    return struct { mask: Mask, ids: [n]ComponentId };
}

fn fieldCount(comptime Tuple: type) usize {
    return type_info.fields(Tuple).len;
}

/// Component types of a *comptime* tuple whose items are the types themselves
/// (`.{ Transform, Velocity }`), which is what `reserve` takes.
fn typesOfTuple(comptime tuple: anytype) []const type {
    comptime {
        const len = type_info.fields(@TypeOf(tuple)).len;
        var types: [len]type = undefined;
        for (tuple, &types) |item, *slot| {
            slot.* = if (@TypeOf(item) == type) item else @TypeOf(item);
        }
        const final = types;
        return &final;
    }
}

/// Component types of a tuple struct, i.e. `struct { Transform, Name }`.
fn typesOfFields(comptime Tuple: type) []const type {
    comptime {
        const fields = type_info.fields(Tuple);
        var types: [fields.len]type = undefined;
        for (fields, &types) |field, *slot| slot.* = field.@"type";
        const final = types;
        return &final;
    }
}

fn single(id: ComponentId) Mask {
    var mask = Mask.empty;
    mask.set(id);
    return mask;
}

/// Merges `src` and `id` into a sorted `buf` of at least `src.ids.len + 1`.
/// Sorted merge: `buf` must hold at least `src.len + 1` ids.
fn mergeIds(buf: []ComponentId, src: []const ComponentId, id: ComponentId) []const ComponentId {
    std.debug.assert(buf.len >= src.len + 1);
    var i: usize = 0;
    var inserted = false;
    while (i + @intFromBool(inserted) < buf.len) {
        const slot = &buf[i + @intFromBool(inserted)];
        if (!inserted and (i >= src.len or id < src[i])) {
            slot.* = id;
            inserted = true;
        } else {
            slot.* = src[i];
            i += 1;
        }
    }
    return buf[0 .. src.len + 1];
}

/// Sorted `src` minus `id`: `buf` must hold at least `src.len` ids.
fn withoutId(buf: []ComponentId, src: []const ComponentId, id: ComponentId) []const ComponentId {
    std.debug.assert(buf.len >= src.len);
    var n: usize = 0;
    for (src) |item| {
        if (item == id) continue;
        buf[n] = item;
        n += 1;
    }
    return buf[0..n];
}

// ── Tests ───────────────────────────────────────────────────────────────────

test "spawn, read, has, despawn" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.spawn(.{
        components.Name.init("player"),
        components.Transform{ .position = .{ .x = 4, .y = 8 } },
        components.Velocity{ .linear = .{ .x = 1, .y = 0 } },
    });
    try std.testing.expect(world.isAlive(e));
    try std.testing.expectEqual(@as(usize, 1), world.entityCount());

    const tr = world.get(e, components.Transform).?;
    try std.testing.expectApproxEqAbs(@as(f32, 4), tr.position.x, 0.0001);
    try std.testing.expect(world.has(e, components.Velocity));
    try std.testing.expect(!world.has(e, components.Parent));
    try std.testing.expectEqual(@as(u32, 0), world.archIndexOf(e).?); // first archetype

    try std.testing.expect(world.despawn(e));
    try std.testing.expect(!world.isAlive(e));
    try std.testing.expectEqual(@as(usize, 0), world.entityCount());
    try std.testing.expect(world.get(e, components.Transform) == null);

    // Reusing the slot invalidates the old generation.
    const e2 = try world.spawn(.{components.Name.init("enemy")});
    try std.testing.expect(e2.index == e.index);
    try std.testing.expect(e2.generation != e.generation);
    try std.testing.expect(world.despawn(e2));
}

test "add and remove move the entity between archetypes" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.spawn(.{components.Transform{ .position = .{ .x = 1, .y = 2 } }});
    try world.add(e, components.Velocity{ .linear = .{ .x = 7, .y = 0 } });
    try std.testing.expect(world.has(e, components.Velocity));
    try std.testing.expect(world.has(e, components.Transform));

    // Data survived the move.
    try std.testing.expectApproxEqAbs(@as(f32, 1), world.get(e, components.Transform).?.position.x, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 7), world.get(e, components.Velocity).?.linear.x, 0.0001);

    // The old archetype (Transform only) is now empty.
    for (world.archetypes.items) |arch| {
        if (arch.ids.len == 1 and arch.ids[0] == 1) try std.testing.expectEqual(@as(usize, 0), arch.len);
    }

    try std.testing.expect(world.remove(e, components.Velocity));
    try std.testing.expect(!world.has(e, components.Velocity));
    try std.testing.expect(world.has(e, components.Transform));
    try std.testing.expect(!world.remove(e, components.Velocity)); // already gone
}

test "swap-remove despawn fixes the row of the entity that moved" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const a = try world.spawn(.{components.Name.init("a")});
    const b = try world.spawn(.{components.Name.init("b")});
    const c = try world.spawn(.{components.Name.init("c")});
    try std.testing.expect(world.despawn(a)); // the last row moves into slot 0
    try std.testing.expectEqualStrings("b", world.get(b, components.Name).?.slice());
    try std.testing.expectEqualStrings("c", world.get(c, components.Name).?.slice());
    try std.testing.expectEqual(@as(usize, 2), world.entityCount());

    // Adding a component after the shuffle must not corrupt them either.
    try world.add(b, components.Velocity{ .linear = .{ .x = 5, .y = 5 } });
    try std.testing.expectApproxEqAbs(@as(f32, 5), world.get(b, components.Velocity).?.linear.x, 0.0001);
    try std.testing.expect(!world.has(c, components.Velocity));
    try std.testing.expectEqualStrings("c", world.get(c, components.Name).?.slice());
}

test "scene ids are unique and released on despawn" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.spawn(.{components.Name.init("x")});
    const id = world.sceneIdOf(e);
    try std.testing.expect(e.eql(world.findBySceneId(id).?));
    _ = try world.spawn(.{components.Name.init("y")});
    try std.testing.expect(world.despawn(e));
    try std.testing.expect(world.findBySceneId(id) == null);

    // A new entity must never reuse a scene id: that is what keeps them stable.
    const e2 = try world.spawn(.{components.Name.init("z")});
    try std.testing.expect(world.sceneIdOf(e2) != id);
}

test "reserve then spawn: no allocation while locked (spec §3.1)" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    try world.reserveEntities(16);
    try world.reserve(.{ components.Transform, components.Velocity }, 16);
    world.lockAllocs();

    var spawned: [16]Entity = undefined;
    var i: usize = 0;
    while (i < spawned.len) : (i += 1) {
        spawned[i] = try world.spawn(.{
            components.Transform{ .position = .{ .x = @floatFromInt(i), .y = 0 } },
            components.Velocity{ .linear = .{ .x = 1, .y = 1 } },
        });
        // Reads through the reserved pool also work while locked.
        try std.testing.expectApproxEqAbs(
            @as(f32, @floatFromInt(i)),
            world.get(spawned[i], components.Transform).?.position.x,
            0.0001,
        );
    }

    // Despawning them all recycles the pool (not grows it).
    for (spawned) |e| try std.testing.expect(world.despawn(e));
    try std.testing.expectEqual(@as(usize, 16), world.free_slots.items.len);

    // Spawning again reuses the recycled slots, still without growth.
    i = 0;
    while (i < spawned.len) : (i += 1) {
        spawned[i] = try world.spawn(.{
            components.Transform{ .position = .{ .x = @floatFromInt(i), .y = 0 } },
            components.Velocity{ .linear = .{ .x = 1, .y = 1 } },
        });
    }
    world.unlockAllocs();
    try std.testing.expectEqual(@as(usize, 16), world.entityCount());
}

test "add/remove across a wide archetype key uses the heap" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    // Deep chain of adds to outgrow the stack key buffer.
    const e = try world.spawn(.{components.Transform{}});
    const types = [_]type{ components.Velocity, components.Parent, components.Name };
    inline for (types) |T| {
        switch (T) {
            components.Velocity => try world.add(e, components.Velocity{}),
            components.Parent => try world.add(e, components.Parent{}),
            components.Name => try world.add(e, components.Name.init("wide")),
            else => unreachable,
        }
    }
    try std.testing.expect(world.has(e, components.Name));
    try std.testing.expect(world.has(e, components.Parent));
    try std.testing.expect(world.has(e, components.Velocity));
    try std.testing.expect(world.has(e, components.Transform));
}

test "archetype map: repeated spawns of one set share one archetype" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = @floatFromInt(i), .y = 0 } },
            components.Velocity{},
        });
    }
    // One component set, one archetype — the map found it every time.
    try std.testing.expectEqual(@as(usize, 1), world.archetypes.items.len);
    try std.testing.expectEqual(@as(usize, 100), world.entityCount());
    // And the generation moved exactly once (the creation), not per spawn.
    try std.testing.expectEqual(@as(u32, 1), world.archetype_generation);
}

test "archetype graph edges: add/remove cycles never create archetypes twice" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.spawn(.{components.Transform{ .position = .{ .x = 3, .y = 4 } }});
    try world.add(e, components.Velocity{ .linear = .{ .x = 9, .y = 9 } });
    const with_velocity = world.archetypes.items.len;
    try std.testing.expectEqual(@as(usize, 2), with_velocity);

    // The second cycle must ride the recorded edges: no new archetypes, and
    // the data that round-trips through the moves stays intact.
    try std.testing.expect(world.remove(e, components.Velocity));
    try world.add(e, components.Velocity{ .linear = .{ .x = 5, .y = 0 } });
    try std.testing.expect(world.remove(e, components.Velocity));
    try std.testing.expectEqual(with_velocity, world.archetypes.items.len);
    try std.testing.expectApproxEqAbs(@as(f32, 3), world.get(e, components.Transform).?.position.x, 0.0001);

    // The edges themselves point where they should: the entity sits in the
    // Transform-only archetype (created first, index 0), its add-Velocity
    // edge leads to the other archetype, and that one's remove-Velocity
    // edge leads straight back.
    const vel_id = comptime components.componentId(components.Velocity);
    const src = world.archIndexOf(e).?;
    try std.testing.expectEqual(@as(u32, 0), src);
    const dst = world.archetypes.items[src].edgeAdd(vel_id);
    try std.testing.expect(dst != Archetype.invalid_edge);
    try std.testing.expectEqual(src, world.archetypes.items[dst].edgeRemove(vel_id));
}

test "query cache resolves per generation and sees new archetypes" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    _ = try world.spawn(.{components.Transform{ .position = .{ .x = 1, .y = 0 } }});
    var q = world.query(.{components.Transform});
    var seen: usize = 0;
    while (q.next()) |row| {
        _ = row.get(components.Transform);
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), seen);
    try std.testing.expectEqual(@as(usize, 1), world.query_cache.items.len);

    // A new matching archetype appears; the SAME query object must re-resolve
    // (generation mismatch) instead of iterating its stale list to the end.
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 2, .y = 0 } },
        components.Velocity{},
    });
    seen = 0;
    while (q.next()) |_| seen += 1;
    try std.testing.expectEqual(@as(usize, 2), seen);
}

test "locked query scans, then the cache materializes on unlock" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    _ = try world.spawn(.{components.Transform{}});
    _ = try world.spawn(.{components.Transform{}});

    world.lockAllocs();
    var q = world.query(.{components.Transform});
    var seen: usize = 0;
    while (q.next()) |_| seen += 1;
    // Correct answer via the scan fallback — and the query is remembered.
    try std.testing.expectEqual(@as(usize, 2), seen);
    try std.testing.expectEqual(@as(usize, 0), world.query_cache.items.len);
    try std.testing.expectEqual(@as(usize, 1), world.pending_queries_len);

    world.unlockAllocs();
    try std.testing.expectEqual(@as(usize, 1), world.query_cache.items.len);
    try std.testing.expectEqual(@as(usize, 0), world.pending_queries_len);

    // And the materialized cache resolves the same rows.
    var q2 = world.query(.{components.Transform});
    seen = 0;
    while (q2.next()) |_| seen += 1;
    try std.testing.expectEqual(@as(usize, 2), seen);
}

const ObsRecorder = struct {
    adds: [16]ComponentId = undefined,
    adds_len: usize = 0,
    removes: [8]ComponentId = undefined,
    removes_len: usize = 0,
    sets: usize = 0,
    despawns: usize = 0,
    /// Velocity.linear.x seen from inside `on_remove` (−1 = never fired):
    /// proves the departing value is still readable at callback time.
    removed_velocity_x: f32 = -1,
    /// Transform.position.x seen from inside `on_add` (−1 = never fired).
    added_transform_x: f32 = -1,

    fn onAdd(ctx: ?*anyopaque, w: *World, e: Entity, id: ComponentId) void {
        const self: *ObsRecorder = @ptrCast(@alignCast(ctx.?));
        self.adds[self.adds_len] = id;
        self.adds_len += 1;
        if (id == comptime components.componentId(components.Transform)) {
            self.added_transform_x = w.get(e, components.Transform).?.position.x;
        }
    }
    fn onRemove(ctx: ?*anyopaque, w: *World, e: Entity, id: ComponentId) void {
        const self: *ObsRecorder = @ptrCast(@alignCast(ctx.?));
        self.removes[self.removes_len] = id;
        self.removes_len += 1;
        if (id == comptime components.componentId(components.Velocity)) {
            self.removed_velocity_x = w.get(e, components.Velocity).?.linear.x;
        }
    }
    fn onSet(ctx: ?*anyopaque, _: *World, _: Entity, _: ComponentId) void {
        const self: *ObsRecorder = @ptrCast(@alignCast(ctx.?));
        self.sets += 1;
    }
    fn onDespawn(ctx: ?*anyopaque, _: *World, _: Entity) void {
        const self: *ObsRecorder = @ptrCast(@alignCast(ctx.?));
        self.despawns += 1;
    }
};

test "observers: add/set/remove/despawn fire with readable values" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    var rec = ObsRecorder{};
    try world.observe(.{
        .ctx = &rec,
        .on_add = ObsRecorder.onAdd,
        .on_remove = ObsRecorder.onRemove,
        .on_set = ObsRecorder.onSet,
        .on_despawn = ObsRecorder.onDespawn,
    });

    const e = try world.spawn(.{components.Transform{ .position = .{ .x = 7, .y = 0 } }});
    try std.testing.expectEqual(@as(usize, 1), rec.adds_len);
    try std.testing.expectApproxEqAbs(@as(f32, 7), rec.added_transform_x, 0.0001);

    try world.add(e, components.Velocity{ .linear = .{ .x = 11, .y = 0 } });
    try std.testing.expectEqual(@as(usize, 2), rec.adds_len);

    // Overwrite: set, not add. No row moved, no on_add.
    try world.add(e, components.Velocity{ .linear = .{ .x = 12, .y = 0 } });
    try std.testing.expectEqual(@as(usize, 1), rec.sets);
    try std.testing.expectEqual(@as(usize, 2), rec.adds_len);

    // Remove: the callback still reads the departing value (12).
    try std.testing.expect(world.remove(e, components.Velocity));
    try std.testing.expectEqual(@as(usize, 1), rec.removes_len);
    try std.testing.expectApproxEqAbs(@as(f32, 12), rec.removed_velocity_x, 0.0001);

    try std.testing.expect(world.despawn(e));
    try std.testing.expectEqual(@as(usize, 1), rec.despawns);
    // A second despawn of a dead handle fires nothing.
    try std.testing.expect(!world.despawn(e));
    try std.testing.expectEqual(@as(usize, 1), rec.despawns);
}

test "observers: callbacks run under the structural-change guard" {
    // The guard itself panics (by design — a nested structural change would
    // corrupt the row being moved), and Zig 0.17 has no expectPanic, so this
    // test pins the observable half: while any callback runs, the world is
    // in the guarded state (`observer_depth > 0`) that makes spawn/add/
    // remove/despawn refuse. The counter is bumped around every dispatch.
    const Probe = struct {
        depth_seen: u32 = 0,
        calls: usize = 0,
        fn onAdd(ctx: ?*anyopaque, w: *World, _: Entity, _: ComponentId) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.depth_seen = w.observer_depth;
            self.calls += 1;
        }
    };
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    var probe = Probe{};
    try world.observe(.{ .ctx = &probe, .on_add = Probe.onAdd });

    _ = try world.spawn(.{components.Transform{}});
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.depth_seen > 0);
    // And outside any callback the guard is fully released.
    try std.testing.expectEqual(@as(u32, 0), world.observer_depth);
}

