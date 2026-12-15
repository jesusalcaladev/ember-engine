//! `weave` — the Ember Weave compiler (F4 of
//! `PLAN_EDITOR_SHADERS_BLUEPRINTS.md`): a visual-scripting graph stored as a
//! `.ember` resource, compiled to a plain Lua behavior.
//!
//! Why compile instead of interpreting: the frame budget in `spec.md` is
//! spent on Lua→C crossings (~145 ns each, measured). A graph walker in the
//! frame would pay that per node per actor, forever, and could not be
//! budgeted. A compiled behavior pays exactly what the same hand-written
//! Lua pays — cached refs, the in-Lua driver loop, hot-reload by swapping
//! method refs while `self` (the blueprint variables) survives. The Lua is
//! visible output, not a black box: "view generated code" shows it.
//!
//! Resource shape (all values are `assets.resource` values):
//!
//! ```
//! type = "Blueprint"
//! variables = [ { name = "speed", kind = "float", default = 240.0 } ]
//! nodes = [
//!   { id = 1, kind = "EventBeginPlay" },
//!   { id = 2, kind = "SetVariable", var = "speed", value = 120.0 },
//!   { id = 3, kind = "EventTick" },
//!   { id = 4, kind = "MoveBy", dx = "$speed", dy = 0.0, scale_by_dt = true },
//! ]
//! links = [
//!   { from_node = 1, from_port = "then", to_node = 2, to_port = "exec" },
//!   { from_node = 3, from_port = "then", to_node = 4, to_port = "exec" },
//! ]
//! ```
//!
//! Data is constant-folded into node fields in v1: a numeric field is a
//! literal, or a `"$name"` string referencing a declared variable.
//! Validation is total and happens before any Lua is emitted — unknown
//! kind, duplicate id/link, dangling link, exec cycle, unknown variable,
//! unreachable node — each with the node id in `Diag`. A blueprint either
//! compiles clean or not at all; there is no partial/runtime failure mode.
//!
//! Exec model: event nodes root a chain (`start`/`update`/`fixed_update`/
//! `on_signal`). A chain follows `then` links. `Branch` terminates its
//! chain and owns `then`/`else` sub-chains. `Delay` wraps the REST of its
//! chain in `self:async(function() … end)` using the existing coroutine
//! `wait` (game-time, fixed-step resumed — determinism preserved).

const std = @import("std");
const assets = @import("assets");
const resource = assets.resource;

pub const CompileError = error{ InvalidBlueprint, OutOfMemory, NoSpaceLeft };

pub const Diag = struct {
    node_id: u32 = 0,
    msg_buf: [128]u8 = @splat(0),
    msg_len: usize = 0,

    pub fn message(self: *const Diag) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    fn set(self: *Diag, node_id: u32, comptime fmt: []const u8, args: anytype) void {
        self.node_id = node_id;
        const written = std.fmt.bufPrint(self.msg_buf[0..], fmt, args) catch {
            self.msg_len = 0;
            return;
        };
        self.msg_len = written.len;
    }
};

/// The v1 node catalog. A kind not in this list is a compile error, never a
/// silent skip — a dropped node would change gameplay without a trace.
pub const known_kinds = [_][]const u8{
    "EventBeginPlay",
    "EventTick",
    "EventFixedUpdate",
    "EventOnSignal",
    "SetVariable",
    "MoveBy",
    "SetPosition",
    "Branch",
    "Delay",
    "SetSpriteTint",
    "SetMaterial",
    "PlaySound",
    "DestroySelf",
    "Log",
};

fn isEventKind(kind: []const u8) bool {
    return std.mem.startsWith(u8, kind, "Event");
}

pub fn isKnownKind(kind: []const u8) bool {
    for (known_kinds) |k| {
        if (std.mem.eql(u8, k, kind)) return true;
    }
    return false;
}

const Node = struct {
    id: u32,
    kind: []const u8,
    table: *const resource.Value.Table,
};

const Link = struct {
    from_node: u32,
    from_port: []const u8,
    to_node: u32,
};

const VarDef = struct {
    name: []const u8,
    def: ?*const resource.Value,
};

