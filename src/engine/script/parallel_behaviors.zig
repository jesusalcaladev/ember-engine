//! Real-thread Lua behavior dispatch.
//!
//! Each worker owns its OWN `lua_State`, a read-only world snapshot and a
//! command buffer. `bindings.registerParallel` installs ONLY bindings that read
//! the snapshot, record into the buffer, or are pure (`actor.get_position`,
//! `set_position`, `get_rotation`, `set_rotation`, the spatial queries and the
//! `math`/`vec2` sets). Everything that reaches the live `World` is absent from
//! the worker VM. Writes are recorded, never applied by the worker. The main
//! thread applies all buffers after the fence in entity-index order
//! (`script.commands.applyAll`), which is the determinism contract.
//!
//! A `lua_State` is single-threaded: sharing one between workers would be a
//! data race, so this module never does it. One VM per worker, no exceptions.

const std = @import("std");
const ecs = @import("ecs");
const core = @import("core");
const vm_mod = @import("vm.zig");
const bindings = @import("bindings.zig");
const commands = @import("commands.zig");
const lua = @import("luajit.zig");
const core_time = core.time;

const World = ecs.World;
const Entity = ecs.Entity;

pub const Worker = struct {
    allocator: std.mem.Allocator,
    vm: vm_mod.Vm,
    input: @import("input.zig").Input = .{},
    ctx: bindings.Context,
    snapshot: *const ecs.snapshot.Snapshot,
    buffer: commands.CommandBuffer,
    entities: []const Entity,
    self_refs: []i32 = &.{},
    update_ref: i32 = -1,
    last_error: ?[]u8 = null,
    /// True when `last_error` was already counted by the Host. The error stays
    /// stored for inspection, but the per-step/error counters must not grow
    /// forever on a worker that failed once.
    error_reported: bool = false,
    steps: usize = 0,

    /// Initializes IN PLACE. Returning a `Worker` by value would leave
    /// `ctx.commands` and `ctx.input` pointing at the temporary copy.
    pub fn init(
        self: *Worker,
        allocator: std.mem.Allocator,
        world: *World,
        snapshot: *const ecs.snapshot.Snapshot,
        source: []const u8,
        base: usize,
        entities: []const Entity,
    ) !void {
        if (base > snapshot.len) return error.WorkerRangeOutOfBounds;
        self.* = .{
            .allocator = allocator,
            .vm = try vm_mod.Vm.init(allocator),
            .ctx = bindings.Context.init(world, undefined),
            .snapshot = snapshot,
            .buffer = try commands.CommandBuffer.init(allocator, base, snapshot.len - base),
            .entities = entities,
            .self_refs = try allocator.alloc(i32, entities.len),
        };
        errdefer self.deinit();
        self.vm.sandbox();
        // Now that `self` has its FINAL address, the context upvalues point at
        // this worker's own input and command buffer, not at a temporary.
        self.ctx = bindings.Context.init(world, &self.input);
        self.ctx.snapshot = snapshot;
        self.ctx.commands = &self.buffer;
        const L = self.vm.state().?;
        bindings.registerParallel(L, &self.ctx);

        try self.vm.loadBuffer(source, "parallel_behavior");
        if (lua.lua_pcall(L, 0, 1, 0) != 0) return error.ScriptCompileFailed;
        lua.getField(L, -1, "update");
        if (!lua.isFunction(L, -1)) return error.NoUpdate;
        self.update_ref = self.vm.refTop();
        lua.pop(L, 1); // module table

        for (entities, 0..) |entity, i| {
            lua.lua_createtable(L, 0, 1);
            // `stampEntityForTest` stores the handle under `__entity` itself
            // and pops the userdata; the table is all that remains on top.
            bindings.stampEntityForTest(L, entity);
            self.self_refs[i] = self.vm.refTop();
        }
    }

    pub fn deinit(self: *Worker) void {
        if (self.last_error) |msg| self.allocator.free(msg);
        for (self.self_refs) |r| self.vm.unref(r);
        self.allocator.free(self.self_refs);
        self.vm.unref(self.update_ref);
        self.buffer.deinit();
        self.vm.deinit();
        self.* = undefined;
    }

    pub fn step(self: *Worker, dt: f32) void {
        self.steps += 1;
        const L = self.vm.state() orelse return;
        for (self.self_refs) |self_ref| {
            self.vm.pushRef(self.update_ref);
            self.vm.pushRef(self_ref);
            lua.lua_pushnumber(L, @floatCast(dt));
            if (lua.lua_pcall(L, 2, 0, 0) != 0) {
                if (self.last_error == null) {
                    var buf: [256]u8 = undefined;
                    const msg = self.vm.readError(&buf) orelse "lua error";
                    self.last_error = self.allocator.dupe(u8, msg) catch null;
                }
                lua.pop(L, 1); // error message
            }
        }
        self.vm.gcStep();
    }
};

