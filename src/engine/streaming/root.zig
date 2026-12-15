//! Entity streaming and off-camera dormancy.
//!
//! Three independent axes, deliberately never collapsed into one state:
//!
//! - **Existence** (`Residency`): resident, dormant, streamed out.
//! - **Simulation**: physics tiers decide this (see `physics/activity.zig`).
//! - **Render**: frustum culling and residency decide this (see `render/2d.zig`).
//!
//! The reason they are separate is that their answers differ. An entity just
//! off-screen is worth simulating and not worth drawing; an entity far away is
//! worth neither; an entity that was streamed out does not exist in the ECS at
//! all until it comes back. A single "visible" flag cannot say all three, and a
//! system that tries ends up either deleting things that still matter or paying
//! for things nobody can see.
//!
//! ## Two classes of entity
//!
//! - `streamed`: despawned outside the unload radius and re-instantiated from
//!   a ZSON snapshot on return. It keeps no runtime state across the gap.
//! - `persistent`: never despawned. Outside the dormant radius it is dormant:
//!   hidden from the sprite pass, ticked at a low fixed cadence by a budgeted
//!   round-robin, and optionally handed to a script callback.
//!
//! A scripted entity that owns runtime state must be persistent, because the
//! streamed class cannot restore a Lua instance's table. That rule is enforced
//! by the caller (the runtime decides the class), not guessed here.
//!
//! ## Why it stays cheap
//!
//! The camera only touches cells that enter or leave a radius, and only when it
//! crosses a cell boundary. Entries inside those cells are visited then; the
//! per-frame cost is the budgeted queues plus the dormant slice, both of which
//! are constant. Nothing in this file walks the world per frame.
//!
//! ## Determinism
//!
//! Every decision is a pure function of (entity position, camera, config), and
//! iteration is over registration order or sorted cell ranges, never over a
//! hash map's layout. The same camera walk produces the same residency set.

const std = @import("std");
const ecs = @import("ecs");
const core = @import("core");

const World = ecs.World;
const Entity = ecs.Entity;
const components = ecs.components;
const zson = ecs.zson;
const Vec2 = core.math.Vec2;

const log = core.log.scoped("streaming");

pub const Mode = enum(u8) {
    /// No streaming and no dormancy: the manager does nothing.
    off = 0,
    /// Cell-based residency around the camera.
    cells = 1,
    /// Every entity stays resident; only dormancy still applies.
    whole_map = 2,
};

pub const Class = enum(u8) {
    /// Despawned outside the unload radius, re-instantiated on return.
    streamed = 0,
    /// Never despawned; dormant when off-camera.
    persistent = 1,
};

pub const Residency = enum(u8) {
    resident = 0,
    dormant = 1,
    streamed_out = 2,
};

pub const Options = struct {
    class: Class = .streamed,
    /// Pinned entities are never streamed out or sent dormant.
    pinned: bool = false,
    /// Off-camera tick rate for this entity. 0 = use the config's default.
    dormant_hz: f32 = 0,
};

pub const Config = struct {
    enabled: bool = true,
    mode: Mode = .cells,
    /// Side of a cell, in world units.
    cell_size: f32 = 512,
    /// Cells within this distance of the camera are acquired.
    load_radius: f32 = 1536,
    /// Cells beyond this distance are released. Must exceed `load_radius`:
    /// the band between the two is the hysteresis that stops a cell on the
    /// boundary from loading and unloading every frame.
    unload_radius: f32 = 2048,
    /// Persistent entities farther than this from the camera go dormant.
    /// 0 disables dormancy.
    dormant_radius: f32 = 1024,
    /// Off-camera tick rate, Hz. 4 means a dormant entity's cheap update runs
    /// four times a second, not sixty.
    dormant_hz: f32 = 4,
    /// Streamed entities loaded per frame.
    max_loads_per_frame: u32 = 32,
    /// Streamed entities unloaded per frame.
    max_unloads_per_frame: u32 = 32,
    /// Dormant entities ticked per frame (the round-robin slice).
    dormant_budget: u32 = 64,

    pub fn validate(self: Config) !void {
        if (!(self.cell_size > 0)) return error.NonPositiveCellSize;
        if (!(self.load_radius > 0)) return error.NonPositiveRadius;
        if (!(self.unload_radius > self.load_radius)) return error.RadiiOutOfOrder;
        if (self.dormant_radius < 0) return error.NegativeRadius;
        if (self.dormant_hz < 0) return error.NegativeRate;
        if (self.max_loads_per_frame == 0 or self.max_unloads_per_frame == 0)
            return error.ZeroBudget;
    }
};

pub const Stats = struct {
    resident: u32 = 0,
    dormant: u32 = 0,
    streamed_out: u32 = 0,
    /// Cells currently held by the manager.
    cells: u32 = 0,
    /// Frame counters.
    loads: u32 = 0,
    unloads: u32 = 0,
    dormant_ticks: u32 = 0,
    pending_loads: u32 = 0,
    pending_unloads: u32 = 0,
    /// Cumulative counters, never reset.
    total_loads: u64 = 0,
    total_unloads: u64 = 0,
    total_dormant_ticks: u64 = 0,

    pub fn total(self: *const Stats) u32 {
        return self.resident + self.dormant + self.streamed_out;
    }
};