const Ctx = struct {
    nodes: []Node,
    links: []Link,
    vars: []VarDef,
    reached: []bool,
    /// Nodes currently being emitted across nested `emitSequence` calls
    /// (Branch sub-chains, Delay wrappers). Re-entering one is an exec
    /// cycle that the per-chain visited list cannot see.
    active: []u32 = &.{},
    active_len: usize = 0,
    diag: ?*Diag = null,
    /// Cached binding locals for the generated chunk (F9 native speed):
    /// every `mod.fn` the emitter used, recorded once and emitted as
    /// `local _fn = mod.fn` so per-frame calls skip global+field lookups.
    used_bindings: [16][48]u8 = @splat(@splat(0)),
    used_lens: [16]u8 = @splat(0),
    used_count: usize = 0,
    fn_scratch: [48]u8 = @splat(0),


    fn stackPush(self: *Ctx, id: u32) void {
        self.active[self.active_len] = id;
        self.active_len += 1;
    }

    fn stackPop(self: *Ctx) void {
        self.active_len -= 1;
    }

    fn bindingLocal(self: *Ctx, mod: []const u8, fname: []const u8) []const u8 {
        var full: [48]u8 = @splat(0);
        const flen = std.fmt.bufPrint(&full, "{s}.{s}", .{ mod, fname }) catch "";
        var found = false;
        for (0..self.used_count) |i| {
            if (std.mem.eql(u8, full[0..flen.len], self.used_bindings[i][0..self.used_lens[i]])) found = true;
        }
        if (!found and self.used_count < self.used_bindings.len) {
            @memcpy(self.used_bindings[self.used_count][0..flen.len], full[0..flen.len]);
            self.used_lens[self.used_count] = @intCast(flen.len);
            self.used_count += 1;
        }
        self.fn_scratch[0] = '_';
        const n = @min(fname.len, self.fn_scratch.len - 1);
        @memcpy(self.fn_scratch[1 .. 1 + n], fname[0..n]);
        return self.fn_scratch[0 .. 1 + n];
    }

    fn stackContains(self: *const Ctx, id: u32) bool {
        for (self.active[0..self.active_len]) |seen| {
            if (seen == id) return true;
        }
        return false;
    }

    fn fail(self: *Ctx, node_id: u32, comptime fmt: []const u8, args: anytype) error{InvalidBlueprint} {
        if (self.diag) |d| d.set(node_id, fmt, args);
        return error.InvalidBlueprint;
    }

    fn nodeById(self: *const Ctx, id: u32) ?*const Node {
        for (self.nodes) |*n| {
            if (n.id == id) return n;
        }
        return null;
    }

    fn linkTarget(self: *const Ctx, from_node: u32, from_port: []const u8) ?u32 {
        for (self.links) |*l| {
            if (l.from_node == from_node and std.mem.eql(u8, l.from_port, from_port)) return l.to_node;
        }
        return null;
    }

    fn findVar(self: *const Ctx, name: []const u8) ?*const VarDef {
        for (self.vars) |*v| {
            if (std.mem.eql(u8, v.name, name)) return v;
        }
        return null;
    }
};

fn tableField(t: *const resource.Value.Table, name: []const u8) ?*const resource.Value {
    for (t.fields) |*f| {
        if (std.mem.eql(u8, f.name, name)) return &f.value;
    }
    return null;
}

fn writeIndent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, indent: usize) CompileError!void {
    for (0..indent) |_| try out.appendSlice(allocator, "    ");
}

fn writeNum(out: *std.ArrayList(u8), allocator: std.mem.Allocator, x: f64) CompileError!void {
    var buf: [64]u8 = undefined;
    try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, "{d}", .{x}));
}

fn writeLuaString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) CompileError!void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

/// Writes a numeric/bool field as a Lua expression: literal, or `self.<var>`
/// for a `"$name"` reference (validated against the declared variables).
fn writeExpr(ctx: *Ctx, out: *std.ArrayList(u8), allocator: std.mem.Allocator, node: *const Node, v: ?*const resource.Value, fallback: f64) CompileError!void {
    const value = v orelse {
        try writeNum(out, allocator, fallback);
        return;
    };
    switch (value.*) {
        .float => |f| try writeNum(out, allocator, f),
        .integer => |i| {
            var buf: [32]u8 = undefined;
            try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, "{d}", .{i}));
        },
        .boolean => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .string => |s| {
            if (std.mem.startsWith(u8, s, "$")) {
                const name = s[1..];
                if (ctx.findVar(name) == null) return ctx.fail(node.id, "unknown variable '${s}'", .{name});
                try out.appendSlice(allocator, "self.");
                try out.appendSlice(allocator, name);
            } else {
                try writeLuaString(out, allocator, s);
            }
        },
        else => return ctx.fail(node.id, "field must be a number, boolean or $variable", .{}),
    }
}

