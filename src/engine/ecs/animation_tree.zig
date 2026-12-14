//! `animation_tree` — AnimationTree evaluation (M13 completion, F9 of
//! `PLAN_EDITOR_SHADERS_BLUEPRINTS.md`): a named tree that each fixed step
//! drives the sibling `AnimationPlayer`.
//!
//! Two root modes, composable the Godot way:
//! - **Blend1D** — one float parameter, sorted `(value, clip)` points;
//!   evaluation crossfades between the two surrounding clips by the
//!   parameter's position in the segment.
//! - **State machine** — states (each a clip, or its own Blend1D), transitions
//!   by named events (`tree.fire`) plus automatic `finished` transitions
//!   when the current clip ends. This is how a oneshot attack works: a state
//!   whose clip ends falls back via its `finished` transition.
//!
//! The tree never touches Transform/Sprite itself: it only writes the
//! player's clip/blend fields, and the existing `animation.System` update
//! does the mixing (value tracks, sprite UVs, method events, queues) — so
//! trees compose with root motion and method tracks for free.
//!
//! Definitions are built through the registry (Lua `tree.*` bindings), the
//! same shape as `script/statemachine.zig`: trees are engine-side objects,
//! the component carries only the id.

const std = @import("std");
const components = @import("components.zig");

pub const Error = error{ OutOfMemory, InvalidTree };

pub const Point = struct {
    value: f32,
    clip_id: u32,
};

pub const State = struct {
    id: u32,
    name: []u8,
    clip_id: u32 = 0,
    blend_param: ?[]u8 = null,
    points: []Point = &.{},
};

pub const Transition = struct {
    from: u32,
    event: []u8,
    to: u32,
};

pub const RootMode = enum { blend1d, states };

pub const Tree = struct {
    root: RootMode = .blend1d,
    param_name: []u8 = &.{},
    points: []Point = &.{},
    states: []State = &.{},
    transitions: []Transition = &.{},
    current_state: u32 = 0,
    initial_state: u32 = 0,
    params: std.StringHashMap(f32),
    pending_event: ?[]u8 = null,
};

