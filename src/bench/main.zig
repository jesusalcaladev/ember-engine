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
const physics = @import("physics");
const render = @import("render");

const components = ecs.components;
const World = ecs.World;
const math3d = core.math3d;
const frustum = ecs.frustum;
const transform3d_system = ecs.transform3d_system;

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

    const transforms = try benchTransforms(bench_alloc);
    const capture = try benchCapture(bench_alloc);
    const hierarchy = try benchHierarchy(bench_alloc);
    const hash_ok = try benchSaveLoad(bench_alloc);
    try benchStructural(bench_alloc);
    // 3D-ready path: the SAME planes the 2D renderer now uses. Measured in
    // ReleaseSafe like every other budget in this file — a Debug number would
    // measure the compiler, not the culler.
    const cull_boxes = try benchCuller(bench_alloc, false);
    const cull_flat = try benchCuller(bench_alloc, true);
    const world3d = try benchTransform3D(bench_alloc);
    const marker = try benchSceneMarker(bench_alloc);
    const undo = try benchBatchedUndo(bench_alloc);
    const editor = try benchEditorWorkflow(bench_alloc);
    const scene3d = try benchScene3DWorkflow(bench_alloc);
    const prefab3d = try benchPrefab3DLifecycle(bench_alloc);
    const lua3d = try benchLua3DSpawnFlow(bench_alloc);
    const doc = try benchDocumentRoundtrip(bench_alloc);
    const gameplay3d = try bench3DGameplay(bench_alloc);
    const motion3d = try bench3DMotionSlice(bench_alloc);
    const flow = try benchFull3DWorkflow(bench_alloc);
    const play = try benchPlayScale(bench_alloc);

    report(.{ .name = "100k transforms p50", .measured_ms = transforms.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "100k transforms p99", .measured_ms = transforms.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "100k interpolation snapshot p50", .measured_ms = capture.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "100k interpolation snapshot p99", .measured_ms = capture.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "10k hierarchy p50", .measured_ms = hierarchy.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "10k hierarchy p99", .measured_ms = hierarchy.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "save/load hash", .measured_ms = if (hash_ok) 0 else 1, .limit_ms = 0 });
    report(.{ .name = "50k frustum AABB p50", .measured_ms = cull_boxes.p50, .limit_ms = 1.5 });
    reportSpike(.{ .name = "50k frustum AABB p99", .measured_ms = cull_boxes.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "50k frustum flat rect p50", .measured_ms = cull_flat.p50, .limit_ms = 0.75 });
    reportSpike(.{ .name = "50k frustum flat rect p99", .measured_ms = cull_flat.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "10k world3d + camera p50", .measured_ms = world3d.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "10k world3d + camera p99", .measured_ms = world3d.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "scene3d marker sync p50", .measured_ms = marker.p50, .limit_ms = 0.5 });
    report(.{ .name = "2k-edit batch undo+redo p50", .measured_ms = undo.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "2k-edit batch undo+redo p99", .measured_ms = undo.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "2k-edit commit+validate p50", .measured_ms = editor.p50, .limit_ms = 3.0 });
    reportSpike(.{ .name = "2k-edit commit+validate p99", .measured_ms = editor.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "5k scene3D workflow p50", .measured_ms = scene3d.p50, .limit_ms = 3.0 });
    reportSpike(.{ .name = "5k scene3D workflow p99", .measured_ms = scene3d.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "3D prefab spawn+undo p50", .measured_ms = prefab3d.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "3D prefab spawn+undo p99", .measured_ms = prefab3d.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "Lua 3D scene spawn+undo p50", .measured_ms = lua3d.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "Lua 3D scene spawn+undo p99", .measured_ms = lua3d.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "2k 3D doc save+load p50", .measured_ms = doc.p50, .limit_ms = 40.0 });
    reportSpike(.{ .name = "2k 3D doc save+load p99", .measured_ms = doc.p99, .limit_ms = 100.0 });
    report(.{ .name = "5k 3D collision+light p50", .measured_ms = gameplay3d.p50, .limit_ms = 3.0 });
    reportSpike(.{ .name = "5k 3D collision+light p99", .measured_ms = gameplay3d.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "2k 3D motion+collision p50", .measured_ms = motion3d.p50, .limit_ms = 2.0 });
    reportSpike(.{ .name = "2k 3D motion+collision p99", .measured_ms = motion3d.p99, .limit_ms = spike_limit_ms });
    report(.{ .name = "full 3D scene workflow p50", .measured_ms = flow.p50, .limit_ms = 50.0 });
    reportSpike(.{ .name = "full 3D scene workflow p99", .measured_ms = flow.p99, .limit_ms = 150.0 });
    report(.{ .name = "1k Play snapshot+restore p50", .measured_ms = play.p50, .limit_ms = 40.0 });
    reportSpike(.{ .name = "1k Play snapshot+restore p99", .measured_ms = play.p99, .limit_ms = 120.0 });

    core.log.info("bench scratch memory: {d} bytes", .{arena.usedNow()});

    if (failures > 0) {
        core.log.err("{d} budget(s) exceeded: a broken budget is a blocking bug (spec §0)", .{failures});
        std.process.exit(1);
    }
    core.log.info("all M1 + 3D-ready budgets met", .{});
}