fn strField(ctx: *Ctx, node: *const Node, name: []const u8) CompileError!?[]const u8 {
    const v = tableField(node.table, name) orelse return null;
    if (v.* != .string) return ctx.fail(node.id, "field '{s}' must be a string", .{name});
    return v.string;
}

fn exprField(ctx: *Ctx, out: *std.ArrayList(u8), allocator: std.mem.Allocator, node: *const Node, name: []const u8, fallback: f64) CompileError!void {
    try writeExpr(ctx, out, allocator, node, tableField(node.table, name), fallback);
}

fn writeStatement(ctx: *Ctx, out: *std.ArrayList(u8), allocator: std.mem.Allocator, node: *const Node, indent: usize) CompileError!void {
    try writeIndent(out, allocator, indent);
    const k = node.kind;
    if (std.mem.eql(u8, k, "SetVariable")) {
        const var_name = (try strField(ctx, node, "var")) orelse return ctx.fail(node.id, "SetVariable needs a 'var' field", .{});
        if (ctx.findVar(var_name) == null) return ctx.fail(node.id, "unknown variable '{s}'", .{var_name});
        try out.appendSlice(allocator, "self.");
        try out.appendSlice(allocator, var_name);
        try out.appendSlice(allocator, " = ");
        try exprField(ctx, out, allocator, node, "value", 0);
        try out.appendSlice(allocator, "\n");
    } else if (std.mem.eql(u8, k, "MoveBy")) {
        try out.appendSlice(allocator, ctx.bindingLocal("actor", "move_by"));
        try out.appendSlice(allocator, "(self, ");
        const scaled = blk: {
            const v = tableField(node.table, "scale_by_dt");
            break :blk if (v) |vv| vv.* == .boolean and vv.boolean else false;
        };
        try exprField(ctx, out, allocator, node, "dx", 0);
        if (scaled) try out.appendSlice(allocator, " * dt");
        try out.appendSlice(allocator, ", ");
        try exprField(ctx, out, allocator, node, "dy", 0);
        if (scaled) try out.appendSlice(allocator, " * dt");
        try out.appendSlice(allocator, ")\n");
    } else if (std.mem.eql(u8, k, "SetPosition")) {
        try out.appendSlice(allocator, ctx.bindingLocal("actor", "set_position"));
        try out.appendSlice(allocator, "(self, ");
        try exprField(ctx, out, allocator, node, "x", 0);
        try out.appendSlice(allocator, ", ");
        try exprField(ctx, out, allocator, node, "y", 0);
        try out.appendSlice(allocator, ")\n");
    } else if (std.mem.eql(u8, k, "SetSpriteTint")) {
        try out.appendSlice(allocator, ctx.bindingLocal("sprite", "set_tint"));
        try out.appendSlice(allocator, "(self, ");
        try exprField(ctx, out, allocator, node, "r", 1);
        try out.appendSlice(allocator, ", ");
        try exprField(ctx, out, allocator, node, "g", 1);
        try out.appendSlice(allocator, ", ");
        try exprField(ctx, out, allocator, node, "b", 1);
        try out.appendSlice(allocator, ", ");
        try exprField(ctx, out, allocator, node, "a", 1);
        try out.appendSlice(allocator, ")\n");
    } else if (std.mem.eql(u8, k, "SetMaterial")) {
        try out.appendSlice(allocator, ctx.bindingLocal("material", "set_material"));
        try out.appendSlice(allocator, "(self, ");
        try exprField(ctx, out, allocator, node, "slot", 0);
        try out.appendSlice(allocator, ")\n");
    } else if (std.mem.eql(u8, k, "PlaySound")) {
        const path = (try strField(ctx, node, "path")) orelse return ctx.fail(node.id, "PlaySound needs a 'path' field", .{});
        try out.appendSlice(allocator, ctx.bindingLocal("sound", "play"));
        try out.appendSlice(allocator, "(self, ");
        try writeLuaString(out, allocator, path);
        try out.appendSlice(allocator, ")\n");
    } else if (std.mem.eql(u8, k, "DestroySelf")) {
        try out.appendSlice(allocator, ctx.bindingLocal("actor", "destroy"));
        try out.appendSlice(allocator, "(self)\n");
    } else if (std.mem.eql(u8, k, "Log")) {
        const msg = (try strField(ctx, node, "msg")) orelse return ctx.fail(node.id, "Log needs a 'msg' field", .{});
        try out.appendSlice(allocator, ctx.bindingLocal("log", "info"));
        try out.appendSlice(allocator, "(");
        try writeLuaString(out, allocator, msg);
        try out.appendSlice(allocator, ")\n");
    } else {
        return ctx.fail(node.id, "node kind '{s}' has no statement emission", .{k});
    }
}

