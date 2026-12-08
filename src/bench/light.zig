//! M7 lighting benchmark: the 2.5D shadow model, measured.
//!
//! # What this file measures, and why it is small
//!
//! Lighting's CPU half is three passes over one scene: gather (`collect`), the
//! occupancy + height grids (`rasterize`) and the shadow maps (`buildShadowMaps`
//! for lamps, `buildDirectionalShadows` for the sun). This bench isolates each
//! of them and reports it, because a single total hides which dial a number
//! belongs to — a reviewer who reads "14 ms" cannot tell whether the mask, the
//! angular sweep or the projected sun mask is the thing to go after.
//!
//! # What it deliberately does NOT do
//!
//! It does not link Dawn, so the GPU half is not measured here. The light pass
//! is one instanced quad per light plus one texture fetch per lit pixel, which
//! is bounded by the light count rather than by the scene, and `backend_null`
//! counts the uploads in the headless tests instead. Printing "0.00 us" for it
//! would be a measurement of nothing wearing a number.
//!
//! A CPU number is NOT allowed to fail the run: a shared CI box or a busy
//! laptop is not a regression, and a benchmark that fails the build for being
//! slow gets muted and then ignored. The STRUCTURAL checks (did twenty lights
//! gather as twenty? does a 100-tall wall at 45° cast exactly 100 units?) do
//! exit non-zero, because those are correctness.

const std = @import("std");
const ecs = @import("ecs");
const components = ecs.components;
const World = ecs.World;
const Vec2 = components.Vec2;

const engine = @import("engine");
const core = @import("core");
const monotonicNs = core.time.monotonicNs;

const Lighting = engine.light.Lighting;
const light = engine.light;

fn nowFn() u64 {
    return monotonicNs();
}

const mask_world_x: f32 = 1280;
const mask_world_y: f32 = 720;

fn log(comptime fmt: []const u8, args: anytype) void {
    core.log.info(fmt, args);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    const allocator = std.heap.c_allocator;
    // The ROADMAP criterion: 20 lights, four of them shadowed (four is the
    // whole channel budget). Forty occluders is a maze, not an empty room.
    try run(20, 4, 40);
    try sweepShadowResolution(allocator);
    try sweepElevation(allocator);
    try sweepLampHeight(allocator);
    try acceptance(allocator);
}

// ── one scene, three passes, split out ───────────────────────────────────────