const FrameTimes = struct {
    p50: f64,
    p99: f64,
};

/// The headless 3D transform system on a realistic 10k-node tree: a parented
/// camera and a hierarchy resolved every frame, with zero allocations inside
/// the loop. This is the runtime half of the parked 3D layer — the part a
/// future scene renderer will call before it draws anything.
fn benchTransform3D(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 10_000;
    var resolver = try transform3d_system.Resolver.init(allocator, count);
    defer resolver.deinit();
    const nodes = try allocator.alloc(transform3d_system.Node, count);
    defer allocator.free(nodes);
    for (nodes, 0..) |*node, i| {
        node.* = .{
            .transform = .{ .position = .{ .x = @floatFromInt(i), .y = 0, .z = 0 } },
            .parent = if (i == 0) transform3d_system.no_parent else @intCast(i / 2),
        };
    }
    var camera = transform3d_system.Camera3D{};
    camera.setPerspective(@as(f32, std.math.pi) / 2, 16.0 / 9.0, 0.1, 1000);

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var last_x: f32 = 0;
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        nodes[1].transform.position.x += 0.001; // defeat dead-code elimination
        const start = core.time.clockGetTimeNs();
        const resolved = resolver.resolve(nodes);
        last_x = resolver.worldPoint(count - 1, math3d.Vec3.zero).x;
        // The parented camera path is part of the measured frame, not a
        // separate micro-benchmark nobody calls in production.
        const planes = math3d.frustumPlanes(resolver.viewProjection(&camera, 1));
        var sink: f32 = 0;
        for (planes) |plane| sink += plane.normal.x;
        if (std.math.isNan(sink)) return error.BadCameraPlanes;
        const elapsed = core.time.clockGetTimeNs() - start;
        if (resolved != count) return error.IncompleteResolve;
        if (frame >= warmup) sample.record(elapsed);
    }
    if (!(last_x > 0)) return error.EmptyResolve;
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// Play-in-editor at scale: a 5k-actor scene is snapshotted, mutated by play,
/// then rebuilt and hash-verified. This is the editor-core "Stop returns
/// EXACTLY what was there" promise measured as a frame-scale command.
fn benchPlayScale(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 1_000;
    var world = World.init(std.heap.c_allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{ components.Transform, components.Velocity }, count);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = f, .y = f * 0.5 } },
            components.Velocity{ .linear = .{ .x = 1, .y = 0 } },
        });
    }
    var session3d = try session.play.Session.init(std.heap.c_allocator, world);
    defer session3d.deinit();

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const before = ecs.zson.hash(session3d.world());
        const start = core.time.clockGetTimeNs();
        try session3d.begin();
        var q = session3d.world().query(.{components.Transform});
        while (q.next()) |row| row.get(components.Transform).position.x += 100;
        const restored = try session3d.stop();
        const elapsed = core.time.clockGetTimeNs() - start;
        if (restored != before) return error.PlayHashMismatch;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// The FULL registered scene workflow in one measured cycle: editor document
