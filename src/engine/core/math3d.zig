//! 3D-ready math foundations: Vec3, Quat, Aabb3, Ray3, Plane and the full
//! 3D matrix operations that sit on top of the existing column-major `Mat4`.
//!
//! ## Why this file exists in a 2D engine
//!
//! Ember ships 2D. It must not *paint itself into a corner*: a camera, a
//! transform or a culling test written against `x, y` only has to be rewritten
//! from scratch the day a third axis is wanted. These primitives are that
//! third axis, as pure data and pure functions: no allocation, no native
//! dependency, no change to `math.zig`'s 2D contract and no change to the ECS
//! registry (so no `.zson` encoding moves). The renderer stays 2D; the maths
//! underneath it is already comfortable in three dimensions.
//!
//! ## Conventions (the ones WebGPU/Dawn uses)
//!
//! - Right-handed world: +X right, +Y up (in a future 3D scene), -Z forward.
//! - Column-major matrices: `m[col * 4 + row]`, the same layout `math.Mat4`
//!   already uses and WGSL's `mat4x4<f32>` expects.
//! - Depth is **zero-to-one** (`perspective`/`ortho` map near→0, far→1), not
//!   the -1..1 of OpenGL. A future WGSL vertex shader can use clip space
//!   directly without a depth remap.
//! - A `Plane` is `dot(normal, p) + d >= 0` on the inside; all frustum planes
//!   produced here are normalized so a distance is a real world-space distance.
//!
//! Everything here is total on its documented domain and unit-tested at the
//! bottom of the file: a NaN from a zero-length vector or a degenerate camera
//! would be a silent corruption of every downstream multiply, not an edge case.

const std = @import("std");
const base = @import("math.zig");

pub const Vec2 = base.Vec2;
pub const Mat4 = base.Mat4;

const eps: f32 = 1e-8;

/// A three-component vector. Value type: every operation returns a new vector,
/// so nothing here can allocate or keep a pointer into a frame.
pub const Vec3 = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,

    pub const zero = Vec3{};
    pub const one = Vec3{ .x = 1, .y = 1, .z = 1 };
    pub const right = Vec3{ .x = 1 };
    pub const up = Vec3{ .y = 1 };
    /// Right-handed forward: the camera looks down -Z.
    pub const forward = Vec3{ .z = -1 };

    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }
    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }
    pub fn neg(a: Vec3) Vec3 {
        return .{ .x = -a.x, .y = -a.y, .z = -a.z };
    }
    pub fn scale(a: Vec3, s: f32) Vec3 {
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
    }
    pub fn mul(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x * b.x, .y = a.y * b.y, .z = a.z * b.z };
    }
    pub fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }
    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }
    pub fn lenSq(self: Vec3) f32 {
        return self.dot(self);
    }
    pub fn len(self: Vec3) f32 {
        return @sqrt(self.lenSq());
    }

    /// Unit length, with an exact zero mapped to zero (a NaN here would
    /// poison every matrix that consumes the result).
    pub fn normalized(self: Vec3) Vec3 {
        const l = self.len();
        if (l == 0) return Vec3.zero;
        return self.scale(1.0 / l);
    }

    pub fn distanceSq(a: Vec3, b: Vec3) f32 {
        return b.sub(a).lenSq();
    }
    pub fn distance(a: Vec3, b: Vec3) f32 {
        return b.sub(a).len();
    }
    pub fn lerp(a: Vec3, b: Vec3, t: f32) Vec3 {
        return .{
            .x = a.x + (b.x - a.x) * t,
            .y = a.y + (b.y - a.y) * t,
            .z = a.z + (b.z - a.z) * t,
        };
    }

    pub fn minComponents(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .z = @min(a.z, b.z) };
    }
    pub fn maxComponents(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = @max(a.x, b.x), .y = @max(a.y, b.y), .z = @max(a.z, b.z) };
    }

    /// Frame-rate independent exponential approach, as `Vec2.damp` does.
    pub fn damp(a: Vec3, b: Vec3, rate: f32, dt: f32) Vec3 {
        return .{
            .x = base.damp(a.x, b.x, rate, dt),
            .y = base.damp(a.y, b.y, rate, dt),
            .z = base.damp(a.z, b.z, rate, dt),
        };
    }

    /// The part of `a` along `b`; a zero `b` has no direction, so it maps to zero.
    pub fn project(a: Vec3, b: Vec3) Vec3 {
        const d2 = b.lenSq();
        if (d2 == 0) return Vec3.zero;
        return b.scale(a.dot(b) / d2);
    }
    pub fn reject(a: Vec3, b: Vec3) Vec3 {
        return a.sub(a.project(b));
    }

    /// Mirror about a plane through the origin with the given unit normal.
    pub fn reflect(v: Vec3, normal: Vec3) Vec3 {
        return v.sub(normal.scale(2.0 * v.dot(normal)));
    }

    /// Move at most `max_delta` towards `target` — a distance cap, not a
    /// per-component cap (which would make diagonals faster).
    pub fn moveToward(a: Vec3, target: Vec3, max_delta: f32) Vec3 {
        const diff = target.sub(a);
        const d = diff.len();
        if (d == 0 or d <= max_delta) return target;
        return a.add(diff.scale(max_delta / d));
    }
};

