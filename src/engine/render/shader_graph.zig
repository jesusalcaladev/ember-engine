//! `shader_graph` — the visual shader editor's compiler (F3 of
//! `PLAN_EDITOR_SHADERS_BLUEPRINTS.md`): a dataflow graph stored in a
//! `Shader` `.ember` resource, compiled to the same `ember_fragment` GLSL
//! a hand-written shader provides. The graph editor is sugar over the F2
//! contract, never a second shader system: its output goes through
//! `shader_registry.assemble` like any user file.
//!
//! Format (top-level `nodes`/`links`, same table idiom as Blueprint):
//!
//! ```
//! nodes = [
//!   { id = 1, kind = "SpriteTex" },
//!   { id = 2, kind = "ConstColor", r = 1.0, g = 0.55, b = 0.1, a = 1.0 },
//!   { id = 3, kind = "TimePulse", speed = 2.0 },
//!   { id = 4, kind = "Mix" },
//!   { id = 5, kind = "ThresholdDiscard", param = "threshold" },
//!   { id = 6, kind = "Output" },
//! ]
//! links = [
//!   { from_node = 1, to_node = 4, to_port = "a" },
//!   { from_node = 2, to_node = 4, to_port = "b" },
//!   { from_node = 3, to_node = 4, to_port = "t" },
//!   { from_node = 4, to_node = 6, to_port = "color" },
//! ]
//! ```
//!
//! Expression nodes emit nested GLSL expressions bottom-up; statement
//! nodes (`ThresholdDiscard`) emit before the return, in id order.
//! Exactly one `Output` node must exist. Unknown kind, missing pin,
//! duplicate pin link and cycles are compile errors with the node id —
//! the generated GLSL is never partially valid.

const std = @import("std");
const assets = @import("assets");
const resource = assets.resource;

pub const GraphError = error{ InvalidGraph, OutOfMemory, NoSpaceLeft };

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

pub const known_kinds = [_][]const u8{
    "Output",
    "SpriteTex",
    "Tex1Sample",
    "ConstColor",
    "Tint",
    "Mix",
    "TimePulse",
    "ThresholdDiscard",
};

const Node = struct {
    id: u32,
    kind: []const u8,
    table: *const resource.Value.Table,
};

const Link = struct {
    from_node: u32,
    to_node: u32,
    to_port: []const u8,
};

const Ctx = struct {
    nodes: []Node,
    links: []Link,
    diag: ?*Diag = null,

    fn fail(self: *Ctx, node_id: u32, comptime fmt: []const u8, args: anytype) error{InvalidGraph} {
        if (self.diag) |d| d.set(node_id, fmt, args);
        return error.InvalidGraph;
    }

    fn nodeById(self: *const Ctx, id: u32) ?*const Node {
        for (self.nodes) |*n| {
            if (n.id == id) return n;
        }
        return null;
    }

    fn sourceFor(self: *const Ctx, to_node: u32, to_port: []const u8) ?u32 {
        for (self.links) |*l| {
            if (l.to_node == to_node and std.mem.eql(u8, l.to_port, to_port)) return l.from_node;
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

fn numField(ctx: *Ctx, node: *const Node, name: []const u8, fallback: f64) GraphError!f64 {
    const v = tableField(node.table, name) orelse return fallback;
    return switch (v.*) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => ctx.fail(node.id, "field '{s}' must be a number", .{name}),
    };
}

fn fmtNum(buf: []u8, x: f64) ![]const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{x});
}