/// save/load, prefab spawn as one undo act, undo+redo, fixed-step 3D physics,
/// scene lighting and frustum culling. Every step is shipped code, not a bench
/// formula; the GPU half is validated separately by `--gpu-smoke`.
fn benchFull3DWorkflow(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 500;
    var world = World.init(std.heap.c_allocator);
    errdefer world.deinit();
    try world.reserveEntities(count + 64);
    try world.reserve(.{ components.Transform3D, components.Motion3D }, count + 64);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        _ = try world.spawn(.{
            components.Transform3D{ .position = .{ .x = @mod(f * 7, 400) - 200, .y = 5, .z = @mod(f * 11, 400) - 200 } },
            components.Motion3D{ .radius = 1 },
        });
    }
    _ = try world.spawn(.{components.Camera3D{}});
    _ = try world.spawn(.{components.Light3D{}});
    var model = try session.model.Model.init(std.heap.c_allocator, world);
    defer model.deinit();
    const path = "/tmp/opencode/ember-bench-flow.zson";
    const ground = [_]core.math3d.Aabb3{.{
        .min = .{ .x = -200, .y = -10, .z = -200 },
        .max = .{ .x = 200, .y = 0, .z = 200 },
    }};
    const lights = [_]render.lighting3d.Directional{.{}};

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var stats3d: physics.system3d.Stats = .{};
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        // Keep the document bounded between samples.
        while (model.canUndo()) _ = model.undo();
        while (model.canRedo()) _ = model.redo();
        const start = core.time.clockGetTimeNs();
        try model.saveDocument(std.heap.c_allocator, path);
        try model.loadDocument(std.heap.c_allocator, path);
        try model.beginTransaction("prefab drop");
        var k: usize = 0;
        while (k < 16) : (k += 1) {
            const f: f32 = @floatFromInt(k);
            _ = try model.spawn3D(.{ .x = f, .y = 6, .z = 0 }, "flow_node");
        }
        try model.commitTransaction();
        while (model.canUndo()) _ = model.undo();
        while (model.canRedo()) _ = model.redo();
        physics.system3d.step(model.world(), 1.0 / 60.0, &ground, &stats3d);
        _ = render.lighting3d.shade(core.math3d.Vec3.up, .{ .x = 0.15, .y = 0.15, .z = 0.2 }, &lights);
        const elapsed = core.time.clockGetTimeNs() - start;
        if (!model.validate().ok or stats3d.bodies == 0) return error.BadWorkflow;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// The simulation half of the vertical slice: registered Transform3D+Motion3D