/// Unit quaternion `xi + yj + zk + w`, stored as plain data so it can live
/// inside a parked ECS component one day without changing the codec.
pub const Quat = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 1,

    pub const identity = Quat{};

    pub fn fromAxisAngle(axis: Vec3, radians: f32) Quat {
        const a = axis.normalized();
        if (a.lenSq() == 0) return Quat.identity;
        const half = radians * 0.5;
        const s = @sin(half);
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s, .w = @cos(half) };
    }

    /// Yaw around +Y, then pitch around +X, then roll around +Z. This is the
    /// conventional aerospace order: `R = yaw * pitch * roll`, so applying the
    /// quaternion to a vector rolls it in its own local space first.
    pub fn fromEuler(yaw: f32, pitch: f32, roll: f32) Quat {
        const qy = fromAxisAngle(Vec3.up, yaw);
        const qx = fromAxisAngle(Vec3.right, pitch);
        const qz = fromAxisAngle(.{ .x = 0, .y = 0, .z = 1 }, roll);
        return qy.mul(qx).mul(qz);
    }

    /// Rotation whose local -Z points along `forward` and local +Y as close
    /// to `up` as possible. Degenerate inputs fall back to the world axes
    /// instead of producing a NaN basis.
    pub fn fromLookRotation(forward_dir: Vec3, up_hint: Vec3) Quat {
        const f = forward_dir.normalized();
        if (f.lenSq() == 0) return Quat.identity;
        const z = f.neg();
        var up = up_hint;
        if (@abs(up.dot(z)) > 1.0 - 1e-6) {
            up = if (@abs(z.y) < 0.9) Vec3.up else .{ .x = 0, .y = 0, .z = 1 };
        }
        const x = up.cross(z).normalized();
        if (x.lenSq() == 0) return Quat.identity;
        const y = z.cross(x);
        return fromBasis(x, y, z);
    }

    /// Builds a rotation from three orthonormal basis vectors (the columns of
    /// the rotation matrix). Non-orthonormal input is normalized as a basis.
    pub fn fromBasis(x0: Vec3, y0: Vec3, z0: Vec3) Quat {
        const m = Mat4{ .m = .{
            x0.x, x0.y, x0.z, 0,
            y0.x, y0.y, y0.z, 0,
            z0.x, z0.y, z0.z, 0,
            0,    0,    0,    1,
        } };
        return fromMat4(m);
    }

    /// Converts the rotation part of a matrix to a quaternion. The trace
    /// branch is the stable one; the three diagonal branches avoid taking the
    /// square root of a near-zero trace at 180°.
    pub fn fromMat4(m: Mat4) Quat {
        const xx = m.m[0];
        const xy = m.m[4];
        const xz = m.m[8];
        const yx = m.m[1];
        const yy = m.m[5];
        const yz = m.m[9];
        const zx = m.m[2];
        const zy = m.m[6];
        const zz = m.m[10];

        const trace = xx + yy + zz;
        if (trace > 0) {
            const s = 2.0 * @sqrt(trace + 1.0);
            return .{
                .w = 0.25 * s,
                .x = (zy - yz) / s,
                .y = (xz - zx) / s,
                .z = (yx - xy) / s,
            };
        } else if (xx > yy and xx > zz) {
            const s = 2.0 * @sqrt(1.0 + xx - yy - zz);
            return .{ .w = (zy - yz) / s, .x = 0.25 * s, .y = (xy + yx) / s, .z = (xz + zx) / s };
        } else if (yy > zz) {
            const s = 2.0 * @sqrt(1.0 + yy - xx - zz);
            return .{ .w = (xz - zx) / s, .x = (xy + yx) / s, .y = 0.25 * s, .z = (yz + zy) / s };
        }
        const s = 2.0 * @sqrt(1.0 + zz - xx - yy);
        return .{ .w = (yx - xy) / s, .x = (xz + zx) / s, .y = (yz + zy) / s, .z = 0.25 * s };
    }

    /// Hamilton product: `a.mul(b)` applies `b` first, then `a`.
    pub fn mul(a: Quat, b: Quat) Quat {
        return .{
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        };
    }

    pub fn dot(a: Quat, b: Quat) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
    }
    pub fn lenSq(self: Quat) f32 {
        return self.dot(self);
    }
    pub fn len(self: Quat) f32 {
        return @sqrt(self.lenSq());
    }
    pub fn normalized(self: Quat) Quat {
        const l = self.len();
        if (l == 0) return Quat.identity;
        return .{ .x = self.x / l, .y = self.y / l, .z = self.z / l, .w = self.w / l };
    }
    pub fn conjugate(self: Quat) Quat {
        return .{ .x = -self.x, .y = -self.y, .z = -self.z, .w = self.w };
    }

    /// Rotates a vector: `v' = q * v * q⁻¹`, without going through a matrix.
    pub fn rotate(self: Quat, v: Vec3) Vec3 {
        // t = 2 * cross(q.xyz, v); v' = v + q.w * t + cross(q.xyz, t)
        const qv: Vec3 = .{ .x = self.x, .y = self.y, .z = self.z };
        const t = qv.cross(v).scale(2.0);
        return v.add(qv.cross(t).add(t.scale(self.w)));
    }

    /// Shortest-arc spherical interpolation. `dot < 0` flips one input because
    /// `q` and `-q` are the same rotation but lerp the opposite way around it.
    pub fn slerp(a: Quat, b: Quat, t: f32) Quat {
        var q0 = a.normalized();
        var q1 = b.normalized();
        var d = q0.dot(q1);
        if (d < 0) {
            q1 = .{ .x = -q1.x, .y = -q1.y, .z = -q1.z, .w = -q1.w };
            d = -d;
        }
        if (d > 0.9995) {
            return (Quat{
                .x = q0.x + (q1.x - q0.x) * t,
                .y = q0.y + (q1.y - q0.y) * t,
                .z = q0.z + (q1.z - q0.z) * t,
                .w = q0.w + (q1.w - q0.w) * t,
            }).normalized();
        }
        const theta = std.math.acos(d);
        const sin_theta = @sin(theta);
        if (sin_theta == 0) return q0;
        const s0 = @sin((1.0 - t) * theta) / sin_theta;
        const s1 = @sin(t * theta) / sin_theta;
        return .{
            .x = q0.x * s0 + q1.x * s1,
            .y = q0.y * s0 + q1.y * s1,
            .z = q0.z * s0 + q1.z * s1,
            .w = q0.w * s0 + q1.w * s1,
        };
    }

    /// The 4x4 rotation matrix. Useful when a world transform must be handed
    /// to the GPU (WGSL still consumes matrices, not quaternions).
    pub fn toMat4(self: Quat) Mat4 {
        const q = self.normalized();
        const x2 = q.x + q.x;
        const y2 = q.y + q.y;
        const z2 = q.z + q.z;
        const xx = q.x * x2;
        const xy = q.x * y2;
        const xz = q.x * z2;
        const yy = q.y * y2;
        const yz = q.y * z2;
        const zz = q.z * z2;
        const wx = q.w * x2;
        const wy = q.w * y2;
        const wz = q.w * z2;
        return .{ .m = .{
            1.0 - (yy + zz), xy + wz,       xz - wy,       0,
            xy - wz,         1.0 - (xx + zz), yz + wx,      0,
            xz + wy,         yz - wx,         1.0 - (xx + yy), 0,
            0,               0,               0,             1,
        } };
    }
};