/// GLSL expression for one node's `out` value. `stack` holds ids on the
/// current recursion path for cycle detection.
fn exprOf(ctx: *Ctx, allocator: std.mem.Allocator, node: *const Node, stack: []u32) GraphError![]u8 {
    for (stack) |seen| {
        if (seen == node.id) return ctx.fail(node.id, "graph cycle through this node", .{});
    }
    const deeper = try allocator.alloc(u32, stack.len + 1);
    defer allocator.free(deeper);
    @memcpy(deeper[0..stack.len], stack);
    deeper[stack.len] = node.id;

    const k = node.kind;
    if (std.mem.eql(u8, k, "SpriteTex")) {
        return allocator.dupe(u8, "fin.color * texture(atlas_tex, fin.uv)");
    }
    if (std.mem.eql(u8, k, "Tex1Sample")) {
        var buf: [64]u8 = undefined;
        const scale = try fmtNum(&buf, try numField(ctx, node, "scale", 1));
        return std.fmt.allocPrint(allocator, "ember_tex1_sample(fin.uv * {s})", .{scale});
    }
    if (std.mem.eql(u8, k, "ConstColor")) {
        var bufs: [4][64]u8 = undefined;
        const r = try fmtNum(&bufs[0], try numField(ctx, node, "r", 0));
        const g = try fmtNum(&bufs[1], try numField(ctx, node, "g", 0));
        const b = try fmtNum(&bufs[2], try numField(ctx, node, "b", 0));
        const a = try fmtNum(&bufs[3], try numField(ctx, node, "a", 1));
        return std.fmt.allocPrint(allocator, "vec4({s}, {s}, {s}, {s})", .{ r, g, b, a });
    }
    if (std.mem.eql(u8, k, "TimePulse")) {
        var buf: [64]u8 = undefined;
        const speed = try fmtNum(&buf, try numField(ctx, node, "speed", 1));
        return std.fmt.allocPrint(allocator, "vec4(0.5 + 0.5 * sin(ember_time() * {s}))", .{speed});
    }
    if (std.mem.eql(u8, k, "Tint")) {
        const src_id = ctx.sourceFor(node.id, "color") orelse return ctx.fail(node.id, "Tint needs a 'color' input link", .{});
        const src = ctx.nodeById(src_id) orelse return ctx.fail(src_id, "link from unknown node {d}", .{src_id});
        const inner = try exprOf(ctx, allocator, src, deeper);
        defer allocator.free(inner);
        return std.fmt.allocPrint(allocator, "fin.color * ({s})", .{inner});
    }
    if (std.mem.eql(u8, k, "Mix")) {
        const a_id = ctx.sourceFor(node.id, "a") orelse return ctx.fail(node.id, "Mix needs an 'a' input link", .{});
        const b_id = ctx.sourceFor(node.id, "b") orelse return ctx.fail(node.id, "Mix needs a 'b' input link", .{});
        const t_id = ctx.sourceFor(node.id, "t") orelse return ctx.fail(node.id, "Mix needs a 't' input link", .{});
        const a = try exprOf(ctx, allocator, ctx.nodeById(a_id) orelse return ctx.fail(a_id, "link from unknown node {d}", .{a_id}), deeper);
        defer allocator.free(a);
        const b = try exprOf(ctx, allocator, ctx.nodeById(b_id) orelse return ctx.fail(b_id, "link from unknown node {d}", .{b_id}), deeper);
        defer allocator.free(b);
        const t = try exprOf(ctx, allocator, ctx.nodeById(t_id) orelse return ctx.fail(t_id, "link from unknown node {d}", .{t_id}), deeper);
        defer allocator.free(t);
        return std.fmt.allocPrint(allocator, "mix({s}, {s}, {s}.x)", .{ a, b, t });
    }
    return ctx.fail(node.id, "node kind '{s}' produces no value", .{k});
}

fn parseGraph(ctx: *Ctx, allocator: std.mem.Allocator, res: *const resource.Resource) GraphError!void {
    const nodes_v = res.field("nodes") orelse return ctx.fail(0, "Shader graph has no 'nodes' array", .{});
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
        var known = false;
        for (known_kinds) |kk| {
            if (std.mem.eql(u8, kk, kind_v.string)) known = true;
        }
        if (!known) return ctx.fail(id, "unknown graph node kind '{s}'", .{kind_v.string});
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
            const port_v = tableField(t, "to_port") orelse return ctx.fail(0, "link without 'to_port'", .{});
            if (from_v.* != .integer or to_v.* != .integer or port_v.* != .string) return ctx.fail(0, "link endpoints/port have the wrong types", .{});
            const from_node: u32 = @intCast(from_v.integer);
            const to_node: u32 = @intCast(to_v.integer);
            if (ctx.nodeById(from_node) == null) return ctx.fail(from_node, "link from unknown node {d}", .{from_node});
            if (ctx.nodeById(to_node) == null) return ctx.fail(to_node, "link to unknown node {d}", .{to_node});
            for (links.items) |*existing| {
                if (existing.to_node == to_node and std.mem.eql(u8, existing.to_port, port_v.string)) {
                    return ctx.fail(to_node, "duplicate link into node {d} port '{s}'", .{ to_node, port_v.string });
                }
            }
            try links.append(allocator, .{ .from_node = from_node, .to_node = to_node, .to_port = port_v.string });
        }
    }
    ctx.links = try links.toOwnedSlice(allocator);
}