/// One entry the manager tracks. It outlives the entity handle: a streamed-out
/// entry has no entity until it is re-instantiated.
pub const Entry = struct {
    entity: Entity = Entity.invalid,
    cell: Cell = .{ .x = 0, .y = 0 },
    class: Class = .streamed,
    pinned: bool = false,
    dormant_hz: f32 = 0,
    residency: Residency = .resident,
    /// ZSON document of the entity while it is streamed out.
    snapshot: ?[]u8 = null,
    /// The sprite's authored visibility, saved when dormancy hides it.
    sprite_visible: bool = true,
    sprite_saved: bool = false,
    /// Seconds accumulated toward the next dormant tick, as an absolute
    /// manager clock: the budget bounds how many entries are EXAMINED per
    /// frame, and a cadence that depended on how often an entry was visited
    /// would run slower the bigger the dormant set is.
    next_tick: f32 = 0,
    /// Manager time of the last tick, for the integration delta.
    last_tick: f32 = 0,
    /// Queue membership, so one entry is never queued twice.
    queued: enum { none, load, unload } = .none,
};

pub const Cell = struct {
    x: i32,
    y: i32,

    pub fn key(self: Cell) u64 {
        const ux: u32 = @bitCast(self.x);
        const uy: u32 = @bitCast(self.y);
        return (@as(u64, ux) << 32) | @as(u64, uy);
    }

    pub fn fromKey(k: u64) Cell {
        return .{ .x = @bitCast(@as(u32, @truncate(k >> 32))), .y = @bitCast(@as(u32, @truncate(k))) };
    }

    pub fn eql(a: Cell, b: Cell) bool {
        return a.x == b.x and a.y == b.y;
    }
};

/// What the runtime plugs into the manager. Every callback is optional: a
/// headless test streams with none of them.
pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    /// AFTER an entity is re-instantiated: mount its scripts, sync its solver
    /// body, restore whatever the runtime owns per entity.
    on_loaded: ?*const fn (ctx: ?*anyopaque, world: *World, entity: Entity) void = null,
    /// BEFORE a streamed entity is despawned: release per-entity systems that
    /// must see the entity alive (behavior `on_destroy`, for one).
    on_unloading: ?*const fn (ctx: ?*anyopaque, world: *World, entity: Entity) void = null,
    /// A dormant entity's cheap tick. The manager has already advanced the
    /// kinematic position; this is where a script decides what else changes.
    on_dormant_tick: ?*const fn (ctx: ?*anyopaque, world: *World, entity: Entity, dt: f32) void = null,
    /// A persistent entity just woke up: the solver body may be stale, since it
    /// did not move while dormant and the Transform did.
    on_wake: ?*const fn (ctx: ?*anyopaque, world: *World, entity: Entity) void = null,
};

