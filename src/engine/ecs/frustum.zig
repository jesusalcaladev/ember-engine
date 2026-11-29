//! Frustum culling at the engine boundary — a 3D-ready entry point that the
//! 2D renderer can already call for its bounds (and a future 3D renderer can
//! call for meshes without changing its name or its contract).
//!
//! The maths lives in `core.math3d.frustumPlanes`; this file is the OPERATION:
//! given six planes, decide what is visible, in batches, with no allocation
//! and no dependence on a camera type. A camera contributes a view-projection
//! matrix; a spatial index contributes boxes or spheres; this decides.
//!
//! The conservative rule is deliberate: an object is rejected only when ALL
//! of its support is outside a plane. A false positive (drawing something
//! just off-screen) costs a few triangles; a false negative (dropping
//! something on-screen) is a visible bug.

const std = @import("std");
const core = @import("core");

const math3d = core.math3d;
pub const Mat4 = math3d.Mat4;
pub const Vec3 = math3d.Vec3;
pub const Aabb3 = math3d.Aabb3;
pub const Plane = math3d.Plane;

pub const Culler = struct {
    /// Left, right, bottom, top, near, far — normalized, positive inside.
    planes: [6]Plane,

    pub fn init(view_projection: Mat4) Culler {
        return .{ .planes = math3d.frustumPlanes(view_projection) };
    }

    pub fn containsAabb(self: *const Culler, box: Aabb3) bool {
        return !box.outsideFrustum(&self.planes);
    }

    pub fn containsSphere(self: *const Culler, center: Vec3, radius: f32) bool {
        for (self.planes) |plane| {
            if (plane.signedDistance(center) + radius < 0) return false;
        }
        return true;
    }

    /// Flat 2D fast path: the same six planes, with Z pinned to 0 and no
    /// `Aabb3` construction. The renderer's sprites are flat quads; building a
    /// box and calling three helper methods per sprite made this path ~7x the
    /// rect test in Debug, which is not a viable frame loop. Inlining the six
    /// support-point tests keeps ONE definition of visibility (the planes)
    /// without paying for the general 3D box machinery on every sprite.
    pub inline fn containsFlatRect(self: *const Culler, x: f32, y: f32, half_w: f32, half_h: f32) bool {
        for (self.planes) |plane| {
            const dist = plane.normal.x * x + plane.normal.y * y + plane.d;
            const support = @abs(plane.normal.x) * half_w + @abs(plane.normal.y) * half_h;
            if (dist + support < 0) return false;
        }
        return true;
    }

    /// Writes one visibility flag per box and returns the visible count.
    /// Extra flags are cleared rather than left stale from a previous frame.
    pub fn cullAabbs(self: *const Culler, boxes: []const Aabb3, visible: []bool) usize {
        const n = @min(boxes.len, visible.len);
        var count: usize = 0;
        for (0..n) |i| {
            visible[i] = self.containsAabb(boxes[i]);
            if (visible[i]) count += 1;
        }
        for (n..visible.len) |i| visible[i] = false;
        return count;
    }

    /// The sphere form: a cheap early test for a renderer's bounding volume
    /// before it bothers with an oriented box or a mesh's real bounds.
    pub fn cullSpheres(self: *const Culler, centers: []const Vec3, radii: []const f32, visible: []bool) usize {
        const n = @min(@min(centers.len, radii.len), visible.len);
        var count: usize = 0;
        for (0..n) |i| {
            visible[i] = self.containsSphere(centers[i], radii[i]);
            if (visible[i]) count += 1;
        }
        for (n..visible.len) |i| visible[i] = false;
        return count;
    }
};