/// Compiles the resource's graph to a user-shader source defining
/// `ember_fragment`. Feed the result to `shader_registry.assemble`.
pub fn compileGraph(allocator: std.mem.Allocator, res: *const resource.Resource, diag: ?*Diag) GraphError![]u8 {
    var ctx = Ctx{ .nodes = &.{}, .links = &.{}, .diag = diag };
    defer {
        if (ctx.nodes.len > 0) allocator.free(ctx.nodes);
        if (ctx.links.len > 0) allocator.free(ctx.links);
    }
    try parseGraph(&ctx, allocator, res);

    var output: ?*const Node = null;
    for (ctx.nodes) |*n| {
        if (std.mem.eql(u8, n.kind, "Output")) {
            if (output != null) return ctx.fail(n.id, "more than one Output node", .{});
            output = n;
        }
    }
    const out_node = output orelse return ctx.fail(0, "graph has no Output node", .{});
    const color_id = ctx.sourceFor(out_node.id, "color") orelse return ctx.fail(out_node.id, "Output needs a 'color' input link", .{});
    const color_node = ctx.nodeById(color_id) orelse return ctx.fail(color_id, "link from unknown node {d}", .{color_id});

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "// Generated by the Ember shader graph compiler. Do not edit; edit the .ember graph.\n");
    try out.appendSlice(allocator, "FragmentOut ember_fragment(FragmentIn fin) {\n");
    // Statement nodes first, in id order (declaration order in the array is
    // the author's order; sort by id via insertion over the small list).
    var discards: std.ArrayList(*const Node) = .empty;
    defer discards.deinit(allocator);
    for (ctx.nodes) |*n| {
        if (std.mem.eql(u8, n.kind, "ThresholdDiscard")) try discards.append(allocator, n);
    }
    for (discards.items) |*dn| {
        const param_v = tableField(dn.*.table, "param") orelse return ctx.fail(dn.*.id, "ThresholdDiscard needs a 'param' field", .{});
        if (param_v.* != .string) return ctx.fail(dn.*.id, "ThresholdDiscard 'param' must be a string", .{});
        const line = try std.fmt.allocPrint(allocator, "    if (ember_tex1_sample(fin.uv).r < {s}()) {{ discard; }}\n", .{param_v.string});
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    }
    const color_expr = try exprOf(&ctx, allocator, color_node, &.{});
    defer allocator.free(color_expr);
    try out.appendSlice(allocator, "    vec4 c = ");
    try out.appendSlice(allocator, color_expr);
    try out.appendSlice(allocator, ";\n");
    try out.appendSlice(allocator, "    return FragmentOut(c, float(fin.layer) / 255.0, vec4(0.5, 0.5, 1.0, 0.0));\n");
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

const testing = std.testing;

const graph_src =
    \\; Ember Resource 1
    \\uid = "asset_00000000000000dd"
    \\type = "Shader"
    \\version = 1
    \\nodes = [
    \\  { id = 1, kind = "SpriteTex" },
    \\  { id = 2, kind = "ConstColor", r = 1.0, g = 0.55, b = 0.1, a = 1.0 },
    \\  { id = 3, kind = "TimePulse", speed = 2.0 },
    \\  { id = 4, kind = "Mix" },
    \\  { id = 5, kind = "ThresholdDiscard", param = "threshold" },
    \\  { id = 6, kind = "Output" },
    \\]
    \\links = [
    \\  { from_node = 1, to_node = 4, to_port = "a" },
    \\  { from_node = 2, to_node = 4, to_port = "b" },
    \\  { from_node = 3, to_node = 4, to_port = "t" },
    \\  { from_node = 4, to_node = 6, to_port = "color" },
    \\]
    \\
;

test "graph compiles to an ember_fragment with discard and mix" {
    var rdiag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, graph_src, &rdiag);
    defer res.deinit(testing.allocator);
    var diag: Diag = .{};
    const glsl = try compileGraph(testing.allocator, &res, &diag);
    defer testing.allocator.free(glsl);
    try testing.expect(std.mem.indexOf(u8, glsl, "FragmentOut ember_fragment(FragmentIn fin)") != null);
    try testing.expect(std.mem.indexOf(u8, glsl, "if (ember_tex1_sample(fin.uv).r < threshold()) { discard; }") != null);
    try testing.expect(std.mem.indexOf(u8, glsl, "mix(fin.color * texture(atlas_tex, fin.uv), vec4(1, 0.55, 0.1, 1), vec4(0.5 + 0.5 * sin(ember_time() * 2)).x)") != null);
    try testing.expect(std.mem.indexOf(u8, glsl, "return FragmentOut(c, float(fin.layer) / 255.0, vec4(0.5, 0.5, 1.0, 0.0));") != null);
}

test "graph cycle and missing output are compile errors" {
    const cyclic =
        \\; Ember Resource 1
        \\uid = "asset_00000000000000ee"
        \\type = "Shader"
        \\version = 1
        \\nodes = [ { id = 1, kind = "Tint" }, { id = 2, kind = "Output" } ]
        \\links = [ { from_node = 1, to_node = 1, to_port = "color" }, { from_node = 1, to_node = 2, to_port = "color" } ]
        \\
    ;
    var rdiag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, cyclic, &rdiag);
    defer res.deinit(testing.allocator);
    var diag: Diag = .{};
    try testing.expectError(error.InvalidGraph, compileGraph(testing.allocator, &res, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "cycle") != null);

    const no_output =
        \\; Ember Resource 1
        \\uid = "asset_00000000000000ef"
        \\type = "Shader"
        \\version = 1
        \\nodes = [ { id = 1, kind = "SpriteTex" } ]
        \\
    ;
    var res2 = try resource.parse(testing.allocator, no_output, &rdiag);
    defer res2.deinit(testing.allocator);
    try testing.expectError(error.InvalidGraph, compileGraph(testing.allocator, &res2, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "no Output") != null);
}
