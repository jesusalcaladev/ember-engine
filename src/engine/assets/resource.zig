//! `resource` — the `.ember` resource format (F1 of
//! `PLAN_EDITOR_SHADERS_BLUEPRINTS.md`): Ember's own equivalent of Godot's
//! `.tres`, covering every non-scene resource (Material, Shader, Blueprint,
//! Curve) in ONE canonical text format.
//!
//! Format (see the plan for the rationale):
//!
//! ```
//! ; Ember Resource 1
//! uid     = "asset_0123…"
//! type    = "Material"
//! version = 1
//! deps    = ["res://shaders/dissolve.wgsl"]
//! shader  = "res://shaders/dissolve.wgsl"
//! params  = { threshold = 0.35, edge_color = (1.0, 0.55, 0.1, 1.0) }
//! ```
//!
//! Rules that make it a contract rather than a suggestion:
//! - **Canonical encoding.** `encode` writes the header in fixed order and
//!   every float through Zig's round-tripping float formatter (with `.0`
//!   appended when the shortest form has no `.`/`e`, so a float can never be
//!   re-read as an int). `parse(encode(parse(x)))` re-encodes byte-identical.
//! - **Identity in the file, not the path.** `uid` is the asset registry GUID
//!   string; renaming the file does not rename the resource.
//! - **Closed type list.** `type` must be one of `known_types`; an unknown
//!   type is a parse diagnostic, never a silent generic blob.
//! - **Errors carry a line.** Every `InvalidResource` fills `Diag` with the
//!   1-based line and a message; the editor's Problems panel consumes it.
//!
//! Load/bake-time only, like the rest of the asset layer (spec §3.5).

const std = @import("std");

pub const ParseError = error{ InvalidResource, OutOfMemory };

pub const Diag = struct {
    line: usize = 0,
    msg_buf: [96]u8 = @splat(0),
    msg_len: usize = 0,

    pub fn message(self: *const Diag) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    fn set(self: *Diag, line: usize, comptime fmt: []const u8, args: anytype) void {
        self.line = line;
        const written = std.fmt.bufPrint(self.msg_buf[0..], fmt, args) catch {
            self.msg_len = 0;
            return;
        };
        self.msg_len = written.len;
    }
};

/// The resource types v1 knows. Appending a type is a one-line change here
/// plus its loader; the format itself does not change.
pub const known_types = [_][]const u8{ "Material", "Shader", "Weave", "Blueprint", "Curve", "Data" };

pub fn isKnownType(name: []const u8) bool {
    for (known_types) |t| {
        if (std.mem.eql(u8, t, name)) return true;
    }
    return false;
}

/// One parsed value. Owned: strings are duplicated, arrays/tables own their
/// elements recursively. `vec` is a fixed-shape numeric vector `(x, y, …)`.
pub const Value = union(enum) {
    boolean: bool,
    integer: i64,
    float: f64,
    string: []u8,
    vec: []f64,
    array: []Value,
    /// Inline struct, optionally typed: `Curve { points = … }` or plain `{ … }`.
    table: Table,

    pub const Table = struct {
        type_name: ?[]u8 = null,
        fields: []Field,
    };

    pub const Field = struct {
        name: []u8,
        value: Value,
    };

    pub fn deinit(self: *Value, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .vec => |v| allocator.free(v),
            .array => |items| {
                for (items) |*it| it.deinit(allocator);
                allocator.free(items);
            },
            .table => |*t| {
                if (t.type_name) |n| allocator.free(n);
                for (t.fields) |*f| {
                    allocator.free(f.name);
                    f.value.deinit(allocator);
                }
                allocator.free(t.fields);
            },
            else => {},
        }
    }

    pub fn asTable(self: *const Value) ?*const Table {
        return switch (self.*) {
            .table => |*t| t,
            else => null,
        };
    }
};

pub const Resource = struct {
    uid: []u8,
    type_name: []u8,
    version: u32,
    deps: [][]u8,
    fields: []Value.Field,

    pub fn deinit(self: *Resource, allocator: std.mem.Allocator) void {
        allocator.free(self.uid);
        allocator.free(self.type_name);
        for (self.deps) |d| allocator.free(d);
        allocator.free(self.deps);
        for (self.fields) |*f| {
            allocator.free(f.name);
            f.value.deinit(allocator);
        }
        allocator.free(self.fields);
        self.* = undefined;
    }

    pub fn field(self: *const Resource, name: []const u8) ?*const Value {
        for (self.fields) |*f| {
            if (std.mem.eql(u8, f.name, name)) return &f.value;
        }
        return null;
    }

    pub fn fieldString(self: *const Resource, name: []const u8) ?[]const u8 {
        const v = self.field(name) orelse return null;
        return switch (v.*) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn fieldFloat(self: *const Resource, name: []const u8, fallback: f64) f64 {
        const v = self.field(name) orelse return fallback;
        return switch (v.*) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => fallback,
        };
    }

    pub fn fieldInt(self: *const Resource, name: []const u8, fallback: i64) i64 {
        const v = self.field(name) orelse return fallback;
        return switch (v.*) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f),
            else => fallback,
        };
    }

    pub fn fieldBool(self: *const Resource, name: []const u8, fallback: bool) bool {
        const v = self.field(name) orelse return fallback;
        return switch (v.*) {
            .boolean => |b| b,
            else => fallback,
        };
    }
};

