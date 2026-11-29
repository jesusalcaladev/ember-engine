//! Scene validation for the registered 3D layer — editor-core tooling that
//! answers "is this scene sane?" before Play, export or save. Pure ECS reads,
//! a caller-owned fixed output array, and NO allocation: a scene with a broken
//! light must not allocate in the frame that reports it.

const std = @import("std");
const ecs = @import("ecs");

const World = ecs.World;
const Entity = ecs.Entity;
const components = ecs.components;

pub const ProblemKind = enum {
    camera_without_transform,
    multiple_enabled_cameras,
    light_without_transform,
    light_nonfinite_direction,
    light_negative_intensity,
    motion_without_transform,
    motion_bad_radius,
};

pub const Problem = struct {
    kind: ProblemKind,
    entity: Entity,
};

/// Writes every problem it can fit and returns the used slice. Callers that
/// only need a boolean can pass a one-element array.
pub fn validate(world: *World, out: []Problem) []Problem {
    var n: usize = 0;

    var enabled_cameras: usize = 0;
    var qc = world.query(.{components.Camera3D});
    while (qc.next()) |row| {
        const e = row.entity();
        const cam = row.get(components.Camera3D);
        if (world.get(e, components.Transform3D) == null and n < out.len) {
            out[n] = .{ .kind = .camera_without_transform, .entity = e };
            n += 1;
        }
        if (cam.enabled) {
            enabled_cameras += 1;
            if (enabled_cameras == 2 and n < out.len) {
                out[n] = .{ .kind = .multiple_enabled_cameras, .entity = e };
                n += 1;
            }
        }
    }

    var ql = world.query(.{components.Light3D});
    while (ql.next()) |row| {
        const e = row.entity();
        const light = row.get(components.Light3D);
        if (world.get(e, components.Transform3D) == null and n < out.len) {
            out[n] = .{ .kind = .light_without_transform, .entity = e };
            n += 1;
        }
        const d = light.direction;
        if (!(std.math.isFinite(d.x) and std.math.isFinite(d.y) and std.math.isFinite(d.z)) and n < out.len) {
            out[n] = .{ .kind = .light_nonfinite_direction, .entity = e };
            n += 1;
        }
        if ((!std.math.isFinite(light.intensity) or light.intensity < 0) and n < out.len) {
            out[n] = .{ .kind = .light_negative_intensity, .entity = e };
            n += 1;
        }
    }

    var qm = world.query(.{components.Motion3D});
    while (qm.next()) |row| {
        const e = row.entity();
        const motion = row.get(components.Motion3D);
        if (world.get(e, components.Transform3D) == null and n < out.len) {
            out[n] = .{ .kind = .motion_without_transform, .entity = e };
            n += 1;
        }
        if (!(std.math.isFinite(motion.radius) and motion.radius > 0) and n < out.len) {
            out[n] = .{ .kind = .motion_bad_radius, .entity = e };
            n += 1;
        }
    }
    return out[0..n];
}

// ── Tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a well-formed 3D scene validates clean" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const e = try world.spawn(.{
        components.Transform3D{},
        components.Camera3D{},
        components.Light3D{},
        components.Motion3D{},
    });
    var problems: [8]Problem = undefined;
    const found = validate(&world, &problems);
    try testing.expectEqual(@as(usize, 0), found.len);
    _ = e;
}

test "validation reports broken cameras, lights and bodies by entity" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const cam = try world.spawn(.{components.Camera3D{}}); // no transform
    _ = try world.spawn(.{components.Camera3D{}}); // second enabled camera
    const light = try world.spawn(.{components.Light3D{
        .direction = .{ .x = std.math.nan(f32), .y = 0, .z = 0 },
        .intensity = -1,
    }});
    const body = try world.spawn(.{components.Motion3D{ .radius = 0 }});

    var problems: [16]Problem = undefined;
    const found = validate(&world, &problems);
    var kinds = [_]bool{ false, false, false, false, false, false, false };
    for (found) |p| {
        kinds[@intFromEnum(p.kind)] = true;
        switch (p.kind) {
            .camera_without_transform, .multiple_enabled_cameras => try testing.expect(p.entity.index != light.index),
            .light_nonfinite_direction, .light_negative_intensity => try testing.expectEqual(light.index, p.entity.index),
            .motion_bad_radius => try testing.expectEqual(body.index, p.entity.index),
            else => {},
        }
    }
    try testing.expect(kinds[@intFromEnum(ProblemKind.camera_without_transform)]);
    try testing.expect(kinds[@intFromEnum(ProblemKind.multiple_enabled_cameras)]);
    try testing.expect(kinds[@intFromEnum(ProblemKind.light_nonfinite_direction)]);
    try testing.expect(kinds[@intFromEnum(ProblemKind.light_negative_intensity)]);
    try testing.expect(kinds[@intFromEnum(ProblemKind.motion_bad_radius)]);
    try testing.expect(cam.index != light.index);
}
