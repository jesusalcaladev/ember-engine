//! `Camera3D` — a PARKED 3D camera component (the door, not the walk through it).
//!
//! Ember is a 2D engine and stays one for now: this type is deliberately NOT
//! in `registry.component_list`, so it consumes no dense component id and
//! changes no committed `.zson` file. It is here so that the ECS/editor layer
//! already knows what a camera with a third axis looks like: plain data, every
//! field defaulted, no pointer/slice/union, no callback. When a 3D milestone
//! opens, this type is APPENDED to the registry (never inserted) and the math
//! it uses is already battle-tested by `core.math3d`.
//!
//! Conventions match `core.math3d`: right-handed, -Z forward, WebGPU depth
//! [0, 1], column-major matrices ready for a WGSL uniform buffer. `Vec2` is
//! still the screen-space type — 3D does not need a new 2D vector.

const std = @import("std");
const core = @import("core");

const math = core.math;
const math3d = core.math3d;

pub const Vec2 = math.Vec2;
pub const Vec3 = math3d.Vec3;
pub const Quat = math3d.Quat;
pub const Mat4 = math3d.Mat4;
pub const Ray3 = math3d.Ray3;

pub const Projection = enum(u8) {
    perspective = 0,
    orthographic = 1,
};

pub const Camera3D = struct {
    position: Vec3 = .{ .x = 0, .y = 0, .z = 8 },
    rotation: Quat = Quat.identity,

    projection: Projection = .perspective,
    /// Vertical field of view in radians (perspective only).
    fov_y: f32 = 0.78539816339, // 45°
    /// Aspect ratio of the target viewport (width / height).
    aspect: f32 = 16.0 / 9.0,
    near: f32 = 0.1,
    far: f32 = 1000.0,
    /// Half-height in world units (orthographic only); width = half * aspect.
    ortho_half_height: f32 = 5.0,
    /// Mirrors `Camera2D.enabled`: first enabled camera in slot order wins.
    enabled: bool = true,

    pub fn setPerspective(self: *Camera3D, fov_y: f32, aspect: f32, near_z: f32, far_z: f32) void {
        self.projection = .perspective;
        self.fov_y = fov_y;
        self.aspect = aspect;
        self.near = near_z;
        self.far = far_z;
    }

    pub fn setOrthographic(self: *Camera3D, half_height: f32, aspect: f32, near_z: f32, far_z: f32) void {
        self.projection = .orthographic;
        self.ortho_half_height = half_height;
        self.aspect = aspect;
        self.near = near_z;
        self.far = far_z;
    }

    /// Points the camera at `target`, keeping `up_hint` as close to screen-up
    /// as the chosen direction allows.
    pub fn lookAt(self: *Camera3D, target: Vec3, up_hint: Vec3) void {
        self.rotation = Quat.fromLookRotation(target.sub(self.position), up_hint);
    }

    /// The camera's world-to-view matrix. A unit rotation with no scale is
    /// always invertible; the identity fallback is for a hand-corrupted value.
    pub fn viewMatrix(self: *const Camera3D) Mat4 {
        return math3d.invert(math3d.trs(self.position, self.rotation, Vec3.one)) orelse Mat4.identity;
    }

    pub fn projectionMatrix(self: *const Camera3D) Mat4 {
        return switch (self.projection) {
            .perspective => math3d.perspective(self.fov_y, self.aspect, self.near, self.far),
            .orthographic => math3d.ortho(
                -self.ortho_half_height * self.aspect,
                self.ortho_half_height * self.aspect,
                -self.ortho_half_height,
                self.ortho_half_height,
                self.near,
                self.far,
            ),
        };
    }

    pub fn viewProjection(self: *const Camera3D) Mat4 {
        return math3d.multiply(self.projectionMatrix(), self.viewMatrix());
    }

    /// World point -> viewport NDC. `null` when the point is behind the lens.
    pub fn project(self: *const Camera3D, world: Vec3) ?Vec2 {
        return math3d.projectToNdc(self.viewProjection(), world);
    }

    /// NDC -> world picking ray. Works for both projection modes because the
    /// inverse view-projection already encodes near/far and the lens type.
    pub fn screenRay(self: *const Camera3D, ndc: Vec2) Ray3 {
        const inverse_vp = math3d.invert(self.viewProjection()) orelse return Ray3{};
        return math3d.rayFromNdc(inverse_vp, ndc);
    }

    /// The six view-frustum planes, ready for `Aabb3.outsideFrustum`.
    pub fn frustum(self: *const Camera3D) [6]math3d.Plane {
        return math3d.frustumPlanes(self.viewProjection());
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

test "Camera3D is plain parked data, small enough for a future ECS column" {
    // A component column is copied with memcpy on every archetype move and
    // decoded into `max_stride`. Pinning the bound now means a future 3D
    // milestone cannot silently inflate every row.
    try testing.expect(@sizeOf(Camera3D) <= 96);
    try testing.expect(@sizeOf(Camera3D) > 0);
    const cam = Camera3D{};
    try testing.expect(cam.enabled);
    try testing.expect(cam.projection == .perspective);
    try testing.expect(cam.near > 0 and cam.far > cam.near);
    try testing.expect(closeVec(cam.position, .{ .x = 0, .y = 0, .z = 8 }));
}

test "a perspective Camera3D projects, picks and frustum-culls consistently" {
    var cam = Camera3D{};
    cam.setPerspective(@as(f32, std.math.pi) / 2, 1, 0.1, 100);
    cam.lookAt(Vec3.zero, Vec3.up);

    const ndc = cam.project(Vec3.zero).?;
    try testing.expect(close(ndc.x, 0));
    try testing.expect(close(ndc.y, 0));
    try testing.expect(cam.project(.{ .x = 0, .y = 0, .z = 20 }) == null);

    const ray = cam.screenRay(.{ .x = 0, .y = 0 });
    try testing.expect(closeVec(ray.direction, Vec3.forward));
    const target = math3d.Aabb3.fromCenter(Vec3.zero, .{ .x = 2, .y = 2, .z = 2 });
    const t = ray.intersectAabb(target);
    try testing.expect(t != null and t.? > 0);

    const planes = cam.frustum();
    try testing.expect(!target.outsideFrustum(&planes));
    try testing.expect(math3d.Aabb3.fromCenter(.{ .x = 200, .y = 0, .z = 0 }, .{ .x = 1, .y = 1, .z = 1 }).outsideFrustum(&planes));
}

test "an orthographic Camera3D maps its half-height to the NDC edge" {
    var cam = Camera3D{ .position = Vec3.zero, .rotation = Quat.identity };
    cam.setOrthographic(5, 2, 0.1, 100);
    const edge = cam.project(.{ .x = 10, .y = 5, .z = -5 }).?;
    try testing.expect(close(edge.x, 1));
    try testing.expect(close(edge.y, 1));
    const ray = cam.screenRay(.{ .x = 0, .y = 0 });
    try testing.expect(closeVec(ray.direction, Vec3.forward));
}