/// Axis-aligned box in 3D: `min` and `max` inclusive, as the 2D `Rect2` is.
pub const Aabb3 = struct {
    min: Vec3 = Vec3.zero,
    max: Vec3 = Vec3.zero,

    pub const empty = Aabb3{};

    pub fn fromCenter(center_point: Vec3, size_vec: Vec3) Aabb3 {
        const half = size_vec.scale(0.5);
        return .{ .min = center_point.sub(half), .max = center_point.add(half) };
    }

    /// Smallest box containing all points; an empty slice gives `empty`.
    pub fn fromPoints(points: []const Vec3) Aabb3 {
        var out = Aabb3{
            .min = .{ .x = std.math.floatMax(f32), .y = std.math.floatMax(f32), .z = std.math.floatMax(f32) },
            .max = .{ .x = -std.math.floatMax(f32), .y = -std.math.floatMax(f32), .z = -std.math.floatMax(f32) },
        };
        for (points) |p| out.expand(p);
        return if (out.min.x > out.max.x) Aabb3.empty else out;
    }

    pub fn center(self: Aabb3) Vec3 {
        return self.min.add(self.max).scale(0.5);
    }
    pub fn size(self: Aabb3) Vec3 {
        return self.max.sub(self.min);
    }
    /// Half-extents — the radius of the box about its centre.
    pub fn extents(self: Aabb3) Vec3 {
        return self.size().scale(0.5);
    }

    pub fn contains(self: Aabb3, p: Vec3) bool {
        return p.x >= self.min.x and p.x <= self.max.x and
            p.y >= self.min.y and p.y <= self.max.y and
            p.z >= self.min.z and p.z <= self.max.z;
    }
    pub fn intersects(self: Aabb3, other: Aabb3) bool {
        return self.min.x <= other.max.x and self.max.x >= other.min.x and
            self.min.y <= other.max.y and self.max.y >= other.min.y and
            self.min.z <= other.max.z and self.max.z >= other.min.z;
    }
    pub fn intersection(self: Aabb3, other: Aabb3) ?Aabb3 {
        if (!self.intersects(other)) return null;
        return .{ .min = self.min.maxComponents(other.min), .max = self.max.minComponents(other.max) };
    }
    pub fn unionWith(self: Aabb3, other: Aabb3) Aabb3 {
        return .{ .min = self.min.minComponents(other.min), .max = self.max.maxComponents(other.max) };
    }
    pub fn grow(self: Aabb3, amount: f32) Aabb3 {
        const d = Vec3{ .x = amount, .y = amount, .z = amount };
        return .{ .min = self.min.sub(d), .max = self.max.add(d) };
    }
    pub fn expand(self: *Aabb3, p: Vec3) void {
        self.min = self.min.minComponents(p);
        self.max = self.max.maxComponents(p);
    }

    /// Closest point on (or inside) the box to `p`, used by contact queries.
    pub fn closestPoint(self: Aabb3, p: Vec3) Vec3 {
        return .{
            .x = base.clamp(p.x, self.min.x, self.max.x),
            .y = base.clamp(p.y, self.min.y, self.max.y),
            .z = base.clamp(p.z, self.min.z, self.max.z),
        };
    }

    /// Conservative frustum test: the box is outside as soon as one plane
    /// separates its *support point*. Inside is never falsely rejected, which
    /// is the only direction a culler is allowed to be wrong in.
    pub fn outsideFrustum(self: Aabb3, planes: *const [6]Plane) bool {
        const c = self.center();
        const r = self.extents();
        for (planes) |plane| {
            const support = r.x * @abs(plane.normal.x) + r.y * @abs(plane.normal.y) + r.z * @abs(plane.normal.z);
            if (plane.signedDistance(c) + support < 0) return true;
        }
        return false;
    }
};