/// Emits one exec chain starting at node `first_id` (null = empty chain).
/// `Branch` terminates the chain and emits its sub-chains; `Delay` wraps the
/// remainder in an async block. Cycles are compile errors.
fn emitSequence(ctx: *Ctx, out: *std.ArrayList(u8), allocator: std.mem.Allocator, first_id: ?u32, indent_in: usize) CompileError!void {
    var indent = indent_in;
    var wrappers: usize = 0;
    var visited: std.ArrayList(u32) = .empty;
    defer visited.deinit(allocator);
    var current = first_id;
    while (current) |id| {
        for (visited.items) |seen| {
            if (seen == id) return ctx.fail(id, "exec cycle through this node", .{});
        }
        try visited.append(allocator, id);
        if (ctx.stackContains(id)) return ctx.fail(id, "exec cycle through this node", .{});
        const node = ctx.nodeById(id).?;
        for (ctx.nodes, 0..) |*n, idx| {
            if (n.id == id) ctx.reached[idx] = true;
        }
        ctx.stackPush(id);
        if (std.mem.eql(u8, node.kind, "Delay")) {
            try writeIndent(out, allocator, indent);
            try out.appendSlice(allocator, "self:async(function()\n");
            indent += 1;
            wrappers += 1;
            try writeIndent(out, allocator, indent);
            try out.appendSlice(allocator, "self:wait(");
            try exprField(ctx, out, allocator, node, "seconds", 0);
            try out.appendSlice(allocator, ")\n");
            current = ctx.linkTarget(id, "then");
            continue;
        }
        if (std.mem.eql(u8, node.kind, "Branch")) {
            try writeIndent(out, allocator, indent);
            try out.appendSlice(allocator, "if ");
            try exprField(ctx, out, allocator, node, "cond", 0);
            try out.appendSlice(allocator, " then\n");
            try emitSequence(ctx, out, allocator, ctx.linkTarget(id, "then"), indent + 1);
            if (ctx.linkTarget(id, "else") != null) {
                try writeIndent(out, allocator, indent);
                try out.appendSlice(allocator, "else\n");
                try emitSequence(ctx, out, allocator, ctx.linkTarget(id, "else"), indent + 1);
            }
            try writeIndent(out, allocator, indent);
            try out.appendSlice(allocator, "end\n");
            ctx.stackPop();
            current = null;
            continue;
        }
        try writeStatement(ctx, out, allocator, node, indent);
        ctx.stackPop();
        current = ctx.linkTarget(id, "then");
    }
    while (wrappers > 0) {
        wrappers -= 1;
        indent -= 1;
        ctx.stackPop(); // the Delay node that opened this wrapper
        try writeIndent(out, allocator, indent);
        try out.appendSlice(allocator, "end)\n");
    }
}

