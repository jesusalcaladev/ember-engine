//! M1 benchmark suite: the acceptance criteria of ROADMAP M1, in numbers.
//!
//! Usage: `zig build bench` (headless, exits after reporting)
//!
//! What it measures and against what (spec.md is law):
//! 1. **100k actors with updated transforms ≤ 2 ms** (M1 criterion #1).
//! 2. **10k parent/child entities with no frame spikes** (M1 criterion #3).
//! 3. **save→load reproduces an identical hash** (M1 criterion #2).
//! 4. Informational: structural churn (spawn + add + remove + despawn).
//!
//! Every number is measured, not estimated (spec §0): the frame loop runs with
//! the world's growth locked, so an allocation here is a panic, not a sample.

// Headless on purpose: the bench links `core` and `ecs` directly, so a renderer
// being edited in the middle does not stop the numbers from being measured.
const std = @import("std");
const core = @import("core");
const ecs = @import("ecs");
const session = @import("session");
const script = @import("script");
const lua = script.luajit;

const components = ecs.components;
const World = ecs.World;

const transforms_count: usize = 100_000;
const hierarchy_count: usize = 10_000;
const scene_count: usize = 1_000;
const structural_count: usize = 10_000;
const iterations: usize = 240; // frames simulated per measurement
const warmup: usize = 8;

/// Seconds per simulated frame (60 Hz, like the real loop).
const dt: f32 = 1.0 / 60.0;

/// Spike ceiling from spec §2: a p99 above this would cost a dropped frame.
const spike_limit_ms: f64 = 10.0;

const Budget = struct {
    name: []const u8,
    measured_ms: f64,
    limit_ms: f64,
};

var failures: usize = 0;

/// Steady-state measurement against a budget: the ROADMAP criteria are
/// per-frame costs, so they are checked at p50 like spec §2 does.
fn report(b: Budget) void {
    const ok = b.measured_ms <= b.limit_ms;
    if (!ok) failures += 1;
    core.log.info("  {s:<28} {d:>9.3} ms   (budget {d:.3} ms) {s}", .{
        b.name, b.measured_ms, b.limit_ms, if (ok) "OK" else "OVER BUDGET",
    });
}

/// Tail measurement: not a budget by itself, but a spike above the §2 p99
/// ceiling would mean dropped frames at 60 Hz, so it still gates the run.
fn reportSpike(b: Budget) void {
    const ok = b.measured_ms <= b.limit_ms;
    if (!ok) failures += 1;
    core.log.info("  {s:<28} {d:>9.3} ms   (spike ceiling {d:.3} ms) {s}", .{
        b.name, b.measured_ms, b.limit_ms, if (ok) "OK" else "SPIKE",
    });
}

const Sample = struct {
    values: []u64 = &.{},
    filled: usize = 0,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator, count: usize) !Sample {
        var sample = Sample{ .allocator = allocator };
        sample.values = try allocator.alloc(u64, count);
        @memset(sample.values, 0); // the tail must not pollute the percentiles
        return sample;
    }
    fn deinit(self: *Sample) void {
        self.allocator.free(self.values);
    }
    fn record(self: *Sample, ns: u64) void {
        if (self.filled < self.values.len) {
            self.values[self.filled] = ns;
            self.filled += 1;
        }
    }
    /// Percentile with nearest-rank ordering (deterministic, no fuss).
    fn percentile(self: *Sample, fraction: f64) f64 {
        std.mem.sort(u64, self.values[0..self.filled], {}, std.sort.asc(u64));
        const last = if (self.filled == 0) 0 else self.filled - 1;
        const index: usize = @intFromFloat(@max(0, @as(f64, @floatFromInt(last)) * fraction));
        return @as(f64, @floatFromInt(self.values[index])) / std.time.ns_per_ms;
    }
};

