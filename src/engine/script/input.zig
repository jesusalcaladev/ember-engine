//! Action-based input for Lua (ROADMAP M3: "action-based Input API for Lua").
//!
//! Gameplay must never read a physical key: it reads a named *action*
//! ("move_left", "jump"). The mapping action → key lives in the engine (and,
//! later, in a remappable project file), so rebinding a control never touches a
//! line of Lua, and the same script runs unchanged on keyboard and gamepad.
//!
//! The snapshot is a flat, fixed table the runtime rebuilds once per frame from
//! the platform `Input`. Bindings only read it, so the per-call path is a string
//! compare against a small interned set and an array read — no allocation, no
//! hashing in the common case.
//!
//! Design: actions are interned by name into a fixed pool at setup. The frame
//! path (`pressed`/`down`) is O(actions) with an early length check, which for
//! the handful of actions a 2D game has is cheaper than any hash map and needs
//! no per-frame allocation.

const std = @import("std");

/// Maximum distinct actions the engine tracks. 2D games use a dozen; 64 leaves
/// generous headroom while keeping the whole snapshot compact and the scan
/// trivially branch-predictable.
pub const max_actions = 64;

/// Longest action name (bytes). "move_left" fits with room; this bound lets
/// names live inline, so no action string is ever allocated.
pub const max_name_len = 24;