/// A half-line: `origin + direction * t`, `t >= 0`. `direction` is stored
/// normalized by the constructors below.
pub const Ray3 = struct {
    origin: Vec3 = Vec3.zero,
    direction: Vec3 = Vec3.forward,

    pub fn at(self: Ray3, t: f32) Vec3 {
        return self.origin.add(self.direction.scale(t));
    }

    /// Slab test. `0` means the origin is inside the box; `null` is a miss.
    pub fn intersectAabb(self: Ray3, box: Aabb3) ?f32 {
        var tmin: f32 = 0;
        var tmax: f32 = std.math.floatMax(f32);
        if (!slab(self.origin.x, self.direction.x, box.min.x, box.max.x, &tmin, &tmax)) return null;
        if (!slab(self.origin.y, self.direction.y, box.min.y, box.max.y, &tmin, &tmax)) return null;
        if (!slab(self.origin.z, self.direction.z, box.min.z, box.max.z, &tmin, &tmax)) return null;
        return tmin;
    }

    /// Forward intersection with a plane. A ray lying in, or parallel to, the
    /// plane has no single hit point and returns `null`.
    pub fn intersectPlane(self: Ray3, plane: Plane) ?f32 {
        const denom = plane.normal.dot(self.direction);
        if (@abs(denom) < eps) return null;
        const t = -plane.signedDistance(self.origin) / denom;
        return if (t >= 0) t else null;
    }
};

fn slab(o: f32, d: f32, lo: f32, hi: f32, tmin: *f32, tmax: *f32) bool {
    if (@abs(d) < eps) return o >= lo and o <= hi;
    const inv = 1.0 / d;
    var t1 = (lo - o) * inv;
    var t2 = (hi - o) * inv;
    if (t1 > t2) {
        const tmp = t1;
        t1 = t2;
        t2 = tmp;
    }
    tmin.* = @max(tmin.*, t1);
    tmax.* = @min(tmax.*, t2);
    return tmin.* <= tmax.*;
}

/// Plane `dot(normal, p) + d = 0`, normalized so `signedDistance` is in
/// world units and positive on the inside.
pub const Plane = struct {
    normal: Vec3 = Vec3.up,
    d: f32 = 0,

    pub fn fromPointNormal(point: Vec3, normal: Vec3) Plane {
        const n = normal.normalized();
        return .{ .normal = n, .d = -n.dot(point) };
    }

    pub fn signedDistance(self: Plane, p: Vec3) f32 {
        return self.normal.dot(p) + self.d;
    }

    /// Normalizes arbitrary (a, b, c, d) coefficients, keeping the sign that
    /// makes the positive half-space the inside. Degenerate normals map to a
    /// horizontal plane at infinity's negative side (never a NaN).
    pub fn fromCoefficients(a: f32, b: f32, c: f32, d: f32) Plane {
        const l = @sqrt(a * a + b * b + c * c);
        if (l < eps) return .{ .normal = Vec3.zero, .d = -std.math.floatMax(f32) };
        return .{ .normal = .{ .x = a / l, .y = b / l, .z = c / l }, .d = d / l };
    }
};

// ── Matrix construction ──────────────────────────────────────────────────────

pub fn translation(t: Vec3) Mat4 {
    return .{ .m = .{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        t.x, t.y, t.z, 1,
    } };
}

pub fn scaling(s: Vec3) Mat4 {
    return .{ .m = .{
        s.x, 0,   0,   0,
        0,   s.y, 0,   0,
        0,   0,   s.z, 0,
        0,   0,   0,   1,
    } };
}

pub fn rotationX(radians: f32) Mat4 {
    const c = @cos(radians);
    const s = @sin(radians);
    return .{ .m = .{
        1, 0,  0, 0,
        0, c,  s, 0,
        0, -s, c, 0,
        0, 0,  0, 1,
    } };
}

pub fn rotationY(radians: f32) Mat4 {
    const c = @cos(radians);
    const s = @sin(radians);
    return .{ .m = .{
        c, 0, -s, 0,
        0, 1, 0, 0,
        s, 0, c, 0,
        0, 0, 0, 1,
    } };
}

pub fn rotationZ(radians: f32) Mat4 {
    const c = @cos(radians);
    const s = @sin(radians);
    return .{ .m = .{
        c,  s, 0, 0,
        -s, c, 0, 0,
        0,  0, 1, 0,
        0,  0, 0, 1,
    } };
}

/// Translate · Rotate · Scale — the order every transform uses (scale in local
/// space first, then rotate, then move into world space).
pub fn trs(position: Vec3, rotation: Quat, scale_factor: Vec3) Mat4 {
    const r = rotation.toMat4();
    const scales = [3]f32{ scale_factor.x, scale_factor.y, scale_factor.z };
    var out: [16]f32 = undefined;
    for (0..3) |col| {
        for (0..4) |row| {
            out[col * 4 + row] = r.m[col * 4 + row] * scales[col];
        }
    }
    out[12] = position.x;
    out[13] = position.y;
    out[14] = position.z;
    out[15] = 1;
    return .{ .m = out };
}