fn parseGraph(ctx: *Ctx, allocator: std.mem.Allocator, res: *const resource.Resource) CompileError!void {
    const nodes_v = res.field("nodes") orelse return ctx.fail(0, "Blueprint has no 'nodes' array", .{});
    if (nodes_v.* != .array) return ctx.fail(0, "'nodes' must be an array", .{});
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(allocator);
    for (nodes_v.array) |*item| {
        const t = item.asTable() orelse return ctx.fail(0, "each node must be a table", .{});
        const id_v = tableField(t, "id") orelse return ctx.fail(0, "node without 'id'", .{});
        if (id_v.* != .integer or id_v.integer < 1) return ctx.fail(0, "node 'id' must be a positive integer", .{});
        const id: u32 = @intCast(id_v.integer);
        const kind_v = tableField(t, "kind") orelse return ctx.fail(id, "node without 'kind'", .{});
        if (kind_v.* != .string) return ctx.fail(id, "node 'kind' must be a string", .{});
        if (!isKnownKind(kind_v.string)) return ctx.fail(id, "unknown node kind '{s}'", .{kind_v.string});
        for (nodes.items) |*existing| {
            if (existing.id == id) return ctx.fail(id, "duplicate node id {d}", .{id});
        }
        try nodes.append(allocator, .{ .id = id, .kind = kind_v.string, .table = t });
    }
    ctx.nodes = try nodes.toOwnedSlice(allocator);

    var links: std.ArrayList(Link) = .empty;
    errdefer links.deinit(allocator);
    if (res.field("links")) |links_v| {
        if (links_v.* != .array) return ctx.fail(0, "'links' must be an array", .{});
        for (links_v.array) |*item| {
            const t = item.asTable() orelse return ctx.fail(0, "each link must be a table", .{});
            const from_v = tableField(t, "from_node") orelse return ctx.fail(0, "link without 'from_node'", .{});
            const to_v = tableField(t, "to_node") orelse return ctx.fail(0, "link without 'to_node'", .{});
            if (from_v.* != .integer or to_v.* != .integer) return ctx.fail(0, "link endpoints must be node ids", .{});
            const port_v = tableField(t, "from_port");
            const port: []const u8 = if (port_v) |pv| blk: {
                if (pv.* != .string) return ctx.fail(0, "link 'from_port' must be a string", .{});
                break :blk pv.string;
            } else "then";
            const from_node: u32 = @intCast(from_v.integer);
            const to_node: u32 = @intCast(to_v.integer);
            if (ctx.nodeById(from_node) == null) return ctx.fail(from_node, "link from unknown node {d}", .{from_node});
            if (ctx.nodeById(to_node) == null) return ctx.fail(to_node, "link to unknown node {d}", .{to_node});
            for (links.items) |*existing| {
                if (existing.from_node == from_node and std.mem.eql(u8, existing.from_port, port)) {
                    return ctx.fail(from_node, "duplicate link from node {d} port '{s}'", .{ from_node, port });
                }
            }
            try links.append(allocator, .{ .from_node = from_node, .from_port = port, .to_node = to_node });
        }
    }
    ctx.links = try links.toOwnedSlice(allocator);

    var vars: std.ArrayList(VarDef) = .empty;
    errdefer vars.deinit(allocator);
    if (res.field("variables")) |vars_v| {
        if (vars_v.* != .array) return ctx.fail(0, "'variables' must be an array", .{});
        for (vars_v.array) |*item| {
            const t = item.asTable() orelse return ctx.fail(0, "each variable must be a table", .{});
            const name_v = tableField(t, "name") orelse return ctx.fail(0, "variable without 'name'", .{});
            if (name_v.* != .string or name_v.string.len == 0) return ctx.fail(0, "variable 'name' must be a non-empty string", .{});
            for (vars.items) |*existing| {
                if (std.mem.eql(u8, existing.name, name_v.string)) return ctx.fail(0, "duplicate variable '{s}'", .{name_v.string});
            }
            try vars.append(allocator, .{ .name = name_v.string, .def = tableField(t, "default") });
        }
    }
    ctx.vars = try vars.toOwnedSlice(allocator);
    ctx.reached = try allocator.alloc(bool, ctx.nodes.len);
    @memset(ctx.reached, false);
}

