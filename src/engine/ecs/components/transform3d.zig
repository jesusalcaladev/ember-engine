//! `Transform3D` — PARKED 3D transform with the same interpolation contract as
//! the 2D `Transform` (spec §3.3: render interpolates, simulation does not).
//!
//! Like `Camera3D`, this is deliberately NOT in `registry.component_list`: no
//! dense id is consumed and no `.zson` file changes. It is the shape a future
//! 3D milestone can append to the registry (at the END, never inserted) once a
//! renderer exists. Everything it uses is already exercised by `core.math3d`.
//!
//! Plain data by design: no pointer, no slice, no union, a default for every
//! field. `Quat` is four f32s, so the previous snapshot can be captured and
//! slerped without allocating in a frame.

const std = @import("std");
const core = @import("core");

const Vec3 = core.math3d.Vec3;
const Quat = core.math3d.Quat;
const Mat4 = core.math3d.Mat4;
const math3d = core.math3d;

pub const unit_scale = Vec3.one;

pub const Transform3D = struct {
    position: Vec3 = Vec3.zero,
    rotation: Quat = Quat.identity,
    scale: Vec3 = unit_scale,

    /// Previous fixed-tick snapshot, captured at the start of every tick.
    prev_position: Vec3 = Vec3.zero,
    prev_rotation: Quat = Quat.identity,
    prev_scale: Vec3 = unit_scale,

    /// Call at the start of a fixed tick: the values being overwritten must
    /// survive as "previous" for the render interpolator.
    pub fn capturePrevious(self: *Transform3D) void {
        self.prev_position = self.position;
        self.prev_rotation = self.rotation;
        self.prev_scale = self.scale;
    }

    /// Render-side interpolation. Positions/scales lerp; rotations SLERP — a
    /// plain component-wise lerp of quaternion components is not a rotation
    /// and would shrink (or invert) the orientation mid-turn.
    pub fn interpolated(self: *const Transform3D, alpha: f32) Transform3D {
        return .{
            .position = self.prev_position.lerp(self.position, alpha),
            .rotation = Quat.slerp(self.prev_rotation, self.rotation, alpha),
            .scale = self.prev_scale.lerp(self.scale, alpha),
        };
    }

    /// The world matrix a future 3D batcher would upload as a uniform.
    pub fn toMat4(self: *const Transform3D) Mat4 {
        return math3d.trs(self.position, self.rotation, self.scale);
    }

    /// Transforms a local point by this transform (the same order as `toMat4`).
    pub fn apply(self: *const Transform3D, point: Vec3) Vec3 {
        return math3d.transformPoint(self.toMat4(), point);
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
fn close(a: f32, b: f32) bool {
    return @abs(a - b) < 1e-4;
}
fn closeVec(a: Vec3, b: Vec3) bool {
    return close(a.x, b.x) and close(a.y, b.y) and close(a.z, b.z);
}

test "Transform3D stays plain, small data" {
    // A future ECS column copies this with memcpy; the size is pinned now so
    // an added field cannot silently inflate every future 3D entity.
    try testing.expect(@sizeOf(Transform3D) <= 96);
    const t = Transform3D{};
    try testing.expect(closeVec(t.position, Vec3.zero));
    try testing.expect(t.rotation.w == 1);
    try testing.expect(closeVec(t.scale, Vec3.one));
}

test "Transform3D interpolates positions, scales and rotations by slerp" {
    var t = Transform3D{};
    t.capturePrevious();
    t.position = .{ .x = 10, .y = -20, .z = 30 };
    t.scale = .{ .x = 2, .y = 3, .z = 4 };
    t.rotation = Quat.fromAxisAngle(Vec3.up, @as(f32, std.math.pi) / 2);

    const mid = t.interpolated(0.5);
    try testing.expect(closeVec(mid.position, .{ .x = 5, .y = -10, .z = 15 }));
    try testing.expect(closeVec(mid.scale, .{ .x = 1.5, .y = 2, .z = 2.5 }));
    // Midway between identity and a 90° turn is exactly 45°, and its LENGTH
    // stays 1 — the property a component-wise quaternion lerp would break.
    try testing.expect(close(mid.rotation.len(), 1));
    try testing.expect(closeVec(mid.rotation.rotate(Vec3.forward), .{ .x = -0.70710678, .y = 0, .z = -0.70710678 }));

    try testing.expect(closeVec(t.interpolated(0).position, Vec3.zero));
    try testing.expect(closeVec(t.interpolated(1).position, t.position));
    // A freshly spawned transform seeds prev from itself: interpolation must
    // not slide it in from the origin on the first frame.
    var spawned = Transform3D{ .position = .{ .x = 7, .y = 8, .z = 9 } };
    spawned.capturePrevious();
    try testing.expect(closeVec(spawned.interpolated(0).position, spawned.position));
}

test "Transform3D applies scale, rotation and translation consistently with its matrix" {
    const t = Transform3D{
        .position = .{ .x = 10, .y = 20, .z = 30 },
        .rotation = Quat.fromAxisAngle(Vec3.up, @as(f32, std.math.pi) / 2),
        .scale = .{ .x = 2, .y = 3, .z = 4 },
    };
    const by_method = t.apply(Vec3.right);
    const by_matrix = math3d.transformPoint(t.toMat4(), Vec3.right);
    try testing.expect(closeVec(by_method, by_matrix));
    try testing.expect(closeVec(by_method, .{ .x = 10, .y = 20, .z = 28 }));
}
