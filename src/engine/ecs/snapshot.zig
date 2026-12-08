//! Read-only SoA snapshot of the ECS for parallel Lua workers.
//!
//! Workers never touch `World`: a `lua_State` is single-threaded and the frame
//! locks world growth. This snapshot is captured BEFORE the parallel phase,
//! indexed by entity slot, and generation-checked so a despawned actor is not
//! read as alive. Writes from Lua go to `script.commands.CommandBuffer`, never
//! into this structure.

const std = @import("std");
const ecs = @import("root.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const math = @import("core").math;

pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    /// Live slots captured this step. May be shorter than the arrays when the
    /// snapshot is reused (`captureInto`) and the world has fewer live slots.
    len: usize = 0,
    /// Indexed by entity handle index. `generations[i] == 0` means no live actor.
    generations: []u32 = &.{},
    alive: []bool = &.{},
    positions: []math.Vec2 = &.{},
    velocities: []math.Vec2 = &.{},
    rotations: []f32 = &.{},
    names: []ecs.components.Name = &.{},

    pub fn capture(allocator: std.mem.Allocator, world: *World) !Snapshot {
        const n = world.slotCount();
        var out = Snapshot{
            .allocator = allocator,
            .len = n,
            .generations = try allocator.alloc(u32, n),
            .alive = try allocator.alloc(bool, n),
            .positions = try allocator.alloc(math.Vec2, n),
            .velocities = try allocator.alloc(math.Vec2, n),
            .rotations = try allocator.alloc(f32, n),
            .names = try allocator.alloc(ecs.components.Name, n),
        };
        errdefer out.deinit();
        out.fill(world, n);
        return out;
    }

    /// Refills a snapshot reserved by `capture` WITHOUT allocating. Used by the
    /// parallel host between fixed steps: the world stops growing at boot, so
    /// the capacity checked here is a fixed cost, never a frame allocation.
    pub fn captureInto(self: *Snapshot, world: *World) !void {
        const n = world.slotCount();
        if (n > self.generations.len) return error.SnapshotCapacityExceeded;
        self.len = n;
        self.fill(world, n);
    }

    fn fill(self: *Snapshot, world: *World, n: usize) void {
        @memset(self.generations[0..n], 0);
        @memset(self.alive[0..n], false);
        @memset(self.positions[0..n], math.Vec2{});
        @memset(self.velocities[0..n], math.Vec2{});
        @memset(self.rotations[0..n], 0);
        for (0..n) |slot| {
            const e = world.entityAtSlot(slot) orelse continue;
            self.generations[slot] = e.generation;
            self.alive[slot] = true;
            if (world.get(e, ecs.components.Transform)) |t| {
                self.positions[slot] = t.position;
                self.rotations[slot] = t.rotation;
            }
            if (world.get(e, ecs.components.Velocity)) |v| self.velocities[slot] = v.linear;
            if (world.get(e, ecs.components.Name)) |name| self.names[slot] = name.*;
        }
    }

    pub fn deinit(self: *Snapshot) void {
        self.allocator.free(self.generations);
        self.allocator.free(self.alive);
        self.allocator.free(self.positions);
        self.allocator.free(self.velocities);
        self.allocator.free(self.rotations);
        self.allocator.free(self.names);
        self.* = .{ .allocator = undefined };
    }

    pub fn isAlive(self: *const Snapshot, e: Entity) bool {
        if (e.index >= self.len) return false;
        return self.alive[e.index] and self.generations[e.index] == e.generation;
    }

    pub fn position(self: *const Snapshot, e: Entity) ?math.Vec2 {
        if (!self.isAlive(e)) return null;
        return self.positions[e.index];
    }

    pub fn velocity(self: *const Snapshot, e: Entity) ?math.Vec2 {
        if (!self.isAlive(e)) return null;
        return self.velocities[e.index];
    }

    pub fn rotation(self: *const Snapshot, e: Entity) ?f32 {
        if (!self.isAlive(e)) return null;
        return self.rotations[e.index];
    }
};

const testing = std.testing;

test "a snapshot is read-only, generation-checked and exact at capture time" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const e = try world.spawn(.{
        ecs.components.Transform{ .position = .{ .x = 7, .y = 8 }, .rotation = 0.25 },
        ecs.components.Velocity{ .linear = .{ .x = 2, .y = -1 } },
    });

    var snap = try Snapshot.capture(testing.allocator, &world);
    defer snap.deinit();
    try testing.expect(snap.isAlive(e));
    try testing.expectEqual(@as(f32, 7), snap.position(e).?.x);
    try testing.expectEqual(@as(f32, -1), snap.velocity(e).?.y);
    try testing.expectEqual(@as(f32, 0.25), snap.rotation(e).?);

    // Mutating the world afterwards does NOT change the snapshot.
    world.get(e, ecs.components.Transform).?.position.x = 99;
    try testing.expectEqual(@as(f32, 7), snap.position(e).?.x);

    // The snapshot is a POINT-IN-TIME copy: it still describes the actor as
    // it was at capture. A later despawn is handled by the command applier,
    // which validates generations against the LIVE world before writing.
    _ = world.despawn(e);
    try testing.expect(snap.isAlive(e));
    try testing.expectEqual(@as(f32, 7), snap.position(e).?.x);
}

test "captureInto reuses storage and refreshes the view" {
    var world = World.init(testing.allocator);
    defer world.deinit();
    const e = try world.spawn(.{
        ecs.components.Transform{ .position = .{ .x = 1, .y = 2 }, .rotation = 1 },
        ecs.components.Velocity{ .linear = .{ .x = 3, .y = 4 } },
    });
    var snap = try Snapshot.capture(testing.allocator, &world);
    defer snap.deinit();

    world.get(e, ecs.components.Transform).?.position = .{ .x = 9, .y = 8 };
    world.get(e, ecs.components.Transform).?.rotation = 2;
    world.get(e, ecs.components.Velocity).?.linear = .{ .x = 7, .y = 6 };
    try snap.captureInto(&world);
    try testing.expectEqual(@as(f32, 9), snap.position(e).?.x);
    try testing.expectEqual(@as(f32, 2), snap.rotation(e).?);
    try testing.expectEqual(@as(f32, 7), snap.velocity(e).?.x);
}
