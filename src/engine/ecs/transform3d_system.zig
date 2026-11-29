//! 3D transform resolution — a HEADLESS SYSTEM for the parked 3D layer.
//!
//! `Transform3D` and `Camera3D` are data. This is the missing behaviour: a
//! frame-safe resolver that composes local transforms into world matrices and
//! lets a parented camera produce a real view-projection. It deliberately does
//! NOT enter the ECS registry or the 2D renderer — the engine still ships 2D —
//! but the maths and the iteration discipline are the ones a future 3D
//! milestone needs, so they are exercised here instead of being discovered on
//! the day someone adds a Z axis to the scene.
//!
//! ## Discipline
//!
//! - All buffers are reserved in `init` and reused in `resolve`: **zero
//!   allocation in the frame path** (spec §3.1).
//! - Parents may appear AFTER their children in the input array. A fixed-point
//!   pass resolves them; a cycle is NOT a hang — unresolved nodes keep their
//!   LOCAL matrix, which is deterministic and finite.
//! - A result matrix is always a `core.math3d` column-major `Mat4`, ready to
//!   be uploaded as a WGSL uniform or fed to `ecs.frustum`.

const std = @import("std");
const core = @import("core");
const math3d = core.math3d;
const components = @import("components.zig");
const frustum = @import("frustum.zig");

pub const Transform3D = components.Transform3D;
pub const Camera3D = components.Camera3D;
pub const Vec3 = math3d.Vec3;
pub const Mat4 = math3d.Mat4;

pub const no_parent: u32 = std.math.maxInt(u32);

/// One node of a 3D scene graph. Plain data; the caller owns the list.
pub const Node = struct {
    transform: Transform3D = .{},
    /// Index of the parent in the SAME array, or `no_parent` for a root.
    parent: u32 = no_parent,
};