pub fn main(init: std.process.Init) !void {
    var arena = core.arena.FrameArena.init(std.heap.c_allocator, 256 * 1024 * 1024) catch unreachable;
    defer arena.deinit(std.heap.c_allocator);
    const bench_alloc = arena.allocator();

    // `zig build bench -- --scene` also exercises the `.zson` file format
    // end-to-end (write a scene, load it back), which is what the editor, the
    // exports and the undo/redo of M5 will use.
    if (hasArg(init, "--scene")) {
        try sceneFile(init.io, bench_alloc);
        return;
    }

    core.log.info("== M1 benchmarks ({d} runs, {d} warmup) ==", .{ iterations, warmup });
    core.log.info("budget reference: spec.md §2 and ROADMAP M1", .{});

    const jobs = try benchJobs(bench_alloc);
    const lua_batch = try benchLuaBatch(bench_alloc);
    const parallel = try benchLuaParallel(bench_alloc);
    const behaviors = try benchParallelBehaviors(bench_alloc);
    const transforms = try benchTransforms(bench_alloc);
    const capture = try benchCapture(bench_alloc);
    const hierarchy = try benchHierarchy(bench_alloc);
    const hash_ok = try benchSaveLoad(bench_alloc);
    try benchStructural(bench_alloc);
    const undo = try benchBatchedUndo(bench_alloc);
    const editor = try benchEditorWorkflow(bench_alloc);
    const doc = try benchDocumentRoundtrip(bench_alloc);
    const play = try benchPlayScale(bench_alloc);

    report(.{ .name = "core thread pool 4k p50", .measured_ms = jobs.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "core thread pool 4k p99", .measured_ms = jobs.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "Lua parallel behaviors p50", .measured_ms = behaviors.p50, .limit_ms = 20.0 });
    reportSpike(.{ .name = "Lua parallel behaviors p99", .measured_ms = behaviors.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "Lua parallel validate p50", .measured_ms = parallel.p50, .limit_ms = 30.0 });
    reportSpike(.{ .name = "Lua parallel validate p99", .measured_ms = parallel.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "Lua batch 4k p50", .measured_ms = lua_batch.p50, .limit_ms = 5.0 });
    reportSpike(.{ .name = "Lua batch 4k p99", .measured_ms = lua_batch.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "100k transforms p50", .measured_ms = transforms.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "100k transforms p99", .measured_ms = transforms.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "100k interpolation snapshot p50", .measured_ms = capture.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "100k interpolation snapshot p99", .measured_ms = capture.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "10k hierarchy p50", .measured_ms = hierarchy.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "10k hierarchy p99", .measured_ms = hierarchy.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "2k-edit batch undo+redo p50", .measured_ms = undo.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "2k-edit batch undo+redo p99", .measured_ms = undo.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "2k-edit commit+validate p50", .measured_ms = editor.p50, .limit_ms = 3.0 });
    reportSpike(.{ .name = "2k-edit commit+validate p99", .measured_ms = editor.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "2k document save+load p50", .measured_ms = doc.p50, .limit_ms = 100.0 });
    reportSpike(.{ .name = "2k document save+load p99", .measured_ms = doc.p99, .limit_ms = 250.0 });
    report(.{ .name = "1k Play snapshot+restore p50", .measured_ms = play.p50, .limit_ms = 60.0 });
    reportSpike(.{ .name = "1k Play snapshot+restore p99", .measured_ms = play.p99, .limit_ms = 150.0 });
    report(.{ .name = "save/load hash", .measured_ms = if (hash_ok) 0 else 1, .limit_ms = 0 });

    core.log.info("bench scratch memory: {d} bytes", .{arena.usedNow()});

    if (failures > 0) {
        core.log.err("{d} budget(s) exceeded: a broken budget is a blocking bug (spec §0)", .{failures});
        std.process.exit(1);
    }
    core.log.info("all M1 budgets met", .{});
}

const FrameTimes = struct {
    p50: f64,
    p99: f64,
};