pub const max_workers: usize = 64;

pub const Batch = struct {
    workers: []Worker,
    dt: f32,
    /// Job array lives with the batch: no global mutable state shared by workers.
    jobs: [max_workers]core.jobs.JobFn = blk: {
        var out: [max_workers]core.jobs.JobFn = undefined;
        for (&out) |*j| j.* = Batch.job;
        break :blk out;
    },

    pub fn job(ctx: ?*anyopaque, index: usize) void {
        const batch: *Batch = @ptrCast(@alignCast(ctx.?));
        batch.workers[index].step(batch.dt);
    }
};

/// Runs one fixed tick over all workers through the real thread pool.
pub fn dispatch(pool: *core.jobs.ThreadPool, batch: *Batch) void {
    if (batch.workers.len == 0) return;
    if (batch.workers.len > max_workers)
        @panic("script.parallel_behaviors: more workers than the batch job array");
    const jobs = batch.jobs[0..batch.workers.len];
    for (jobs) |*job| job.* = Batch.job;
    pool.run(batch, jobs);
}

/// One Lua module and the CONTIGUOUS entity-index range it owns. Disjoint,
/// ascending ranges are what make command application deterministic: each
/// slot has exactly one writer, and the main thread applies them in order.
pub const Group = struct {
    source: []const u8,
    entities: []const Entity,
};

/// Frame counters. Main-thread only; the UI reads these from a snapshot of
/// the last completed step, never from a worker.
pub const Stats = struct {
    steps: u64 = 0,
    workers: usize = 0,
    jobs: usize = 0,
    applied: usize = 0,
    rejected: usize = 0,
    errors: usize = 0,
    last_step_ns: u64 = 0,
};

/// One fixed-step report, returned to the runtime/profiler.
pub const StepReport = struct {
    workers: usize = 0,
    jobs: usize = 0,
    applied: usize = 0,
    rejected: usize = 0,
    errors: usize = 0,
    ns: u64 = 0,
};

/// Last completed step from the active host. Main-thread only: written at the
/// end of `Host.step()`, read by the editor/debug UI. A plain snapshot, not a
/// synchronization primitive.
pub var last_report: StepReport = .{};
pub var host_active: bool = false;