pub const Manager = struct {
    allocator: std.mem.Allocator,
    config: Config,
    stats: Stats = .{},

    entries: std.ArrayListUnmanaged(Entry) = .empty,
    by_entity: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Cell -> entry indices. A cell's list is maintained across residency
    /// changes because it is the entry's HOME, not its current state.
    cells: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(u32)) = .empty,
    resident_cells: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Entry indices currently dormant, for the O(budget) tick slice.
    dormant_list: std.ArrayListUnmanaged(u32) = .empty,
    dormant_cursor: usize = 0,
    /// Dormant-list entries known to be stale (the entity woke or died).
    /// Counted incrementally so compaction is amortised instead of a scan
    /// every frame.
    dormant_stale: usize = 0,
    /// Monotonic simulation clock, seconds. Only the dormant cadence reads it.
    clock: f32 = 0,

    load_queue: std.ArrayListUnmanaged(u32) = .empty,
    load_head: usize = 0,
    unload_queue: std.ArrayListUnmanaged(u32) = .empty,
    unload_head: usize = 0,

    camera_cell: Cell = .{ .x = 0, .y = 0 },
    camera_pos: Vec2 = .{ .x = 0, .y = 0 },
    camera_seen: bool = false,
    /// Whether the manager was making decisions on the previous update. Used to
    /// run the one-shot restore exactly once when streaming is turned off.
    was_active: bool = true,

    /// Scratch lists reused every refresh; never grow in the steady state.
    scratch_cells: std.ArrayListUnmanaged(u64) = .empty,
    scratch_entries: std.ArrayListUnmanaged(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator, config: Config) !Manager {
        try config.validate();
        return .{ .allocator = allocator, .config = config };
    }

    pub fn deinit(self: *Manager) void {
        for (self.entries.items) |*e| {
            if (e.snapshot) |s| self.allocator.free(s);
        }
        self.entries.deinit(self.allocator);
        self.by_entity.deinit(self.allocator);
        var it = self.cells.valueIterator();
        while (it.next()) |list| list.deinit(self.allocator);
        self.cells.deinit(self.allocator);
        self.resident_cells.deinit(self.allocator);
        self.dormant_list.deinit(self.allocator);
        self.load_queue.deinit(self.allocator);
        self.unload_queue.deinit(self.allocator);
        self.scratch_cells.deinit(self.allocator);
        self.scratch_entries.deinit(self.allocator);
        self.* = undefined;
    }

    // ── Registration ────────────────────────────────────────────────────────

    /// Starts tracking `entity`. Its cell is its Transform NOW; a streamed
    /// entity that moves across cells is re-filed when it is resident (the
    /// caller re-registers after a teleport, exactly like the physics grid).
    pub fn register(self: *Manager, world: *World, entity: Entity, options: Options) !void {
        if (self.by_entity.contains(entity.bits())) return;
        const xf = world.get(entity, components.Transform) orelse return error.NoTransform;
        const cell = self.cellOf(xf.position);
        const idx: u32 = @intCast(self.entries.items.len);
        try self.entries.append(self.allocator, .{
            .entity = entity,
            .cell = cell,
            .class = options.class,
            .pinned = options.pinned,
            .dormant_hz = options.dormant_hz,
        });
        errdefer _ = self.entries.pop();
        try self.by_entity.put(self.allocator, entity.bits(), idx);
        const list = try self.cellList(cell);
        errdefer _ = list.pop();
        try list.append(self.allocator, idx);
        self.countResidency(.resident, 1);
        // Entities start resident, so their cell is held from the start: the
        // first camera refresh is what releases the far ones. Adding the cell
        // only when it is already near would leave a far entity resident
        // forever, because a cell that was never held is never released.
        if (self.camera_seen and self.config.enabled and self.config.mode == .cells and
            cellDistance(self.camera_pos, cell, self.config.cell_size) > self.config.unload_radius)
        {
            self.queueUnload(idx);
        } else {
            try self.resident_cells.put(self.allocator, cell.key(), {});
        }
    }

    pub fn unregister(self: *Manager, world: *World, entity: Entity) void {
        const idx = self.by_entity.get(entity.bits()) orelse return;
        _ = world;
        self.removeAt(idx);
    }

    pub fn setPinned(self: *Manager, world: *World, entity: Entity, pinned: bool) void {
        const idx = self.by_entity.get(entity.bits()) orelse return;
        const e = &self.entries.items[idx];
        e.pinned = pinned;
        if (pinned and e.residency == .dormant) self.wake(world, idx, .{});
    }

    pub fn isTracked(self: *const Manager, entity: Entity) bool {
        return self.by_entity.contains(entity.bits());
    }

    pub fn residencyOf(self: *const Manager, entity: Entity) ?Residency {
        const idx = self.by_entity.get(entity.bits()) orelse return null;
        return self.entries.items[idx].residency;
    }

    pub fn entryCount(self: *const Manager) usize {
        return self.entries.items.len;
    }

    /// Forces the next `update` to re-decide the held cells. Used when the
    /// config changed under a still camera (a Lua radius change): without it
    /// the new radii would not take effect until the camera crossed a cell.
    pub fn invalidateView(self: *Manager) void {
        self.camera_seen = false;
    }

    // ── The frame -----------------------------------------------------------

    /// One frame. `camera` is the view centre in world units, or null when the
    /// scene has no camera (a server, a headless test): then nothing is
    /// streamed out and nothing is dormant, because there is no "off-camera".
    pub fn update(self: *Manager, world: *World, camera: ?Vec2, dt: f32, hooks: Hooks) void {
        self.stats.loads = 0;
        self.stats.unloads = 0;
        self.stats.dormant_ticks = 0;
        const active = self.config.enabled and self.config.mode != .off;
        if (!active) {
            // Turning streaming off is a request to get the world back, not a
            // request to leave it half-despawned. The restore is one O(entries)
            // walk on the transition; the loads themselves still go through
            // the per-frame budget, so the return is spread over frames.
            if (self.was_active) {
                self.was_active = false;
                self.restoreAll(world, hooks);
            }
            self.applyQueues(world, hooks);
            return;
        }
        self.was_active = true;

        if (camera) |c| {
            self.camera_pos = c;
            const cell = self.cellOf(c);
            if (!self.camera_seen or !cell.eql(self.camera_cell)) {
                self.camera_seen = true;
                self.camera_cell = cell;
                self.refresh(world, c, hooks);
            }
        }

        self.applyQueues(world, hooks);
        self.dormantPass(world, dt, hooks);
    }

    /// Re-decides which cells are held. Only runs when the camera changes cell,
    /// so the world-sized walk never happens inside the frame loop.
    fn refresh(self: *Manager, world: *World, camera: Vec2, hooks: Hooks) void {
        const c = self.config;

        // Release first: a cell must leave before it can re-enter, otherwise
        // the hysteresis band would keep it forever.
        if (c.mode == .cells) {
            self.scratch_cells.clearRetainingCapacity();
            var it = self.resident_cells.keyIterator();
            while (it.next()) |key| {
                if (cellDistance(camera, Cell.fromKey(key.*), c.cell_size) > c.unload_radius) {
                    self.scratch_cells.append(self.allocator, key.*) catch continue;
                }
            }
            for (self.scratch_cells.items) |key| {
                _ = self.resident_cells.remove(key);
                self.releaseCell(world, Cell.fromKey(key), hooks);
            }
        }

        // Acquire everything inside the load radius.
        const range: i32 = @intFromFloat(@ceil(c.load_radius / c.cell_size));
        var dy: i32 = -range;
        while (dy <= range) : (dy += 1) {
            var dx: i32 = -range;
            while (dx <= range) : (dx += 1) {
                const cell = Cell{ .x = self.camera_cell.x + dx, .y = self.camera_cell.y + dy };
                if (c.mode == .whole_map) continue;
                if (cellDistance(camera, cell, c.cell_size) > c.load_radius) continue;
                const key = cell.key();
                if (self.resident_cells.contains(key)) continue;
                if (!self.cells.contains(key)) continue;
                self.resident_cells.put(self.allocator, key, {}) catch continue;
                self.acquireCell(world, cell, camera, hooks);
            }
        }

        // whole_map: every registered cell is held, once.
        if (c.mode == .whole_map) {
            var it = self.cells.keyIterator();
            while (it.next()) |key| {
                if (self.resident_cells.contains(key.*)) continue;
                self.resident_cells.put(self.allocator, key.*, {}) catch continue;
                self.acquireCell(world, Cell.fromKey(key.*), camera, hooks);
            }
        }

        // Dormancy is re-evaluated for every held cell, because the camera can
        // cross a cell while an entity stays in the same held cell and crosses
        // the dormant radius. Bounded by the held cells, not the world.
        if (c.dormant_radius > 0) {
            var held = self.resident_cells.keyIterator();
            while (held.next()) |key| {
                const cell = Cell.fromKey(key.*);
                const far = cellDistance(camera, cell, c.cell_size) > c.dormant_radius;
                const list = self.cells.get(key.*) orelse continue;
                for (list.items) |idx| self.decideDormancy(world, idx, far, hooks);
            }
        }
    }

    fn acquireCell(self: *Manager, world: *World, cell: Cell, camera: Vec2, hooks: Hooks) void {
        const list = self.cells.get(cell.key()) orelse return;
        for (list.items) |idx| {
            const e = &self.entries.items[idx];
            // The camera came back before the budget did: cancel the pending
            // unload rather than despawn something the player is looking at.
            if (e.queued == .unload) e.queued = .none;
            if (e.residency == .streamed_out) self.queueLoad(idx) else if (e.residency == .dormant) {
                // Stays dormant unless it is now near; the dormancy pass below
                // decides with the fresh camera.
                if (cellDistance(camera, cell, self.config.cell_size) <= self.config.dormant_radius) {
                    self.wake(world, idx, hooks);
                }
            }
        }
    }

    fn releaseCell(self: *Manager, world: *World, cell: Cell, hooks: Hooks) void {
        const list = self.cells.get(cell.key()) orelse return;
        for (list.items) |idx| {
            const e = &self.entries.items[idx];
            if (e.pinned) continue;
            // Left before the budget did: a queued load must not drag it back.
            if (e.queued == .load) e.queued = .none;
            switch (e.class) {
                .streamed => if (e.residency == .resident) self.queueUnload(idx),
                // A persistent entity is not unloaded, it goes dormant: that is
                // the whole difference between the two classes.
                .persistent => if (e.residency == .resident) self.sleep(world, idx, hooks),
            }
        }
    }

    fn decideDormancy(self: *Manager, world: *World, idx: u32, far: bool, hooks: Hooks) void {
        const e = &self.entries.items[idx];
        if (e.pinned or e.class != .persistent) return;
        if (far and e.residency == .resident) {
            self.sleep(world, idx, hooks);
        } else if (!far and e.residency == .dormant) {
            self.wake(world, idx, hooks);
        }
    }

    /// Brings every entry back to resident: dormant entities wake and
    /// streamed-out ones queue a load. Called once when streaming is switched
    /// off, so "off" means the whole world is back, not half of it.
    fn restoreAll(self: *Manager, world: *World, hooks: Hooks) void {
        self.resident_cells.clearRetainingCapacity();
        for (self.entries.items, 0..) |*e, i| {
            self.resident_cells.put(self.allocator, e.cell.key(), {}) catch {};
            // A pending unload would undo the restore in the same update.
            if (e.queued == .unload) e.queued = .none;
            switch (e.residency) {
                .dormant => self.wake(world, @intCast(i), hooks),
                .streamed_out => self.queueLoad(@intCast(i)),
                .resident => {},
            }
        }
        self.camera_seen = false;
    }

    // ── Residency transitions ───────────────────────────────────────────────

    fn setResidency(self: *Manager, e: *Entry, to: Residency) void {
        if (e.residency == to) return;
        self.countResidency(e.residency, -1);
        self.countResidency(to, 1);
        e.residency = to;
    }

    fn countResidency(self: *Manager, r: Residency, delta: i8) void {
        const target = switch (r) {
            .resident => &self.stats.resident,
            .dormant => &self.stats.dormant,
            .streamed_out => &self.stats.streamed_out,
        };
        if (delta > 0) {
            target.* += 1;
        } else if (target.* > 0) {
            target.* -= 1;
        }
    }

    fn sleep(self: *Manager, world: *World, idx: u32, hooks: Hooks) void {
        _ = hooks;
        const e = &self.entries.items[idx];
        if (e.residency != .resident) return;
        if (world.get(e.entity, components.Sprite)) |s| {
            e.sprite_visible = s.visible;
            e.sprite_saved = true;
            s.visible = false;
        }
        e.last_tick = self.clock;
        const hz = if (e.dormant_hz > 0) e.dormant_hz else self.config.dormant_hz;
        e.next_tick = self.clock + (if (hz > 0) 1.0 / hz else 0);
        self.setResidency(e, .dormant);
        self.dormant_list.append(self.allocator, idx) catch {};
    }

    fn wake(self: *Manager, world: *World, idx: u32, hooks: Hooks) void {
        const e = &self.entries.items[idx];
        if (e.residency != .dormant) return;
        self.dormant_stale += 1;
        if (e.sprite_saved) {
            if (world.get(e.entity, components.Sprite)) |s| s.visible = e.sprite_visible;
            e.sprite_saved = false;
        }
        self.setResidency(e, .resident);
        if (hooks.on_wake) |f| f(hooks.ctx, world, e.entity);
    }

    fn queueLoad(self: *Manager, idx: u32) void {
        const e = &self.entries.items[idx];
        if (e.queued != .none) return;
        e.queued = .load;
        self.load_queue.append(self.allocator, idx) catch {
            e.queued = .none;
        };
    }

    fn queueUnload(self: *Manager, idx: u32) void {
        const e = &self.entries.items[idx];
        if (e.queued != .none) return;
        e.queued = .unload;
        self.unload_queue.append(self.allocator, idx) catch {
            e.queued = .none;
        };
    }

    fn applyQueues(self: *Manager, world: *World, hooks: Hooks) void {
        var done: u32 = 0;
        while (self.load_head < self.load_queue.items.len and done < self.config.max_loads_per_frame) {
            const idx = self.load_queue.items[self.load_head];
            self.load_head += 1;
            const e = &self.entries.items[idx];
            if (e.queued != .load) continue;
            e.queued = .none;
            self.load(world, idx, hooks);
            done += 1;
        }
        self.compactQueue(&self.load_queue, &self.load_head);

        done = 0;
        while (self.unload_head < self.unload_queue.items.len and done < self.config.max_unloads_per_frame) {
            const idx = self.unload_queue.items[self.unload_head];
            self.unload_head += 1;
            const e = &self.entries.items[idx];
            if (e.queued != .unload) continue;
            e.queued = .none;
            self.unload(world, idx, hooks);
            done += 1;
        }
        self.compactQueue(&self.unload_queue, &self.unload_head);

        self.stats.pending_loads = @intCast(self.load_queue.items.len - self.load_head);
        self.stats.pending_unloads = @intCast(self.unload_queue.items.len - self.unload_head);
    }

    fn compactQueue(_: *Manager, queue: *std.ArrayListUnmanaged(u32), head: *usize) void {
        if (head.* == 0) return;
        if (head.* == queue.items.len) {
            queue.clearRetainingCapacity();
            head.* = 0;
            return;
        }
        if (head.* < 64) return;
        const rest = queue.items.len - head.*;
        std.mem.copyForwards(u32, queue.items[0..rest], queue.items[head.*..]);
        queue.shrinkRetainingCapacity(rest);
        head.* = 0;
    }

    fn load(self: *Manager, world: *World, idx: u32, hooks: Hooks) void {
        const e = &self.entries.items[idx];
        if (e.residency != .streamed_out) return;
        const blob = e.snapshot orelse return;
        var out: [1]Entity = undefined;
        const created = zson.instantiateInto(world, blob, &out) catch |err| {
            log.warn("stream: could not re-instantiate entity ({s})", .{@errorName(err)});
            return;
        };
        if (created == 0) return;
        self.allocator.free(blob);
        e.snapshot = null;
        e.entity = out[0];
        self.by_entity.put(self.allocator, e.entity.bits(), idx) catch {};
        self.setResidency(e, .resident);
        self.stats.loads += 1;
        self.stats.total_loads += 1;
        if (hooks.on_loaded) |f| f(hooks.ctx, world, e.entity);
    }

    fn unload(self: *Manager, world: *World, idx: u32, hooks: Hooks) void {
        const e = &self.entries.items[idx];
        if (e.residency != .resident) return;
        const entity = e.entity;
        if (!world.isAlive(entity)) return;
        if (hooks.on_unloading) |f| f(hooks.ctx, world, entity);
        const blob = zson.encodeToStringEntities(world, &.{entity}, self.allocator) catch |err| {
            log.warn("stream: could not snapshot entity ({s})", .{@errorName(err)});
            return;
        };
        _ = self.by_entity.remove(entity.bits());
        _ = world.despawn(entity);
        e.entity = Entity.invalid;
        e.snapshot = blob;
        self.setResidency(e, .streamed_out);
        self.stats.unloads += 1;
        self.stats.total_unloads += 1;
    }

    // ── Dormant tick ────────────────────────────────────────────────────────

    fn dormantPass(self: *Manager, world: *World, dt: f32, hooks: Hooks) void {
        self.clock += dt;
        if (self.config.dormant_radius <= 0) return;
        const n = self.dormant_list.items.len;
        if (n == 0) return;
        // The budget bounds how many entries are EXAMINED, not how many tick:
        // a pass that skipped everything because nothing was due yet would
        // still have to walk the whole list to learn that, which is exactly the
        // per-frame world walk this system exists to avoid.
        const budget = @min(self.config.dormant_budget, @as(u32, @intCast(n)));
        var visited: usize = 0;
        while (visited < budget) : (visited += 1) {
            const pos = (self.dormant_cursor + visited) % n;
            const idx = self.dormant_list.items[pos];
            const e = &self.entries.items[idx];
            if (e.residency != .dormant) continue;
            const hz = if (e.dormant_hz > 0) e.dormant_hz else self.config.dormant_hz;
            if (hz <= 0) continue;
            if (self.clock < e.next_tick) continue;
            const step_dt = self.clock - e.last_tick;
            e.last_tick = self.clock;
            e.next_tick = self.clock + 1.0 / hz;
            self.stats.dormant_ticks += 1;
            self.stats.total_dormant_ticks += 1;
            // The cheapest thing that still looks alive: move by the velocity
            // the entity already had, with no solver and no broadphase.
            //
            // Bodies are SKIPPED on purpose: a solver-owned Transform is
            // authoritative, and writing it behind the solver's back would be
            // overwritten on the next step (or, worse, fight it). A body's
            // off-camera movement is the physics tiers' job, not this one.
            if (world.get(e.entity, components.RigidBody2D) == null) {
                if (world.get(e.entity, components.Transform)) |t| {
                    if (world.get(e.entity, components.Velocity)) |v| {
                        t.position.x += v.linear.x * step_dt;
                        t.position.y += v.linear.y * step_dt;
                    }
                }
            }
            if (hooks.on_dormant_tick) |f| f(hooks.ctx, world, e.entity, step_dt);
        }
        if (n != 0) self.dormant_cursor = (self.dormant_cursor + visited) % n;
        self.compactDormant();
    }

    fn compactDormant(self: *Manager) void {
        // Stale entries are skipped by the pass; compact once they dominate so
        // the slice never degrades into a scan of dead indices. The stale count
        // is maintained incrementally, so this is amortised O(1) per wake
        // rather than an O(dormant) scan every frame.
        const len = self.dormant_list.items.len;
        if (len == 0 or self.dormant_stale * 2 < len) return;
        var write: usize = 0;
        for (self.dormant_list.items) |idx| {
            if (self.entries.items[idx].residency != .dormant) continue;
            self.dormant_list.items[write] = idx;
            write += 1;
        }
        self.dormant_list.shrinkRetainingCapacity(write);
        self.dormant_stale = 0;
        if (self.dormant_cursor >= write) self.dormant_cursor = 0;
    }

    // ── Helpers ─────────────────────────────────────────────────────────────

    fn cellOf(self: *const Manager, p: Vec2) Cell {
        const s = self.config.cell_size;
        return .{
            .x = @intFromFloat(@floor(p.x / s)),
            .y = @intFromFloat(@floor(p.y / s)),
        };
    }

    fn cellList(self: *Manager, cell: Cell) !*std.ArrayListUnmanaged(u32) {
        const gop = try self.cells.getOrPut(self.allocator, cell.key());
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        return gop.value_ptr;
    }

    fn removeAt(self: *Manager, idx: u32) void {
        const e = self.entries.items[idx];
        if (e.residency == .dormant) self.dormant_stale += 1;
        if (e.snapshot) |s| self.allocator.free(s);
        if (e.entity.index != Entity.invalid.index) _ = self.by_entity.remove(e.entity.bits());
        if (self.cells.get(e.cell.key())) |list| {
            for (list.items, 0..) |ref, i| {
                if (ref != idx) continue;
                _ = list.swapRemove(i);
                break;
            }
        }
        const last = self.entries.items.len - 1;
        self.entries.swapRemove(idx);
        if (idx != last) {
            const moved = self.entries.items[idx];
            if (moved.entity.index != Entity.invalid.index)
                self.by_entity.put(self.allocator, moved.entity.bits(), idx) catch {};
            if (self.cells.get(moved.cell.key())) |list| {
                for (list.items) |*ref| if (ref.* == @as(u32, @intCast(last))) {
                    ref.* = idx;
                    break;
                };
            }
            for (self.dormant_list.items) |*ref| if (ref.* == @as(u32, @intCast(last))) {
                ref.* = idx;
                break;
            };
        }
        self.countResidency(e.residency, -1);
        self.stats.cells = @intCast(self.resident_cells.count());
    }

    pub fn statsView(self: *const Manager) Stats {
        var s = self.stats;
        s.cells = @intCast(self.resident_cells.count());
        return s;
    }
};

