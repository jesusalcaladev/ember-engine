//! `Light3D` — plain-data directional light for the 3D scene path (registry id 31).
//!
//! Appended at the END of `component_list` like every later component: dense
//! ids are part of `.zson`, so an insertion would renumber committed scenes.
//! The shader-side maths is `render.lighting3d`; this component is only the
//! scene data an editor saves and a runtime reads.

const std = @import("std");
const core = @import("core");

const Vec3 = core.math3d.Vec3;

pub const Light3D = struct {
    /// Direction the light RAYS travel; a surface facing -direction is lit.
    direction: Vec3 = .{ .x = 0, .y = -1, .z = 0 },
    /// Linear RGB, normally within [0, 1].
    color: Vec3 = .{ .x = 1, .y = 1, .z = 1 },
    intensity: f32 = 1,
    enabled: bool = true,
};

const testing = std.testing;

test "Light3D is plain data with a sane default" {
    const light = Light3D{};
    try testing.expectEqual(@as(usize, 0), @offsetOf(Light3D, "direction"));
    try testing.expect(light.enabled);
    try testing.expectApproxEqAbs(@as(f32, 1), light.intensity, 0.0001);
    try testing.expectEqual(@as(usize, 32), @sizeOf(Light3D));
}