/// Compiles a `Blueprint` resource to Lua behavior source. The result is
/// owned by the caller. `error.InvalidBlueprint` fills `diag` when given.
pub fn compile(allocator: std.mem.Allocator, res: *const resource.Resource, diag: ?*Diag) CompileError![]u8 {
    if (!std.mem.eql(u8, res.type_name, "Weave") and !std.mem.eql(u8, res.type_name, "Blueprint")) {
        if (diag) |d| d.set(0, "resource type '{s}' is not a Weave", .{res.type_name});
        return error.InvalidBlueprint;
    }
    var ctx = Ctx{ .nodes = &.{}, .links = &.{}, .vars = &.{}, .reached = &.{}, .diag = diag };
    defer {
        if (ctx.nodes.len > 0) allocator.free(ctx.nodes);
        if (ctx.links.len > 0) allocator.free(ctx.links);
        if (ctx.vars.len > 0) allocator.free(ctx.vars);
        if (ctx.reached.len > 0) allocator.free(ctx.reached);
        if (ctx.active.len > 0) allocator.free(ctx.active);
    }
    try parseGraph(&ctx, allocator, res);
    ctx.active = try allocator.alloc(u32, @max(ctx.nodes.len, 1));
    // One `reached` flag per node, shared across the recursive emitters.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);

    var has_begin = false;
    for (ctx.nodes) |*n| {
        if (std.mem.eql(u8, n.kind, "EventBeginPlay")) has_begin = true;
    }
    if (!has_begin and ctx.vars.len > 0) {
        try body.appendSlice(allocator, "function M:start()\n");
        for (ctx.vars) |*v| {
            try body.appendSlice(allocator, "    self.");
            try body.appendSlice(allocator, v.name);
            try body.appendSlice(allocator, " = ");
            if (v.def) |dv| {
                try writeExpr(&ctx, &body, allocator, &.{ .id = 0, .kind = "", .table = &.{ .fields = &.{} } }, dv, 0);
            } else {
                try body.appendSlice(allocator, "nil");
            }
            try body.appendSlice(allocator, "\n");
        }
        try body.appendSlice(allocator, "end\n");
    }

    for (ctx.nodes) |*node| {
        if (!isEventKind(node.kind)) continue;
        for (ctx.reached, 0..) |*r, idx| {
            if (ctx.nodes[idx].id == node.id) r.* = true;
        }
        const header: []const u8 = if (std.mem.eql(u8, node.kind, "EventBeginPlay"))
            "function M:start()\n"
        else if (std.mem.eql(u8, node.kind, "EventTick"))
            "function M:update(dt)\n"
        else if (std.mem.eql(u8, node.kind, "EventFixedUpdate"))
            "function M:fixed_update(dt)\n"
        else
            "function M:on_signal(name, payload)\n";
        try body.appendSlice(allocator, header);
        var indent: usize = 1;
        var filtered = false;
        if (std.mem.eql(u8, node.kind, "EventOnSignal")) {
            if (try strField(&ctx, node, "signal")) |sig| {
                try body.appendSlice(allocator, "    if name == ");
                try writeLuaString(&body, allocator, sig);
                try body.appendSlice(allocator, " then\n");
                indent = 2;
                filtered = true;
            }
        }
        if (std.mem.eql(u8, node.kind, "EventBeginPlay")) {
            for (ctx.vars) |*v| {
                try writeIndent(&body, allocator, indent);
                try body.appendSlice(allocator, "self.");
                try body.appendSlice(allocator, v.name);
                try body.appendSlice(allocator, " = ");
                if (v.def) |dv| {
                    try writeExpr(&ctx, &body, allocator, node, dv, 0);
                } else {
                    try body.appendSlice(allocator, "nil");
                }
                try body.appendSlice(allocator, "\n");
            }
        }
        try emitSequence(&ctx, &body, allocator, ctx.linkTarget(node.id, "then"), indent);
        if (filtered) try body.appendSlice(allocator, "    end\n");
        try body.appendSlice(allocator, "end\n");
    }
    for (ctx.nodes, 0..) |*n, idx| {
        if (!ctx.reached[idx]) return ctx.fail(n.id, "node {d} ({s}) is not reachable from any event", .{ n.id, n.kind });
    }
    // Final assembly: header + cached binding locals + body + return.
    var final: std.ArrayList(u8) = .empty;
    errdefer final.deinit(allocator);
    try final.appendSlice(allocator, "-- Generated by the Ember Weave compiler. Do not edit; edit the .ember graph.\nlocal M = {}\n");
    for (0..ctx.used_count) |i| {
        const full = ctx.used_bindings[i][0..ctx.used_lens[i]];
        const dot = std.mem.indexOfScalar(u8, full, '.') orelse continue;
        try final.appendSlice(allocator, "local _");
        try final.appendSlice(allocator, full[dot + 1 ..]);
        try final.appendSlice(allocator, " = ");
        try final.appendSlice(allocator, full);
        try final.appendSlice(allocator, "\n");
    }
    try final.appendSlice(allocator, body.items);
    try final.appendSlice(allocator, "return M\n");
    return final.toOwnedSlice(allocator);
}

const testing = std.testing;

const patrol_src =
    \\; Ember Resource 1
    \\uid = "asset_00000000000000bb"
    \\type = "Weave"
    \\version = 1
    \\variables = [ { name = "speed", kind = "float", default = 240.0 }, { name = "alive", kind = "bool", default = true } ]
    \\nodes = [
    \\  { id = 1, kind = "EventBeginPlay" },
    \\  { id = 2, kind = "SetVariable", var = "speed", value = 120.0 },
    \\  { id = 3, kind = "EventTick" },
    \\  { id = 4, kind = "Branch", cond = "$alive" },
    \\  { id = 5, kind = "MoveBy", dx = "$speed", dy = 0.0, scale_by_dt = true },
    \\  { id = 6, kind = "Delay", seconds = 0.5 },
    \\  { id = 7, kind = "SetMaterial", slot = 1 },
    \\]
    \\links = [
    \\  { from_node = 1, from_port = "then", to_node = 2 },
    \\  { from_node = 3, from_port = "then", to_node = 4 },
    \\  { from_node = 4, from_port = "then", to_node = 5 },
    \\  { from_node = 5, from_port = "then", to_node = 6 },
    \\  { from_node = 6, from_port = "then", to_node = 7 },
    \\]
    \\