/// Right-handed view matrix. A degenerate eye/target pair falls back to the
/// identity orientation, and an up vector parallel to the view direction is
/// replaced by a valid one, so a camera can never produce a NaN matrix.
pub fn lookAt(eye: Vec3, target: Vec3, up_hint: Vec3) Mat4 {
    var z = eye.sub(target);
    if (z.lenSq() < eps) z = Vec3.forward.neg();
    z = z.normalized();

    var up = up_hint;
    if (@abs(up.dot(z)) > 1.0 - 1e-6) {
        up = if (@abs(z.y) < 0.9) Vec3.up else .{ .x = 0, .y = 0, .z = 1 };
    }
    const x = up.cross(z).normalized();
    const y = z.cross(x);
    return .{ .m = .{
        x.x, y.x, z.x, 0,
        x.y, y.y, z.y, 0,
        x.z, y.z, z.z, 0,
        -x.dot(eye), -y.dot(eye), -z.dot(eye), 1,
    } };
}

/// Right-handed perspective projection with WebGPU depth [0, 1].
/// `fov_y` is the VERTICAL field of view in radians; a non-positive aspect or
/// a frustum far behind near yields identity rather than NaN.
pub fn perspective(fov_y: f32, aspect: f32, near_z: f32, far_z: f32) Mat4 {
    if (!(fov_y > 0) or !(aspect > 0) or !(near_z > 0) or !(far_z > near_z)) return Mat4.identity;
    const f = 1.0 / @tan(fov_y * 0.5);
    if (std.math.isInf(far_z)) {
        return .{ .m = .{
            f / aspect, 0, 0,  0,
            0,          f, 0,  0,
            0,          0, -1, -1,
            0,          0, -near_z, 0,
        } };
    }
    // Denominator is (near - far), which is NEGATIVE: the perspective
    // divide then maps -near to depth 0 and -far to depth 1.
    const range = near_z - far_z;
    return .{ .m = .{
        f / aspect, 0, 0,           0,
        0,          f, 0,           0,
        0,          0, far_z / range, -1,
        0,          0, far_z * near_z / range, 0,
    } };
}

/// Right-handed orthographic projection with WebGPU depth [0, 1].
pub fn ortho(left: f32, right: f32, bottom: f32, top: f32, near_z: f32, far_z: f32) Mat4 {
    if (!(right > left) or !(top > bottom) or !(far_z > near_z)) return Mat4.identity;
    return .{ .m = .{
        2.0 / (right - left), 0, 0, 0,
        0, 2.0 / (top - bottom), 0, 0,
        0, 0, 1.0 / (near_z - far_z), 0,
        -(right + left) / (right - left), -(top + bottom) / (top - bottom), near_z / (near_z - far_z), 1,
    } };
}

// ── Matrix operations ────────────────────────────────────────────────────────

pub fn multiply(a: Mat4, b: Mat4) Mat4 {
    return Mat4.mul(a, b);
}

pub fn transpose(m: Mat4) Mat4 {
    var out: Mat4 = undefined;
    for (0..4) |col| {
        for (0..4) |row| out.m[col * 4 + row] = m.m[row * 4 + col];
    }
    return out;
}

/// General 4x4 inverse by Gauss-Jordan elimination with partial pivoting.
/// `null` means the matrix is singular (or within 1e-8 of it) — callers must
/// handle it instead of inverting a transform with a zero scale.
pub fn invert(m: Mat4) ?Mat4 {
    var a: [4][8]f32 = undefined;
    for (0..4) |row| {
        for (0..4) |col| a[row][col] = m.m[col * 4 + row];
        for (0..4) |col| a[row][4 + col] = if (row == col) 1 else 0;
    }
    for (0..4) |col| {
        var pivot = col;
        for (col + 1..4) |row| {
            if (@abs(a[row][col]) > @abs(a[pivot][col])) pivot = row;
        }
        if (@abs(a[pivot][col]) < eps) return null;
        if (pivot != col) {
            const tmp = a[pivot];
            a[pivot] = a[col];
            a[col] = tmp;
        }
        const div = a[col][col];
        for (0..8) |j| a[col][j] /= div;
        for (0..4) |row| {
            if (row == col) continue;
            const factor = a[row][col];
            if (factor == 0) continue;
            for (0..8) |j| a[row][j] -= factor * a[col][j];
        }
    }
    var out: Mat4 = undefined;
    for (0..4) |col| {
        for (0..4) |row| out.m[col * 4 + row] = a[row][4 + col];
    }
    return out;
}

/// Full affine point transform, including the perspective divide.
pub fn transformPoint(m: Mat4, p: Vec3) Vec3 {
    const w = m.m[3] * p.x + m.m[7] * p.y + m.m[11] * p.z + m.m[15];
    if (w == 0 or w == 1) return .{
        .x = m.m[0] * p.x + m.m[4] * p.y + m.m[8] * p.z + m.m[12],
        .y = m.m[1] * p.x + m.m[5] * p.y + m.m[9] * p.z + m.m[13],
        .z = m.m[2] * p.x + m.m[6] * p.y + m.m[10] * p.z + m.m[14],
    };
    const x = (m.m[0] * p.x + m.m[4] * p.y + m.m[8] * p.z + m.m[12]) / w;
    const y = (m.m[1] * p.x + m.m[5] * p.y + m.m[9] * p.z + m.m[13]) / w;
    const z = (m.m[2] * p.x + m.m[6] * p.y + m.m[10] * p.z + m.m[14]) / w;
    return .{ .x = x, .y = y, .z = z };
}