pub const Registry = struct {
    allocator: std.mem.Allocator,
    trees: std.ArrayList(*Tree) = .empty,

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Registry) void {
        for (self.trees.items) |tree| {
            self.allocator.free(tree.param_name);
            if (tree.points.len > 0) self.allocator.free(tree.points);
            for (tree.states) |*state| {
                self.allocator.free(state.name);
                if (state.blend_param) |bp| self.allocator.free(bp);
                if (state.points.len > 0) self.allocator.free(state.points);
            }
            if (tree.states.len > 0) self.allocator.free(tree.states);
            for (tree.transitions) |*tr| self.allocator.free(tr.event);
            if (tree.transitions.len > 0) self.allocator.free(tree.transitions);
            if (tree.pending_event) |pending| self.allocator.free(pending);
            var params_it = tree.params.iterator();
            while (params_it.next()) |entry| self.allocator.free(entry.key_ptr.*);
            tree.params.deinit();
            self.allocator.destroy(tree);
        }
        self.trees.deinit(self.allocator);
    }

    /// Creates an empty tree (Blend1D root, no points). Ids start at 1;
    /// 0 is "no tree" so a default component never evaluates.
    pub fn create(self: *Registry) Error!u32 {
        const tree = try self.allocator.create(Tree);
        tree.* = .{ .params = std.StringHashMap(f32).init(self.allocator) };
        try self.trees.append(self.allocator, tree);
        return @intCast(self.trees.items.len);
    }

    pub fn get(self: *Registry, id: u32) ?*Tree {
        if (id == 0 or id > self.trees.items.len) return null;
        return self.trees.items[id - 1];
    }

    pub fn setRootBlend(self: *Registry, id: u32, param: []const u8) Error!bool {
        const tree = self.get(id) orelse return false;
        const copy = try self.allocator.dupe(u8, param);
        if (tree.param_name.len > 0) self.allocator.free(tree.param_name);
        tree.param_name = copy;
        tree.root = .blend1d;
        return true;
    }

    pub fn setRootStates(self: *Registry, id: u32) Error!bool {
        const tree = self.get(id) orelse return false;
        tree.root = .states;
        return true;
    }

    fn insertPoint(self: *Registry, points: *[]Point, value: f32, clip_id: u32) Error!void {
        var list: std.ArrayList(Point) = .empty;
        defer list.deinit(self.allocator);
        try list.appendSlice(self.allocator, points.*);
        var at: usize = 0;
        while (at < list.items.len and list.items[at].value < value) : (at += 1) {}
        // Re-adding a value replaces its clip (last write wins, like a DAW).
        if (at < list.items.len and list.items[at].value == value) {
            list.items[at].clip_id = clip_id;
        } else {
            try list.insert(self.allocator, at, .{ .value = value, .clip_id = clip_id });
        }
        const owned = try list.toOwnedSlice(self.allocator);
        if (points.*.len > 0) self.allocator.free(points.*);
        points.* = owned;
    }

    pub fn addPoint(self: *Registry, id: u32, value: f32, clip_id: u32) Error!bool {
        const tree = self.get(id) orelse return false;
        try self.insertPoint(&tree.points, value, clip_id);
        return true;
    }

    pub fn addState(self: *Registry, id: u32, name: []const u8, clip_id: u32) Error!u32 {
        const tree = self.get(id) orelse return error.InvalidTree;
        var states: std.ArrayList(State) = .empty;
        defer states.deinit(self.allocator);
        try states.appendSlice(self.allocator, tree.states);
        const state_id: u32 = @intCast(states.items.len + 1);
        try states.append(self.allocator, .{
            .id = state_id,
            .name = try self.allocator.dupe(u8, name),
            .clip_id = clip_id,
        });
        const owned = try states.toOwnedSlice(self.allocator);
        if (tree.states.len > 0) self.allocator.free(tree.states);
        tree.states = owned;
        if (tree.initial_state == 0) {
            tree.initial_state = state_id;
            tree.current_state = state_id;
        }
        return state_id;
    }

    pub fn setStateBlend(self: *Registry, id: u32, state_id: u32, param: []const u8) Error!bool {
        const tree = self.get(id) orelse return false;
        const state = findState(tree, state_id) orelse return false;
        const copy = try self.allocator.dupe(u8, param);
        if (state.blend_param) |old| self.allocator.free(old);
        state.blend_param = copy;
        return true;
    }

    pub fn addStatePoint(self: *Registry, id: u32, state_id: u32, value: f32, clip_id: u32) Error!bool {
        const tree = self.get(id) orelse return false;
        const state = findState(tree, state_id) orelse return false;
        try self.insertPoint(&state.points, value, clip_id);
        return true;
    }

    pub fn addTransition(self: *Registry, id: u32, from: u32, event: []const u8, to: u32) Error!bool {
        const tree = self.get(id) orelse return false;
        if (findState(tree, from) == null or findState(tree, to) == null) return false;
        var transitions: std.ArrayList(Transition) = .empty;
        defer transitions.deinit(self.allocator);
        try transitions.appendSlice(self.allocator, tree.transitions);
        try transitions.append(self.allocator, .{
            .from = from,
            .event = try self.allocator.dupe(u8, event),
            .to = to,
        });
        const owned = try transitions.toOwnedSlice(self.allocator);
        if (tree.transitions.len > 0) self.allocator.free(tree.transitions);
        tree.transitions = owned;
        return true;
    }

    pub fn setInitial(self: *Registry, id: u32, state_id: u32) bool {
        const tree = self.get(id) orelse return false;
        if (findState(tree, state_id) == null) return false;
        tree.initial_state = state_id;
        tree.current_state = state_id;
        return true;
    }

    pub fn setParam(self: *Registry, id: u32, name: []const u8, value: f32) Error!bool {
        const tree = self.get(id) orelse return false;
        const existing = tree.params.getKey(name);
        if (existing) |key| {
            try tree.params.put(key, value);
        } else {
            const copy = try self.allocator.dupe(u8, name);
            tree.params.put(copy, value) catch |err| {
                self.allocator.free(copy);
                return err;
            };
        }
        return true;
    }

    pub fn getParam(self: *Registry, id: u32, name: []const u8) f32 {
        const tree = self.get(id) orelse return 0;
        return tree.params.get(name) orelse 0;
    }

    /// Queues an event for the state machine; the next `evaluate` consumes
    /// it (one transition per step, in call order would need a queue — the
    /// v1 contract is one pending event, last fire wins before the step).
    pub fn fire(self: *Registry, id: u32, event: []const u8) Error!bool {
        const tree = self.get(id) orelse return false;
        if (tree.pending_event) |old| self.allocator.free(old);
        tree.pending_event = try self.allocator.dupe(u8, event);
        return true;
    }

    pub fn currentStateName(self: *Registry, id: u32) []const u8 {
        const tree = self.get(id) orelse return "";
        const state = findState(tree, tree.current_state) orelse return "";
        return state.name;
    }
};

