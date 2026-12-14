//! `shader_registry` — the CPU half of user shaders (F2, `ember_shader_abi_v1`).
//!
//! What lives here is everything that must happen BEFORE a shader module
//! exists, and that can be unit-tested without a GPU:
//!
//! - **Schema.** A `Shader` `.ember` resource declares typed params
//!   (`float`, `vec2/3/4`, `color`, `int`, `bool`, `texture`). The schema
//!   fixes each param's slot in the 16-float material block, its default
//!   and its range — the same schema that generates the inspector fields
//!   and the Lua `material.set_param` surface, so the three can never
//!   disagree (one source of truth, the `metadata.zig` rule applied to
//!   shaders).
//! - **Assembly.** The GLSL handed to the backend is
//!   `ember_abi.frag` (prelude) + generated accessors + user source +
//!   the stock fragment wrapper. A user file contributes exactly one
//!   function, `ember_fragment`; a file without it is refused here with
//!   `error.MissingEntry` instead of failing opaquely in the GL compiler.
//! - **Packing.** `MaterialInstance` owns the 16 floats the backend binds
//!   as the material uniform block. `setParam` clamps to the schema range
//!   at write time, so a bad Lua call can tint wrongly but never index out
//!   of the block.
//!
//! Pipeline creation itself stays in the graphics backend: it consumes
//! `Entry.assembled` per slot, at load time only.
//! Slot 0 is permanently the stock sprite shader; slots 1..63 are user
//! shaders (the batcher packs the slot in 6 bits — `batcher.zig`).

const std = @import("std");
const assets = @import("assets");
const resource = assets.resource;

pub const abi_source = @embedFile("shaders/ember_abi.frag");

pub const param_count = 16;
pub const max_user_slots: u16 = 63;

pub const RegistryError = error{
    NoSpaceLeft,
    InvalidSchema,
    MissingEntry,
    UnknownParam,
    ParamOverflow,
    RegistryFull,
    OutOfMemory,
};

pub const ParamKind = enum {
    float,
    vec2,
    vec3,
    vec4,
    color,
    int,
    boolean,
    texture,

    pub fn slots(self: ParamKind) u32 {
        return switch (self) {
            .float, .int, .boolean, .texture => @as(u32, @intFromBool(self != .texture)),
            .vec2 => 2,
            .vec3 => 3,
            .vec4, .color => 4,
        };
    }
};

pub const ParamDef = struct {
    name: []u8,
    kind: ParamKind,
    def: [4]f64 = .{ 0, 0, 0, 0 },
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    /// Byte offset in floats inside the 16-float block (0 for textures).
    offset: u32 = 0,
    /// `res://…` path for `kind == .texture`, else null.
    texture_path: ?[]u8 = null,
};

pub const Schema = struct {
    params: []ParamDef = &.{},
    total_slots: u32 = 0,

    pub fn deinit(self: *Schema, allocator: std.mem.Allocator) void {
        for (self.params) |*p| {
            allocator.free(p.name);
            if (p.texture_path) |tp| allocator.free(tp);
        }
        if (self.params.len > 0) allocator.free(self.params);
        self.* = undefined;
    }

    pub fn find(self: *const Schema, name: []const u8) ?*const ParamDef {
        for (self.params) |*p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }
};

const glsl_reserved = [_][]const u8{
    "void",     "float",     "vec2",     "vec3",    "vec4",     "mat4",
    "int",      "uint",      "bool",     "in",      "out",      "uniform",
    "layout",   "texture",   "struct",   "if",      "else",     "return",
    "true",     "false",     "discard",  "while",   "do",       "for",
    "break",    "continue",  "switch",   "case",    "default",  "const",
    "sampler2D",
};

/// A param name becomes a GLSL function name, so it must be a plain
/// identifier that collides with nothing the prelude or GLSL owns.
pub fn isValidParamName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    if (std.mem.startsWith(u8, name, "ember_")) return false;
    for (glsl_reserved) |r| {
        if (std.mem.eql(u8, r, name)) return false;
    }
    return true;
}

fn paramKindFromName(name: []const u8) ?ParamKind {
    if (std.mem.eql(u8, name, "float")) return .float;
    if (std.mem.eql(u8, name, "vec2")) return .vec2;
    if (std.mem.eql(u8, name, "vec3")) return .vec3;
    if (std.mem.eql(u8, name, "vec4")) return .vec4;
    if (std.mem.eql(u8, name, "color")) return .color;
    if (std.mem.eql(u8, name, "int")) return .int;
    if (std.mem.eql(u8, name, "bool") or std.mem.eql(u8, name, "boolean")) return .boolean;
    if (std.mem.eql(u8, name, "texture")) return .texture;
    return null;
}