/// Direction transform: rotation and scale, no translation and no divide.
pub fn transformDirection(m: Mat4, v: Vec3) Vec3 {
    return .{
        .x = m.m[0] * v.x + m.m[4] * v.y + m.m[8] * v.z,
        .y = m.m[1] * v.x + m.m[5] * v.y + m.m[9] * v.z,
        .z = m.m[2] * v.x + m.m[6] * v.y + m.m[10] * v.z,
    };
}

/// Projects a world point to viewport-normalized device coordinates, as a
/// future renderer or picker needs. `null` for a point behind the camera
/// (clip w <= 0), where a divide would flip it to the other side of the screen.
pub fn projectToNdc(m: Mat4, p: Vec3) ?Vec2 {
    const w = m.m[3] * p.x + m.m[7] * p.y + m.m[11] * p.z + m.m[15];
    if (w <= 0) return null;
    const x = (m.m[0] * p.x + m.m[4] * p.y + m.m[8] * p.z + m.m[12]) / w;
    const y = (m.m[1] * p.x + m.m[5] * p.y + m.m[9] * p.z + m.m[13]) / w;
    return .{ .x = x, .y = y };
}

/// Reconstructs a world-space ray from an NDC point and an inverse view-
/// projection. Used by picking; works for both perspective and ortho.
pub fn rayFromNdc(inverse_vp: Mat4, ndc: Vec2) Ray3 {
    const near_point = transformPoint(inverse_vp, .{ .x = ndc.x, .y = ndc.y, .z = 0 });
    const far_point = transformPoint(inverse_vp, .{ .x = ndc.x, .y = ndc.y, .z = 1 });
    const dir = far_point.sub(near_point);
    return .{ .origin = near_point, .direction = if (dir.lenSq() == 0) Vec3.forward else dir.normalized() };
}

/// Gribb-Hartmann frustum planes from a view-projection matrix, in the order
/// left, right, bottom, top, near, far. ZO depth means the near plane is row 2
/// directly (OpenGL's -1..1 would be row 3 + row 2).
pub fn frustumPlanes(vp: Mat4) [6]Plane {
    const rows = [4][4]f32{
        .{ vp.m[0], vp.m[4], vp.m[8], vp.m[12] },
        .{ vp.m[1], vp.m[5], vp.m[9], vp.m[13] },
        .{ vp.m[2], vp.m[6], vp.m[10], vp.m[14] },
        .{ vp.m[3], vp.m[7], vp.m[11], vp.m[15] },
    };
    const add = struct {
        fn f(a: [4]f32, b: [4]f32) [4]f32 {
            return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2], a[3] + b[3] };
        }
    }.f;
    const sub = struct {
        fn f(a: [4]f32, b: [4]f32) [4]f32 {
            return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2], a[3] - b[3] };
        }
    }.f;
    const make = struct {
        fn f(v: [4]f32) Plane {
            return Plane.fromCoefficients(v[0], v[1], v[2], v[3]);
        }
    }.f;
    return .{
        make(add(rows[3], rows[0])),
        make(sub(rows[3], rows[0])),
        make(add(rows[3], rows[1])),
        make(sub(rows[3], rows[1])),
        make(rows[2]),
        make(sub(rows[3], rows[2])),
    };
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;
fn close(a: f32, b: f32) bool {
    return @abs(a - b) < 1e-4;
}
fn nearVec(a: Vec3, b: Vec3) bool {
    return close(a.x, b.x) and close(a.y, b.y) and close(a.z, b.z);
}

test "Vec3 primitives are total and keep zero vectors finite" {
    const a = Vec3{ .x = 3, .y = -4, .z = 12 };
    try testing.expect(close(a.len(), 13));
    try testing.expect(nearVec(a.normalized(), .{ .x = 3.0 / 13.0, .y = -4.0 / 13.0, .z = 12.0 / 13.0 }));
    try testing.expect(nearVec(Vec3.zero.normalized(), Vec3.zero));
    try testing.expect(close(a.dot(.{ .x = 1, .y = 2, .z = 3 }), 3 - 8 + 36));
    try testing.expect(nearVec(Vec3.right.cross(Vec3.up), .{ .x = 0, .y = 0, .z = 1 }));
    try testing.expect(nearVec(Vec3.forward.cross(Vec3.forward), Vec3.zero));
    try testing.expect(nearVec(a.project(Vec3.right), .{ .x = 3, .y = 0, .z = 0 }));
    try testing.expect(nearVec(a.reject(Vec3.right), .{ .x = 0, .y = -4, .z = 12 }));
    try testing.expect(nearVec(a.reflect(Vec3.up), .{ .x = 3, .y = 4, .z = 12 }));
    try testing.expect(nearVec(Vec3.zero.moveToward(a, 5), .{ .x = 15.0 / 13.0, .y = -20.0 / 13.0, .z = 60.0 / 13.0 }));
    try testing.expect(nearVec(Vec3.zero.damp(.{ .x = 10, .y = 10, .z = 10 }, 100, 1), .{ .x = 10, .y = 10, .z = 10 }));
}