/// 1. 100k actors integrating a transform, inside the locked frame.
fn benchTransforms(allocator: std.mem.Allocator) !FrameTimes {
    var world = World.init(allocator);
    defer world.deinit();

    // Everything the frames will need is reserved before the loop: the budget
    // is about the frame cost, not about hiding an allocation.
    try world.reserveEntities(transforms_count);
    try world.reserve(.{ components.Transform, components.Velocity }, transforms_count);

    var i: usize = 0;
    while (i < transforms_count) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = @floatFromInt(i % 1000), .y = 0 } },
            components.Velocity{ .linear = .{ .x = 1.5, .y = -0.75 }, .angular = 0.1 },
        });
    }
    try std.testing.expectEqual(transforms_count, world.entityCount());

    var samples = try Sample.init(allocator, iterations);
    defer samples.deinit();

    world.lockAllocs(); // from here on, allocating is a bug (spec §3.1)
    for (0..iterations) |frame| {
        const t0 = core.time.monotonicNs();
        var q = world.query(.{ components.Transform, components.Velocity });
        while (q.nextBatch()) |batch| {
            // Batch iteration: the loop body is a plain Zig loop over slices.
            const transforms = batch.slice(components.Transform);
            const velocities = batch.slice(components.Velocity);
            for (transforms, velocities) |*transform, velocity| {
                transform.position.x += velocity.linear.x * dt;
                transform.position.y += velocity.linear.y * dt;
                transform.rotation += velocity.angular * dt;
                transform.capturePrevious();
            }
        }
        const elapsed = core.time.monotonicNs() - t0;
        if (frame >= warmup) samples.record(elapsed);
        std.mem.doNotOptimizeAway(transform_query_checksum(&world));
    }
    world.unlockAllocs();
    return .{ .p50 = samples.percentile(0.50), .p99 = samples.percentile(0.99) };
}

fn transform_query_checksum(world: *World) u64 {
    var sum: u64 = 0;
    var q = world.query(.{components.Transform});
    while (q.nextBatch()) |batch| {
        for (batch.slice(components.Transform)) |t| sum +%= @as(u32, @bitCast(t.position.x));
    }
    return sum;
}

/// 2. The interpolation snapshot: the walk that records where every actor
///    was, so the renderer can draw it BETWEEN two simulation ticks.
///
/// It is a per-tick cost the frame pays for EVERY actor, moved or not, so it
/// has to be measured on its own: 100k actors, half of them moving, which is
/// a busy scene. The movers are the ones that cost (the snapshot is a write);
/// the still ones cost a read and a compare.
fn benchCapture(allocator: std.mem.Allocator) !FrameTimes {
    var world = World.init(allocator);
    defer world.deinit();

    try world.reserveEntities(transforms_count);
    try world.reserve(.{ components.Transform, components.Velocity }, transforms_count);

    var i: usize = 0;
    while (i < transforms_count) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = @floatFromInt(i % 1000), .y = 0 } },
            components.Velocity{ .linear = .{ .x = 1.5, .y = -0.75 }, .angular = 0.1 },
        });
    }

    var samples = try Sample.init(allocator, iterations);
    defer samples.deinit();

    world.lockAllocs(); // from here on, allocating is a bug (spec §3.1)
    for (0..iterations) |frame| {
        // Half the world moves, the way a real scene does: a static
        // background and a busy foreground.
        {
            var q = world.query(.{ components.Transform, components.Velocity });
            while (q.nextBatch()) |batch| {
                const transforms = batch.slice(components.Transform);
                const velocities = batch.slice(components.Velocity);
                var row: usize = 0;
                for (transforms, velocities) |*transform, velocity| {
                    if (row % 2 == 0) {
                        transform.position.x += velocity.linear.x * dt;
                        transform.position.y += velocity.linear.y * dt;
                    }
                    row += 1;
                }
            }
        }
        const t0 = core.time.monotonicNs();
        world.captureTransforms();
        const elapsed = core.time.monotonicNs() - t0;
        if (frame >= warmup) samples.record(elapsed);
        std.mem.doNotOptimizeAway(transform_query_checksum(&world));
    }
    world.unlockAllocs();
    return .{ .p50 = samples.percentile(0.50), .p99 = samples.percentile(0.99) };
}