fn valueAsVec(v: *const resource.Value, out: *[4]f64) void {
    out.* = .{ 0, 0, 0, 0 };
    switch (v.*) {
        .float => |f| out[0] = f,
        .integer => |i| out[0] = @floatFromInt(i),
        .vec => |vec| for (vec, 0..) |c, idx| {
            if (idx < 4) out[idx] = c;
        },
        .array => |items| for (items, 0..) |*it, idx| {
            if (idx >= 4) break;
            out[idx] = switch (it.*) {
                .float => |f| f,
                .integer => |i| @floatFromInt(i),
                else => 0,
            };
        },
        else => {},
    }
}

/// Builds the schema from a `Shader` resource's `params` array:
/// `[{ name = "threshold", kind = "float", default = 0.35, min = 0.0, max = 1.0 }, …]`.
pub fn parseSchema(allocator: std.mem.Allocator, res: *const resource.Resource) RegistryError!Schema {
    const field = res.field("params") orelse return .{};
    if (field.* != .array) return error.InvalidSchema;
    var params: std.ArrayList(ParamDef) = .empty;
    errdefer {
        for (params.items) |*p| {
            allocator.free(p.name);
            if (p.texture_path) |tp| allocator.free(tp);
        }
        params.deinit(allocator);
    }
    var offset: u32 = 0;
    for (field.array) |*item| {
        const table = item.asTable() orelse return error.InvalidSchema;
        var pd: ParamDef = .{ .name = &.{}, .kind = .float }; // kind overwritten; validated by have_kind below
        var name_copy: ?[]u8 = null;
        var tex_copy: ?[]u8 = null;
        errdefer {
            if (name_copy) |n| allocator.free(n);
            if (tex_copy) |t| allocator.free(t);
        }
        var have_name = false;
        var have_kind = false;
        for (table.fields) |*tf| {
            if (std.mem.eql(u8, tf.name, "name")) {
                if (tf.value != .string) return error.InvalidSchema;
                if (!isValidParamName(tf.value.string)) return error.InvalidSchema;
                name_copy = try allocator.dupe(u8, tf.value.string);
                have_name = true;
            } else if (std.mem.eql(u8, tf.name, "kind")) {
                if (tf.value != .string) return error.InvalidSchema;
                pd.kind = paramKindFromName(tf.value.string) orelse return error.InvalidSchema;
                have_kind = true;
            } else if (std.mem.eql(u8, tf.name, "default")) {
                if (tf.value == .string) {
                    tex_copy = try allocator.dupe(u8, tf.value.string);
                } else {
                    valueAsVec(&tf.value, &pd.def);
                }
            } else if (std.mem.eql(u8, tf.name, "min")) {
                var v: [4]f64 = undefined;
                valueAsVec(&tf.value, &v);
                pd.min = v[0];
            } else if (std.mem.eql(u8, tf.name, "max")) {
                var v: [4]f64 = undefined;
                valueAsVec(&tf.value, &v);
                pd.max = v[0];
            }
        }
        if (!have_name or !have_kind) return error.InvalidSchema;
        pd.name = name_copy.?;
        name_copy = null;
        for (params.items) |*existing| {
            if (std.mem.eql(u8, existing.name, pd.name)) return error.InvalidSchema;
        }
        if (pd.kind == .texture) {
            pd.texture_path = tex_copy;
            tex_copy = null;
        } else {
            if (tex_copy) |t| allocator.free(t);
            tex_copy = null;
            pd.offset = offset;
            offset += pd.kind.slots();
            if (offset > param_count) return error.ParamOverflow;
        }
        try params.append(allocator, pd);
    }
    return .{ .params = try params.toOwnedSlice(allocator), .total_slots = offset };
}