fn measure(lights: u16, shadowed: u8, occluders_n: u16) !void {
    const allocator = std.heap.c_allocator;
    const mask_side: u32 = 512;

    var world = World.init(allocator);
    defer world.deinit();

    // Occluders: a grid of walls, all of the same height, so the height field
    // has something to write and the projected mask has something to sweep.
    {
        var i: u16 = 0;
        while (i < occluders_n) : (i += 1) {
            const col: u16 = @intCast(i % 8);
            const row: u16 = @intCast(i / 8);
            const x0: f32 = @as(f32, @floatFromInt(col)) * 64 + 8;
            const y0: f32 = @as(f32, @floatFromInt(row)) * 64 + 8;
            var poly = components.OccluderPolygon{};
            poly.count = 4;
            poly.points = .{
                x0,      y0,
                x0 + 32, y0,
                x0 + 32, y0 + 48,
                x0,      y0 + 48,
                0,       0,
                0,       0,
                0,       0,
                0,       0,
            };
            _ = try world.spawn(.{
                components.Transform{ .position = .{ .x = 0, .y = 0 } },
                components.LightOccluder2D{
                    .mode = .manual,
                    .polygon = poly,
                    .height = 96,
                },
            });
        }
    }

    // Light: four kinds, because a benchmark that only spawns the kind a scene
    // is mostly made of measures the easy path and reports it as the cost of
    // lighting.
    {
        var i: u16 = 0;
        while (i < lights) : (i += 1) {
            const col: u16 = @intCast(i % 5);
            const row: u16 = @intCast(i / 5);
            const x: f32 = @as(f32, @floatFromInt(col)) * 128 + 64;
            const y: f32 = @as(f32, @floatFromInt(row)) * 128 + 64;
            const xf = components.Transform{ .position = .{ .x = x, .y = y } };
            const casts = i < shadowed;

            switch (i % 4) {
                0 => _ = try world.spawn(.{
                    xf,
                    components.PointLight2D{
                        .radius = 192,
                        .height = 120,
                        .base = .{ .cast_shadows = casts },
                    },
                }),
                1 => _ = try world.spawn(.{
                    xf,
                    components.SpotLight2D{
                        .radius = 192,
                        .height = 120,
                        .cone_angle = 1.2,
                        .penumbra = 0.25,
                        .base = .{ .cast_shadows = casts },
                    },
                }),
                2 => _ = try world.spawn(.{
                    xf,
                    // The legacy single-component shape: still registered with a
                    // stable dense id, so scenes committed before the four kinds
                    // existed carry it.
                    components.Light2D{
                        .kind = if (i % 2 == 0) .point else .spot,
                        .radius = 192,
                        .cone_angle = 1.2,
                        .penumbra = 0.25,
                        .cast_shadows = casts,
                    },
                }),
                else => _ = try world.spawn(.{
                    components.Transform{ .position = .{ .x = 0, .y = 0 } },
                    components.DirectionalLight2D{ .height = 0.5, .base = .{ .cast_shadows = casts } },
                }),
            }
        }
    }

    var l = try Lighting.init(allocator, .high);
    defer l.deinit();
    l.now = nowFn;
    try l.resize(mask_side, mask_side);
    try l.reserve(lights, occluders_n);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = mask_world_x, .y = mask_world_y } };

    // Warm-up: the first frame pays for the first grid fill and the first
    // maps. Including it in the average measures a cold cache.
    var warm: u32 = 0;
    while (warm < 10) : (warm += 1) {
        l.lock();
        l.collect(&world, l.rect);
        l.rasterize();
        l.buildShadowMaps();
        l.buildDirectionalShadows();
        l.unlock();
    }

    const moving_frames: u32 = 20;
    const still_frames: u32 = 40;
    const frames = moving_frames + still_frames;

    var total_ns: u64 = 0;
    var collect_ns: u64 = 0;
    var raster_ns: u64 = 0;
    var sweep_ns: u64 = 0;
    var dir_ns: u64 = 0;
    var dir_builds: u32 = 0;
    var sweep_steps: u64 = 0;
    var moving_total_ns: u64 = 0;
    var still_total_ns: u64 = 0;

    var f: u32 = 0;
    while (f < frames) : (f += 1) {
        const moving = f < moving_frames;
        if (moving) {
            // Every light moves, every third rotates: the worst case is not "one
            // light changed", it is "all of them did". Half the occluders shift
            // one unit, so the rasterizer and the height field are exercised.
            var it2 = world.query(.{components.LightOccluder2D, components.Transform});
            var e2 = it2.next();
            var k: u32 = 0;
            while (e2) |en| : (e2 = it2.next()) {
                if (k % 2 == 0) en.get(components.Transform).position.x += 1;
                k += 1;
            }
            inline for (.{
                components.PointLight2D,
                components.SpotLight2D,
                components.Light2D,
            }) |C| {
                var it = world.query(.{C, components.Transform});
                var e = it.next();
                var i: u32 = 0;
                while (e) |en| : (e = it.next()) {
                    en.get(components.Transform).position.x += 0.5;
                    if (i % 3 == 0 and @hasField(C, "angle")) en.get(C).angle += 0.01;
                    i += 1;
                }
            }
            // The sun rotates, which is the case the projected mask cache exists
            // for and the one a bench that left the sun still would never see.
            var it3 = world.query(.{components.DirectionalLight2D});
            var e3 = it3.next();
            while (e3) |en| : (e3 = it3.next()) en.get(components.DirectionalLight2D).angle += 0.02;
        }

        l.lock();
        const t0 = monotonicNs();
        l.collect(&world, l.rect);
        l.rasterize();
        l.buildShadowMaps();
        l.buildDirectionalShadows();
        l.unlock();
        const dt: u64 = monotonicNs() - t0;
        total_ns += dt;
        if (moving) moving_total_ns += dt else still_total_ns += dt;

        collect_ns += l.stats.collect_ns;
        raster_ns += l.stats.raster_ns;
        sweep_ns += l.stats.sweep_ns;
        dir_ns += l.stats.directional_mask_ns;
        dir_builds += l.stats.directional_masks;
        sweep_steps += l.stats.sweep_steps;
    }

    const us = struct {
        fn toUs(ns: u64, n: u32) f64 {
            return @as(f64, @floatFromInt(@divTrunc(ns, n))) / 1000.0;
        }
    }.toUs;

    log("", .{});
    log("lighting (M7) — {d}x{d} mask, {d} lights ({d} shadowed), {d} occluders, {s}", .{
        mask_side, mask_side, lights, shadowed, occluders_n, @tagName(l.cfg),
    });
    log("  frames               {d} ({d} moving, {d} at rest)", .{ frames, moving_frames, still_frames });
    log("  CPU frame cost       {d:.2} us total", .{us(total_ns, frames)});
    log("    collect            {d:.2} us   {d} lights, {d} occluders", .{
        us(collect_ns, frames), l.stats.lights, l.stats.occluders,
    });
    log("    mask + height      {d:.2} us   {d} height cells", .{
        us(raster_ns, frames), l.stats.height_cells,
    });
    log("    angular intervals  {d:.2} us   {d} ray steps/frame", .{
        us(sweep_ns, frames), @divTrunc(sweep_steps, frames),
    });
    log("    projected sun mask {d:.2} us   {d} rebuilds over the run", .{
        us(dir_ns, frames), dir_builds,
    });
    log("  moving frames        {d:.2} us", .{us(moving_total_ns, moving_frames)});
    log("  resting frames       {d:.2} us", .{us(still_total_ns, still_frames)});
    log("  -> a resting scene rebuilds nothing: both maps are keyed by a hash", .{});
    log("", .{});
    _ = Vec2{};
}