/// 3. 10k entities in a parent/child tree, resolved flat every frame.
fn benchHierarchy(allocator: std.mem.Allocator) !FrameTimes {
    var world = World.init(allocator);
    defer world.deinit();

    // A wide tree (4 children per node, 5 levels): worst case for a recursive
    // walker, trivial for the flat resolver.
    try world.reserveEntities(hierarchy_count);
    const root = try world.spawn(.{components.Transform{ .position = .{ .x = 8, .y = 16 } }});
    var spawned: usize = 1;
    var nodes: [hierarchy_count]ecs.Entity = undefined;
    nodes[0] = root;
    var tail: usize = 1;
    while (spawned < hierarchy_count) {
        const parent = nodes[tail - 1];
        tail -= 1;
        var c: usize = 0;
        while (c < 4 and spawned < hierarchy_count) : (c += 1) {
            const child = try world.spawn(.{
                components.Transform{ .position = .{ .x = 1, .y = -1 }, .rotation = 0.01 },
                components.Parent{ .parent = parent },
            });
            nodes[spawned] = child;
            spawned += 1;
        }
        // Push the children back so the walk stays breadth-first-ish.
        tail += c;
    }
    try world.enableHierarchy();

    var samples = try Sample.init(allocator, iterations);
    defer samples.deinit();

    world.lockAllocs();
    for (0..iterations) |frame| {
        const t0 = core.time.monotonicNs();
        world.hierarchy.resolve(&world);
        const elapsed = core.time.monotonicNs() - t0;
        if (frame >= warmup) samples.record(elapsed);
        std.mem.doNotOptimizeAway(world.hierarchy.last_resolved);
    }
    world.unlockAllocs();
    return .{ .p50 = samples.percentile(0.50), .p99 = samples.percentile(0.99) };
}

/// 3. Save → load must reproduce the exact same state (bit-exact, spec §6).
fn benchSaveLoad(allocator: std.mem.Allocator) !bool {
    var world = World.init(allocator);
    defer world.deinit();

    var i: usize = 0;
    while (i < scene_count) : (i += 1) {
        const name = try std.fmt.allocPrint(allocator, "actor_{d}", .{i});
        _ = try world.spawn(.{
            components.Name.init(name),
            components.Transform{
                .position = .{ .x = @as(f32, @floatFromInt(i)) * 0.25, .y = -1.5 },
                .rotation = @as(f32, @floatFromInt(i % 360)) * 0.017453292,
            },
            components.Velocity{ .linear = .{ .x = 0.5, .y = -0.5 }, .angular = 0.002 },
        });
        if (i % 4 == 0) {
            const parent = try world.spawn(.{components.Name.init("group")});
            _ = try world.spawn(.{components.Parent{ .parent = parent }});
        }
    }

    const before = ecs.zson.hash(&world);
    const text = try ecs.zson.encodeToString(&world, allocator);
    defer allocator.free(text);

    const t0 = core.time.monotonicNs();
    var reloaded = try ecs.zson.decode(allocator, text);
    defer reloaded.deinit();
    const decode_ms = @as(f64, @floatFromInt(core.time.monotonicNs() - t0)) / std.time.ns_per_ms;

    const after = ecs.zson.hash(&reloaded);
    core.log.info("  scene: {d} entities, {d} bytes, decode {d:.3} ms", .{ world.entityCount(), text.len, decode_ms });
    core.log.info("  hash: {d} -> {d} ({s})", .{
        before, after, if (before == after) "identical" else "DIFFERENT",
    });
    return before == after;
}

/// Argument scanning without an allocator (bench args are flags at most).
fn hasArg(init: std.process.Init, name: []const u8) bool {
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next(); // program name
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, name)) return true;
    }
    return false;
}