/// Distance from a point to a cell's axis-aligned box. Zero inside.
pub fn cellDistance(p: Vec2, cell: Cell, cell_size: f32) f32 {
    const min_x = @as(f32, @floatFromInt(cell.x)) * cell_size;
    const min_y = @as(f32, @floatFromInt(cell.y)) * cell_size;
    const max_x = min_x + cell_size;
    const max_y = min_y + cell_size;
    const dx = @max(@max(min_x - p.x, p.x - max_x), 0);
    const dy = @max(@max(min_y - p.y, p.y - max_y), 0);
    return @sqrt(dx * dx + dy * dy);
}

// ── Tests ────────────────────────────────────────────────────────────────────
//
// Pure ECS: no renderer, no solver, no window. The interesting failures here
// are state-machine failures (thrash, budget starvation, dormancy that never
// wakes), and those are exactly the ones a benchmark would hide in noise.

const testing = std.testing;

fn testWorld() World {
    return World.init(testing.allocator);
}

fn spawnAt(world: *World, x: f32, y: f32) !Entity {
    return world.spawn(.{
        components.Transform{ .position = .{ .x = x, .y = y } },
        components.Sprite{},
        components.Velocity{ .linear = .{ .x = 10, .y = 0 } },
    });
}

test "a registered entity is filed in its cell and counted" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{});
    defer m.deinit();

    const e = try spawnAt(&world, 700, -10); // cell (1, -1) at 512
    try m.register(&world, e, .{});
    try testing.expect(m.isTracked(e));
    try testing.expectEqual(Residency.resident, m.residencyOf(e).?);
    try testing.expectEqual(@as(u32, 1), m.statsView().resident);
}