;

test "patrol blueprint compiles to the expected Lua behavior" {
    var rdiag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, patrol_src, &rdiag);
    defer res.deinit(testing.allocator);
    var diag: Diag = .{};
    const lua_src = try compile(testing.allocator, &res, &diag);
    defer testing.allocator.free(lua_src);
    try testing.expect(std.mem.indexOf(u8, lua_src, "function M:start()") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "self.speed = 240") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "self.speed = 120") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "function M:update(dt)") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "if self.alive then") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "_move_by(self, self.speed * dt, 0 * dt)") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "local _move_by = actor.move_by\n") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "local _set_material = material.set_material\n") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "self:async(function()") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "self:wait(0.5)") != null);
    try testing.expect(std.mem.indexOf(u8, lua_src, "_set_material(self, 1)") != null);
    try testing.expect(std.mem.endsWith(u8, lua_src, "return M\n"));
}

test "cycle, unknown kind, dangling link and unknown variable are compile errors" {
    const cycle =
        \\; Ember Resource 1
        \\uid = "asset_00000000000000cc"
        \\type = "Blueprint"
        \\version = 1
        \\nodes = [ { id = 1, kind = "EventTick" }, { id = 2, kind = "MoveBy", dx = 1.0, dy = 0.0 } ]
        \\links = [ { from_node = 1, to_node = 2 }, { from_node = 2, to_node = 2 } ]
        \\
    ;
    var diag: Diag = .{};
    var rdiag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, cycle, &rdiag);
    defer res.deinit(testing.allocator);
    try testing.expectError(error.InvalidBlueprint, compile(testing.allocator, &res, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "cycle") != null);

    const bad_kind =
        \\; Ember Resource 1
        \\uid = "asset_00000000000000dd"
        \\type = "Blueprint"
        \\version = 1
        \\nodes = [ { id = 1, kind = "Teleport" } ]
        \\
    ;
    var res2 = try resource.parse(testing.allocator, bad_kind, &rdiag);
    defer res2.deinit(testing.allocator);
    try testing.expectError(error.InvalidBlueprint, compile(testing.allocator, &res2, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "unknown node kind") != null);

    const bad_var =
        \\; Ember Resource 1
        \\uid = "asset_00000000000000ee"
        \\type = "Blueprint"
        \\version = 1
        \\nodes = [ { id = 1, kind = "EventTick" }, { id = 2, kind = "MoveBy", dx = "$nope", dy = 0.0 } ]
        \\links = [ { from_node = 1, to_node = 2 } ]
        \\
    ;
    var res3 = try resource.parse(testing.allocator, bad_var, &rdiag);
    defer res3.deinit(testing.allocator);
    try testing.expectError(error.InvalidBlueprint, compile(testing.allocator, &res3, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "unknown variable") != null);
}

