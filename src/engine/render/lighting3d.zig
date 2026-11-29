//! 3D lighting for the scene-driven mesh path: pure, allocation-free shading.
//!
//! The 2D lighting system (shadow maps, GI, normal maps) stays untouched. This
//! is the smallest honest 3D light model — ambient + directional lambert — so a
//! scene's registered `Light3D` component visibly affects the instanced meshes
//! the runtime draws, without pretending to be a full deferred renderer.

const std = @import("std");
const core = @import("core");
const math3d = core.math3d;

pub const Vec3 = math3d.Vec3;

pub const Directional = struct {
    /// Direction the light RAYS travel. A surface facing `-direction` is lit.
    direction: Vec3 = .{ .x = 0, .y = -1, .z = 0 },
    color: Vec3 = .{ .x = 1, .y = 1, .z = 1 },
    intensity: f32 = 1,
};

/// Lambert term, clamped to [0, 1]. Non-finite normals/directions produce zero
/// rather than NaN — a NaN tint would blank a whole draw run on the GPU.
pub fn lambert(normal: Vec3, light_direction: Vec3) f32 {
    if (!std.math.isFinite(normal.x) or !std.math.isFinite(normal.y) or !std.math.isFinite(normal.z)) return 0;
    if (!std.math.isFinite(light_direction.x) or !std.math.isFinite(light_direction.y) or !std.math.isFinite(light_direction.z)) return 0;
    return @max(0, normal.dot(light_direction.neg().normalized()));
}

/// Shades a normal with ambient + all directional lights and packs the result
/// into an RGBA byte tint for `render.Mesh3DInstance.color`.
pub fn shade(normal: Vec3, ambient: Vec3, lights: []const Directional) [4]u8 {
    var r = ambient.x;
    var g = ambient.y;
    var b = ambient.z;
    for (lights) |light| {
        const n = lambert(normal, light.direction);
        if (n == 0) continue;
        const k = n * @max(0, light.intensity);
        r += light.color.x * k;
        g += light.color.y * k;
        b += light.color.z * k;
    }
    return .{
        pack(r),
        pack(g),
        pack(b),
        255,
    };
}

fn pack(v: f32) u8 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(@round(@min(1, @max(0, v)) * 255));
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "lambert faces the light and ignores non-finite inputs" {
    const down = Vec3{ .x = 0, .y = -1, .z = 0 };
    try testing.expectApproxEqAbs(@as(f32, 1), lambert(.{ .x = 0, .y = 1, .z = 0 }, down), 0.0001);
    try testing.expectEqual(@as(f32, 0), lambert(.{ .x = 0, .y = -1, .z = 0 }, down));
    try testing.expectEqual(@as(f32, 0), lambert(.{ .x = 0, .y = 1, .z = 0 }, down.scale(std.math.nan(f32))));
}

test "shade packs ambient and lights into finite bytes" {
    const flat = [_]Directional{.{ .direction = .{ .x = 0, .y = -1, .z = 0 }, .color = .{ .x = 1, .y = 0.5, .z = 0 } }};
    const top = shade(.{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0.2, .y = 0.2, .z = 0.2 }, &flat);
    try testing.expect(top[0] > top[1] and top[1] > top[2]);
    try testing.expectEqual(@as(u8, 255), top[3]);
    const back = shade(.{ .x = 0, .y = -1, .z = 0 }, .{ .x = 0.2, .y = 0.2, .z = 0.2 }, &flat);
    try testing.expect(back[0] < top[0]);
    const nan = shade(.{ .x = 0, .y = 1, .z = 0 }, .{ .x = std.math.nan(f32), .y = 0, .z = 0 }, &flat);
    try testing.expectEqual(@as(u8, 0), nan[0]);
}