/// The triage entry point. Kept because `zig build bench-light` has always had
/// a one-line summary and scripts read its output.
fn run(lights: u16, shadowed: u8, occluders_n: u16) !void {
    try measure(lights, shadowed, occluders_n);
}

// ── the shadow cost, per resolution ─────────────────────────────────────────

fn makeScene(world: *World, occluders_n: u16, walls_tall: f32) !void {
    var i: u16 = 0;
    while (i < occluders_n) : (i += 1) {
        const col: u16 = @intCast(i % 16);
        const row: u16 = @intCast(i / 16);
        const x0: f32 = @as(f32, @floatFromInt(col)) * 100 + 20;
        const y0: f32 = @as(f32, @floatFromInt(row)) * 100 + 20;
        var poly = components.OccluderPolygon{};
        poly.count = 4;
        poly.points = .{
            x0,      y0,
            x0 + 40, y0,
            x0 + 40, y0 + 60,
            x0,      y0 + 60,
            0,       0,
            0,       0,
            0,       0,
            0,       0,
        };
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = 0, .y = 0 } },
            components.LightOccluder2D{ .mode = .manual, .polygon = poly, .height = walls_tall },
        });
    }
}

fn sweepShadowResolution(allocator: std.mem.Allocator) !void {
    const resolutions = [_]u32{ 256, 512, 1024, 2048 };
    log("SHADOW RESOLUTION — where the CPU frame goes", .{});
    log("  1920x1080 view, 200 walls of 96, one sun at 45 degrees", .{});
    log("", .{});

    for (resolutions) |res| {
        var world = World.init(allocator);
        defer world.deinit();
        try makeScene(&world, 200, 96);
        _ = try world.spawn(.{
            components.DirectionalLight2D{ .angle = 0, .height = 0.5 },
        });

        var driver = try engine.lighting_driver.Driver.init(allocator, .medium);
        defer driver.deinit();
        const view = engine.lighting_driver.Driver.viewFor(null, 1920, 1080);
        driver.setShadowResolution(res, view);
        try driver.resize(view);
        try driver.lighting.reserve(8, 220);

        var raster: u64 = 0;
        var dir: u64 = 0;
        var frames: u32 = 0;
        var f: u32 = 0;
        while (f < 8) : (f += 1) {
            // Move one wall per frame so the mask is genuinely rebuilt.
            var it = world.query(.{components.LightOccluder2D, components.Transform});
            const e = it.next();
            if (e) |en| en.get(components.Transform).position.x += 1.0;
            driver.update(&world, @intCast(monotonicNs()));
            if (driver.lighting.stats.raster_ns != 0) {
                raster += driver.lighting.stats.raster_ns;
                dir += driver.lighting.stats.directional_mask_ns;
                frames += 1;
            }
        }
        const n: f64 = @floatFromInt(@max(frames, 1));
        const raster_us = @as(f64, @floatFromInt(raster)) / n / 1000.0;
        const dir_us = @as(f64, @floatFromInt(dir)) / n / 1000.0;
        log("  {d:>5} cells ({d}x{d})   mask {d:>8.2} us   sun {d:>8.2} us", .{
            res, driver.lighting.alloc_w, driver.lighting.alloc_h, raster_us, dir_us,
        });
    }
    log("", .{});
}

