//! Per-worker command buffers — the ONLY way a parallel Lua worker may change
//! the world. Workers see a read-only `ecs.snapshot.Snapshot`; writes are
//! recorded here and applied by the main thread in entity-index order after
//! the fence. That ordering is the determinism contract (spec §6).
//!
//! One buffer owns a contiguous entity-index range. Its arrays are reserved at
//! load time; `record` and `apply` never allocate. Commands are keyed by entity
//! index, so two workers can never race on one slot, and a generation check
//! rejects writes to an actor despawned during the frame.

const std = @import("std");
const ecs = @import("ecs");
const math = @import("core").math;

const World = ecs.World;
const Entity = ecs.Entity;
const Vec2 = math.Vec2;

pub const CommandBuffer = struct {
    allocator: std.mem.Allocator,
    /// First entity index this worker owns.
    base: usize,
    count: usize,
    positions: []Vec2 = &.{},
    velocities: []Vec2 = &.{},
    rotations: []f32 = &.{},
    generations: []u32 = &.{},
    /// Bit 0 = position, 1 = velocity, 2 = rotation.
    flags: []u8 = &.{},
    applied: usize = 0,
    rejected: usize = 0,

    pub fn init(allocator: std.mem.Allocator, base: usize, count: usize) !CommandBuffer {
        var out = CommandBuffer{
            .allocator = allocator,
            .base = base,
            .count = count,
            .positions = try allocator.alloc(Vec2, count),
            .velocities = try allocator.alloc(Vec2, count),
            .rotations = try allocator.alloc(f32, count),
            .generations = try allocator.alloc(u32, count),
            .flags = try allocator.alloc(u8, count),
        };
        errdefer out.deinit();
        @memset(out.flags, 0);
        @memset(out.generations, 0);
        return out;
    }

    pub fn deinit(self: *CommandBuffer) void {
        self.allocator.free(self.positions);
        self.allocator.free(self.velocities);
        self.allocator.free(self.rotations);
        self.allocator.free(self.generations);
        self.allocator.free(self.flags);
        self.* = undefined;
    }

    fn slot(self: *CommandBuffer, e: Entity) ?usize {
        if (e.index < self.base) return null;
        const i = e.index - self.base;
        if (i >= self.count) return null;
        return i;
    }

    pub fn setPosition(self: *CommandBuffer, e: Entity, value: Vec2) bool {
        const i = self.slot(e) orelse return false;
        self.positions[i] = value;
        self.generations[i] = e.generation;
        self.flags[i] |= 1;
        return true;
    }

    pub fn setVelocity(self: *CommandBuffer, e: Entity, value: Vec2) bool {
        const i = self.slot(e) orelse return false;
        self.velocities[i] = value;
        self.generations[i] = e.generation;
        self.flags[i] |= 2;
        return true;
    }

    pub fn setRotation(self: *CommandBuffer, e: Entity, value: f32) bool {
        const i = self.slot(e) orelse return false;
        self.rotations[i] = value;
        self.generations[i] = e.generation;
        self.flags[i] |= 4;
        return true;
    }

    /// Applies this worker's commands in ASCENDING entity-index order.
    pub fn apply(self: *CommandBuffer, world: *World) usize {
        self.applied = 0;
        self.rejected = 0;
        for (0..self.count) |i| {
            const flags = self.flags[i];
            if (flags == 0) continue;
            const entity = Entity{ .index = @intCast(self.base + i), .generation = self.generations[i] };
            if (!world.isAlive(entity)) {
                self.rejected += 1;
                self.flags[i] = 0;
                continue;
            }
            if ((flags & 1) != 0) {
                if (world.get(entity, ecs.components.Transform)) |t| t.position = self.positions[i];
            }
            if ((flags & 2) != 0) {
                if (world.get(entity, ecs.components.Velocity)) |v| v.linear = self.velocities[i];
            }
            if ((flags & 4) != 0) {
                if (world.get(entity, ecs.components.Transform)) |t| t.rotation = self.rotations[i];
            }
            self.applied += 1;
            self.flags[i] = 0; // consumed: a second apply is a no-op
        }
        return self.applied;
    }
};

/// Buffers must be supplied in ascending `base` order. The main thread calls
/// this ONCE after the worker fence; no Lua worker ever reaches `World`.
/// Buffers are mutable so `applied`/`rejected` stay on the real buffer: the
/// profiling and editor layers read those counters after the step.
pub fn applyAll(buffers: []CommandBuffer, world: *World) usize {
    var total: usize = 0;
    for (buffers) |*buffer| total += buffer.apply(world);
    return total;
}

const testing = std.testing;

test "worker commands apply deterministically and reject stale generations" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const a = try world.spawn(.{
        ecs.components.Transform{ .position = .{ .x = 1, .y = 1 } },
        ecs.components.Velocity{},
    });
    const b = try world.spawn(.{ecs.components.Transform{}});
    const dead = try world.spawn(.{ecs.components.Transform{}});
    _ = world.despawn(dead);

    var buffer = try CommandBuffer.init(testing.allocator, 0, 3);
    defer buffer.deinit();
    try testing.expect(buffer.setPosition(a, .{ .x = 9, .y = 8 }));
    try testing.expect(buffer.setVelocity(a, .{ .x = 3, .y = 4 }));
    try testing.expect(buffer.setRotation(b, 0.5));

    const stale = ecs.Entity{ .index = dead.index, .generation = dead.generation +% 1 };
    try testing.expect(buffer.setPosition(stale, .{ .x = -99, .y = -99 }));

    var one = [_]CommandBuffer{buffer};
    const applied = applyAll(&one, &world);
    try testing.expectEqual(@as(usize, 2), applied);
    try testing.expectEqual(@as(usize, 2), one[0].applied);
    try testing.expectEqual(@as(usize, 1), one[0].rejected);
    try testing.expectEqual(@as(f32, 9), world.get(a, ecs.components.Transform).?.position.x);
    try testing.expectEqual(@as(f32, 3), world.get(a, ecs.components.Velocity).?.linear.x);
    try testing.expectEqual(@as(f32, 0.5), world.get(b, ecs.components.Transform).?.rotation);
    // Applying twice is a no-op: commands are consumed once.
    try testing.expectEqual(@as(usize, 0), applyAll(&one, &world));
}