fn findState(tree: *Tree, id: u32) ?*State {
    for (tree.states) |*state| {
        if (state.id == id) return state;
    }
    return null;
}

/// Direct clip switch with a short crossfade (state changes). Same clip is
/// a no-op so a blend state re-evaluating every step never restarts itself.
fn playWithFade(player: *components.AnimationPlayer, clip_id: u32, fade: f32) void {
    if (clip_id == 0 or player.clip_id == clip_id) return;
    // From nothing playing there is nothing to fade from (and the player
    // update skips clip_id == 0 entirely), so start directly.
    if (player.clip_id == 0) {
        playDirect(player, clip_id);
        return;
    }
    if (player.next_clip_id == clip_id and player.blend_remaining > 0) return;
    player.next_clip_id = clip_id;
    player.next_time = 0;
    player.blend_duration = fade;
    player.blend_remaining = fade;
}

fn playDirect(player: *components.AnimationPlayer, clip_id: u32) void {
    if (clip_id == 0 or player.clip_id == clip_id) return;
    player.clip_id = clip_id;
    player.time = 0;
    player.next_clip_id = 0;
    player.blend_remaining = 0;
    player.blend_duration = 0;
}

/// Drives the player's crossfade to an exact weight (Blend1D): clip A under,
/// clip B over, weight `w` toward B. `blend_duration` is pinned to 1s so
/// `blend_remaining = 1 - w` reads as the weight directly in the mixer.
fn driveBlend(player: *components.AnimationPlayer, a: u32, b: u32, w: f32) void {
    if (w <= 0) {
        playDirect(player, a);
        return;
    }
    if (w >= 1) {
        playDirect(player, b);
        return;
    }
    if (player.clip_id != a) {
        player.clip_id = a;
        player.time = 0;
    }
    if (player.next_clip_id != b) {
        player.next_clip_id = b;
        player.next_time = player.time;
    }
    player.blend_duration = 1.0;
    player.blend_remaining = 1.0 - w;
}

fn applyBlend(tree: *Tree, player: *components.AnimationPlayer, param: []const u8, points: []const Point) void {
    if (points.len == 0) return;
    const v = tree.params.get(param) orelse 0;
    if (points.len == 1 or v <= points[0].value) {
        playDirect(player, points[0].clip_id);
        return;
    }
    const last = points[points.len - 1];
    if (v >= last.value) {
        playDirect(player, last.clip_id);
        return;
    }
    var idx: usize = 0;
    while (idx + 1 < points.len and v >= points[idx + 1].value) : (idx += 1) {}
    const p0 = points[idx];
    const p1 = points[idx + 1];
    const span = p1.value - p0.value;
    const w = if (span > 0) std.math.clamp((v - p0.value) / span, 0, 1) else 0;
    driveBlend(player, p0.clip_id, p1.clip_id, w);
}

/// Evaluates one tree into its player's playback fields. Called by the
/// animation system before the player's own update each fixed step.
pub fn evaluate(registry: *Registry, tree_id: u32, player: *components.AnimationPlayer) void {
    const tree = registry.get(tree_id) orelse return;
    switch (tree.root) {
        .blend1d => applyBlend(tree, player, tree.param_name, tree.points),
        .states => {
            if (tree.current_state == 0) tree.current_state = tree.initial_state;
            // Automatic finished transitions first (oneshot fallbacks).
            if (player.state == 3) {
                for (tree.transitions) |*tr| {
                    if (tr.from == tree.current_state and std.mem.eql(u8, tr.event, "finished")) {
                        tree.current_state = tr.to;
                        break;
                    }
                }
            }
            if (tree.pending_event) |event| {
                defer {
                    registry.allocator.free(event);
                    tree.pending_event = null;
                }
                for (tree.transitions) |*tr| {
                    if (tr.from == tree.current_state and std.mem.eql(u8, tr.event, event)) {
                        tree.current_state = tr.to;
                        break;
                    }
                }
            }
            const state = findState(tree, tree.current_state) orelse return;
            if (state.points.len > 0 and state.blend_param != null) {
                applyBlend(tree, player, state.blend_param.?, state.points);
            } else {
                playWithFade(player, state.clip_id, 0.12);
            }
        },
    }
}