/// True when the bytes start with the resource banner line. Content sniff,
/// same rule as every other importer (`import.zig`): bytes, not extension.
pub fn looksLikeResource(bytes: []const u8) bool {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        return std.mem.startsWith(u8, t, "; Ember Resource");
    }
    return false;
}

const max_depth = 16;

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    line: usize = 1,
    diag: ?*Diag = null,

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) error{InvalidResource} {
        if (self.diag) |d| d.set(self.line, fmt, args);
        return error.InvalidResource;
    }

    fn peek(self: *const Parser) ?u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else null;
    }

    fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '\n') {
                self.line += 1;
                self.pos += 1;
            } else if (c == ' ' or c == '\t' or c == '\r') {
                self.pos += 1;
            } else if (c == ';') {
                // Comment to end of line (the banner line is one).
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else break;
        }
    }

    fn expect(self: *Parser, ch: u8) ParseError!void {
        self.skipWs();
        if (self.peek() != ch) return self.fail("expected '{c}'", .{ch});
        self.pos += 1;
    }

    fn parseIdent(self: *Parser) ParseError![]const u8 {
        self.skipWs();
        const start = self.pos;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                self.pos += 1;
            } else break;
        }
        if (self.pos == start) return self.fail("expected a name", .{});
        return self.src[start..self.pos];
    }

    fn parseString(self: *Parser, allocator: std.mem.Allocator) ParseError![]u8 {
        self.skipWs();
        if (self.peek() != '"') return self.fail("expected a string", .{});
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        while (true) {
            const c = self.peek() orelse return self.fail("unterminated string", .{});
            if (c == '"') {
                self.pos += 1;
                break;
            }
            if (c == '\\') {
                self.pos += 1;
                const e = self.peek() orelse return self.fail("unterminated escape", .{});
                self.pos += 1;
                try out.append(allocator, switch (e) {
                    'n' => '\n',
                    't' => '\t',
                    '"' => '"',
                    '\\' => '\\',
                    else => return self.fail("unknown escape '\\{c}'", .{e}),
                });
                continue;
            }
            if (c == '\n') return self.fail("unterminated string", .{});
            try out.append(allocator, c);
            self.pos += 1;
        }
        return out.toOwnedSlice(allocator);
    }

    fn parseNumber(self: *Parser) ParseError!Value {
        self.skipWs();
        const start = self.pos;
        if (self.peek() == '-' or self.peek() == '+') self.pos += 1;
        var is_float = false;
        var any_digit = false;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (std.ascii.isDigit(c)) {
                any_digit = true;
                self.pos += 1;
            } else if (c == '.' or c == 'e' or c == 'E') {
                is_float = true;
                self.pos += 1;
                if (c != '.' and self.pos < self.src.len and (self.src[self.pos] == '-' or self.src[self.pos] == '+')) self.pos += 1;
            } else break;
        }
        const text = self.src[start..self.pos];
        if (!any_digit) return self.fail("expected a number", .{});
        if (is_float) {
            const f = std.fmt.parseFloat(f64, text) catch return self.fail("bad number '{s}'", .{text});
            if (!std.math.isFinite(f)) return self.fail("non-finite number '{s}'", .{text});
            return .{ .float = f };
        }
        const i = std.fmt.parseInt(i64, text, 10) catch return self.fail("bad integer '{s}'", .{text});
        return .{ .integer = i };
    }

    fn parseValue(self: *Parser, allocator: std.mem.Allocator, depth: usize) ParseError!Value {
        if (depth > max_depth) return self.fail("nesting too deep", .{});
        self.skipWs();
        const c = self.peek() orelse return self.fail("expected a value", .{});
        switch (c) {
            '"' => return .{ .string = try self.parseString(allocator) },
            '(' => {
                self.pos += 1;
                var items: std.ArrayList(f64) = .empty;
                errdefer items.deinit(allocator);
                while (true) {
                    self.skipWs();
                    if (self.peek() == ')') {
                        self.pos += 1;
                        break;
                    }
                    const v = try self.parseNumber();
                    try items.append(allocator, switch (v) {
                        .float => |f| f,
                        .integer => |i| @floatFromInt(i),
                        else => unreachable,
                    });
                    self.skipWs();
                    if (self.peek() == ',') self.pos += 1;
                }
                return .{ .vec = try items.toOwnedSlice(allocator) };
            },
            '[' => {
                self.pos += 1;
                var items: std.ArrayList(Value) = .empty;
                errdefer {
                    for (items.items) |*it| it.deinit(allocator);
                    items.deinit(allocator);
                }
                while (true) {
                    self.skipWs();
                    if (self.peek() == ']') {
                        self.pos += 1;
                        break;
                    }
                    try items.append(allocator, try self.parseValue(allocator, depth + 1));
                    self.skipWs();
                    if (self.peek() == ',') self.pos += 1;
                }
                return .{ .array = try items.toOwnedSlice(allocator) };
            },
            '{' => return self.parseTable(allocator, depth, null),
            else => {
                if (std.ascii.isDigit(c) or c == '-' or c == '+') return self.parseNumber();
                // Bare word: true/false, or a typed table `Curve { … }`.
                const word = try self.parseIdent();
                if (std.mem.eql(u8, word, "true")) return .{ .boolean = true };
                if (std.mem.eql(u8, word, "false")) return .{ .boolean = false };
                self.skipWs();
                if (self.peek() == '{') {
                    const name_copy = try allocator.dupe(u8, word);
                    errdefer allocator.free(name_copy);
                    return self.parseTable(allocator, depth, name_copy);
                }
                return self.fail("unknown literal '{s}'", .{word});
            },
        }
    }

    fn parseTable(self: *Parser, allocator: std.mem.Allocator, depth: usize, type_name: ?[]u8) ParseError!Value {
        try self.expect('{');
        var fields: std.ArrayList(Value.Field) = .empty;
        errdefer {
            if (type_name) |n| allocator.free(n);
            for (fields.items) |*f| {
                allocator.free(f.name);
                f.value.deinit(allocator);
            }
            fields.deinit(allocator);
        }
        while (true) {
            self.skipWs();
            if (self.peek() == '}') {
                self.pos += 1;
                break;
            }
            const name = try self.parseIdent();
            for (fields.items) |f| {
                if (std.mem.eql(u8, f.name, name)) return self.fail("duplicate field '{s}'", .{name});
            }
            try self.expect('=');
            const value = try self.parseValue(allocator, depth + 1);
            const name_copy = try allocator.dupe(u8, name);
            fields.append(allocator, .{ .name = name_copy, .value = value }) catch |e| {
                allocator.free(name_copy);
                var v = value;
                v.deinit(allocator);
                return e;
            };
            self.skipWs();
            if (self.peek() == ',') self.pos += 1;
        }
        return .{ .table = .{ .type_name = type_name, .fields = try fields.toOwnedSlice(allocator) } };
    }

    fn parseTopFields(self: *Parser, allocator: std.mem.Allocator) ParseError![]Value.Field {
        var fields: std.ArrayList(Value.Field) = .empty;
        errdefer {
            for (fields.items) |*f| {
                allocator.free(f.name);
                f.value.deinit(allocator);
            }
            fields.deinit(allocator);
        }
        while (true) {
            self.skipWs();
            if (self.peek() == null) break;
            const name = try self.parseIdent();
            for (fields.items) |f| {
                if (std.mem.eql(u8, f.name, name)) return self.fail("duplicate field '{s}'", .{name});
            }
            try self.expect('=');
            var value = try self.parseValue(allocator, 0);
            errdefer value.deinit(allocator);
            try fields.append(allocator, .{ .name = try allocator.dupe(u8, name), .value = value });
        }
        return fields.toOwnedSlice(allocator);
    }
};