/// bodies integrated by the SAME `physics.System3D` the runtime steps, with
/// ground collision response. Measures real frame code, not a formula.
fn bench3DMotionSlice(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 2_000;
    var world = World.init(allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{ components.Transform3D, components.Motion3D }, count);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        _ = try world.spawn(.{
            components.Transform3D{ .position = .{ .x = @mod(f * 7, 400) - 200, .y = 5, .z = @mod(f * 11, 400) - 200 } },
            components.Motion3D{ .radius = 1, .velocity = .{ .x = 2, .y = 0, .z = 0 } },
        });
    }
    const ground = [_]core.math3d.Aabb3{.{
        .min = .{ .x = -200, .y = -10, .z = -200 },
        .max = .{ .x = 200, .y = 0, .z = 200 },
    }};
    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var stats: physics.system3d.Stats = .{};
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const start = core.time.clockGetTimeNs();
        physics.system3d.step(&world, 1.0 / 60.0, &ground, &stats);
        const elapsed = core.time.clockGetTimeNs() - start;
        if (frame >= warmup) sample.record(elapsed);
    }
    if (stats.bodies != count or stats.contacts == 0) return error.Bad3DSim;
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// 3D gameplay narrow phase + lighting over a 5k-sphere scene: the per-frame
/// work a real 3D game does before it submits mesh instances. Uses the same
/// collision and shading code the runtime path uses, so the number measures
/// shipped code rather than a benchmark-only formula.
fn bench3DGameplay(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 5_000;
    const Collision = physics.collision3d;
    const lights = [_]render.lighting3d.Directional{.{
        .direction = .{ .x = 0, .y = -1, .z = 0 },
        .color = .{ .x = 1, .y = 0.8, .z = 0.6 },
        .intensity = 1.5,
    }};
    const obstacle = core.math3d.Aabb3.fromCenter(
        .{ .x = 0, .y = 0, .z = 0 },
        .{ .x = 200, .y = 200, .z = 200 },
    );
    const spheres = try allocator.alloc(Collision.Sphere, count);
    defer allocator.free(spheres);
    for (spheres, 0..) |*s, i| {
        const f: f32 = @floatFromInt(i);
        s.* = .{ .center = .{ .x = @mod(f * 7, 900) - 450, .y = @mod(f * 13, 900) - 450, .z = @mod(f * 3, 200) - 100 }, .radius = 2 };
    }

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var last_hits: usize = 0;
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        spheres[0].center.x += 0.001;
        const start = core.time.clockGetTimeNs();
        var hits: usize = 0;
        var tint_sum: u32 = 0;
        for (spheres) |s| {
            if (Collision.separateSphereAabb(s, obstacle) != null) hits += 1;
            tint_sum += render.lighting3d.shade(core.math3d.Vec3.up, .{ .x = 0.15, .y = 0.15, .z = 0.2 }, &lights)[0];
        }
        const elapsed = core.time.clockGetTimeNs() - start;
        last_hits = hits;
        if (tint_sum == 0) return error.NoLight;
        if (frame >= warmup) sample.record(elapsed);
    }
    if (last_hits == 0) return error.NoCollisions;
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// Editor-core document I/O: a 2k-actor 3D scene written as canonical `.zson`
/// and loaded back in place. Measured because "save" and "load" are commands a
/// user runs while watching the editor, not background tasks.
fn benchDocumentRoundtrip(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 2_000;
    var world = World.init(std.heap.c_allocator);
    errdefer world.deinit();
    try world.reserveEntities(count + 1);
    try world.reserve(.{components.Transform3D}, count + 1);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        _ = try world.spawn(.{components.Transform3D{ .position = .{ .x = f, .y = 0, .z = f * 0.25 } }});
    }
    _ = try world.spawn(.{components.Camera3D{}});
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
        if (model.entityCount() != count + 1) return error.DocumentLostEntities;
        if (!model.validate().ok or model.historyLen() != 0) return error.BadDocumentState;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// End-to-end workflow: a `.zson` scene with registered Camera3D/Transform3D