test "a streamed entity round-trips through unload and load with its transform" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 512,
        .load_radius = 512,
        .unload_radius = 1024,
        .dormant_radius = 0,
    });
    defer m.deinit();

    const e = try spawnAt(&world, 100, 100);
    try m.register(&world, e, .{});

    // Camera far away: the cell is released and the entry is unloaded.
    m.update(&world, .{ .x = 100_000, .y = 100_000 }, 1.0 / 60.0, .{});
    m.update(&world, .{ .x = 100_000, .y = 100_000 }, 1.0 / 60.0, .{});
    try testing.expectEqual(Residency.streamed_out, m.entries.items[0].residency);
    try testing.expect(!world.isAlive(e));
    try testing.expect(m.entries.items[0].snapshot != null);

    // Camera back: the entry is re-instantiated with the snapshot's values.
    m.update(&world, .{ .x = 0, .y = 0 }, 1.0 / 60.0, .{});
    m.update(&world, .{ .x = 0, .y = 0 }, 1.0 / 60.0, .{});
    try testing.expectEqual(Residency.resident, m.entries.items[0].residency);
    const back = m.entries.items[0].entity;
    try testing.expect(world.isAlive(back));
    const xf = world.get(back, components.Transform).?;
    try testing.expectEqual(@as(f32, 100), xf.position.x);
    try testing.expectEqual(@as(f32, 100), xf.position.y);
}