/// The fragment wrapper appended after the user source. It reproduces the
/// stock sprite behaviour (texel inset, shape mask, alpha-gradient normal)
/// so a user fragment receives the same `FragmentIn` the stock shader
/// computes internally, and its `FragOut` goes to the wire unchanged.
pub const fragment_wrapper =
    \\// ---- ember fragment wrapper (engine) ----
    \\layout(location=0) out vec4 o_color;
    \\layout(location=1) out float o_layer;
    \\layout(location=2) out vec4 o_normal;
    \\void main() {
    \\    if (v_shape == 1u) {
    \\        if (dot(v_local, v_local) > 1.0) { discard; }
    \\    }
    \\    float inset = min(0.5, min(min(v_uv.x, 1.0 - v_uv.x) * texel.x, min(v_uv.y, 1.0 - v_uv.y) * texel.y));
    \\    vec2 uv = clamp(v_uv + vec2(inset) * sign(v_uv - vec2(0.5)), vec2(0.0), vec2(1.0));
    \\    vec4 nmap = texture(atlas_normal_tex, clamp(uv, v_uv_rect.xy, v_uv_rect.zw));
    \\    vec2 t = inverse;
    \\    float a_l = texture(atlas_tex, clamp(uv - vec2(t.x, 0.0), v_uv_rect.xy, v_uv_rect.zw)).a;
    \\    float a_r = texture(atlas_tex, clamp(uv + vec2(t.x, 0.0), v_uv_rect.xy, v_uv_rect.zw)).a;
    \\    float a_u = texture(atlas_tex, clamp(uv - vec2(0.0, t.y), v_uv_rect.xy, v_uv_rect.zw)).a;
    \\    float a_d = texture(atlas_tex, clamp(uv + vec2(0.0, t.y), v_uv_rect.xy, v_uv_rect.zw)).a;
    \\    vec2 g = vec2(a_r - a_l, a_d - a_u);
    \\    float gl = length(g);
    \\    vec2 dir = vec2(0.0);
    \\    if (gl > 1e-5) { dir = g / gl; }
    \\    float strength = clamp(v_normal_strength, 0.0, 2.0);
    \\    vec2 enc = clamp(vec2(0.5) + dir * 0.5 * strength, vec2(0.0), vec2(1.0));
    \\    if (nmap.a > 0.5) {
    \\        enc = clamp((nmap.rg * 2.0 - 1.0) * strength * 0.5 + vec2(0.5), vec2(0.0), vec2(1.0));
    \\    }
    \\    FragmentIn fin;
    \\    fin.uv = uv;
    \\    fin.uv_rect = v_uv_rect;
    \\    fin.color = v_color;
    \\    fin.local = v_local;
    \\    fin.shape = v_shape;
    \\    fin.layer = v_layer;
    \\    fin.normal_strength = v_normal_strength;
    \\    fin.normal = vec3(enc.x, enc.y, nmap.b);
    \\    FragmentOut fo = ember_fragment(fin);
    \\    o_color = fo.color;
    \\    o_layer = fo.layer;
    \\    o_normal = fo.normal;
    \\}
    \\
;

/// Concatenates prelude + accessors + user source + wrapper into the exact
/// GLSL text the backend compiles. Refuses a source with no
/// `ember_fragment` entry (the fallback decision is the caller's).
pub fn assemble(allocator: std.mem.Allocator, user_src: []const u8, schema: *const Schema) RegistryError![]u8 {
    if (std.mem.indexOf(u8, user_src, "ember_fragment") == null) return error.MissingEntry;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, abi_source);
    try out.appendSlice(allocator, "\n// ---- generated param accessors (engine) ----\n");
    for (schema.params) |*pd| {
        if (pd.kind == .texture) continue;
        const ret: []const u8 = switch (pd.kind) {
            .float => "float",
            .vec2 => "vec2",
            .vec3 => "vec3",
            .vec4, .color => "vec4",
            .int => "int",
            .boolean => "bool",
            .texture => unreachable,
        };
        var expr_buf: [256]u8 = undefined;
        const expr = expr: {
            switch (pd.kind) {
                .float => break :expr try std.fmt.bufPrint(&expr_buf, "ember_p[{d}]", .{pd.offset}),
                .int => break :expr try std.fmt.bufPrint(&expr_buf, "int(ember_p[{d}])", .{pd.offset}),
                .boolean => break :expr try std.fmt.bufPrint(&expr_buf, "ember_p[{d}] > 0.5", .{pd.offset}),
                .vec2 => break :expr try std.fmt.bufPrint(&expr_buf, "vec2(ember_p[{d}], ember_p[{d}])", .{ pd.offset, pd.offset + 1 }),
                .vec3 => break :expr try std.fmt.bufPrint(&expr_buf, "vec3(ember_p[{d}], ember_p[{d}], ember_p[{d}])", .{ pd.offset, pd.offset + 1, pd.offset + 2 }),
                .vec4, .color => break :expr try std.fmt.bufPrint(&expr_buf, "vec4(ember_p[{d}], ember_p[{d}], ember_p[{d}], ember_p[{d}])", .{ pd.offset, pd.offset + 1, pd.offset + 2, pd.offset + 3 }),
                .texture => unreachable,
            }
        };
        const line = try std.fmt.allocPrint(allocator, "{s} {s}() {{ return {s}; }}\n", .{ ret, pd.name, expr });
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    }
    try out.appendSlice(allocator, "\n// ---- user shader ----\n");
    try out.appendSlice(allocator, user_src);
    try out.appendSlice(allocator, "\n");
    try out.appendSlice(allocator, fragment_wrapper);
    return out.toOwnedSlice(allocator);
}