/// Owns the whole parallel Lua phase: real threads, one VM per worker, one
/// reusable snapshot, one command buffer per worker. Created at boot; `step()`
/// is called inside the fixed tick and allocates nothing.
pub const Host = struct {
    allocator: std.mem.Allocator,
    world: *World,
    pool: core.jobs.ThreadPool,
    snapshot: ecs.snapshot.Snapshot,
    workers: []Worker,
    batch: Batch,
    stats: Stats = .{},

    /// Initialises IN PLACE: like `Behaviors`, the Host is self-referential —
    /// every worker's Context points at the snapshot INSIDE the Host. Returning
    /// it by value would leave those pointers aimed at a dead temporary.
    pub fn init(
        self: *Host,
        allocator: std.mem.Allocator,
        world: *World,
        groups: []const Group,
        requested_workers: usize,
    ) !void {
        if (groups.len == 0) return error.NoGroups;
        if (groups.len > max_workers) return error.TooManyGroups;

        var snap = try ecs.snapshot.Snapshot.capture(allocator, world);
        errdefer snap.deinit();
        const workers = try allocator.alloc(Worker, groups.len);
        errdefer allocator.free(workers);
        var initialized: usize = 0;
        errdefer for (workers[0..initialized]) |*w| w.deinit();

        var last_index: ?usize = null;
        for (groups, 0..) |group, i| {
            if (group.entities.len == 0) return error.EmptyGroup;
            const first = group.entities[0].index;
            if (last_index) |last| {
                if (first <= last) return error.GroupsMustBeAscending;
            }
            for (group.entities, 0..) |e, j| {
                if (e.index != first + j) return error.GroupsMustBeContiguous;
                if (e.index >= snap.len) return error.EntityOutOfSnapshot;
            }
            try workers[i].init(allocator, world, &snap, group.source, first, group.entities);
            initialized += 1;
            last_index = first + group.entities.len - 1;
        }

        const pool = try core.jobs.ThreadPool.init(allocator, @min(@max(1, requested_workers), groups.len));
        errdefer pool.deinit();
        self.* = .{
            .allocator = allocator,
            .world = world,
            .pool = pool,
            .snapshot = snap,
            .workers = workers,
            .batch = .{ .workers = workers, .dt = 0 },
            .stats = .{ .workers = pool.worker_count, .jobs = groups.len },
        };
        // Now that `self` has its FINAL address, repoint every context at the
        // snapshot it will use for the whole lifetime of the Host.
        for (self.workers) |*w| {
            w.snapshot = &self.snapshot;
            w.ctx.snapshot = &self.snapshot;
        }
        host_active = true;
        last_report = .{ .workers = self.stats.workers, .jobs = self.workers.len };
    }

    pub fn deinit(self: *Host) void {
        for (self.workers) |*w| w.deinit();
        self.allocator.free(self.workers);
        self.snapshot.deinit();
        self.pool.deinit();
        host_active = false;
        last_report = .{};
        self.* = undefined;
    }

    /// One fixed tick: recapture the read-only world, run every worker on a
    /// real thread, then apply their commands on THIS thread in index order.
    pub fn step(self: *Host, dt: f32) StepReport {
        const started = core_time.clockGetTimeNs();
        self.snapshot.captureInto(self.world) catch {
            self.stats.errors += 1;
            return .{ .workers = self.stats.workers, .jobs = self.workers.len, .errors = 1 };
        };
        for (self.workers) |*w| {
            w.snapshot = &self.snapshot;
            w.ctx.snapshot = &self.snapshot;
        }
        self.batch.dt = dt;
        dispatch(&self.pool, &self.batch);

        var applied: usize = 0;
        var rejected: usize = 0;
        var errors: usize = 0;
        for (self.workers) |*w| {
            applied += w.buffer.apply(self.world);
            rejected += w.buffer.rejected;
            if (w.last_error != null and !w.error_reported) {
                errors += 1;
                w.error_reported = true;
            }
        }
        const ns = core_time.clockGetTimeNs() - started;
        self.stats.steps += 1;
        self.stats.applied += applied;
        self.stats.rejected += rejected;
        self.stats.errors += errors;
        self.stats.last_step_ns = ns;
        const report = StepReport{
            .workers = self.stats.workers,
            .jobs = self.workers.len,
            .applied = applied,
            .rejected = rejected,
            .errors = errors,
            .ns = ns,
        };
        host_active = true;
        last_report = report;
        return report;
    }
};

const testing = std.testing;

const script_source =
    \\local M = {}
    \\function M:update(dt)
    \\  local x, y = actor.get_position(self)
    \\  local vx, vy = actor.get_velocity(self)
    \\  actor.set_position(self, x + dt, y)
    \\  actor.set_velocity(self, vx + 1, vy)
    \\end
    \\return M
;