test "hysteresis: a cell between load and unload radii stays resident" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 100,
        .load_radius = 100,
        .unload_radius = 500,
        .dormant_radius = 0,
    });
    defer m.deinit();

    const e = try spawnAt(&world, 0, 0);
    try m.register(&world, e, .{});
    // 300 units away: outside load, inside unload.
    m.update(&world, .{ .x = 300, .y = 0 }, 0.016, .{});
    try testing.expectEqual(Residency.resident, m.entries.items[0].residency);
    try testing.expect(world.isAlive(e));
    // 600 away: outside unload, it goes.
    m.update(&world, .{ .x = 800, .y = 0 }, 0.016, .{});
    m.update(&world, .{ .x = 800, .y = 0 }, 0.016, .{});
    try testing.expectEqual(Residency.streamed_out, m.entries.items[0].residency);
}

test "the per-frame budget is a ceiling, and the rest waits" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 100,
        .load_radius = 100,
        .unload_radius = 200,
        .dormant_radius = 0,
        .max_unloads_per_frame = 2,
    });
    defer m.deinit();

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const e = try spawnAt(&world, 0, 0);
        try m.register(&world, e, .{});
    }
    m.update(&world, .{ .x = 10_000, .y = 0 }, 0.016, .{});
    try testing.expectEqual(@as(u32, 2), m.stats.unloads);
    try testing.expectEqual(@as(u32, 2), m.stats.streamed_out);
    try testing.expectEqual(@as(u32, 8), m.stats.pending_unloads);
    m.update(&world, .{ .x = 10_000, .y = 0 }, 0.016, .{});
    try testing.expectEqual(@as(u32, 4), m.stats.streamed_out);
}

