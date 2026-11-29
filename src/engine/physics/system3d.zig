//! `System3D` — the fixed-step movement + collision slice for the 3D scene.
//!
//! It integrates registered `Motion3D` velocities on `Transform3D` rows and
//! resolves them against caller-owned AABB obstacles. No solver, no pointers in
//! components, no allocation: pure ECS data and the narrow phase in
//! `physics.collision3d`. This is the vertical slice's simulation half; the
//! runtime calls it once per fixed tick and the renderer draws the result.

const std = @import("std");
const ecs = @import("ecs");
const core = @import("core");
const collision3d = @import("collision3d.zig");

const World = ecs.World;
const Transform3D = ecs.components.Transform3D;
const Motion3D = ecs.components.Motion3D;
const Vec3 = core.math3d.Vec3;
const Aabb3 = core.math3d.Aabb3;

pub const gravity = Vec3{ .x = 0, .y = -9.8, .z = 0 };
/// A body faster than this is a bug, not a game: cap it so one bad frame
/// cannot tunnel through every obstacle at once.
pub const max_speed: f32 = 500;

pub const Stats = struct {
    bodies: usize = 0,
    contacts: usize = 0,
    grounded: usize = 0,
};

/// Advances every body by one fixed tick. Returns what it did, so a headless
/// test (or the runtime's report) can see that simulation really ran.
pub fn step(world: *World, dt: f32, obstacles: []const Aabb3, stats: *Stats) void {
    stats.* = .{};
    if (!std.math.isFinite(dt) or dt <= 0) return;

    var q = world.query(.{ Transform3D, Motion3D });
    while (q.next()) |row| {
        const t = row.get(Transform3D);
        const m = row.get(Motion3D);
        if (!std.math.isFinite(m.radius) or m.radius <= 0) continue;
        stats.bodies += 1;

        var velocity = m.velocity.add(gravity.scale(dt));
        if (velocity.lenSq() > max_speed * max_speed) velocity = velocity.normalized().scale(max_speed);
        m.velocity = velocity;
        t.position = t.position.add(m.velocity.scale(dt));

        var grounded = false;
        for (obstacles) |box| {
            const sphere = collision3d.Sphere{ .center = t.position, .radius = m.radius };
            const push = collision3d.separateSphereAabb(sphere, box) orelse continue;
            t.position = t.position.add(push);
            const normal = push.normalized();
            const into = m.velocity.dot(normal);
            if (into < 0) m.velocity = m.velocity.sub(normal.scale(into)); // slide, don't bounce
            stats.contacts += 1;
            if (normal.y > 0.5) grounded = true;
        }
        m.grounded = grounded;
        if (grounded) stats.grounded += 1;
    }
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn testWorld(a: std.mem.Allocator, start_y: f32) !struct { world: World, entity: ecs.Entity } {
    var world = World.init(a);
    try world.reserveEntities(8);
    try world.reserve(.{ Transform3D, Motion3D }, 8);
    const e = try world.spawn(.{
        Transform3D{ .position = .{ .x = 0, .y = start_y, .z = 0 } },
        Motion3D{ .radius = 1, .velocity = .{ .x = 2, .y = 0, .z = 0 } },
    });
    return .{ .world = world, .entity = e };
}

test "a falling sphere lands on a box, stops vertically and slides along it" {
    var w = try testWorld(testing.allocator, 8);
    defer w.world.deinit();
    const ground = [_]Aabb3{Aabb3.fromCenter(.{ .x = 0, .y = -5, .z = 0 }, .{ .x = 200, .y = 10, .z = 200 })};
    var stats: Stats = .{};
    var i: usize = 0;
    while (i < 180) : (i += 1) step(&w.world, 1.0 / 60.0, &ground, &stats);

    const t = w.world.get(w.entity, Transform3D).?;
    const m = w.world.get(w.entity, Motion3D).?;
    // Ground top is y=0, radius 1 => centre rests at y=1.
    try testing.expectApproxEqAbs(@as(f32, 1), t.position.y, 0.05);
    try testing.expect(@abs(m.velocity.y) < 0.1);
    try testing.expect(t.position.x > 5); // horizontal velocity survived
    try testing.expect(m.grounded);
    try testing.expect(stats.contacts > 0);
    try testing.expect(stats.grounded > 0);
}

test "a non-finite tick changes nothing and reports zero bodies" {
    var w = try testWorld(testing.allocator, 4);
    defer w.world.deinit();
    const box = [_]Aabb3{Aabb3.fromCenter(.{}, .{ .x = 2, .y = 2, .z = 2 })};
    const before = w.world.get(w.entity, Transform3D).?.position;
    var stats: Stats = .{ .bodies = 99 };
    step(&w.world, std.math.nan(f32), &box, &stats);
    try testing.expectEqual(@as(usize, 0), stats.bodies);
    const after = w.world.get(w.entity, Transform3D).?.position;
    try testing.expect(std.math.isFinite(after.x));
    try testing.expect(@abs(after.y - before.y) < 0.0001);
}
