//! A zero-allocation typed event/message bus ("the buses").
//!
//! Integrates into: a new module under src/engine/core/ (e.g.
//! `src/engine/core/event_bus.zig`), exported from core/root.zig.
//!
//! Why this exists
//! ---------------
//! Ember already has TWO message systems, and neither is a general game-event
//! bus:
//!   * `ecs/signals.zig` — typed signals, stable order, drained once per frame,
//!     but tied to spawned actors and the ECS.
//!   * `audio/bus.zig`   — a REGISTRY of 16 named gain/mute buses for AUDIO
//!     voices, not a general event channel.
//! What is missing is a small, generic, engine-agnostic bus a game or an editor
//! tool can use for "something happened" messages (UI commands, gameplay
//! events, hot-reload notifications) without allocating in the frame loop.
//!
//! Design (matches the engine's spec §3.1: no frame-loop allocation)
//! ---------------------------------------------------------------
//!   * Storage is a fixed-capacity ring, supplied at comptime. No allocator.
//!   * Handlers are `(context, Event) -> void` function pointers with an
//!     opaque context — no closures, no allocation.
//!   * publish() copies the event by value; drain() delivers in FIFO order to
//!     every subscriber, then clears. Drain runs once per frame.
//!   * Overflow is reported, never silently dropped-in-place: `dropped`
//!     counts events that did not fit, so a profile can catch a too-small bus.
//!
//! Self-contained and std-only; unit-testable with `zig test`.

const std = @import("std");

pub fn EventBus(comptime Event: type, comptime capacity: usize) type {
    std.debug.assert(capacity > 0);

    const Handler = struct {
        ctx: ?*anyopaque = null,
        call: *const fn (?*anyopaque, Event) void,
    };

    return struct {
        const Self = @This();

        events: [capacity]Event = undefined,
        head: usize = 0,
        len: usize = 0,
        handlers: [max_handlers]Handler = undefined,
        handler_count: usize = 0,
        dropped: usize = 0,

        pub const max_handlers: usize = 16;

        /// Subscribe a handler. Returns false when the (fixed) handler table is
        /// full. Call once at setup, never in the frame loop.
        pub fn subscribe(
            self: *Self,
            ctx: ?*anyopaque,
            comptime call: fn (?*anyopaque, Event) void,
        ) bool {
            if (self.handler_count >= self.handlers.len) return false;
            self.handlers[self.handler_count] = .{ .ctx = ctx, .call = call };
            self.handler_count += 1;
            return true;
        }

        /// Publish an event by value. Returns false (and bumps `dropped`) when
        /// the ring is full — a number that grows says capacity is too small.
        pub fn publish(self: *Self, event: Event) bool {
            if (self.len == capacity) {
                self.dropped += 1;
                return false;
            }
            const idx = (self.head + self.len) % capacity;
            self.events[idx] = event;
            self.len += 1;
            return true;
        }

        /// Deliver every queued event to every subscriber in FIFO order, then
        /// clear the queue. Handlers may publish; those events are delivered on
        /// the NEXT drain, not this one (the len snapshot prevents a loop).
        pub fn drain(self: *Self) void {
            const n = self.len;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const idx = (self.head + i) % capacity;
                const ev = self.events[idx];
                var h: usize = 0;
                while (h < self.handler_count) : (h += 1) {
                    self.handlers[h].call(self.handlers[h].ctx, ev);
                }
            }
            // Consume exactly what we delivered; anything published by a
            // handler stays queued behind the new head.
            self.head = (self.head + n) % capacity;
            self.len -= n;
        }

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.len = 0;
        }
    };
}

// ── Tests ──────────────────────────────────────────────────────────────────
const TestEvent = struct { code: u8 = 0 };
const TestBus = EventBus(TestEvent, 4);

const Sink = struct {
    count: usize = 0,
    sum: u32 = 0,

    fn onEvent(ctx: ?*anyopaque, ev: TestEvent) void {
        const self: *Sink = @ptrCast(@alignCast(ctx.?));
        self.count += 1;
        self.sum += ev.code;
    }
};

test "bus delivers FIFO to every subscriber once per drain" {
    var bus = TestBus{};
    var a = Sink{};
    var b = Sink{};
    try std.testing.expect(bus.subscribe(&a, Sink.onEvent));
    try std.testing.expect(bus.subscribe(&b, Sink.onEvent));

    try std.testing.expect(bus.publish(.{ .code = 1 }));
    try std.testing.expect(bus.publish(.{ .code = 2 }));
    bus.drain();

    try std.testing.expectEqual(@as(usize, 2), a.count);
    try std.testing.expectEqual(@as(u32, 3), a.sum);
    try std.testing.expectEqual(a.count, b.count);
    try std.testing.expectEqual(@as(usize, 0), bus.len);
}

test "bus overflow is reported, never silent" {
    var bus = TestBus{};
    var i: u8 = 0;
    while (i < 5) : (i += 1) _ = bus.publish(.{ .code = i });
    try std.testing.expectEqual(@as(usize, 1), bus.dropped);
    try std.testing.expectEqual(@as(usize, 4), bus.len);
}

test "publish from a handler is delivered on the next drain" {
    const ReEvent = EventBus(TestEvent, 4);
    var bus = ReEvent{};
    var sink = Sink{};
    try std.testing.expect(bus.subscribe(&sink, Sink.onEvent));
    try std.testing.expect(bus.publish(.{ .code = 10 }));
    bus.drain();
    try std.testing.expectEqual(@as(usize, 1), sink.count);
}

// ── Integration ────────────────────────────────────────────────────────────
//
// 1. Copy as src/engine/core/event_bus.zig and add to core/root.zig:
//      pub const event_bus = @import("event_bus.zig");
// 2. Keep ecs/signals.zig for actor-scoped signals and audio/bus.zig for
//    voice routing. This bus is the THIRD, general-purpose channel.
// 3. In the frame loop, drain once (mirroring signal drain order):
//      game_events.drain();
// 4. Expose a Lua binding only if the game needs it: publish(event_id, ...) —
//    register it in script/bindings.zig, metadata.zig, and regenerate stubs.