test "a pinned entity is never streamed out" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 100,
        .load_radius = 100,
        .unload_radius = 200,
        .dormant_radius = 0,
    });
    defer m.deinit();

    const e = try spawnAt(&world, 0, 0);
    try m.register(&world, e, .{ .pinned = true });
    var i: usize = 0;
    while (i < 5) : (i += 1) m.update(&world, .{ .x = 10_000, .y = 0 }, 0.016, .{});
    try testing.expectEqual(Residency.resident, m.entries.items[0].residency);
    try testing.expect(world.isAlive(e));
}

test "a persistent entity goes dormant off-camera and its script tick is budgeted" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 100,
        .load_radius = 1000,
        .unload_radius = 2000,
        .dormant_radius = 100,
        .dormant_hz = 10,
    });
    defer m.deinit();

    const e = try spawnAt(&world, 1000, 0);
    try m.register(&world, e, .{ .class = .persistent });
    m.update(&world, .{ .x = 0, .y = 0 }, 0.016, .{});
    try testing.expectEqual(Residency.dormant, m.entries.items[0].residency);
    try testing.expect(!world.get(e, components.Sprite).?.visible);

    // Ten frames at 60 Hz is ~0.166 s, past the 0.1 s period: one tick runs
    // and the kinematic position advances by velocity * accumulated dt.
    var i: usize = 0;
    while (i < 10) : (i += 1) m.update(&world, .{ .x = 0, .y = 0 }, 1.0 / 60.0, .{});
    try testing.expect(m.stats.total_dormant_ticks >= 1);
    const x = world.get(e, components.Transform).?.position.x;
    try testing.expect(x > 1000);

    // Camera near: it wakes, the sprite comes back, and the dormant list loses it.
    m.update(&world, .{ .x = 1000, .y = 0 }, 0.016, .{});
    try testing.expectEqual(Residency.resident, m.entries.items[0].residency);
    try testing.expect(world.get(e, components.Sprite).?.visible);
}