fn fieldMut(res: *Resource, name: []const u8) ?*Value {
    for (res.fields) |*f| {
        if (std.mem.eql(u8, f.name, name)) return &f.value;
    }
    return null;
}

/// Sets (or appends) float `x`/`y` fields on the `nodes` entry whose `id`
/// matches — the editor canvas writes node positions back through here.
/// Returns false when no such node exists.
pub fn setNodePosition(allocator: std.mem.Allocator, res: *Resource, node_id: u32, x: f32, y: f32) !bool {
    const nodes = res.field("nodes") orelse return false;
    if (nodes.* != .array) return false;
    for (nodes.array) |*item| {
        const table = switch (item.*) {
            .table => |*t| t,
            else => continue,
        };
        var found = false;
        for (table.fields) |*tf| {
            if (std.mem.eql(u8, tf.name, "id") and tf.value == .integer and tf.value.integer == node_id) found = true;
        }
        if (!found) continue;
        try setFloatField(allocator, table, "x", x);
        try setFloatField(allocator, table, "y", y);
        return true;
    }
    return false;
}

fn setFloatField(allocator: std.mem.Allocator, table: *Value.Table, name: []const u8, v: f32) !void {
    for (table.fields) |*tf| {
        if (std.mem.eql(u8, tf.name, name)) {
            tf.value.deinit(allocator);
            tf.value = .{ .float = @floatCast(v) };
            return;
        }
    }
    var fields: std.ArrayList(Value.Field) = .empty;
    defer fields.deinit(allocator);
    try fields.appendSlice(allocator, table.fields);
    try fields.append(allocator, .{
        .name = try allocator.dupe(u8, name),
        .value = .{ .float = @floatCast(v) },
    });
    const owned = try fields.toOwnedSlice(allocator);
    if (table.fields.len > 0) allocator.free(table.fields);
    table.fields = owned;
}

/// Graph editing (F9): structural ops the editor canvases drive, all
/// mutating the parsed resource in place so `encode` writes the new graph
/// back whole. Node/link tables keep declaration order (append = new node
/// at the end, which is also where the editor's placed pool expects it).

fn tableFieldMut(table: *Value.Table, name: []const u8) ?*Value {
    for (table.fields) |*tf| {
        if (std.mem.eql(u8, tf.name, name)) return &tf.value;
    }
    return null;
}