test "parallel Lua behaviors move actors through command buffers, then apply deterministically" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    var handles: [8]Entity = undefined;
    for (&handles) |*e| {
        e.* = try world.spawn(.{
            ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
            ecs.components.Velocity{},
        });
    }
    var snap = try ecs.snapshot.Snapshot.capture(testing.allocator, &world);
    defer snap.deinit();

    var pool = try core.jobs.ThreadPool.init(testing.allocator, 4);
    defer pool.deinit();

    const workers = try testing.allocator.alloc(Worker, 2);
    defer testing.allocator.free(workers);
    for (workers, 0..) |*w, i| {
        const slice = handles[i * 4 .. i * 4 + 4];
        try w.init(testing.allocator, &world, &snap, script_source, i * 4, slice);
    }
    defer for (workers) |*w| w.deinit();

    var batch = Batch{ .workers = workers, .dt = 2 };
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        dispatch(&pool, &batch);
        var buffers: [2]commands.CommandBuffer = undefined;
        var bi: usize = 0;
        while (bi < buffers.len) : (bi += 1) buffers[bi] = workers[bi].buffer;
        _ = commands.applyAll(&buffers, &world);
        // The snapshot is point-in-time; recapture between rounds, exactly as
        // the runtime will between fixed steps.
        snap.deinit();
        snap = try ecs.snapshot.Snapshot.capture(testing.allocator, &world);
        for (workers) |*w| {
            w.snapshot = &snap;
            w.ctx.snapshot = &snap;
        }
        try testing.expectEqual(@as(f32, @floatFromInt(round + 1)) * 2, world.get(handles[0], ecs.components.Transform).?.position.x);
    }
}

test "a worker VM exposes only snapshot/command bindings" {
    // Registering the full surface in a worker let a script call `actor.emit`
    // or `physics.*` from eight threads at once. The whitelist is the contract:
    // only reads from the snapshot, writes to the buffer, and pure math.
    var world = World.init(testing.allocator);
    defer world.deinit();
    const e = try world.spawn(.{ecs.components.Transform{}});
    const handles = [_]Entity{e};
    var snap = try ecs.snapshot.Snapshot.capture(testing.allocator, &world);
    defer snap.deinit();

    var worker: Worker = undefined;
    try worker.init(testing.allocator, &world, &snap, script_source, 0, &handles);
    defer worker.deinit();

    const L = worker.vm.state().?;
    const safe = [_][*:0]const u8{ "actor", "math", "vec2" };
    for (safe) |name| {
        lua.getGlobal(L, name);
        try testing.expect(!lua.isNil(L, -1));
        lua.pop(L, 1);
    }
    const unsafe = [_][*:0]const u8{ "physics", "audio", "world", "render", "scene", "ui", "ember" };
    for (unsafe) |name| {
        lua.getGlobal(L, name);
        try testing.expect(lua.isNil(L, -1));
        lua.pop(L, 1);
    }
    lua.getGlobal(L, "actor");
    lua.getField(L, -1, "emit");
    try testing.expect(lua.isNil(L, -1));
    lua.pop(L, 2);
    lua.getGlobal(L, "actor");
    lua.getField(L, -1, "get_velocity");
    try testing.expect(!lua.isNil(L, -1));
    lua.pop(L, 2);
    lua.getGlobal(L, "actor");
    lua.getField(L, -1, "set_velocity");
    try testing.expect(!lua.isNil(L, -1));
    lua.pop(L, 2);
}

test "Host drives the whole parallel phase from a reusable snapshot" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    var handles: [6]Entity = undefined;
    for (&handles) |*e| {
        e.* = try world.spawn(.{
            ecs.components.Transform{ .position = .{ .x = 0, .y = 0 } },
            ecs.components.Velocity{},
        });
    }
    const groups = [_]Group{
        .{ .source = script_source, .entities = handles[0..3] },
        .{ .source = script_source, .entities = handles[3..6] },
    };
    var host: Host = undefined;
    try host.init(testing.allocator, &world, &groups, 2);
    defer host.deinit();

    for (0..4) |_| _ = host.step(2);
    for (handles) |e| {
        try testing.expectEqual(@as(f32, 8), world.get(e, ecs.components.Transform).?.position.x);
        try testing.expectEqual(@as(f32, 4), world.get(e, ecs.components.Velocity).?.linear.x);
    }
    try testing.expectEqual(@as(u64, 4), host.stats.steps);
    try testing.expectEqual(@as(usize, 24), host.stats.applied);
    try testing.expectEqual(@as(usize, 0), host.stats.errors);
}