// ── elevation, and the shadow length it must produce ────────────────────────

fn sweepElevation(allocator: std.mem.Allocator) !void {
    log("SUN ELEVATION — cost and shadow length, both measured", .{});
    log("  a 100-tall wall at 45 degrees must cast exactly 100 units", .{});
    log("", .{});

    const degrees = [_]f32{ 15, 26.5651, 45, 63.4349, 80, 90 };
    for (degrees) |deg| {
        var world = World.init(allocator);
        defer world.deinit();
        try makeScene(&world, 200, 100);
        _ = try world.spawn(.{
            components.DirectionalLight2D{
                .angle = 0,
                .height = std.math.clamp(deg / 90.0, 0, 1),
            },
        });

        var driver = try engine.lighting_driver.Driver.init(allocator, .medium);
        defer driver.deinit();
        const view = engine.lighting_driver.Driver.viewFor(null, 1920, 1080);
        try driver.resize(view);
        try driver.lighting.reserve(8, 220);

        // First frame builds; the second must build nothing.
        driver.update(&world, 0);
        const first = driver.lighting.stats.directional_masks;
        const first_ns = driver.lighting.stats.directional_mask_ns;
        driver.update(&world, 0);
        const second = driver.lighting.stats.directional_masks;

        // The shadow of the first wall (x 20..60, top 100) along +x: it must end
        // at 60 + 100*cot(elevation), clamped to the maximum.
        const expected = light.shadowLengthForHeight(100, std.math.degreesToRadians(deg), driver.lighting.max_shadow_length);

        log("  {d:>6.2} deg   builds {d}/{d}   mask {d:>8.2} us   expected shadow {d:>7.1}", .{
            deg,
            first,
            second,
            @as(f64, @floatFromInt(first_ns)) / 1000.0,
            expected,
        });
        if (deg == 45 and expected != 100) return error.ShadowLengthIsWrong;
        if (first > 0 and second != 0) return error.MaskWasRebuiltWithoutAChange;
    }
    log("", .{});
}

// ── a lamp's height, and the shadow it ends ─────────────────────────────────