/// Sets (or appends) a string `label` field on a node — the editor's
/// display name for the node (F9 rename). False when the node is absent.
pub fn setNodeLabel(allocator: std.mem.Allocator, res: *Resource, node_id: u32, label: []const u8) !bool {
    const nodes = fieldMut(res, "nodes") orelse return false;
    if (nodes.* != .array) return false;
    for (nodes.array) |*item| {
        const table = switch (item.*) {
            .table => |*t| t,
            else => continue,
        };
        var found = false;
        for (table.fields) |*tf| {
            if (std.mem.eql(u8, tf.name, "id") and tf.value == .integer and tf.value.integer == node_id) found = true;
        }
        if (!found) continue;
        for (table.fields) |*tf| {
            if (std.mem.eql(u8, tf.name, "label")) {
                tf.value.deinit(allocator);
                tf.value = .{ .string = try allocator.dupe(u8, label) };
                return true;
            }
        }
        var fields: std.ArrayList(Value.Field) = .empty;
        defer fields.deinit(allocator);
        try fields.appendSlice(allocator, table.fields);
        try fields.append(allocator, .{ .name = try allocator.dupe(u8, "label"), .value = .{ .string = try allocator.dupe(u8, label) } });
        const owned = try fields.toOwnedSlice(allocator);
        if (table.fields.len > 0) allocator.free(table.fields);
        table.fields = owned;
        return true;
    }
    return false;
}

/// Appends a node `{ id, kind, x, y }` and returns its id (max existing + 1,
/// never reusing a deleted id while the file lives). False when there is no
/// `nodes` array to append to.
pub fn addNode(allocator: std.mem.Allocator, res: *Resource, kind: []const u8, x: f32, y: f32) !u32 {
    const nodes = fieldMut(res, "nodes") orelse return error.InvalidResource;
    if (nodes.* != .array) return error.InvalidResource;
    var max_id: u32 = 0;
    for (nodes.array) |*item| {
        const table = switch (item.*) {
            .table => |*t| t,
            else => continue,
        };
        if (tableFieldMut(table, "id")) |idv| {
            if (idv.* == .integer and idv.integer > 0) {
                const v: u32 = @intCast(idv.integer);
                max_id = @max(max_id, v);
            }
        }
    }
    const new_id = max_id + 1;
    var fields: std.ArrayList(Value.Field) = .empty;
    defer fields.deinit(allocator);
    try fields.append(allocator, .{ .name = try allocator.dupe(u8, "id"), .value = .{ .integer = new_id } });
    errdefer allocator.free(fields.items[0].name);
    try fields.append(allocator, .{ .name = try allocator.dupe(u8, "kind"), .value = .{ .string = try allocator.dupe(u8, kind) } });
    try fields.append(allocator, .{ .name = try allocator.dupe(u8, "x"), .value = .{ .float = @floatCast(x) } });
    try fields.append(allocator, .{ .name = try allocator.dupe(u8, "y"), .value = .{ .float = @floatCast(y) } });
    const items = try allocator.alloc(Value, nodes.array.len + 1);
    errdefer allocator.free(items);
    @memcpy(items[0..nodes.array.len], nodes.array);
    items[nodes.array.len] = .{ .table = .{ .type_name = null, .fields = try fields.toOwnedSlice(allocator) } };
    if (nodes.array.len > 0) allocator.free(nodes.array);
    nodes.array = items;
    return new_id;
}

/// Removes a node and every link touching it. False when absent.
pub fn deleteNode(allocator: std.mem.Allocator, res: *Resource, node_id: u32) !bool {
    const nodes = fieldMut(res, "nodes") orelse return false;
    if (nodes.* != .array) return false;
    var idx: ?usize = null;
    for (nodes.array, 0..) |*item, i| {
        const table = switch (item.*) {
            .table => |*t| t,
            else => continue,
        };
        if (tableFieldMut(table, "id")) |idv| {
            if (idv.* == .integer and idv.integer == node_id) idx = i;
        }
    }
    const at = idx orelse return false;
    var removed = nodes.array[at];
    removed.deinit(allocator);
    const fresh = try allocator.alloc(Value, nodes.array.len - 1);
    @memcpy(fresh[0..at], nodes.array[0..at]);
    @memcpy(fresh[at..], nodes.array[at + 1 ..]);
    if (nodes.array.len > 0) allocator.free(nodes.array);
    nodes.array = fresh;
    // Links touching the node go with it.
    if (fieldMut(res, "links")) |links_v| {
        if (links_v.* == .array) {
            var kept: std.ArrayList(Value) = .empty;
            defer kept.deinit(allocator);
            for (links_v.array) |*item| {
                const table = switch (item.*) {
                    .table => |*t| t,
                    else => {
                        try kept.append(allocator, item.*);
                        continue;
                    },
                };
                const touches = (tableFieldMut(table, "from_node") != null and tableFieldMut(table, "from_node").?.* == .integer and tableFieldMut(table, "from_node").?.integer == node_id) or
                    (tableFieldMut(table, "to_node") != null and tableFieldMut(table, "to_node").?.* == .integer and tableFieldMut(table, "to_node").?.integer == node_id);
                if (touches) {
                    var gone = item.*;
                    gone.deinit(allocator);
                } else {
                    try kept.append(allocator, item.*);
                }
            }
            const owned = try kept.toOwnedSlice(allocator);
            if (links_v.array.len > 0) allocator.free(links_v.array);
            links_v.array = owned;
        }
    }
    return true;
}