/// Writes a scene as `.zson`, loads it back from disk and compares hashes:
/// the M1 sample of the format the whole engine now round-trips through.
fn sceneFile(io: std.Io, allocator: std.mem.Allocator) !void {
    var world = World.init(allocator);
    defer world.deinit();

    const root = try world.spawn(.{
        components.Name.init("camera"),
        components.Transform{ .position = .{ .x = 640, .y = 360 } },
    });
    var i: usize = 0;
    while (i < 24) : (i += 1) {
        const actor = try world.spawn(.{
            components.Name.init(try std.fmt.allocPrint(allocator, "sprite_{d}", .{i})),
            components.Transform{
                .position = .{ .x = @as(f32, @floatFromInt(i * 24)), .y = @as(f32, @floatFromInt(i * 16)) },
                .rotation = @as(f32, @floatFromInt(i)) * 0.05,
                .scale = .{ .x = 2, .y = 2 },
            },
            components.Parent{ .parent = root },
            components.Velocity{ .linear = .{ .x = 1, .y = -1 } },
        });
        if (i % 5 == 0) try world.add(actor, components.Parent{ .parent = root });
    }

    const text = try ecs.zson.encodeToString(&world, allocator);
    const path = "scene.zson"; // the shipped sample is samples/scene.zson
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });

    const loaded = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 24));
    defer allocator.free(loaded);
    var reloaded = try ecs.zson.decode(allocator, loaded);
    defer reloaded.deinit();

    core.log.info("scene {s}: {d} entities, {d} bytes", .{ path, world.entityCount(), text.len });
    core.log.info("hash before {d} / after {d} ({s})", .{
        ecs.zson.hash(&world),                                                               ecs.zson.hash(&reloaded),
        if (ecs.zson.hash(&world) == ecs.zson.hash(&reloaded)) "identical" else "DIFFERENT",
    });
    if (ecs.zson.hash(&world) != ecs.zson.hash(&reloaded)) return error.HashMismatch;
}

/// 4. Informational: archetype churn per second (spawn, add, remove, despawn).
fn benchStructural(allocator: std.mem.Allocator) !void {
    var world = World.init(allocator);
    defer world.deinit();
    try world.reserveEntities(structural_count);

    const t0 = core.time.monotonicNs();
    var i: usize = 0;
    while (i < structural_count) : (i += 1) {
        const e = try world.spawn(.{components.Transform{ .position = .{ .x = 1, .y = 2 } }});
        try world.add(e, components.Velocity{ .linear = .{ .x = 3, .y = 4 } });
        try world.add(e, components.Name.init("churn"));
        _ = world.remove(e, components.Velocity);
        if (!world.despawn(e)) return error.StructuralFailure;
    }
    const total_ms = @as(f64, @floatFromInt(core.time.monotonicNs() - t0)) / std.time.ns_per_ms;
    core.log.info("  {d} structural changes: {d:.3} ms ({d:.1} ns each)", .{
        structural_count * 4, total_ms, total_ms * std.time.ns_per_ms / @as(f64, @floatFromInt(structural_count * 4)),
    });
}


// ── Real-thread Lua behaviors ───────────────────────────────────────────────

const parallel_script =
    \\local M = {}
    \\function M:update(dt)
    \\  local x, y = actor.get_position(self)
    \\  actor.set_position(self, x + dt, y)
    \\end
    \\return M
;

fn benchParallelBehaviors(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 1000;
    const worker_count: usize = 4;

    var world = World.init(std.heap.c_allocator);
    defer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{components.Transform}, count);
    const handles = try allocator.alloc(ecs.Entity, count);
    defer allocator.free(handles);
    for (handles) |*e| {
        e.* = try world.spawn(.{components.Transform{ .position = .{ .x = 0, .y = 0 } }});
    }

    var snap = try ecs.snapshot.Snapshot.capture(std.heap.c_allocator, &world);
    defer snap.deinit();
    var pool = try core.jobs.ThreadPool.init(std.heap.c_allocator, worker_count);
    defer pool.deinit();

    const workers = try std.heap.c_allocator.alloc(script.parallel_behaviors.Worker, worker_count);
    defer std.heap.c_allocator.free(workers);
    const per = count / worker_count;
    for (workers, 0..) |*w, i| {
        try w.init(std.heap.c_allocator, &world, &snap, parallel_script, i * per, handles[i * per .. (i + 1) * per]);
    }
    defer for (workers) |*w| w.deinit();

    var batch = script.parallel_behaviors.Batch{ .workers = workers, .dt = 1 };
    const buffers = try std.heap.c_allocator.alloc(script.commands.CommandBuffer, worker_count);
    defer std.heap.c_allocator.free(buffers);

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const start = core.time.clockGetTimeNs();
        script.parallel_behaviors.dispatch(&pool, &batch);
        for (buffers, workers) |*b, *w| b.* = w.buffer;
        const applied = script.commands.applyAll(buffers, &world);
        const elapsed = core.time.clockGetTimeNs() - start;
        if (applied != count) return error.BadParallelApply;
        for (workers) |w| if (w.last_error != null) return error.ParallelLuaError;
        if (frame >= warmup) sample.record(elapsed);

        snap.deinit();
        snap = try ecs.snapshot.Snapshot.capture(std.heap.c_allocator, &world);
        for (workers) |*w| {
            w.snapshot = &snap;
            w.ctx.snapshot = &snap;
        }
    }
    if (world.get(handles[0], components.Transform).?.position.x != @as(f32, @floatFromInt(warmup + iterations))) return error.BadParallelResult;
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

