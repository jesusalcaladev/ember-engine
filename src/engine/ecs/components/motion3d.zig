//! `Motion3D` — plain-data motion state for the 3D gameplay slice (id 32).
//!
//! A sphere body: linear velocity, collision radius and the grounded flag the
//! physics system writes every fixed tick. The renderer never reads it; the
//! Lua-facing `actor.*velocity3d` bindings and `physics.System3D` own it.

const std = @import("std");
const core = @import("core");

const Vec3 = core.math3d.Vec3;

pub const Motion3D = struct {
    velocity: Vec3 = Vec3.zero,
    radius: f32 = 1,
    grounded: bool = false,
};

const testing = std.testing;

test "Motion3D is small plain data with a sane default" {
    const m = Motion3D{};
    try testing.expect(!m.grounded);
    try testing.expectApproxEqAbs(@as(f32, 1), m.radius, 0.0001);
    try testing.expectEqual(@as(usize, 20), @sizeOf(Motion3D));
}