/// Appends a link table. `from_port` may be null (shader graphs omit it);
/// an existing identical link is replaced, never duplicated (rewire).
pub fn addLink(allocator: std.mem.Allocator, res: *Resource, from_node: u32, from_port: ?[]const u8, to_node: u32, to_port: []const u8) !void {
    const links = fieldMut(res, "links") orelse return error.InvalidResource;
    if (links.* != .array) return error.InvalidResource;
    _ = try deleteLink(allocator, res, from_node, from_port, to_node, to_port);
    var fields: std.ArrayList(Value.Field) = .empty;
    defer fields.deinit(allocator);
    try fields.append(allocator, .{ .name = try allocator.dupe(u8, "from_node"), .value = .{ .integer = from_node } });
    if (from_port) |fp| {
        try fields.append(allocator, .{ .name = try allocator.dupe(u8, "from_port"), .value = .{ .string = try allocator.dupe(u8, fp) } });
    }
    try fields.append(allocator, .{ .name = try allocator.dupe(u8, "to_node"), .value = .{ .integer = to_node } });
    try fields.append(allocator, .{ .name = try allocator.dupe(u8, "to_port"), .value = .{ .string = try allocator.dupe(u8, to_port) } });
    const items = try allocator.alloc(Value, links.array.len + 1);
    errdefer allocator.free(items);
    @memcpy(items[0..links.array.len], links.array);
    items[links.array.len] = .{ .table = .{ .type_name = null, .fields = try fields.toOwnedSlice(allocator) } };
    if (links.array.len > 0) allocator.free(links.array);
    links.array = items;
}

/// Removes the link matching all four endpoints. False when absent.
pub fn deleteLink(allocator: std.mem.Allocator, res: *Resource, from_node: u32, from_port: ?[]const u8, to_node: u32, to_port: []const u8) !bool {
    const links = fieldMut(res, "links") orelse return false;
    if (links.* != .array) return false;
    var kept: std.ArrayList(Value) = .empty;
    defer kept.deinit(allocator);
    var removed_any = false;
    for (links.array) |*item| {
        const table = switch (item.*) {
            .table => |*t| t,
            else => {
                try kept.append(allocator, item.*);
                continue;
            },
        };
        const from_ok = tableFieldMut(table, "from_node") != null and tableFieldMut(table, "from_node").?.* == .integer and tableFieldMut(table, "from_node").?.integer == from_node;
        const to_ok = tableFieldMut(table, "to_node") != null and tableFieldMut(table, "to_node").?.* == .integer and tableFieldMut(table, "to_node").?.integer == to_node;
        const port_ok = blk: {
            const tp = tableFieldMut(table, "to_port");
            if (tp == null or tp.?.* != .string) break :blk false;
            break :blk std.mem.eql(u8, tp.?.string, to_port);
        };
        const from_port_ok = blk: {
            const fp = tableFieldMut(table, "from_port");
            if (from_port) |want| {
                break :blk fp != null and fp.?.* == .string and std.mem.eql(u8, fp.?.string, want);
            }
            break :blk fp == null or fp.?.* != .string;
        };
        if (from_ok and to_ok and port_ok and from_port_ok) {
            var gone = item.*;
            gone.deinit(allocator);
            removed_any = true;
        } else {
            try kept.append(allocator, item.*);
        }
    }
    if (!removed_any) return false;
    const owned = try kept.toOwnedSlice(allocator);
    if (links.array.len > 0) allocator.free(links.array);
    links.array = owned;
    return true;
}

/// The first still-unconnected input port for a node kind (shader graphs):
/// Output/Tint take `color`, Mix takes a/b/t in that order; source nodes
/// have none. Null when every pin is taken or the kind takes no input.
pub fn firstFreeInputPort(res: *Resource, kind: []const u8, to_node: u32) ?[]const u8 {
    const candidates: []const []const u8 = if (std.mem.eql(u8, kind, "Output") or std.mem.eql(u8, kind, "Tint"))
        &.{ "color" }
    else if (std.mem.eql(u8, kind, "Mix"))
        &.{ "a", "b", "t" }
    else
        return null;
    const links = res.field("links") orelse return candidates[0];
    if (links.* != .array) return candidates[0];
    for (candidates) |cand| {
        var taken = false;
        for (links.array) |*item| {
            const table = switch (item.*) {
                .table => |*t| t,
                else => continue,
            };
            const to_v = tableFieldMut(table, "to_node") orelse continue;
            const port_v = tableFieldMut(table, "to_port") orelse continue;
            if (to_v.* == .integer and to_v.integer == to_node and port_v.* == .string and std.mem.eql(u8, port_v.string, cand)) taken = true;
        }
        if (!taken) return cand;
    }
    return null;
}