pub const Resolver = struct {
    allocator: std.mem.Allocator,
    /// Pre-reserved at load time, indexed by node index.
    matrices: []Mat4 = &.{},
    resolved: []bool = &.{},
    capacity: usize = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !Resolver {
        return .{
            .allocator = allocator,
            .matrices = try allocator.alloc(Mat4, capacity),
            .resolved = try allocator.alloc(bool, capacity),
            .capacity = capacity,
        };
    }

    pub fn deinit(self: *Resolver) void {
        self.allocator.free(self.matrices);
        self.allocator.free(self.resolved);
        self.* = undefined;
    }

    /// Composes every node's world matrix: `parent_world * local`.
    /// Returns the number of nodes resolved; a result below `nodes.len` means
    /// a cycle (or an out-of-range parent) was present, and those nodes kept
    /// their local matrices. Returning that count is what lets a tool report
    /// a broken hierarchy without guessing.
    pub fn resolve(self: *Resolver, nodes: []const Node) usize {
        const n = @min(nodes.len, self.capacity);
        for (0..n) |i| {
            self.matrices[i] = nodes[i].transform.toMat4();
            self.resolved[i] = nodes[i].parent == no_parent;
        }

        var done: usize = 0;
        for (self.resolved[0..n]) |yes| if (yes) {
            done += 1;
        };

        // Each pass resolves every node whose parent is already resolved, so
        // a chain of length n costs n passes in the worst case (parents after
        // children) and one pass in the normal, parent-first case.
        var passes: usize = 0;
        while (done < n and passes < n) : (passes += 1) {
            var progress = false;
            for (0..n) |i| {
                if (self.resolved[i]) continue;
                const p = nodes[i].parent;
                if (p >= n or !self.resolved[@intCast(p)]) continue;
                self.matrices[i] = math3d.multiply(self.matrices[@intCast(p)], nodes[i].transform.toMat4());
                self.resolved[i] = true;
                done += 1;
                progress = true;
            }
            if (!progress) break; // cycle: keep the local matrices, stay finite
        }
        return done;
    }

    pub fn worldMatrix(self: *const Resolver, index: usize) Mat4 {
        return self.matrices[index];
    }

    /// Transforms a point from node-local space into world space.
    pub fn worldPoint(self: *const Resolver, index: usize, point: Vec3) Vec3 {
        return math3d.transformPoint(self.matrices[index], point);
    }

    /// A parented camera's view-projection. The camera's own `position` and
    /// `rotation` fields describe a ROOT camera; when it is attached to a
    /// node, the resolver's world matrix is authoritative instead.
    pub fn viewProjection(self: *const Resolver, camera: *const Camera3D, node_index: usize) Mat4 {
        const world = self.matrices[node_index];
        const view = math3d.invert(world) orelse return Mat4.identity;
        return math3d.multiply(camera.projectionMatrix(), view);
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

test "world matrices compose parent-first and child-first input alike" {
    var r = try Resolver.init(testing.allocator, 3);
    defer r.deinit();

    const local = Transform3D{ .position = .{ .x = 5, .y = 0, .z = 0 } };
    const nodes = [_]Node{
        // Deliberately reversed: child before parent before grandparent.
        .{ .transform = .{ .position = .{ .x = 0, .y = 3, .z = 0 } }, .parent = 1 },
        .{ .transform = local, .parent = 2 },
        .{ .transform = .{}, .parent = no_parent },
    };
    try testing.expectEqual(@as(usize, 3), r.resolve(&nodes));
    try testing.expect(closeVec(r.worldPoint(0, Vec3.zero), .{ .x = 5, .y = 3, .z = 0 }));
    try testing.expect(closeVec(r.worldPoint(1, Vec3.zero), .{ .x = 5, .y = 0, .z = 0 }));

    // Scale in the parent and a rotation in the child must compose in that
    // order — the same TRS contract `math3d.trs` pins.
    const scaled = [_]Node{
        .{ .transform = .{ .scale = .{ .x = 2, .y = 2, .z = 2 } }, .parent = no_parent },
        .{ .transform = .{ .position = .{ .x = 1, .y = 0, .z = 0 } }, .parent = 0 },
    };
    try testing.expectEqual(@as(usize, 2), r.resolve(&scaled));
    try testing.expect(closeVec(r.worldPoint(1, Vec3.zero), .{ .x = 2, .y = 0, .z = 0 }));
}

test "a cycle keeps local matrices and terminates" {
    var r = try Resolver.init(testing.allocator, 2);
    defer r.deinit();
    const nodes = [_]Node{
        .{ .transform = .{ .position = .{ .x = 1, .y = 0, .z = 0 } }, .parent = 1 },
        .{ .transform = .{ .position = .{ .x = 0, .y = 2, .z = 0 } }, .parent = 0 },
    };
    try testing.expectEqual(@as(usize, 0), r.resolve(&nodes));
    try testing.expect(closeVec(r.worldPoint(0, Vec3.zero), .{ .x = 1, .y = 0, .z = 0 }));
    try testing.expect(closeVec(r.worldPoint(1, Vec3.zero), .{ .x = 0, .y = 2, .z = 0 }));
}

test "a parented camera produces the planes a culler can use" {
    var r = try Resolver.init(testing.allocator, 2);
    defer r.deinit();
    const nodes = [_]Node{
        .{ .transform = .{ .position = .{ .x = 0, .y = 0, .z = 10 } }, .parent = no_parent },
        .{ .transform = .{}, .parent = 0 },
    };
    _ = r.resolve(&nodes);

    var cam = Camera3D{};
    cam.setPerspective(@as(f32, std.math.pi) / 2, 1, 0.1, 100);
    const vp = r.viewProjection(&cam, 1);
    const culler = frustum.Culler.init(vp);
    try testing.expect(culler.containsSphere(Vec3.zero, 1));
    try testing.expect(!culler.containsSphere(.{ .x = 0, .y = 0, .z = 100 }, 1));
    // Moving the PARENT moves what the camera sees — the whole point of
    // resolving the world matrix instead of using the camera's local fields.
    const moved = [_]Node{
        .{ .transform = .{ .position = .{ .x = 100, .y = 0, .z = 10 } }, .parent = no_parent },
        .{ .transform = .{}, .parent = 0 },
    };
    _ = r.resolve(&moved);
    const moved_culler = frustum.Culler.init(r.viewProjection(&cam, 1));
    try testing.expect(!moved_culler.containsSphere(Vec3.zero, 1));
    try testing.expect(moved_culler.containsSphere(.{ .x = 100, .y = 0, .z = 0 }, 1));
}
