//! `Streamable` — per-entity streaming policy (the entity-streaming milestone).
//!
//! It is authoring data, not runtime state. The residency a manager decides
//! (resident / dormant / streamed out) lives in the manager, because it is a
//! function of the camera and saving it into a scene would make a saved file
//! depend on where the player happened to be standing when it was saved.
//!
//! The class is the one decision that changes semantics:
//! - `streamed` entities may be despawned and re-instantiated from a ZSON
//!   snapshot. They keep no runtime state across the gap.
//! - `persistent` entities are never despawned. Off-camera they go dormant:
//!   hidden from the sprite pass and ticked at a low cadence.
//!
//! A scripted entity that owns runtime state must be persistent: a Lua
//! instance's table cannot be restored from a component snapshot. The runtime
//! applies that rule when it registers entities, and an explicit `streamed`
//! class on a scripted entity is how a developer says "I know, rebuild me".

const std = @import("std");

pub const StreamClass = enum(u8) {
    streamed = 0,
    persistent = 1,
};

pub const Streamable = struct {
    class: StreamClass = .streamed,
    /// Pinned entities are never streamed out and never go dormant. The player,
    /// a quest target, an object held in hand.
    pinned: bool = false,
    /// Off-camera tick rate for this entity, Hz. 0 = the project default.
    /// Only meaningful for `persistent`.
    dormant_hz: f32 = 0,
};

const testing = std.testing;

test "Streamable is plain data with defaults that mean 'stream me'" {
    const s = Streamable{};
    try testing.expectEqual(StreamClass.streamed, s.class);
    try testing.expect(!s.pinned);
    try testing.expectEqual(@as(f32, 0), s.dormant_hz);
}