/// Parses one `.ember` document. On `error.InvalidResource`, `diag` (when
/// given) holds the line and message. The result owns duplicated strings;
/// call `deinit` on it.
pub fn parse(allocator: std.mem.Allocator, src: []const u8, diag: ?*Diag) ParseError!Resource {
    var p = Parser{ .src = src, .diag = diag };
    const all = p.parseTopFields(allocator) catch |e| {
        if (e == error.InvalidResource and diag == null) return error.InvalidResource;
        return e;
    };
    // Ownership: nothing is transferred out of `all` until every header
    // field has been validated, so the error path frees each field exactly
    // once (name + value) and the success path moves each field exactly once.
    var uid: ?[]const u8 = null;
    var type_name: ?[]const u8 = null;
    var version: u32 = 0;
    var have_version = false;
    var deps_field: ?*Value = null;
    for (all) |*f| {
        if (std.mem.eql(u8, f.name, "uid")) {
            if (f.value != .string) {
                if (diag) |d| d.set(1, "uid must be a string", .{});
                freeFields(allocator, all);
                return error.InvalidResource;
            }
            uid = f.value.string;
        } else if (std.mem.eql(u8, f.name, "type")) {
            if (f.value != .string) {
                if (diag) |d| d.set(1, "type must be a string", .{});
                freeFields(allocator, all);
                return error.InvalidResource;
            }
            type_name = f.value.string;
        } else if (std.mem.eql(u8, f.name, "version")) {
            if (f.value != .integer or f.value.integer < 0) {
                if (diag) |d| d.set(1, "version must be a non-negative integer", .{});
                freeFields(allocator, all);
                return error.InvalidResource;
            }
            version = @intCast(f.value.integer);
            have_version = true;
        } else if (std.mem.eql(u8, f.name, "deps")) {
            if (f.value != .array) {
                if (diag) |d| d.set(1, "deps must be an array of strings", .{});
                freeFields(allocator, all);
                return error.InvalidResource;
            }
            for (f.value.array) |*item| {
                if (item.* != .string) {
                    if (diag) |d| d.set(1, "deps must be an array of strings", .{});
                    freeFields(allocator, all);
                    return error.InvalidResource;
                }
            }
            deps_field = &f.value;
        }
    }
    if (uid == null or type_name == null or !have_version) {
        if (diag) |d| {
            if (uid == null) d.set(1, "missing required header field 'uid'", .{})
            else if (type_name == null) d.set(1, "missing required header field 'type'", .{})
            else d.set(1, "missing required header field 'version'", .{});
        }
        freeFields(allocator, all);
        return error.InvalidResource;
    }
    if (!isKnownType(type_name.?)) {
        if (diag) |d| d.set(1, "unknown resource type '{s}'", .{type_name.?});
        freeFields(allocator, all);
        return error.InvalidResource;
    }
    // Success path: move ownership field by field.
    var res_fields: std.ArrayList(Value.Field) = .empty;
    var deps: [][]u8 = &.{};
    var deps_owned = false;
    errdefer {
        for (res_fields.items) |*f| {
            allocator.free(f.name);
            f.value.deinit(allocator);
        }
        res_fields.deinit(allocator);
        if (deps_owned) {
            for (deps) |d| allocator.free(d);
            allocator.free(deps);
        }
    }
    if (deps_field) |df| {
        var list: std.ArrayList([]u8) = .empty;
        errdefer list.deinit(allocator);
        for (df.array) |*item| try list.append(allocator, item.string);
        deps = try list.toOwnedSlice(allocator);
        deps_owned = true;
        allocator.free(df.array);
    }
    for (all) |*f| {
        if (isHeaderField(f.name)) {
            allocator.free(f.name);
        } else {
            try res_fields.append(allocator, f.*);
        }
    }
    allocator.free(all);
    return .{
        .uid = @constCast(uid.?),
        .type_name = @constCast(type_name.?),
        .version = version,
        .deps = deps,
        .fields = try res_fields.toOwnedSlice(allocator),
    };
}

fn isHeaderField(name: []const u8) bool {
    return std.mem.eql(u8, name, "uid") or std.mem.eql(u8, name, "type") or
        std.mem.eql(u8, name, "version") or std.mem.eql(u8, name, "deps");
}

fn freeFields(allocator: std.mem.Allocator, fields: []Value.Field) void {
    for (fields) |*f| {
        allocator.free(f.name);
        f.value.deinit(allocator);
    }
    allocator.free(fields);
}

/// Canonical encoding: fixed header order, floats round-tripping, strings
/// quoted with the escapes the parser accepts. Byte-stable across runs.
pub fn encode(allocator: std.mem.Allocator, res: *const Resource) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "; Ember Resource 1\n");
    try writeField(allocator, &out, "uid", &.{ .string = res.uid });
    try writeField(allocator, &out, "type", &.{ .string = res.type_name });
    {
        var vbuf: [32]u8 = undefined;
        try out.appendSlice(allocator, try std.fmt.bufPrint(&vbuf, "version = {d}\n", .{res.version}));
    }
    if (res.deps.len > 0) {
        var dv: std.ArrayList(Value) = .empty;
        defer dv.deinit(allocator);
        for (res.deps) |d| try dv.append(allocator, .{ .string = @constCast(d) });
        try writeField(allocator, &out, "deps", &.{ .array = dv.items });
    }
    for (res.fields) |*f| try writeField(allocator, &out, f.name, &f.value);
    return out.toOwnedSlice(allocator);
}

fn writeField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, v: *const Value) !void {
    try out.appendSlice(allocator, name);
    try out.appendSlice(allocator, " = ");
    try writeValue(allocator, out, v);
    try out.appendSlice(allocator, "\n");
}

fn writeFloat(allocator: std.mem.Allocator, out: *std.ArrayList(u8), f: f64) !void {
    if (!std.math.isFinite(f)) return error.InvalidResource;
    var buf: [64]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{d}", .{f});
    try out.appendSlice(allocator, s);
    if (std.mem.indexOfScalar(u8, s, '.') == null and std.mem.indexOfScalar(u8, s, 'e') == null and std.mem.indexOfScalar(u8, s, 'E') == null) {
        try out.appendSlice(allocator, ".0");
    }
}

fn writeString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