// ── Real thread pool ────────────────────────────────────────────────────────

fn jobNoop(_: ?*anyopaque, _: usize) void {}

fn benchJobs(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 4096;
    var pool = try core.jobs.ThreadPool.init(allocator, 8);
    defer pool.deinit();
    const job_list = try allocator.alloc(core.jobs.JobFn, count);
    defer allocator.free(job_list);
    for (job_list) |*job| job.* = jobNoop;

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const start = core.time.clockGetTimeNs();
        pool.run(null, job_list);
        const elapsed = core.time.clockGetTimeNs() - start;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

// ── Lua native fast path ────────────────────────────────────────────────────

/// Load-time parallel script validation: 64 real Lua chunks compiled in
/// isolated VMs across worker threads. Results MUST match the single-threaded
/// run by job index; the bench asserts that before recording a sample.
fn benchLuaParallel(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 64;
    const jobs = try std.heap.c_allocator.alloc(script.lua_parallel.Job, count);
    defer std.heap.c_allocator.free(jobs);
    for (jobs, 0..) |*job, i| {
        job.name = try std.fmt.allocPrintSentinel(std.heap.c_allocator, "chunk{d}.lua", .{i}, 0);
        job.source = if (i % 8 == 3) "local = =" else "local x = 1 return x";

    }
    defer for (jobs) |job| std.heap.c_allocator.free(job.name);

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const start = core.time.clockGetTimeNs();
        const results = try script.lua_parallel.validateAll(std.heap.c_allocator, jobs, 4);
        const elapsed = core.time.clockGetTimeNs() - start;
        if (results.len != count) return error.BadParallelResult;
        for (results, 0..) |r, i| {
            if ((r.message != null) != (i % 8 == 3)) return error.BadParallelResult;
        }
        script.lua_parallel.deinitResults(std.heap.c_allocator, results);
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}



fn benchLuaBatch(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 4096; // the native binding caps one call at 4096 actors
    var world = World.init(std.heap.c_allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{components.Transform}, count);
    const handles = try allocator.alloc(ecs.Entity, count);
    defer allocator.free(handles);
    for (handles, 0..) |*slot, i| {
        slot.* = try world.spawn(.{components.Transform{ .position = .{ .x = @floatFromInt(i), .y = 0 } }});
    }

    var vm = try script.Vm.init(allocator);
    defer vm.deinit();
    vm.sandbox();
    const L = vm.state() orelse return error.NoVm;
    var input = script.Input{};
    var ctx = script.bindings.Context.init(&world, &input);
    script.bindings.registerAll(L, &ctx);

    inline for (.{ "BITS", "XS", "YS" }) |name| {
        lua.lua_createtable(L, @intCast(count), 0);
        for (handles, 0..) |e, i| {
            const v: f64 = if (std.mem.eql(u8, name, "BITS"))
                @floatFromInt(@as(u64, e.toBits()))
            else if (std.mem.eql(u8, name, "XS"))
                @floatFromInt(i)
            else
                0;
            lua.lua_pushnumber(L, v);
            lua.lua_rawseti(L, -2, @intCast(i + 1));
        }
        lua.setGlobal(L, name);
    }
    try vm.loadBuffer("return ember.batch_move(BITS, XS, YS)", "bench_batch");
    // REF the function, do not leave it on the stack: a pcall consumes it and
    // replaces it with the result, and calling a number is a Lua error.
    const chunk_ref = vm.refTop();
    if (chunk_ref == -1) return error.LuaLoadFailed;

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const stack_before = lua.lua_gettop(L);
        lua.lua_rawgeti(L, lua.REGISTRYINDEX, chunk_ref);
        const start = core.time.clockGetTimeNs();
        if (lua.lua_pcall(L, 0, 1, 0) != 0) return error.LuaCallFailed;
        const written = lua.toInteger(L, -1);
        const elapsed = core.time.clockGetTimeNs() - start;
        lua.pop(L, 1);
        if (written != count or lua.lua_gettop(L) != stack_before) return error.BatchMismatch;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

// ── Editor-core workflows (2D-agnostic, no 3D scene layer) ───────────────────

fn benchBatchedUndo(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 2_000;
    var world = World.init(std.heap.c_allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{components.Transform}, count);
    const handles = try allocator.alloc(ecs.Entity, count);
    defer allocator.free(handles);
    for (handles, 0..) |*slot, i| {
        slot.* = try world.spawn(.{components.Transform{ .position = .{ .x = @floatFromInt(i), .y = 0 } }});
    }
    var model = try session.model.Model.init(std.heap.c_allocator, world);
    defer model.deinit();
    try model.beginTransaction("bulk move");
    for (handles) |e| {
        const before = model.world().get(e, components.Transform).?.*;
        try model.set(components.Transform, e, .{
            .position = .{ .x = before.position.x + 100, .y = 3 },
            .rotation = before.rotation,
            .scale = before.scale,
        });
    }
    try model.commitTransaction();
    if (model.historyLen() != 1) return error.NotOneAct;

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const start = core.time.clockGetTimeNs();
        const label = model.undo();
        _ = model.redo();
        const elapsed = core.time.clockGetTimeNs() - start;
        if (label == null or !model.validate().ok) return error.BadUndo;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

fn benchEditorWorkflow(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 2_000;
    var world = World.init(std.heap.c_allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{components.Transform}, count);
    const handles = try allocator.alloc(ecs.Entity, count);
    defer allocator.free(handles);
    for (handles, 0..) |*slot, i| {
        slot.* = try world.spawn(.{components.Transform{ .position = .{ .x = @floatFromInt(i), .y = 0 } }});
    }
    var model = try session.model.Model.init(std.heap.c_allocator, world);
    defer model.deinit();
    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        model.clearHistory();
        const start = core.time.clockGetTimeNs();
        try model.beginTransaction("bulk move");
        for (handles) |e| {
            const before = model.world().get(e, components.Transform).?.*;
            try model.set(components.Transform, e, .{
                .position = .{ .x = before.position.x + 1, .y = 0 },
                .rotation = before.rotation,
                .scale = before.scale,
            });
        }
        try model.commitTransaction();
        const check = model.validate();
        const elapsed = core.time.clockGetTimeNs() - start;
        if (!check.ok or check.history_len != 1) return error.BadEditorState;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

fn benchDocumentRoundtrip(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 2_000;
    var world = World.init(std.heap.c_allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{components.Transform}, count);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        _ = try world.spawn(.{components.Transform{ .position = .{ .x = f, .y = f * 0.5 } }});
    }
    var model = try session.model.Model.init(std.heap.c_allocator, world);
    defer model.deinit();
    const path = "/tmp/opencode/ember-bench-doc.zson";
    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const start = core.time.clockGetTimeNs();
        try model.saveDocument(std.heap.c_allocator, path);
        try model.loadDocument(std.heap.c_allocator, path);
        const elapsed = core.time.clockGetTimeNs() - start;
        if (!model.validate().ok or model.historyLen() != 0 or model.entityCount() != count) return error.BadDocument;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

fn benchPlayScale(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 1_000;
    var world = World.init(std.heap.c_allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{components.Transform, components.Velocity}, count);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = f, .y = f * 0.5 } },
            components.Velocity{ .linear = .{ .x = 1, .y = 0 } },
        });
    }
    var play_session = try session.play.Session.init(std.heap.c_allocator, world);
    defer play_session.deinit();
    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const before = ecs.zson.hash(play_session.world());
        const start = core.time.clockGetTimeNs();
        try play_session.begin();
        var q = play_session.world().query(.{components.Transform});
        while (q.next()) |row| row.get(components.Transform).position.x += 100;
        const restored = try play_session.stop();
        const elapsed = core.time.clockGetTimeNs() - start;
        if (restored != before) return error.PlayHashMismatch;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}