/// One material instance: schema defaults packed, then writable by name.
pub const MaterialInstance = struct {
    values: [param_count]f32 = @splat(0),

    pub fn init(schema: *const Schema) MaterialInstance {
        var inst: MaterialInstance = .{};
        for (schema.params) |*pd| {
            if (pd.kind == .texture) continue;
            for (0..pd.kind.slots()) |i| {
                inst.values[pd.offset + i] = @floatCast(pd.def[i]);
            }
        }
        return inst;
    }

    /// Writes one param (clamped to its schema range for scalars/vectors).
    /// Unknown or texture params are `error.UnknownParam`: Lua gets a
    /// diagnostic, never a silent no-op.
    pub fn setParam(self: *MaterialInstance, schema: *const Schema, name: []const u8, v: [4]f64) RegistryError!void {
        const pd = schema.find(name) orelse return error.UnknownParam;
        if (pd.kind == .texture) return error.UnknownParam;
        for (0..pd.kind.slots()) |i| {
            var x = v[i];
            if (std.math.isFinite(pd.min)) x = @max(x, pd.min);
            if (std.math.isFinite(pd.max)) x = @min(x, pd.max);
            self.values[pd.offset + i] = @floatCast(x);
        }
    }

    pub fn getParam(self: *const MaterialInstance, schema: *const Schema, name: []const u8) ?[4]f64 {
        const pd = schema.find(name) orelse return null;
        if (pd.kind == .texture) return null;
        var out: [4]f64 = .{ 0, 0, 0, 0 };
        for (0..pd.kind.slots()) |i| out[i] = self.values[pd.offset + i];
        return out;
    }
};

pub const Entry = struct {
    slot: u16,
    assembled: []u8,
    schema: Schema,
};

/// Slot allocator + assembled-source cache. Re-registering identical GLSL
/// returns the existing slot (hot reload of a shader with the same text is
/// a no-op here; the backend decides on pipeline rebuilds).
pub const Registry = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    by_hash: std.AutoHashMap(u64, u16) = undefined,

    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator, .by_hash = std.AutoHashMap(u64, u16).init(allocator) };
    }

    pub fn deinit(self: *Registry) void {
        for (self.entries.items) |*e| {
            self.allocator.free(e.assembled);
            e.schema.deinit(self.allocator);
        }
        self.entries.deinit(self.allocator);
        self.by_hash.deinit();
    }

    pub fn register(self: *Registry, allocator: std.mem.Allocator, user_src: []const u8, schema_res: *const resource.Resource) RegistryError!u16 {
        var schema = try parseSchema(allocator, schema_res);
        errdefer schema.deinit(allocator);
        const assembled = try assemble(allocator, user_src, &schema);
        defer allocator.free(assembled);
        const hash = std.hash.Wyhash.hash(0, assembled);
        if (self.by_hash.get(hash)) |slot| {
            schema.deinit(allocator);
            return slot;
        }
        if (self.entries.items.len >= max_user_slots) return error.RegistryFull;
        const owned = try allocator.dupe(u8, assembled);
        errdefer allocator.free(owned);
        const slot: u16 = @intCast(self.entries.items.len + 1);
        try self.entries.append(allocator, .{ .slot = slot, .assembled = owned, .schema = schema });
        schema = .{}; // ownership moved into the entry
        try self.by_hash.put(hash, slot);
        return slot;
    }

    pub fn get(self: *Registry, slot: u16) ?*Entry {
        if (slot == 0 or slot > self.entries.items.len) return null;
        return &self.entries.items[slot - 1];
    }
};

const testing = std.testing;

const shader_res_src =
    \\; Ember Resource 1
    \\uid = "asset_00000000000000aa"
    \\type = "Shader"
    \\version = 1
    \\params = [ { name = "threshold", kind = "float", default = 0.35, min = 0.0, max = 1.0 }, { name = "edge_color", kind = "color", default = (1.0, 0.55, 0.1, 1.0) }, { name = "noise_tex", kind = "texture", default = "res://noise.png" }, { name = "steps", kind = "int", default = 3.0 } ]
    \\
;