fn writeValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), v: *const Value) !void {
    switch (v.*) {
        .boolean => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |i| {
            var buf: [32]u8 = undefined;
            try out.appendSlice(allocator, try std.fmt.bufPrint(&buf, "{d}", .{i}));
        },
        .float => |f| try writeFloat(allocator, out, f),
        .string => |s| try writeString(allocator, out, s),
        .vec => |vec| {
            try out.append(allocator, '(');
            for (vec, 0..) |f, idx| {
                if (idx > 0) try out.appendSlice(allocator, ", ");
                try writeFloat(allocator, out, f);
            }
            try out.append(allocator, ')');
        },
        .array => |items| {
            try out.append(allocator, '[');
            for (items, 0..) |*it, idx| {
                if (idx > 0) try out.appendSlice(allocator, ", ");
                try writeValue(allocator, out, it);
            }
            try out.append(allocator, ']');
        },
        .table => |*t| {
            if (t.type_name) |n| {
                try out.appendSlice(allocator, n);
                try out.append(allocator, ' ');
            }
            try out.append(allocator, '{');
            for (t.fields, 0..) |*f, idx| {
                if (idx > 0) try out.appendSlice(allocator, ", ");
                try out.appendSlice(allocator, f.name);
                try out.appendSlice(allocator, " = ");
                try writeValue(allocator, out, &f.value);
            }
            try out.append(allocator, '}');
        },
    }
}

const testing = std.testing;

const sample =
    \\; Ember Resource 1
    \\uid = "asset_0123456789abcdef"
    \\type = "Material"
    \\version = 1
    \\deps = ["res://shaders/dissolve.wgsl"]
    \\shader = "res://shaders/dissolve.wgsl"
    \\blend = "alpha"
    \\params = { threshold = 0.35, edge_color = (1.0, 0.55, 0.1, 1.0), curve = Curve { points = [(0.0, 0.0), (1.0, 1.0)] } }
    \\
;

test "material resource parses and re-encodes byte-identical" {
    var diag: Diag = .{};
    var r = try parse(testing.allocator, sample, &diag);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("Material", r.type_name);
    try testing.expectEqual(@as(u32, 1), r.version);
    try testing.expectEqual(@as(usize, 1), r.deps.len);
    try testing.expectEqualStrings("res://shaders/dissolve.wgsl", r.fieldString("shader").?);
    const params = r.field("params").?.asTable().?;
    try testing.expectEqual(@as(f64, 0.35), params.fields[0].value.float);
    const once = try encode(testing.allocator, &r);
    defer testing.allocator.free(once);
    var r2 = try parse(testing.allocator, once, &diag);
    defer r2.deinit(testing.allocator);
    const twice = try encode(testing.allocator, &r2);
    defer testing.allocator.free(twice);
    try testing.expectEqualStrings(once, twice);
}

test "floats keep their type and bits across a round trip" {
    const src =
        \\; Ember Resource 1
        \\uid = "asset_0000000000000001"
        \\type = "Curve"
        \\version = 2
        \\a = 1.0
        \\b = 0.1
        \\c = 7
        \\d = -2.5e-3
        \\
    ;
    var diag: Diag = .{};
    var r = try parse(testing.allocator, src, &diag);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(std.meta.activeTag(r.field("a").?.*), .float);
    try testing.expectEqual(std.meta.activeTag(r.field("c").?.*), .integer);
    const enc = try encode(testing.allocator, &r);
    defer testing.allocator.free(enc);
    var r2 = try parse(testing.allocator, enc, &diag);
    defer r2.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, @bitCast(r.field("b").?.float)), @as(u64, @bitCast(r2.field("b").?.float)));
    try testing.expectEqual(@as(u64, @bitCast(r.field("d").?.float)), @as(u64, @bitCast(r2.field("d").?.float)));
    try testing.expectEqual(std.meta.activeTag(r2.field("a").?.*), .float);
}

test "unknown type, duplicate field and missing header are diagnostics, not crashes" {
    var diag: Diag = .{};
    const bad_type =
        \\; Ember Resource 1
        \\uid = "asset_0000000000000002"
        \\type = "Nope"
        \\version = 1
        \\
    ;
    try testing.expectError(error.InvalidResource, parse(testing.allocator, bad_type, &diag));
    try testing.expect(diag.line > 0);
    try testing.expect(std.mem.indexOf(u8, diag.message(), "unknown resource type") != null);

    const dup =
        \\; Ember Resource 1
        \\uid = "asset_0000000000000003"
        \\type = "Material"
        \\version = 1
        \\a = 1
        \\a = 2
        \\
    ;
    try testing.expectError(error.InvalidResource, parse(testing.allocator, dup, &diag));
    try testing.expectEqual(@as(usize, 6), diag.line);

    const no_uid =
        \\; Ember Resource 1
        \\type = "Material"
        \\version = 1
        \\
    ;
    try testing.expectError(error.InvalidResource, parse(testing.allocator, no_uid, &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "uid") != null);
}

test "the shipped shader/blueprint demo resources parse" {
    const paths = [_][]const u8{
        "samples/shader-blueprint-demo/materials/dissolve.ember",
        "samples/shader-blueprint-demo/shaders/dissolve.ember",
        "samples/shader-blueprint-demo/blueprints/patrol.ember",
        "samples/shader-blueprint-demo/data/animals/fox.ember",
        "samples/shader-blueprint-demo/data/missions/first_steps.ember",
        "samples/shader-blueprint-demo/shaders/graph.ember",
    };
    const io = std.Io.Threaded.global_single_threaded.io();
    for (paths) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(bytes);
        var diag: Diag = .{};
        var r = parse(testing.allocator, bytes, &diag) catch |e| {
            std.debug.print("parse {s}: line {d}: {s}\n", .{ path, diag.line, diag.message() });
            return e;
        };
        defer r.deinit(testing.allocator);
    }
}