const testing = std.testing;

test "blend1d drives clip, next clip and the exact crossfade weight" {
    var reg = Registry.init(testing.allocator);
    defer reg.deinit();
    const id = try reg.create();
    try testing.expect(try reg.setRootBlend(id, "speed"));
    try testing.expect(try reg.addPoint(id, 0, 10));
    try testing.expect(try reg.addPoint(id, 1, 20));
    try testing.expect(try reg.addPoint(id, 2, 30));
    try testing.expect(try reg.setParam(id, "speed", 0.25));

    var player = components.AnimationPlayer{};
    evaluate(&reg, id, &player);
    try testing.expectEqual(@as(u32, 10), player.clip_id);
    try testing.expectEqual(@as(u32, 20), player.next_clip_id);
    try testing.expectApproxEqAbs(@as(f32, 0.75), player.blend_remaining, 0.0001);

    try testing.expect(try reg.setParam(id, "speed", 1.5));
    evaluate(&reg, id, &player);
    try testing.expectEqual(@as(u32, 20), player.clip_id);
    try testing.expectEqual(@as(u32, 30), player.next_clip_id);
    try testing.expectApproxEqAbs(@as(f32, 0.5), player.blend_remaining, 0.0001);

    try testing.expect(try reg.setParam(id, "speed", 99));
    evaluate(&reg, id, &player);
    try testing.expectEqual(@as(u32, 30), player.clip_id);
    try testing.expectEqual(@as(u32, 0), player.next_clip_id);
}

test "state machine: fired events and finished transitions move the clip" {
    var reg = Registry.init(testing.allocator);
    defer reg.deinit();
    const id = try reg.create();
    try testing.expect(try reg.setRootStates(id));
    const idle = try reg.addState(id, "idle", 10);
    const run = try reg.addState(id, "run", 20);
    const attack = try reg.addState(id, "attack", 30);
    try testing.expect(try reg.addTransition(id, idle, "move", run));
    try testing.expect(try reg.addTransition(id, run, "attack", attack));
    try testing.expect(try reg.addTransition(id, attack, "finished", run));

    var player = components.AnimationPlayer{};
    evaluate(&reg, id, &player);
    try testing.expectEqual(@as(u32, 10), player.clip_id);

    try testing.expect(try reg.fire(id, "move"));
    evaluate(&reg, id, &player);
    try testing.expectEqual(@as(u32, 20), player.next_clip_id); // crossfading to run

    try testing.expect(try reg.fire(id, "attack"));
    player.state = 3; // pretend run finished this tick (no finished tr from run)
    evaluate(&reg, id, &player);
    try testing.expectEqual(@as(u32, 30), player.next_clip_id);

    player.state = 3; // attack finished -> automatic fallback to run
    evaluate(&reg, id, &player);
    try testing.expectEqual(@as(u32, 20), player.next_clip_id);
    try testing.expectEqualStrings("run", reg.currentStateName(id));
}

test "per-state blend1d drives weights inside a state" {
    var reg = Registry.init(testing.allocator);
    defer reg.deinit();
    const id = try reg.create();
    try testing.expect(try reg.setRootStates(id));
    const loco = try reg.addState(id, "loco", 0);
    try testing.expect(try reg.setStateBlend(id, loco, "speed"));
    try testing.expect(try reg.addStatePoint(id, loco, 0, 10));
    try testing.expect(try reg.addStatePoint(id, loco, 1, 20));
    try testing.expect(try reg.setParam(id, "speed", 0.5));

    var player = components.AnimationPlayer{};
    evaluate(&reg, id, &player);
    try testing.expectEqual(@as(u32, 10), player.clip_id);
    try testing.expectEqual(@as(u32, 20), player.next_clip_id);
    try testing.expectApproxEqAbs(@as(f32, 0.5), player.blend_remaining, 0.0001);
}