test "a dormant body is not moved by the dormant tick: the solver owns its transform" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 100,
        .load_radius = 1000,
        .unload_radius = 2000,
        .dormant_radius = 100,
        .dormant_hz = 10,
    });
    defer m.deinit();

    const e = try world.spawn(.{
        components.Transform{ .position = .{ .x = 1000, .y = 0 } },
        components.Velocity{ .linear = .{ .x = 10, .y = 0 } },
        components.Sprite{},
        components.RigidBody2D{},
    });
    try m.register(&world, e, .{ .class = .persistent });
    m.update(&world, .{ .x = 0, .y = 0 }, 0.016, .{});
    var i: usize = 0;
    while (i < 20) : (i += 1) m.update(&world, .{ .x = 0, .y = 0 }, 1.0 / 60.0, .{});
    // The transform is the solver's to write; the dormant tick must not.
    try testing.expectEqual(@as(f32, 1000), world.get(e, components.Transform).?.position.x);
}

test "a pending unload is cancelled when the camera comes back first" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 100,
        .load_radius = 100,
        .unload_radius = 200,
        .dormant_radius = 0,
        .max_unloads_per_frame = 1,
    });
    defer m.deinit();

    const a = try spawnAt(&world, 0, 0);
    const b = try spawnAt(&world, 10, 0);
    try m.register(&world, a, .{});
    try m.register(&world, b, .{});

    m.update(&world, .{ .x = 10_000, .y = 0 }, 0.016, .{});
    try testing.expectEqual(@as(u32, 1), m.stats.streamed_out);
    try testing.expectEqual(@as(u32, 1), m.stats.pending_unloads);

    // Back before the budget ran: the second entry must not be despawned
    // under the player, and the first must be re-loaded.
    m.update(&world, .{ .x = 0, .y = 0 }, 0.016, .{});
    m.update(&world, .{ .x = 0, .y = 0 }, 0.016, .{});
    try testing.expectEqual(@as(u32, 0), m.stats.streamed_out);
    try testing.expect(world.isAlive(m.entries.items[0].entity));
    try testing.expect(world.isAlive(m.entries.items[1].entity));
}

test "turning streaming off brings the world back, budgeted" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 100,
        .load_radius = 100,
        .unload_radius = 200,
        .dormant_radius = 0,
        .max_loads_per_frame = 1,
    });
    defer m.deinit();

    const e = try spawnAt(&world, 0, 0);
    try m.register(&world, e, .{});
    m.update(&world, .{ .x = 10_000, .y = 0 }, 0.016, .{});
    try testing.expectEqual(Residency.streamed_out, m.entries.items[0].residency);

    // Off means "give it back": the first update queues the load and the budget
    // spreads it, so the entity returns on the same update if it fits.
    m.config.enabled = false;
    m.update(&world, .{ .x = 10_000, .y = 0 }, 0.016, .{});
    try testing.expectEqual(Residency.resident, m.entries.items[0].residency);
    try testing.expect(world.isAlive(m.entries.items[0].entity));
}

test "no camera means no streaming and no dormancy" {
    var world = testWorld();
    defer world.deinit();
    var m = try Manager.init(testing.allocator, .{
        .cell_size = 100,
        .load_radius = 100,
        .unload_radius = 200,
        .dormant_radius = 10,
    });
    defer m.deinit();

    const e = try spawnAt(&world, 0, 0);
    try m.register(&world, e, .{ .class = .persistent });
    var i: usize = 0;
    while (i < 5) : (i += 1) m.update(&world, null, 0.016, .{});
    try testing.expectEqual(Residency.resident, m.entries.items[0].residency);
}

test "cell distance is zero inside the box and exact outside it" {
    const cell = Cell{ .x = 0, .y = 0 };
    try testing.expectEqual(@as(f32, 0), cellDistance(.{ .x = 50, .y = 50 }, cell, 100));
    try testing.expectApproxEqAbs(@as(f32, 30), cellDistance(.{ .x = 130, .y = 50 }, cell, 100), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 70.71068), cellDistance(.{ .x = -50, .y = -50 }, cell, 100), 1e-4);
}

test "out-of-order radii are rejected at init" {
    try testing.expectError(error.RadiiOutOfOrder, Manager.init(testing.allocator, .{
        .load_radius = 500,
        .unload_radius = 100,
    }));
    try testing.expectError(error.ZeroBudget, Manager.init(testing.allocator, .{
        .max_loads_per_frame = 0,
    }));
}