test "banner detection is by content" {
    try testing.expect(looksLikeResource(sample));
    try testing.expect(!looksLikeResource("uid = \"x\"\n"));
    try testing.expect(!looksLikeResource(""));
}

test "setNodePosition writes x/y fields that survive a round trip" {
    const src =
        \\; Ember Resource 1
        \\uid = "asset_0000000000000099"
        \\type = "Blueprint"
        \\version = 1
        \\nodes = [ { id = 1, kind = "EventTick" }, { id = 2, kind = "MoveBy", x = 10.0, y = 20.0 } ]
        \\
    ;
    var diag: Diag = .{};
    var r = try parse(testing.allocator, src, &diag);
    defer r.deinit(testing.allocator);

    try testing.expect(try setNodePosition(testing.allocator, &r, 2, 99.5, 42));
    try testing.expect(try setNodePosition(testing.allocator, &r, 1, 5, 6));
    try testing.expect(!try setNodePosition(testing.allocator, &r, 99, 0, 0));

    const enc = try encode(testing.allocator, &r);
    defer testing.allocator.free(enc);
    var r2 = try parse(testing.allocator, enc, &diag);
    defer r2.deinit(testing.allocator);
    const nodes = r2.field("nodes").?.array;
    const n1 = nodes[0].asTable().?;
    try testing.expectEqual(@as(f64, 5), n1.fields[2].value.float);
    try testing.expectEqualStrings("y", n1.fields[3].name);
    const n2 = nodes[1].asTable().?;
    try testing.expectApproxEqAbs(@as(f64, 99.5), n2.fields[2].value.float, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 42), n2.fields[3].value.float, 0.001);
}

test "graph ops: add/delete node and link round-trip through encode" {
    const src =
        \\; Ember Resource 1
        \\uid = "asset_0000000000000098"
        \\type = "Blueprint"
        \\version = 1
        \\nodes = [ { id = 1, kind = "EventTick" }, { id = 2, kind = "MoveBy" } ]
        \\links = [ { from_node = 1, from_port = "then", to_node = 2 } ]
        \\
    ;
    var diag: Diag = .{};
    var r = try parse(testing.allocator, src, &diag);
    defer r.deinit(testing.allocator);

    const new_id = try addNode(testing.allocator, &r, "Log", 120, 40);
    try testing.expectEqual(@as(u32, 3), new_id);
    try addLink(testing.allocator, &r, 2, "then", 3, "exec");
    try testing.expectEqual(@as(?[]const u8, null), firstFreeInputPort(&r, "SpriteTex", 3));

    // Rewire replaces instead of duplicating, delete cascades to links.
    try addLink(testing.allocator, &r, 1, "then", 3, "exec");
    try testing.expectEqual(@as(usize, 3), r.field("links").?.array.len);
    try testing.expect(try deleteNode(testing.allocator, &r, 3));
    try testing.expectEqual(@as(usize, 2), r.field("nodes").?.array.len);
    try testing.expectEqual(@as(usize, 1), r.field("links").?.array.len);
    try testing.expect(!try deleteNode(testing.allocator, &r, 99));

    const enc = try encode(testing.allocator, &r);
    defer testing.allocator.free(enc);
    var r2 = try parse(testing.allocator, enc, &diag);
    defer r2.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r2.field("nodes").?.array.len);
}

test "firstFreeInputPort walks shader pins in order" {
    const src =
        \\; Ember Resource 1
        \\uid = "asset_0000000000000097"
        \\type = "Shader"
        \\version = 1
        \\nodes = [ { id = 1, kind = "SpriteTex" }, { id = 2, kind = "Mix" }, { id = 3, kind = "Output" } ]
        \\links = [ { from_node = 1, to_node = 2, to_port = "a" } ]
        \\
    ;
    var diag: Diag = .{};
    var r = try parse(testing.allocator, src, &diag);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("b", firstFreeInputPort(&r, "Mix", 2).?);
    try testing.expectEqualStrings("color", firstFreeInputPort(&r, "Output", 3).?);
    try testing.expect(firstFreeInputPort(&r, "SpriteTex", 1) == null);
}

test "setNodeLabel sets and replaces the display label" {
    const src =
        \\; Ember Resource 1
        \\uid = "asset_0000000000000096"
        \\type = "Blueprint"
        \\version = 1
        \\nodes = [ { id = 1, kind = "MoveBy", label = "old" } ]
        \\
    ;
    var diag: Diag = .{};
    var r = try parse(testing.allocator, src, &diag);
    defer r.deinit(testing.allocator);
    try testing.expect(try setNodeLabel(testing.allocator, &r, 1, "Patrol"));
    try testing.expect(!try setNodeLabel(testing.allocator, &r, 99, "nope"));
    try testing.expect(try setNodeLabel(testing.allocator, &r, 1, "Chase"));
    const enc = try encode(testing.allocator, &r);
    defer testing.allocator.free(enc);
    var r2 = try parse(testing.allocator, enc, &diag);
    defer r2.deinit(testing.allocator);
    const table = r2.field("nodes").?.array[0].asTable().?;
    try testing.expectEqualStrings("Chase", table.fields[2].value.string);
}