/// is decoded, a real Lua VM spawns more 3D actors through the editor-owned
/// `Spawn3DHooks` (so each spawn is an undo act), and the whole group is
/// undone and redone. The GPU half of this flow is the runtime's
/// `--gpu-smoke` run, which draws the same registered components through Dawn.
fn benchLua3DSpawnFlow(allocator: std.mem.Allocator) !FrameTimes {
    const scene_text =
        \\zson 1
        \\entity 1 {
        \\  Name "camera3d"
        \\  Transform3D {position: {x: 0, y: 0, z: 20}, rotation: {x: 0, y: 0, z: 0, w: 1}, scale: {x: 1, y: 1, z: 1}, prev_position: {x: 0, y: 0, z: 0}, prev_rotation: {x: 0, y: 0, z: 0, w: 1}, prev_scale: {x: 1, y: 1, z: 1}}
        \\  Camera3D {position: {x: 0, y: 0, z: 20}, rotation: {x: 0, y: 0, z: 0, w: 1}, projection: perspective, fov_y: 1.0471976, aspect: 1.7777778, near: 0.1, far: 500, ortho_half_height: 5, enabled: true}
        \\}
        \\
    ;
    var world = try ecs.zson.decode(std.heap.c_allocator, scene_text);
    errdefer world.deinit();
    if (world.findByName("camera3d") == null) return error.NoSceneCamera;

    var model = try session.model.Model.init(std.heap.c_allocator, world);
    defer model.deinit();

    const Hook = struct {
        fn spawn(ctx: ?*anyopaque, x: f32, y: f32, z: f32, name: []const u8, with_camera: bool) ?u64 {
            const m: *session.model.Model = @ptrCast(@alignCast(ctx.?));
            const position = core.math3d.Vec3{ .x = x, .y = y, .z = z };
            const e = if (with_camera)
                m.spawnCamera3D(position, name, .{}) catch return null
            else
                m.spawn3D(position, name) catch return null;
            return @bitCast(ecs.Entity.toBits(e));
        }
    };
    var hooks = script.context.Spawn3DHooks{ .ctx = &model, .spawn = Hook.spawn };

    var vm = try script.Vm.init(allocator);
    defer vm.deinit();
    const L = vm.state() orelse return error.NoVm;
    var input = script.Input{};
    var ctx = script.bindings.Context.init(model.world(), &input);
    ctx.spawn3d_hooks = &hooks;
    script.bindings.registerAll(L, &ctx);

    const lua = script.luajit;
    const source =
        \\local a = actor.spawn3d(1, 2, 3, { name = "lua_node" })
        \\local b = actor.spawn3d(0, 0, 9, { name = "lua_camera", camera = true })
        \\return a ~= nil and b ~= nil
        \\
    ;
    const start_all = core.time.clockGetTimeNs();
    try vm.loadBuffer(source, "bench_lua3d");
    if (lua.lua_pcall(L, 0, 1, 0) != 0) return error.LuaSpawnFailed;
    if (!lua.toBool(L, -1)) return error.LuaSpawnFalse;
    lua.pop(L, 1);
    if (model.historyLen() != 2) return error.SpawnNotRecorded;
    const load_and_spawn_ns = core.time.clockGetTimeNs() - start_all;
    if (load_and_spawn_ns == 0) return error.NoMeasurement;

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const start = core.time.clockGetTimeNs();
        // 1k cycles per sample: a single 2-act undo/redo is sub-microsecond and
        // would round to 0.000 ms in the report, which says nothing.
        var cycle: usize = 0;
        while (cycle < 100) : (cycle += 1) {
            while (model.canUndo()) _ = model.undo();
            while (model.canRedo()) _ = model.redo();
        }
        const elapsed = core.time.clockGetTimeNs() - start;
        if (!model.validate().ok) return error.BadLua3DState;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// Editor-core 3D prefab lifecycle: spawn a group of `Transform3D`/`Camera3D`
/// actors through the Model's tooling hooks, then undo and redo the whole
/// group. Measured as a frame cost because a "drop a 3D prefab" command is a
/// user action that must not stutter.
fn benchPrefab3DLifecycle(allocator: std.mem.Allocator) !FrameTimes {
    const per_batch: usize = 32;
    var world = World.init(allocator);
    errdefer world.deinit();
    try world.reserveEntities(per_batch * (iterations + warmup + 2));
    var model = try session.model.Model.init(std.heap.c_allocator, world);
    defer model.deinit();

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        model.clearHistory();
        const start = core.time.clockGetTimeNs();
        var i: usize = 0;
        while (i < per_batch) : (i += 1) {
            const f: f32 = @floatFromInt(i);
            const position = core.math3d.Vec3{ .x = f, .y = 0, .z = f * 0.5 };
            if (i % 8 == 0) {
                _ = try model.spawnCamera3D(position, "camera3d", .{});
            } else {
                _ = try model.spawn3D(position, "node3d");
            }
        }
        const acts = model.historyLen();
        while (model.canUndo()) _ = model.undo();
        while (model.canRedo()) _ = model.redo();
        const elapsed = core.time.clockGetTimeNs() - start;
        if (acts != per_batch) return error.PrefabSplit;
        if (!model.validate().ok) return error.BadPrefabState;
        if (frame >= warmup) sample.record(elapsed);
    }
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// A complete headless 3D scene workflow on the REAL registered components:
/// read Transform3D/Camera3D rows, resolve the hierarchy, derive the camera
/// view-projection from the resolved parent, cull the scene with the shared
/// frustum Culler and stage the visible model matrices. This is the frame the
/// runtime runs when a scene declares a Camera3D; no GPU or window needed.
fn benchScene3DWorkflow(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 5_000;
    var world = World.init(allocator);
    errdefer world.deinit();
    try world.reserveEntities(count + 1);
    try world.reserve(.{components.Transform3D}, count + 1);

    var nodes = try allocator.alloc(ecs.transform3d_system.Node, count + 1);
    defer allocator.free(nodes);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        const e = try world.spawn(.{components.Transform3D{
            .position = .{ .x = @mod(f * 7, 4000) - 2000, .y = @mod(f * 13, 4000) - 2000, .z = 0 },
        }});
        nodes[i] = .{ .transform = world.get(e, components.Transform3D).?.* };
    }
    const camera_e = try world.spawn(.{
        components.Transform3D{ .position = .{ .x = 0, .y = 0, .z = 60 } },
        components.Camera3D{ .position = .{ .x = 0, .y = 0, .z = 60 } },
    });
    nodes[count] = .{ .transform = world.get(camera_e, components.Transform3D).?.* };
    const camera = world.get(camera_e, components.Camera3D).?.*;

    var resolver = try ecs.transform3d_system.Resolver.init(allocator, nodes.len);
    defer resolver.deinit();

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var last_visible: usize = 0;
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        // A moving scene: one transform changes every frame so the cache cannot
        // turn the benchmark into a constant-folded no-op.
        nodes[0].transform.position.x += 0.001;
        const start = core.time.clockGetTimeNs();
        _ = resolver.resolve(nodes);
        const vp = resolver.viewProjection(&camera, count);
        const culler = frustum.Culler.init(vp);
        var visible: usize = 0;
        for (nodes[0..count]) |node| {
            const p = node.transform.position;
            if (culler.containsSphere(.{ .x = p.x, .y = p.y, .z = p.z }, 8)) visible += 1;
        }
        const elapsed = core.time.clockGetTimeNs() - start;
        last_visible = visible;
        if (frame >= warmup) sample.record(elapsed);
    }
    if (last_visible == 0) return error.EmptySceneCull;
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// The other half of the editor workflow: record a 2k-edit transaction and
/// run the dirty/history invariant check on the resulting document. This is
/// the cost of a "drop a prefab" command in the editor, end to end, including
/// the validation the History panel reads before it enables Undo.
fn benchEditorWorkflow(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 2_000;
    var world = World.init(allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{components.Transform}, count);
    const handles = try allocator.alloc(ecs.Entity, count);
    defer allocator.free(handles);
    for (handles, 0..) |*slot, i| {
        const f: f32 = @floatFromInt(i);
        slot.* = try world.spawn(.{components.Transform{ .position = .{ .x = f, .y = 0 } }});
    }
    // The model's payloads really are freed between samples; a bump arena
    // would make `clearHistory` a no-op and turn the loop into a memory test.
    var model = try session.model.Model.init(std.heap.c_allocator, world);
    defer model.deinit();

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        model.clearHistory(); // bounded payload memory between samples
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

/// Editor-core productivity, measured: a prefab-sized edit touches thousands
/// of rows but must be ONE Ctrl+Z. This times a full undo+redo cycle of a
/// transaction over a 2k-actor scene (both directions really run), against a
/// per-frame budget — a regression here is an editor that stutters on Undo.
fn benchBatchedUndo(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 2_000;
    var world = World.init(allocator);
    errdefer world.deinit();
    try world.reserveEntities(count);
    try world.reserve(.{components.Transform}, count);
    const handles = try allocator.alloc(ecs.Entity, count);
    defer allocator.free(handles);
    for (handles, 0..) |*slot, i| {
        const f: f32 = @floatFromInt(i);
        slot.* = try world.spawn(.{components.Transform{ .position = .{ .x = f, .y = 0 } }});
    }

    var model = try session.model.Model.init(allocator, world);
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
        if (label == null) return error.UndoFailed;
        if (frame >= warmup) sample.record(elapsed);
    }
    // The whole 2k-row edit really is one row in the History panel.
    if (model.historyLen() != 1) return error.BatchSplit;
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// The first-class scene path's per-frame cost: the marker handle is found
/// ONCE at load, so a frame only pays an O(1) liveness check and a component
/// read — never an O(n) `findByName` over a 50k-actor level.
fn benchSceneMarker(allocator: std.mem.Allocator) !FrameTimes {
    const count: usize = 50_000;
    var world = World.init(allocator);
    defer world.deinit();
    try world.reserveEntities(count + 1);
    try world.reserve(.{ components.Transform }, count + 1);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try world.spawn(.{components.Transform{}});
    }
    const marker = try world.spawn(.{components.Transform{ .position = .{ .x = 5, .y = 0 } }});

    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();
    var sink: f32 = 0;
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        const start = core.time.clockGetTimeNs();
        var n: usize = 0;
        while (n < 1_000) : (n += 1) {
            if (world.isAlive(marker)) {
                sink += world.get(marker, components.Transform).?.position.x;
            }
        }
        const elapsed = core.time.clockGetTimeNs() - start;
        if (frame >= warmup) sample.record(elapsed);
    }
    if (!(sink > 0)) return error.BadSceneMarker;
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

