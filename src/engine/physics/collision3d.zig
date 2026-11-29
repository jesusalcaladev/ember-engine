//! 3D collision primitives for the parked-but-integrated 3D scene path.
//!
//! Aabb3/Ray3/Plane already live in `core.math3d`; this module adds the
//! QUESTIONS gameplay asks: does this sphere touch that box, where does a ray
//! hit it, and by how much must a sphere be pushed out. No solver, no ECS, no
//! allocation — it is the narrow phase a future 3D physics system would build
//! on, and it is testable headlessly today.

const std = @import("std");
const core = @import("core");
const math3d = core.math3d;

pub const Vec3 = math3d.Vec3;
pub const Aabb3 = math3d.Aabb3;
pub const Ray3 = math3d.Ray3;

pub const Sphere = struct {
    center: Vec3 = Vec3.zero,
    radius: f32 = 1,

    pub fn moved(self: Sphere, delta: Vec3) Sphere {
        return .{ .center = self.center.add(delta), .radius = self.radius };
    }
};

/// Closest point on a sphere's surface to `p` (zero vector at its centre).
pub fn closestPointOnSphere(s: Sphere, p: Vec3) Vec3 {
    const d = p.sub(s.center);
    if (d.lenSq() == 0) return Vec3.zero;
    return d.normalized().scale(s.radius);
}

pub fn spheresOverlap(a: Sphere, b: Sphere) bool {
    const r = a.radius + b.radius;
    return a.center.distanceSq(b.center) <= r * r;
}

pub fn sphereOverlapsAabb(s: Sphere, box: Aabb3) bool {
    const closest = box.closestPoint(s.center);
    return closest.distanceSq(s.center) <= s.radius * s.radius;
}

pub fn rayHitsSphere(ray: Ray3, s: Sphere) ?f32 {
    const oc = ray.origin.sub(s.center);
    const b = oc.dot(ray.direction);
    const c = oc.dot(oc) - s.radius * s.radius;
    const disc = b * b - c;
    if (disc < 0) return null;
    const root = @sqrt(disc);
    const t_near = -b - root;
    const t_far = -b + root;
    if (t_near >= 0) return t_near;
    if (t_far >= 0) return t_far; // origin inside the sphere
    return null;
}

/// Minimum translation that separates `s` from `box`, or null when they do not
/// touch. A zero-radius sphere inside the box resolves along the shallowest
/// face, so the result is always finite and deterministic.
pub fn separateSphereAabb(s: Sphere, box: Aabb3) ?Vec3 {
    if (!sphereOverlapsAabb(s, box)) return null;
    const closest = box.closestPoint(s.center);
    const delta = s.center.sub(closest);
    const d2 = delta.lenSq();
    if (d2 > 0) {
        const d = @sqrt(d2);
        const depth = s.radius - d;
        if (depth <= 0) return null;
        return delta.scale(depth / d);
    }
    // Centre inside the box: choose the nearest face.
    const c = box.center();
    const e = box.extents();
    const to_center = s.center.sub(c);
    const gaps = [_]f32{
        e.x - @abs(to_center.x),
        e.y - @abs(to_center.y),
        e.z - @abs(to_center.z),
    };
    var axis: usize = 0;
    for (gaps, 0..) |g, i| if (g < gaps[axis]) {
        axis = i;
    };
    const signed_component: f32 = switch (axis) {
        0 => to_center.x,
        1 => to_center.y,
        else => to_center.z,
    };
    const sign: f32 = if (signed_component < 0) -1 else 1;
    var push = Vec3{};
    const depth = gaps[axis] + s.radius;
    switch (axis) {
        0 => push.x = sign * depth,
        1 => push.y = sign * depth,
        else => push.z = sign * depth,
    }
    return push;
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
fn near(a: f32, b: f32) bool {
    return @abs(a - b) < 1e-4;
}

test "sphere-sphere and sphere-box overlap agree at the boundary" {
    const a = Sphere{ .center = .{}, .radius = 1 };
    try testing.expect(spheresOverlap(a, .{ .center = .{ .x = 1.9 }, .radius = 1 }));
    try testing.expect(!spheresOverlap(a, .{ .center = .{ .x = 2.1 }, .radius = 1 }));

    const box = Aabb3.fromCenter(.{}, .{ .x = 2, .y = 2, .z = 2 });
    try testing.expect(sphereOverlapsAabb(a, box));
    try testing.expect(sphereOverlapsAabb(.{ .center = .{ .x = 1.5 }, .radius = 1 }, box));
    try testing.expect(!sphereOverlapsAabb(.{ .center = .{ .x = 3 }, .radius = 1 }, box));
}

test "ray-sphere reports the first hit and ignores rays behind it" {
    const s = Sphere{ .center = .{ .x = 0, .y = 0, .z = 10 }, .radius = 2 };
    const ray = Ray3{ .origin = Vec3.zero, .direction = Vec3.forward.neg() };
    try testing.expect(near(rayHitsSphere(ray, s).?, 8));
    const away = Ray3{ .origin = Vec3.zero, .direction = Vec3.forward };
    try testing.expect(rayHitsSphere(away, s) == null);
    // Origin inside: the exit point is still a forward hit.
    const inside = Ray3{ .origin = s.center, .direction = Vec3.forward.neg() };
    try testing.expect(near(rayHitsSphere(inside, s).?, 2));
}

test "separating a sphere from a box is finite and shallowest-face correct" {
    const box = Aabb3.fromCenter(.{}, .{ .x = 2, .y = 6, .z = 2 });
    const push = separateSphereAabb(.{ .center = .{ .x = 0.5 }, .radius = 1 }, box).?;
    try testing.expect(push.x > 0);
    try testing.expect(near(push.y, 0) and near(push.z, 0));
    const inside = separateSphereAabb(.{ .center = .{ .x = 0.8 }, .radius = 0.5 }, box).?;
    try testing.expect(inside.x > 0);
    try testing.expect(std.math.isFinite(inside.x));
    try testing.expect(separateSphereAabb(.{ .center = .{ .x = 9 }, .radius = 1 }, box) == null);
}