/// One action's name and its per-frame state. Plain data, no allocation.
const Action = struct {
    name_buf: [max_name_len]u8 = @as([max_name_len]u8, @splat(0)),
    name_len: u8 = 0,
    down: bool = false,
    /// True only on the frame the action went down (edge, no auto-repeat).
    pressed: bool = false,

    fn name(self: *const Action) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// One action's device bindings, already resolved from names to codes. The
/// runtime resolves `project.config` once at boot; this is the shape that
/// crosses into the input snapshot, so `script` does not have to import
/// `project` (which imports `script` through the Lua bindings).
pub const ActionBinding = struct {
    action: []const u8,
    keys: []const i32 = &.{},
    /// XInput-style button indices (`JOY_A` = 0). Empty when the action is
    /// keyboard-only; both device lists are OR-ed for one action.
    joy: []const u8 = &.{},
};

/// The per-frame input snapshot Lua reads. The runtime fills it; bindings only
/// query it. This is `Input` in the roadmap sense — never the raw key array,
/// which stays inside the platform layer (spec §7: nothing leaks into gameplay).
pub const Input = struct {
    actions: [max_actions]Action = @as([max_actions]Action, @splat(Action{})),
    count: u8 = 0,
    /// True while the pointer is over an interactive game-UI widget this frame.
    /// Filled by the runtime from `ecs.ui_system` and read by gameplay so a click
    /// on a button cannot also be a world action (spec M14: "the UI never leaks
    /// input to the world"). Distinct from the action table on purpose: it is a
    /// single boolean about the whole UI, not a named action.
    pointer_over_ui: bool = false,

    /// Clears per-frame edge state. Call once at the start of building the
    /// snapshot (pressed flags are recomputed from the platform edge each frame).
    pub fn beginFrame(self: *Input) void {
        for (self.actions[0..self.count]) |*a| a.pressed = false;
        // Recomputed every frame by the UI system; a stale `true` would wedge
        // world input off after the pointer left the widget.
        self.pointer_over_ui = false;
    }

    /// Interns an action name so it can be driven each frame. Idempotent:
    /// interning the same name twice does not duplicate it. Names longer than
    /// the bound are truncated (a config typo surfaces as a missing binding,
    /// not a crash).
    pub fn define(self: *Input, name: []const u8) void {
        if (self.find(name) != null) return;
        if (self.count >= max_actions) return;
        var a = &self.actions[self.count];
        const n = @min(name.len, max_name_len);
        @memcpy(a.name_buf[0..n], name[0..n]);
        a.name_len = @intCast(n);
        a.down = false;
        a.pressed = false;
        self.count += 1;
    }
    /// Sets an action's held state for this frame. `just_pressed` marks the edge
    /// frame. Unknown actions are ignored (define first).
    pub fn set(self: *Input, name: []const u8, is_down: bool, just_pressed: bool) void {
        const a = self.findMut(name) orelse return;
        a.down = is_down;
        if (just_pressed) a.pressed = true;
    }

    /// True while the action is held.
    pub fn down(self: *const Input, name: []const u8) bool {
        const a = self.find(name) orelse return false;
        return a.down;
    }

    /// True only on the frame the action went down.
    pub fn pressed(self: *const Input, name: []const u8) bool {
        const a = self.find(name) orelse return false;
        return a.pressed;
    }

    /// Signed axis from two opposing actions: -1 when `negative` is held, +1
    /// when `positive` is held, 0 when neither or both. Analog devices can push
    /// this between the extremes later; the 2D keyboard path is ternary.
    pub fn axis(self: *const Input, negative: []const u8, positive: []const u8) f32 {
        const neg = self.down(negative);
        const pos = self.down(positive);
        if (neg == pos) return 0; // neither, or the contradictory both
        return if (pos) 1 else -1;
    }

    /// Drives every action from resolved device bindings, once per frame.
    /// `is_down` / `is_pressed` are callbacks so this helper never names GLFW or
    /// the platform module: the runtime passes `platform.Input` through them.
    /// Two keys on one action are OR-ed — a config that binds `KEY_A` and
    /// `KEY_LEFT` to `move_left` means either key moves left, and `pressed`
    /// fires only on the edge of the frame either one went down.
    pub fn drive(
        self: *Input,
        bindings: anytype,
        is_down: *const fn (key: i32, ctx: *anyopaque) bool,
        is_pressed: *const fn (key: i32, ctx: *anyopaque) bool,
        ctx: *anyopaque,
    ) void {
        self.driveAll(bindings, is_down, is_pressed, null, null, ctx);
    }

    /// The full device path: keyboard codes AND gamepad buttons. The joy
    /// callbacks are optional so headless tests can drive only the keyboard
    /// without inventing a fake pad.
    pub fn driveAll(
        self: *Input,
        bindings: anytype,
        is_down: *const fn (key: i32, ctx: *anyopaque) bool,
        is_pressed: *const fn (key: i32, ctx: *anyopaque) bool,
        joy_down: ?*const fn (button: u8, ctx: *anyopaque) bool,
        joy_pressed: ?*const fn (button: u8, ctx: *anyopaque) bool,
        ctx: *anyopaque,
    ) void {
        for (bindings) |b| {
            var is_down_held = false;
            var is_pressed_now = false;
            for (b.keys) |key| {
                is_down_held = is_down_held or is_down(key, ctx);
                is_pressed_now = is_pressed_now or is_pressed(key, ctx);
            }
            if (joy_down) |joy_is_down| {
                if (joy_pressed) |joy_is_pressed| {
                    for (b.joy) |button| {
                        is_down_held = is_down_held or joy_is_down(button, ctx);
                        is_pressed_now = is_pressed_now or joy_is_pressed(button, ctx);
                    }
                }
            }
            self.set(b.action, is_down_held, is_pressed_now);
        }
    }

    /// Clears ONLY the edge flags, keeping held state. Called after each fixed
    /// step: a frame may run several steps, and without this a single key press
    /// would look "just pressed" to every step in the frame — the classic
    /// double-jump on a hitch.
    pub fn clearPressed(self: *Input) void {
        for (self.actions[0..self.count]) |*a| a.pressed = false;
    }

    /// Re-asserts this frame's edges for the variable-step `update`, after the
    /// fixed steps consumed them. The key is still down; only the edge is put
    /// back, so `pressed` means the same thing to both kinds of script.
    pub fn restoreEdges(
        self: *Input,
        bindings: anytype,
        is_pressed: *const fn (key: i32, ctx: *anyopaque) bool,
        joy_pressed: ?*const fn (button: u8, ctx: *anyopaque) bool,
        ctx: *anyopaque,
    ) void {
        for (bindings) |b| {
            var hit = false;
            for (b.keys) |key| {
                if (is_pressed(key, ctx)) {
                    hit = true;
                    break;
                }
            }
            if (!hit and joy_pressed != null) {
                for (b.joy) |button| {
                    if (joy_pressed.?(button, ctx)) {
                        hit = true;
                        break;
                    }
                }
            }
            if (hit) {
                if (self.findMut(b.action)) |a| a.pressed = true;
            }
        }
    }

    /// Sets the UI capture flag for this frame. The runtime owns the call; the
    /// engine's UI system produces the value.
    pub fn setPointerOverUi(self: *Input, over: bool) void {
        self.pointer_over_ui = over;
    }

    /// True while the pointer sits over an interactive game-UI widget. Gameplay
    /// checks this before acting on a click so the UI consumes it first.
    pub fn pointerOverUi(self: *const Input) bool {
        return self.pointer_over_ui;
    }

    fn find(self: *const Input, name: []const u8) ?*const Action {
        for (self.actions[0..self.count]) |*a| {
            if (a.name_len == name.len and std.mem.eql(u8, a.name(), name)) return a;
        }
        return null;
    }

    fn findMut(self: *Input, name: []const u8) ?*Action {
        for (self.actions[0..self.count]) |*a| {
            if (a.name_len == name.len and std.mem.eql(u8, a.name(), name)) return a;
        }
        return null;
    }
};

// ── Tests ────────────────────────────────────────────────────────────────────

test "define is idempotent and set drives down/pressed" {
    var input = Input{};
    input.beginFrame();
    input.define("move_left");
    input.define("move_left"); // no duplicate
    try std.testing.expectEqual(@as(u8, 1), input.count);

    input.set("move_left", true, true);
    try std.testing.expect(input.down("move_left"));
    try std.testing.expect(input.pressed("move_left"));

    // Next frame: held but no longer an edge.
    input.beginFrame();
    try std.testing.expect(input.down("move_left"));
    try std.testing.expect(!input.pressed("move_left"));
}

test "axis is -1/0/+1 and 0 when both or neither" {
    var input = Input{};
    input.define("left");
    input.define("right");
    try std.testing.expectEqual(@as(f32, 0), input.axis("left", "right"));

    input.set("right", true, false);
    try std.testing.expectEqual(@as(f32, 1), input.axis("left", "right"));

    input.set("left", true, false);
    try std.testing.expectEqual(@as(f32, 0), input.axis("left", "right")); // both held

    input.set("right", false, false);
    try std.testing.expectEqual(@as(f32, -1), input.axis("left", "right"));
}

test "unknown actions are inert, not crashes" {
    var input = Input{};
    input.set("nope", true, true); // never defined: ignored
    try std.testing.expect(!input.down("nope"));
    try std.testing.expect(!input.pressed("nope"));
    try std.testing.expectEqual(@as(f32, 0), input.axis("a", "b"));
}

test "pointer_over_ui is set per frame and cleared by beginFrame" {
    var input = Input{};
    try std.testing.expect(!input.pointerOverUi());
    input.setPointerOverUi(true);
    try std.testing.expect(input.pointerOverUi());
    // The next frame recomputes it; a stale true must not survive.
    input.beginFrame();
    try std.testing.expect(!input.pointerOverUi());
}

// ── Resolved bindings → action snapshot ──────────────────────────────────────
//
// The runtime resolves names to codes once and calls `drive` every frame. These
// tests stand in for the raw key array so the OR of two keys, and the edge
// semantics of `pressed`, are checked without a window or a GLFW callback.

const testing = std.testing;

const FakeKeys = struct {
    held: [8]bool = @as([8]bool, @splat(false)),
    edge: [8]bool = @as([8]bool, @splat(false)),
    joy: [4]bool = @as([4]bool, @splat(false)),
    joy_edge: [4]bool = @as([4]bool, @splat(false)),

    fn isDown(key: i32, ctx: *anyopaque) bool {
        const f: *FakeKeys = @ptrCast(@alignCast(ctx));
        const k: usize = @intCast(key);
        return k < f.held.len and f.held[k];
    }
    fn isPressed(key: i32, ctx: *anyopaque) bool {
        const f: *FakeKeys = @ptrCast(@alignCast(ctx));
        const k: usize = @intCast(key);
        return k < f.edge.len and f.edge[k];
    }
    fn joyDown(button: u8, ctx: *anyopaque) bool {
        const f: *FakeKeys = @ptrCast(@alignCast(ctx));
        const b: usize = button;
        return b < f.joy.len and f.joy[b];
    }
    fn joyPressed(button: u8, ctx: *anyopaque) bool {
        const f: *FakeKeys = @ptrCast(@alignCast(ctx));
        const b: usize = button;
        return b < f.joy_edge.len and f.joy_edge[b];
    }
};

test "drive turns two keys on one action into one held action and one edge" {
    var input = Input{};
    input.define("move_left");
    const bindings = [_]ActionBinding{.{ .action = "move_left", .keys = &.{ 0, 1 } }};
    var keys = FakeKeys{};

    keys.held[1] = true; // the SECOND configured key is held
    input.beginFrame();
    input.drive(&bindings, FakeKeys.isDown, FakeKeys.isPressed, &keys);
    try testing.expect(input.down("move_left"));
    try testing.expect(!input.pressed("move_left")); // no edge this frame

    keys.edge[0] = true; // the FIRST key went down this frame
    input.beginFrame();
    input.drive(&bindings, FakeKeys.isDown, FakeKeys.isPressed, &keys);
    try testing.expect(input.down("move_left"));
    try testing.expect(input.pressed("move_left"));

    keys.edge[0] = false; // the platform clears its edge at endFrame()
    input.beginFrame();
    input.drive(&bindings, FakeKeys.isDown, FakeKeys.isPressed, &keys);
    try testing.expect(input.down("move_left"));
    try testing.expect(!input.pressed("move_left")); // edge did not repeat
}

test "edges survive one fixed step, then come back for the frame update" {
    var input = Input{};
    input.define("jump");
    const bindings = [_]ActionBinding{.{ .action = "jump", .keys = &.{1} }};
    var keys = FakeKeys{};
    keys.held[1] = true;
    keys.edge[1] = true;

    input.beginFrame();
    input.drive(&bindings, FakeKeys.isDown, FakeKeys.isPressed, &keys);
    try testing.expect(input.pressed("jump")); // first fixed step sees it

    input.clearPressed(); // consumed by that step
    try testing.expect(input.down("jump"));
    try testing.expect(!input.pressed("jump")); // later steps do NOT

    input.restoreEdges(&bindings, FakeKeys.isPressed, null, &keys);
    try testing.expect(input.pressed("jump")); // variable update still sees it
}

test "a gamepad button drives the same action as a configured key" {
    var input = Input{};
    input.define("attack");
    const bindings = [_]ActionBinding{.{ .action = "attack", .keys = &.{1}, .joy = &.{0} }};
    var keys = FakeKeys{};
    keys.joy[0] = true;
    keys.joy_edge[0] = true;

    input.beginFrame();
    input.driveAll(&bindings, FakeKeys.isDown, FakeKeys.isPressed, FakeKeys.joyDown, FakeKeys.joyPressed, &keys);
    try testing.expect(input.down("attack"));
    try testing.expect(input.pressed("attack"));

    input.clearPressed();
    try testing.expect(!input.pressed("attack"));
    input.restoreEdges(&bindings, FakeKeys.isPressed, FakeKeys.joyPressed, &keys);
    try testing.expect(input.pressed("attack"));
}

test "drive ignores bindings for actions that were never defined" {
    var input = Input{};
    const bindings = [_]ActionBinding{.{ .action = "jump", .keys = &.{100} }}; // out of range
    var keys = FakeKeys{};
    keys.held[0] = true;
    input.drive(&bindings, FakeKeys.isDown, FakeKeys.isPressed, &keys);
    try testing.expectEqual(@as(u8, 0), input.count);
}