/// 3D-ready frustum culling, measured like a frame: 50k boxes against six
/// planes from a real view-projection. `flat` selects the specialized entry
/// point the 2D sprite loop calls; the other is the general AABB path a future
/// 3D mesh culler will use. A visible count of zero means the scene or the
/// planes are broken, and a green benchmark of an empty frame is worthless.
fn benchCuller(allocator: std.mem.Allocator, flat: bool) !FrameTimes {
    const count: usize = 50_000;
    const boxes = try allocator.alloc(math3d.Aabb3, count);
    defer allocator.free(boxes);
    const flats = try allocator.alloc([4]f32, count); // x, y, half_w, half_h
    defer allocator.free(flats);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        const x = @mod(f * 7.0, 4000.0) - 2000.0;
        const y = @mod(f * 13.0, 4000.0) - 2000.0;
        const hw = 8.0 + @mod(f, 8.0);
        boxes[i] = math3d.Aabb3.fromCenter(.{ .x = x, .y = y, .z = 0 }, .{ .x = hw * 2, .y = hw * 2, .z = 2 });
        flats[i] = .{ x, y, hw, hw };
    }

    const vp = math3d.multiply(
        math3d.perspective(@as(f32, std.math.pi) / 3, 16.0 / 9.0, 0.1, 1000),
        math3d.lookAt(.{ .x = 0, .y = 0, .z = 40 }, math3d.Vec3.zero, math3d.Vec3.up),
    );
    const culler = frustum.Culler.init(vp);
    var sample = try Sample.init(allocator, iterations);
    defer sample.deinit();

    var visible_last: usize = 0;
    var frame: usize = 0;
    while (frame < warmup + iterations) : (frame += 1) {
        var visible: usize = 0;
        const start = core.time.clockGetTimeNs();
        if (flat) {
            for (flats) |f| if (culler.containsFlatRect(f[0], f[1], f[2], f[3])) {
                visible += 1;
            };
        } else {
            for (boxes) |box| if (culler.containsAabb(box)) {
                visible += 1;
            };
        }
        const elapsed = core.time.clockGetTimeNs() - start;
        visible_last = visible;
        if (frame >= warmup) sample.record(elapsed);
    }
    if (visible_last == 0) return error.EmptyCull;
    return .{ .p50 = sample.percentile(0.5), .p99 = sample.percentile(0.99) };
}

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
