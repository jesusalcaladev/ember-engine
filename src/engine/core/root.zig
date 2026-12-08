//! `engine.core` — engine foundations (no native dependencies).
//!
//! Everything here is purely testable and follows spec.md:
//! zero allocations in the frame loop (arena), free logging, fixed timestep.

pub const log = @import("log.zig");
pub const time = @import("time.zig");
pub const arena = @import("arena.zig");
/// Persistent real-thread job pool, boot-created and frame-fenced.
pub const jobs = @import("jobs.zig");
pub const tracker = @import("tracker.zig");
pub const profiler = @import("profiler.zig");
pub const sampler = @import("sampler.zig");
pub const json = @import("json.zig");
pub const budget = @import("budget.zig");
pub const trace = @import("trace.zig");
pub const report = @import("report.zig");
pub const loop = @import("loop.zig");
pub const math = @import("math.zig");
/// 3D-ready primitives (Vec3, Quat, Aabb3, Ray3, frustum + full Mat4 ops).
/// They stay separate from the 2D `math` so the renderer's hot path and the
/// `.zson` component ids are untouched — the 3D door is open, not walked through.
pub const math3d = @import("math3d.zig");
pub const random = @import("random.zig");
pub const noise = @import("noise.zig");
pub const global_noise = @import("global_noise.zig");
/// General-purpose, zero-allocation typed event bus. `ecs/signals.zig` stays
/// the actor-scoped channel and `audio/bus.zig` the voice router; this one is
/// for "something happened" messages a game or tool publishes once a frame.
pub const event_bus = @import("event_bus.zig");

/// Reads a whole (small) file into `buf`. Fixed-buffer, no allocation: the
/// CI gate uses it to read a report.json.
pub const readFileToBuf = json.readWholeFile;

test {
    @import("std").testing.refAllDecls(@This());
}