/// Convenience for callers that already have a view-projection matrix but do
/// not want to hold a `Culler` across frames.
pub fn visibleAabb(view_projection: Mat4, box: Aabb3) bool {
    return Culler.init(view_projection).containsAabb(box);
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn testViewProjection() Mat4 {
    const eye = Vec3{ .x = 0, .y = 0, .z = 10 };
    const view = math3d.lookAt(eye, Vec3.zero, Vec3.up);
    const proj = math3d.perspective(@as(f32, std.math.pi) / 2, 1, 0.1, 100);
    return math3d.multiply(proj, view);
}

test "Culler rejects what is behind, beside and beyond the frustum" {
    const c = Culler.init(testViewProjection());
    const center = Aabb3.fromCenter(Vec3.zero, .{ .x = 2, .y = 2, .z = 2 });
    try testing.expect(c.containsAabb(center));
    try testing.expect(!c.containsAabb(Aabb3.fromCenter(.{ .x = 50, .y = 0, .z = 0 }, .{ .x = 1, .y = 1, .z = 1 })));
    try testing.expect(!c.containsAabb(Aabb3.fromCenter(.{ .x = 0, .y = 0, .z = 100 }, .{ .x = 1, .y = 1, .z = 1 })));
    try testing.expect(!c.containsAabb(Aabb3.fromCenter(.{ .x = 0, .y = 0, .z = 20 }, .{ .x = 1, .y = 1, .z = 1 })));
    // A box straddling a plane must NOT be culled: its visible corner is a
    // draw, and dropping it would pop geometry at the screen edge.
    try testing.expect(c.containsAabb(Aabb3.fromCenter(.{ .x = 9, .y = 0, .z = 0 }, .{ .x = 4, .y = 2, .z = 2 })));

    // Sphere form agrees with the box form about the obvious cases.
    try testing.expect(c.containsSphere(Vec3.zero, 1));
    try testing.expect(!c.containsSphere(.{ .x = 0, .y = 0, .z = 100 }, 1));
    try testing.expect(!c.containsSphere(.{ .x = 50, .y = 0, .z = 0 }, 1));
}

test "batch culling writes every flag and returns the visible count" {
    const c = Culler.init(testViewProjection());
    const boxes = [_]Aabb3{
        Aabb3.fromCenter(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 1, .y = 1, .z = 1 }),
        Aabb3.fromCenter(.{ .x = 100, .y = 0, .z = 0 }, .{ .x = 1, .y = 1, .z = 1 }),
        Aabb3.fromCenter(.{ .x = 2, .y = 1, .z = -2 }, .{ .x = 1, .y = 1, .z = 1 }),
    };
    var flags = [_]bool{ true, true, true };
    try testing.expectEqual(@as(usize, 2), c.cullAabbs(&boxes, &flags));
    try testing.expect(flags[0] and !flags[1] and flags[2]);

    const centers = [_]Vec3{ Vec3.zero, .{ .x = 100, .y = 0, .z = 0 } };
    const radii = [_]f32{ 1, 1 };
    var sphere_flags = [_]bool{ true, true };
    try testing.expectEqual(@as(usize, 1), c.cullSpheres(&centers, &radii, &sphere_flags));
    try testing.expect(sphere_flags[0] and !sphere_flags[1]);

    // A shorter input list clears the stale tail instead of trusting it.
    var stale = [_]bool{ true, true, true };
    _ = c.cullAabbs(boxes[0..1], &stale);
    try testing.expect(!stale[1] and !stale[2]);
}

test "visibleAabb is the single-object entry point over the same planes" {
    const vp = testViewProjection();
    try testing.expect(visibleAabb(vp, Aabb3.fromCenter(Vec3.zero, .{ .x = 1, .y = 1, .z = 1 })));
    try testing.expect(!visibleAabb(vp, Aabb3.fromCenter(.{ .x = 0, .y = 0, .z = 100 }, .{ .x = 1, .y = 1, .z = 1 })));
}

test "containsFlatRect agrees with the general AABB test for flat quads" {
    const c = Culler.init(testViewProjection());
    const cases = [_]struct { x: f32, y: f32, hw: f32, hh: f32 }{
        .{ .x = 0, .y = 0, .hw = 1, .hh = 1 },
        .{ .x = 50, .y = 0, .hw = 1, .hh = 1 },
        .{ .x = 0, .y = 0, .hw = 100, .hh = 100 },
    };
    for (cases) |t| {
        const box = Aabb3.fromCenter(.{ .x = t.x, .y = t.y, .z = 0 }, .{ .x = t.hw * 2, .y = t.hh * 2, .z = 2 });
        try testing.expectEqual(c.containsAabb(box), c.containsFlatRect(t.x, t.y, t.hw, t.hh));
    }
}