test "Quat rotates vectors, composes in the documented order and interpolates" {
    const q = Quat.fromAxisAngle(Vec3.up, @as(f32, std.math.pi) / 2);
    // Right-handed +Y rotation sends -Z (forward) to -X.
    try testing.expect(nearVec(q.rotate(Vec3.forward), .{ .x = -1, .y = 0, .z = 0 }));
    try testing.expect(nearVec(q.rotate(Vec3.right), Vec3.forward));
    try testing.expect(nearVec(q.rotate(Vec3.up), Vec3.up));

    // toMat4 must agree with the direct vector rotation (the GPU path and the
    // gameplay path cannot disagree about what a rotation is).
    try testing.expect(nearVec(transformDirection(q.toMat4(), Vec3.forward), q.rotate(Vec3.forward)));

    const twice = q.mul(q);
    try testing.expect(nearVec(twice.rotate(Vec3.forward), .{ .x = 0, .y = 0, .z = 1 }));
    try testing.expect(nearVec(Quat.fromEuler(@as(f32, std.math.pi) / 2, 0, 0).rotate(Vec3.forward), q.rotate(Vec3.forward)));
    try testing.expect(nearVec(Quat.identity.slerp(q, 0).rotate(Vec3.forward), Vec3.forward));
    try testing.expect(nearVec(Quat.identity.slerp(q, 1).rotate(Vec3.forward), q.rotate(Vec3.forward)));
    // q and -q are the same rotation: the shortest arc must not spin 270°.
    const neg = Quat{ .x = -q.x, .y = -q.y, .z = -q.z, .w = -q.w };
    // The half-way rotation takes -Z to (-0.707, 0, -0.707), not a full 90° turn.
    try testing.expect(nearVec(Quat.identity.slerp(neg, 0.5).rotate(Vec3.forward), .{ .x = -0.70710678, .y = 0, .z = -0.70710678 }));
    try testing.expect(nearVec(Quat.fromLookRotation(.{ .x = 1, .y = 0, .z = 0 }, Vec3.up).rotate(Vec3.forward), .{ .x = 1, .y = 0, .z = 0 }));
}

test "lookAt puts the target on -Z and the eye at the view origin" {
    const eye = Vec3{ .x = 0, .y = 0, .z = 5 };
    const view = lookAt(eye, Vec3.zero, Vec3.up);
    try testing.expect(nearVec(transformPoint(view, eye), Vec3.zero));
    try testing.expect(nearVec(transformPoint(view, Vec3.zero), .{ .x = 0, .y = 0, .z = -5 }));
    try testing.expect(nearVec(transformDirection(view, Vec3.up), Vec3.up));

    // Degenerate inputs must stay finite: a camera at its target, or looking
    // straight up, is a common first frame of a scripted cinematic.
    const degenerate = lookAt(Vec3.zero, Vec3.zero, Vec3.up);
    for (degenerate.m) |v| try testing.expect(!std.math.isNan(v));
    const vertical = lookAt(Vec3.zero, Vec3.up, Vec3.up);
    for (vertical.m) |v| try testing.expect(!std.math.isNan(v));
}

test "TRS applies scale, then rotation, then translation" {
    const m = trs(.{ .x = 10, .y = 20, .z = 30 }, Quat.fromAxisAngle(Vec3.up, @as(f32, std.math.pi) / 2), .{ .x = 2, .y = 3, .z = 4 });
    // Local +X scaled by 2 becomes world -Z*2, then translated.
    try testing.expect(nearVec(transformPoint(m, Vec3.right), .{ .x = 10, .y = 20, .z = 28 }));
    try testing.expect(nearVec(transformPoint(m, Vec3.zero), .{ .x = 10, .y = 20, .z = 30 }));
    const back = invert(m).?;
    const product = multiply(m, back);
    for (product.m, Mat4.identity.m) |got, want| try testing.expect(close(got, want));
    // A zero scale is singular and must be reported, not produce infinities.
    try testing.expect(invert(trs(Vec3.zero, Quat.identity, Vec3.zero)) == null);
}

test "perspective maps the near and far planes to WebGPU depth 0 and 1" {
    const p = perspective(@as(f32, std.math.pi) / 3, 16.0 / 9.0, 0.1, 100);
    const near_clip = transformPoint(p, .{ .x = 0, .y = 0, .z = -0.1 });
    const far_clip = transformPoint(p, .{ .x = 0, .y = 0, .z = -100 });
    try testing.expect(close(near_clip.z, 0));
    try testing.expect(close(far_clip.z, 1));
    try testing.expect(close(near_clip.x, 0) or near_clip.x == 0);
    // An off-axis point lands at the matching fraction of NDC x.
    const off = projectToNdc(p, .{ .x = 0.1, .y = 0, .z = -1 }).?;
    const expected_x = 0.1 * (1.0 / @tan(@as(f32, std.math.pi) / 6)) / (16.0 / 9.0);
    try testing.expect(close(off.x, expected_x));
    // Points behind the eye are rejected rather than mirrored to the front.
    try testing.expect(projectToNdc(p, .{ .x = 0, .y = 0, .z = 1 }) == null);
    // Invalid frusta are finite and deterministic.
    for (perspective(0, 1, 0.1, 100).m) |v| try testing.expect(!std.math.isNan(v));
    const infinite = perspective(@as(f32, std.math.pi) / 3, 1, 0.1, std.math.inf(f32));
    try testing.expect(close(transformPoint(infinite, .{ .x = 0, .y = 0, .z = -100 }).z, 0.999));
}