test "schema parses kinds, ranges and a texture param; offsets pack in order" {
    var diag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, shader_res_src, &diag);
    defer res.deinit(testing.allocator);
    var schema = try parseSchema(testing.allocator, &res);
    defer schema.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 6), schema.total_slots);
    try testing.expectEqual(@as(f64, 0.35), schema.find("threshold").?.def[0]);
    try testing.expectEqual(@as(u32, 1), schema.find("edge_color").?.offset);
    try testing.expectEqualStrings("res://noise.png", schema.find("noise_tex").?.texture_path.?);
}

test "assembly refuses a shader with no entry point and generates named accessors" {
    var diag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, shader_res_src, &diag);
    defer res.deinit(testing.allocator);
    var schema = try parseSchema(testing.allocator, &res);
    defer schema.deinit(testing.allocator);
    try testing.expectError(error.MissingEntry, assemble(testing.allocator, "void other() {}", &schema));
    const src =
        \\FragmentOut ember_fragment(FragmentIn fin) {
        \\    vec4 c = fin.color;
        \\    if (ember_tex1_sample(in.uv).r < threshold()) { discard; }
        \\    return FragmentOut(c, float(in.layer) / 255.0, vec4(0.5, 0.5, 1.0, 0.0));
        \\}
        \\
    ;
    const assembled = try assemble(testing.allocator, src, &schema);
    defer testing.allocator.free(assembled);
    try testing.expect(std.mem.indexOf(u8, assembled, "float threshold() { return ember_p[0]; }") != null);
    try testing.expect(std.mem.indexOf(u8, assembled, "vec4 edge_color()") != null);
    try testing.expect(std.mem.indexOf(u8, assembled, "void main()") != null);
    try testing.expect(std.mem.indexOf(u8, assembled, "ember_fragment(FragmentIn fin)") != null);
}

test "material instance packs defaults and clamps writes to the schema range" {
    var diag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, shader_res_src, &diag);
    defer res.deinit(testing.allocator);
    var schema = try parseSchema(testing.allocator, &res);
    defer schema.deinit(testing.allocator);
    var inst = MaterialInstance.init(&schema);
    try testing.expectEqual(@as(f32, 0.35), inst.values[0]);
    try inst.setParam(&schema, "threshold", .{ 7.0, 0, 0, 0 });
    try testing.expectEqual(@as(f32, 1.0), inst.values[0]);
    try testing.expectError(error.UnknownParam, inst.setParam(&schema, "nope", .{ 0, 0, 0, 0 }));
    try testing.expectError(error.UnknownParam, inst.setParam(&schema, "noise_tex", .{ 0, 0, 0, 0 }));
    // Values live in the f32 block; the f64 read-back is the widened f32.
    try testing.expectEqual(@as(f64, @as(f32, 0.55)), inst.getParam(&schema, "edge_color").?[1]);
}

test "abi prelude and wrapper agree on the fragment contract names" {
    // A name mismatch here is invisible until the GL driver compiles a user
    // shader. Pin the contract textually.
    try testing.expect(std.mem.indexOf(u8, abi_source, "struct FragmentOut") != null);
    try testing.expect(std.mem.indexOf(u8, abi_source, "struct FragmentIn") != null);
    try testing.expect(std.mem.indexOf(u8, abi_source, "vec4 ember_tex1_sample(vec2 uv)") != null);
    try testing.expect(std.mem.indexOf(u8, fragment_wrapper, "void main()") != null);
    try testing.expect(std.mem.indexOf(u8, fragment_wrapper, "ember_fragment(fin)") != null);
    // The user's definition lives in their file, never as a prototype here
    // (the doc comment example mentions the signature, so match the `;` form).
    try testing.expect(std.mem.indexOf(u8, abi_source, "ember_fragment(FragmentIn fin);") == null);
}

test "registry assigns slots from 1 and deduplicates identical shaders" {
    var diag: resource.Diag = .{};
    var res = try resource.parse(testing.allocator, shader_res_src, &diag);
    defer res.deinit(testing.allocator);
    var reg = Registry.init(testing.allocator);
    defer reg.deinit();
    const src = "FragmentOut ember_fragment(FragmentIn fin) { return FragmentOut(in.color, 0.0, vec4(0.5,0.5,1.0,0.0)); }\n";
    const a = try reg.register(testing.allocator, src, &res);
    const b = try reg.register(testing.allocator, src, &res);
    try testing.expectEqual(@as(u16, 1), a);
    try testing.expectEqual(a, b);
    try testing.expect(reg.get(0) == null);
    try testing.expect(reg.get(1) != null);
}