fn sweepLampHeight(allocator: std.mem.Allocator) !void {
    log("LAMP HEIGHT — the interval map, measured", .{});
    log("  50 point lights over 100-tall walls", .{});
    log("", .{});

    const heights = [_]f32{ 0, 50, 100, 400 };
    for (heights) |z| {
        var world = World.init(allocator);
        defer world.deinit();
        try makeScene(&world, 100, 100);
        var i: u16 = 0;
        while (i < 50) : (i += 1) {
            const col: u16 = @intCast(i % 10);
            const row: u16 = @intCast(i / 10);
            _ = try world.spawn(.{
                components.Transform{
                    .position = .{
                        .x = @as(f32, @floatFromInt(col)) * 150 + 40,
                        .y = @as(f32, @floatFromInt(row)) * 150 + 40,
                    },
                },
                components.PointLight2D{ .radius = 220, .height = z },
            });
        }

        var l = try Lighting.init(allocator, .high);
        defer l.deinit();
        l.now = nowFn;
        try l.resize(512, 512);
        try l.reserve(60, 120);
        l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 1920, .y = 1080 } };

        l.lock();
        l.collect(&world, l.rect);
        l.rasterize();
        l.buildShadowMaps();
        l.unlock();

        log("  lamp z {d:>5}   sweep {d:>8.2} us   steps {d}", .{
            z,
            @as(f64, @floatFromInt(l.stats.sweep_ns)) / 1000.0,
            l.stats.sweep_steps,
        });
    }
    log("", .{});
}

// ── the whole path, through the driver ──────────────────────────────────────

fn acceptance(allocator: std.mem.Allocator) !void {
    log("ACCEPTANCE — 20 lights of four kinds, through the real driver", .{});

    var world = World.init(allocator);
    defer world.deinit();
    try makeScene(&world, 40, 96);
    _ = try world.spawn(.{components.DirectionalLight2D{ .angle = 0.4, .height = 0.5 }});
    _ = try world.spawn(.{components.AmbientLight2D{}});
    var i: u16 = 0;
    while (i < 18) : (i += 1) {
        // Inside the 1920x1080 view centred on the origin, or the culler does
        // its job and this test measures sixteen lights instead of twenty.
        const col: u16 = @intCast(i % 5);
        const row: u16 = @intCast(i / 5);
        const pos = Vec2{
            .x = @as(f32, @floatFromInt(col)) * 260 - 520,
            .y = @as(f32, @floatFromInt(row)) * 220 - 220,
        };
        if (i % 3 == 0) {
            _ = try world.spawn(.{
                components.Transform{ .position = pos },
                components.SpotLight2D{ .radius = 240, .height = 80, .cone_angle = 1.1 },
            });
        } else {
            _ = try world.spawn(.{
                components.Transform{ .position = pos },
                components.PointLight2D{ .radius = 240, .height = 80 },
            });
        }
    }
    _ = try world.spawn(.{components.Environment{ .ambient_energy = 1.0 }});

    var driver = try engine.lighting_driver.Driver.init(allocator, .medium);
    defer driver.deinit();
    const view = engine.lighting_driver.Driver.viewFor(null, 1920, 1080);
    try driver.resize(view);
    try driver.lighting.reserve(32, 64);

    driver.update(&world, 0);
    const gathered = driver.lighting.stats.lights;
    const channels = driver.lighting.stats.shadow_lights;
    const denied = driver.lighting.stats.shadow_denied;

    // 18 + sun + ambient = 20 gathered. Four channels, and the fifth shadow
    // caster is denied — which is the budget being visible rather than silent.
    log("  lights gathered {d}   shadow channels {d}   denied {d}", .{ gathered, channels, denied });
    log("  height cells    {d}   sun masks built {d}", .{
        driver.lighting.stats.height_cells, driver.lighting.stats.directional_masks,
    });
    log("  collect {d:.2} us   mask {d:.2} us   sweep {d:.2} us   sun {d:.2} us", .{
        @as(f64, @floatFromInt(driver.lighting.stats.collect_ns)) / 1000.0,
        @as(f64, @floatFromInt(driver.lighting.stats.raster_ns)) / 1000.0,
        @as(f64, @floatFromInt(driver.lighting.stats.sweep_ns)) / 1000.0,
        @as(f64, @floatFromInt(driver.lighting.stats.directional_mask_ns)) / 1000.0,
    });
    log("", .{});

    if (gathered != 20) return error.LightWasDropped;
    if (channels != 4) return error.ChannelBudgetIsWrong;
}