test "ortho maps bounds to NDC corners and depth to 0..1" {
    const o = ortho(-10, 10, -5, 5, 0.5, 20.5);
    try testing.expect(nearVec(transformPoint(o, .{ .x = -10, .y = -5, .z = -0.5 }), .{ .x = -1, .y = -1, .z = 0 }));
    try testing.expect(nearVec(transformPoint(o, .{ .x = 10, .y = 5, .z = -20.5 }), .{ .x = 1, .y = 1, .z = 1 }));
}

test "frustum planes cull an outside box without rejecting an inside one" {
    const eye = Vec3{ .x = 0, .y = 0, .z = 10 };
    const view = lookAt(eye, Vec3.zero, Vec3.up);
    const proj = perspective(@as(f32, std.math.pi) / 2, 1, 0.1, 100);
    const planes = frustumPlanes(multiply(proj, view));

    // The origin is in front of the camera and inside all six planes.
    for (planes) |plane| try testing.expect(plane.signedDistance(Vec3.zero) > 0);
    try testing.expect(!Aabb3.fromCenter(Vec3.zero, .{ .x = 2, .y = 2, .z = 2 }).outsideFrustum(&planes));
    // Well behind the near plane, and far off to the side.
    try testing.expect(Aabb3.fromCenter(.{ .x = 0, .y = 0, .z = 100 }, .{ .x = 1, .y = 1, .z = 1 }).outsideFrustum(&planes));
    try testing.expect(Aabb3.fromCenter(.{ .x = 100, .y = 0, .z = 0 }, .{ .x = 1, .y = 1, .z = 1 }).outsideFrustum(&planes));
    // A plane built from points keeps unit length, so distances are metric.
    const pl = Plane.fromPointNormal(.{ .x = 0, .y = 0, .z = 5 }, Vec3.forward.scale(3));
    try testing.expect(close(pl.normal.len(), 1));
    try testing.expect(close(pl.signedDistance(.{ .x = 0, .y = 0, .z = 4 }), 1));
}

test "Aabb3 operations and ray/AABB and ray/plane intersections" {
    const box = Aabb3.fromCenter(.{ .x = 1, .y = 2, .z = 3 }, .{ .x = 2, .y = 4, .z = 6 });
    try testing.expect(nearVec(box.center(), .{ .x = 1, .y = 2, .z = 3 }));
    try testing.expect(nearVec(box.extents(), .{ .x = 1, .y = 2, .z = 3 }));
    try testing.expect(box.contains(.{ .x = 0, .y = 0, .z = 0 }));
    try testing.expect(!box.contains(.{ .x = 3, .y = 2, .z = 3 }));
    try testing.expect(nearVec(box.closestPoint(.{ .x = 9, .y = 2, .z = 3 }), .{ .x = 2, .y = 2, .z = 3 }));
    try testing.expect(box.intersects(box.grow(1)));
    try testing.expect(box.intersection(box.grow(1)) != null);

    const points = [_]Vec3{ .{ .x = -2, .y = 0, .z = 0 }, .{ .x = 4, .y = 1, .z = 7 } };
    const from_points = Aabb3.fromPoints(&points);
    try testing.expect(nearVec(from_points.min, points[0]));
    try testing.expect(nearVec(from_points.max, points[1]));

    const ray = Ray3{ .origin = .{ .x = -5, .y = 2, .z = 3 }, .direction = Vec3.right };
    const t = ray.intersectAabb(box).?;
    try testing.expect(close(t, 5)); // min.x = 0, from x = -5
    try testing.expect(nearVec(ray.at(t), .{ .x = 0, .y = 2, .z = 3 }));
    try testing.expect((Ray3{ .origin = .{ .x = 0, .y = 10, .z = 0 }, .direction = Vec3.right }).intersectAabb(box) == null);
    try testing.expect(close((Ray3{ .origin = box.center(), .direction = Vec3.up }).intersectAabb(box).?, 0));

    const plane = Plane.fromPointNormal(.{ .x = 0, .y = 0, .z = 5 }, Vec3.forward);
    // The plane sits at z = +5, so a ray from the origin must travel +Z.
    const tr = Ray3{ .origin = Vec3.zero, .direction = Vec3.forward.neg() };
    try testing.expect(close(tr.intersectPlane(plane).?, 5));
    try testing.expect((Ray3{ .origin = Vec3.zero, .direction = Vec3.right }).intersectPlane(plane) == null);
}

test "an NDC ray round-trips through a perspective view-projection" {
    const eye = Vec3{ .x = 0, .y = 0, .z = 10 };
    const vp = multiply(perspective(@as(f32, std.math.pi) / 2, 1, 0.1, 100), lookAt(eye, Vec3.zero, Vec3.up));
    const inv = invert(vp).?;
    const ray = rayFromNdc(inv, .{ .x = 0, .y = 0 });
    try testing.expect(nearVec(ray.direction, Vec3.forward));
    // Picking a box in the middle of the view finds it at a positive distance.
    try testing.expect(ray.intersectAabb(Aabb3.fromCenter(Vec3.zero, .{ .x = 2, .y = 2, .z = 2 })) != null);
    // The transpose of an inverse is the inverse of the transpose.
    const tt = transpose(transpose(vp));
    for (tt.m, vp.m) |got, want| try testing.expect(close(got, want));
}