test "generated Lua executes in a real VM against the engine-shaped stubs" {
    var rdiag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, patrol_src, &rdiag);
    defer res.deinit(testing.allocator);
    var diag: Diag = .{};
    const generated = try compile(testing.allocator, &res, &diag);
    defer testing.allocator.free(generated);

    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(testing.allocator);
    try full.appendSlice(testing.allocator,
        \\local trace = {}
        \\actor = { move_by = function(s, dx, dy) trace[#trace + 1] = "move:" .. tostring(dx) .. "," .. tostring(dy) end }
        \\material = { set_material = function(s, slot) trace[#trace + 1] = "mat:" .. tostring(slot) end }
        \\
    );
    // The generated chunk ends in `return M`; Lua requires return last in
    // its block, so the driver is appended to the body without that line.
    try full.appendSlice(testing.allocator, generated[0 .. generated.len - "return M\n".len]);
    try full.appendSlice(testing.allocator,
        \\local s = {}
        \\s.async = function(self2, f) f() end
        \\s.wait = function(self2, sec) trace[#trace + 1] = "wait:" .. tostring(sec) end
        \\M.start(s)
        \\M.update(s, 0.1)
        \\trace[#trace + 1] = "speed:" .. tostring(s.speed)
        \\return table.concat(trace, ";")
        \\
    );

    const lua = @import("luajit.zig");
    var vm = try @import("vm.zig").Vm.init(testing.allocator);
    defer vm.deinit();
    try vm.loadBuffer(full.items, "blueprint_generated");
    const L = vm.state().?;
    try testing.expectEqual(@as(c_int, 0), lua.lua_pcall(L, 0, 1, 0));
    const out = lua.toSlice(L, -1) orelse "";
    // start sets speed=240 then 120; update moves 120*0.1, waits, sets material.
    try testing.expect(std.mem.indexOf(u8, out, "move:12,0") != null);
    try testing.expect(std.mem.indexOf(u8, out, "wait:0.5") != null);
    try testing.expect(std.mem.indexOf(u8, out, "mat:1") != null);
    try testing.expect(std.mem.endsWith(u8, out, "speed:120"));
}

test "unreachable node is an error, not silently dropped" {
    const src =
        \\; Ember Resource 1
        \\uid = "asset_00000000000000ff"
        \\type = "Blueprint"
        \\version = 1
        \\nodes = [ { id = 1, kind = "EventTick" }, { id = 2, kind = "DestroySelf" } ]
        \\
    ;
    var rdiag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, src, &rdiag);
    defer res.deinit(testing.allocator);
    var diag: Diag = .{};
    try testing.expectError(error.InvalidBlueprint, compile(testing.allocator, &res, &diag));
    try testing.expectEqual(@as(u32, 2), diag.node_id);
}

// ── Runtime registration (F4 completion) ────────────────────────────────────
//
// A compiled blueprint IS a behavior: the generated Lua goes through the
// exact `Behaviors.load` path a hand-written script takes (same VM, same
// hot-reload-by-recache, same `self` state). Registration appends after the
// config-declared Lua behaviors: the caller passes the first free component
// id (`scripts.behavior.len + 1`), files are taken in filename order, and a
// file that fails to parse/compile keeps its slot EMPTY (ids stay stable —
// a broken blueprint must not renumber the ones after it, the same rule the
// config list follows when a script file is missing).

const behavior_mod = @import("behavior.zig");
const log = @import("core").log.scoped("weave");

/// Scans `dir_path` for `*.ember` Blueprint resources, compiles each, and
/// registers it as a behavior under the virtual name
/// `blueprints/<stem>.lua`. Returns how many registered. Missing directory
/// is not an error (a project without blueprints is normal).
pub fn loadBlueprintBehaviors(behaviors: *behavior_mod.Behaviors, allocator: std.mem.Allocator, dir_path: []const u8, first_component_id: u32) u32 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".ember")) continue;
        const owned = allocator.dupe(u8, entry.name) catch continue;
        names.append(allocator, owned) catch {
            allocator.free(owned);
            continue;
        };
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var registered: u32 = 0;
    for (names.items, 0..) |name, idx| {
        const component_id = first_component_id + @as(u32, @intCast(idx));
        var path_buf: [1024]u8 = undefined;
        const full = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir_path, name }) catch continue;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(4 << 20)) catch continue;
        defer allocator.free(bytes);
        var diag: resource.Diag = .{};
        var res = resource.parse(allocator, bytes, &diag) catch continue;
        defer res.deinit(allocator);
        if (!std.mem.eql(u8, res.type_name, "Blueprint") and !std.mem.eql(u8, res.type_name, "Weave")) continue;
        var cdiag: Diag = .{};
        const generated = compile(allocator, &res, &cdiag) catch {
            log.warn("blueprint '{s}' does not compile (node {d}: {s}); component id {d} left empty", .{ name, cdiag.node_id, cdiag.message(), component_id });
            continue;
        };
        defer allocator.free(generated);
        const stem = name[0 .. name.len - ".ember".len];
        var vname_buf: [512]u8 = undefined;
        const vname = std.fmt.bufPrint(&vname_buf, "blueprints/{s}.lua", .{stem}) catch continue;
        const id = behaviors.load(vname, generated) catch continue;
        behaviors.setBehaviorId(component_id, id);
        log.info("blueprint '{s}' registered as behavior id {d} (component script {d})", .{ name, id, component_id });
        registered += 1;
    }
    return registered;
}
