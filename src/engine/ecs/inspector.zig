//! The Inspector's schema, derived at comptime from the component registry.
//!
//! There is exactly ONE place a component property is declared — its struct in
//! `components/` — and this module turns that declaration into the rows the
//! Details panel draws. Nothing in the editor lists fields by hand, so adding a
//! float, a bool or an enum to a registered component makes it appear in the
//! inspector on the next frame, and adding a component to
//! `components/registry.zig` gives it its own section, for free.
//!
//! What is skipped is skipped for a reason, not because a widget does not exist:
//! - `prev_*` (render interpolation snapshots) and leading-underscore fields
//!   (cache/scratch owned by a system) are not authored data.
//! - Runtime bookkeeping (`generation`, `body`, `slab`, `live`, `accumulator`,
//!   `seed`, `tick`, …) would let the inspector corrupt a live world.
//! - Arrays and optionals are not rendered by the row pool yet (a fixed string
//!   is edited by its own flow: rename, attach script).
//!
//! Reading and writing go through `world.getById` and the editor's pending-set
//! queue, so the inspector never owns a copy of the component: the same bytes
//! the simulation reads are the bytes the panel edits, and every edit is
//! journaled exactly like a gizmo drag.

const std = @import("std");
const type_info = @import("type_info");
const registry = @import("components/registry.zig");

pub const max_fields = 512;

/// How a value is edited. `integer` and `enumeration` are shown as whole
/// numbers/enum tags by the same text row, `boolean` as a toggle.
pub const Kind = enum { number, integer, boolean, enumeration };

/// The scalar representation behind a field. Kept separate from `Kind` so the
/// byte read/write is a plain switch on the real type, not on how it looks.
pub const Scalar = enum { f32, i8, i16, i32, i64, u8, u16, u32, u64, boolean };

pub const Field = struct {
    component: registry.ComponentId,
    /// Dotted path inside the component ("position.x"), for search and logs.
    path: []const u8,
    /// The innermost name ("x"); the UI prettifies it into a label.
    label: []const u8,
    kind: Kind,
    scalar: Scalar,
    /// Byte offset from the start of the component.
    offset: usize,
    /// The component's declared default, so a row can offer "reset".
    default: f64,
    enum_labels: []const []const u8 = &.{},
};

pub const Range = struct { start: u32, len: u32 };

/// Names that describe a system's own state rather than the authored value.
/// Matching by NAME (not by type) is deliberate: the same `u8` is a meaningful
/// flag in one component and an internal id in another.
fn hiddenName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '_') return true;
    if (std.mem.startsWith(u8, name, "prev_")) return true;
    const runtime = [_][]const u8{
        "generation", "body",     "slab",    "live",   "accumulator", "seed",
        "tick",       "started",  "started_once", "queued_count", "flags",
        "state",      "resolved", "tier",    "owner_scene", "index",
    };
    for (runtime) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

/// Types that are handles or embedded text buffers: their bytes are either
/// owned by a system or edited by a dedicated flow, never by a number row.
fn internalType(comptime T: type) bool {
    const name = @typeName(T);
    const tails = [_][]const u8{ "Entity", "SceneId", "AssetGUID", "VoiceRef", "InlinePath", "Name", "Filter" };
    inline for (tails) |tail| {
        if (std.mem.eql(u8, name, tail)) return true;
        if (name.len > tail.len + 1 and
            std.mem.eql(u8, name[name.len - tail.len - 1 ..], "." ++ tail)) return true;
    }
    return false;
}

fn scalarOf(comptime T: type) Scalar {
    return switch (@typeInfo(T)) {
        .float => .f32,
        .bool => .boolean,
        .int => |i| switch (i.signedness) {
            .signed => switch (i.bits) {
                8 => .i8,
                16 => .i16,
                32 => .i32,
                64 => .i64,
                else => @compileError("inspector: unsupported signed width"),
            },
            .unsigned => switch (i.bits) {
                8 => .u8,
                16 => .u16,
                32 => .u32,
                64 => .u64,
                else => @compileError("inspector: unsupported unsigned width"),
            },
        },
        .@"enum" => |e| scalarOf(e.tag_type),
        else => @compileError("inspector: not a scalar: " ++ @typeName(T)),
    };
}

fn kindOf(comptime T: type) Kind {
    return switch (@typeInfo(T)) {
        .float => .number,
        .bool => .boolean,
        .@"enum" => .enumeration,
        .int => .integer,
        else => @compileError("inspector: not a scalar: " ++ @typeName(T)),
    };
}

fn enumLabels(comptime E: type) []const []const u8 {
    const tags = type_info.enumFields(E);
    const names = comptime blk: {
        var out: [tags.len][]const u8 = undefined;
        for (tags, 0..) |tag, i| out[i] = tag.name;
        break :blk out;
    };
    return &names;
}

fn scalarSize(s: Scalar) usize {
    return switch (s) {
        .f32, .i32, .u32 => 4,
        .i8, .u8, .boolean => 1,
        .i16, .u16 => 2,
        .i64, .u64 => 8,
    };
}

fn valueAsF64(comptime T: type, value: T) f64 {
    return switch (@typeInfo(T)) {
        .float => @floatCast(value),
        .int => @floatFromInt(value),
        .bool => @floatFromInt(@intFromBool(value)),
        .@"enum" => @floatFromInt(@intFromEnum(value)),
        else => 0,
    };
}

fn countFields(comptime T: type) comptime_int {
    comptime var n: usize = 0;
    inline for (type_info.fields(T)) |f| {
        if (hiddenName(f.name)) continue;
        switch (@typeInfo(f.type)) {
            .float, .int, .bool, .@"enum" => n += 1,
            .@"struct" => {
                if (!internalType(f.type)) n += countFields(f.type);
            },
            else => {},
        }
    }
    return n;
}

fn fieldArray(
    comptime T: type,
    comptime component: registry.ComponentId,
    comptime base: usize,
    comptime prefix: []const u8,
    /// A default instance of the WHOLE component, walked by type, so a nested
    /// field's default is the value the path really starts at (`scale.x` is 1,
    /// not Vec2's own 0). Taking it by value keeps autolayout structs out of
    /// comptime pointer casts, which Zig refuses.
    comptime default_value: T,
) [countFields(T)]Field {
    var out: [countFields(T)]Field = undefined;
    var n: usize = 0;
    inline for (type_info.fields(T)) |f| {
        if (hiddenName(f.name)) continue;
        const offset = base + @offsetOf(T, f.name);
        switch (@typeInfo(f.type)) {
            .float, .int, .bool, .@"enum" => {
                var field: Field = .{
                    .component = component,
                    .path = if (prefix.len == 0) f.name else prefix ++ "." ++ f.name,
                    .label = f.name,
                    .kind = kindOf(f.type),
                    .scalar = scalarOf(f.type),
                    .offset = offset,
                    .default = 0,
                    .enum_labels = if (@typeInfo(f.type) == .@"enum") enumLabels(f.type) else &.{},
                };
                field.default = valueAsF64(f.type, @field(default_value, f.name));
                out[n] = field;
                n += 1;
            },
            .@"struct" => {
                if (internalType(f.type)) continue;
                const child_prefix = if (prefix.len == 0) f.name else prefix ++ "." ++ f.name;
                const sub = fieldArray(f.type, component, offset, child_prefix, @field(default_value, f.name));
                for (sub) |field| {
                    out[n] = field;
                    n += 1;
                }
            },
            else => {},
        }
    }
    return out;
}

/// Every editable field of every registered component, in registry order and,
/// inside a component, in declaration order. This is the inspector's whole
/// content: the panel adds no rows of its own.
pub const fields = blk: {
    var all: []const Field = &.{};
    for (registry.entries, 0..) |entry, id| {
        const one = fieldArray(
            entry.type,
            @as(registry.ComponentId, @intCast(id)),
            0,
            "",
            entry.type{},
        );
        all = all ++ &one;
    }
    break :blk all;
};

pub const ranges = blk: {
    var out: [registry.entries.len]Range = undefined;
    var start: u32 = 0;
    for (registry.entries, 0..) |_, id| {
        var len: u32 = 0;
        while (start + len < fields.len and fields[start + len].component == id) len += 1;
        out[id] = .{ .start = start, .len = len };
        start += len;
    }
    break :blk out;
};

pub fn fieldsFor(id: registry.ComponentId) []const Field {
    if (id >= ranges.len) return &.{};
    const range = ranges[id];
    return fields[range.start .. range.start + range.len];
}

/// Read one field out of raw component bytes (`world.getById`).
pub fn read(raw: []const u8, field: Field) f64 {
    const size = scalarSize(field.scalar);
    if (field.offset + size > raw.len) return 0;
    const bytes = raw[field.offset..][0..size];
    return switch (field.scalar) {
        .f32 => @floatCast(std.mem.bytesToValue(f32, bytes)),
        .i8 => @floatFromInt(std.mem.bytesToValue(i8, bytes)),
        .i16 => @floatFromInt(std.mem.bytesToValue(i16, bytes)),
        .i32 => @floatFromInt(std.mem.bytesToValue(i32, bytes)),
        .i64 => @floatFromInt(std.mem.bytesToValue(i64, bytes)),
        .u8 => @floatFromInt(std.mem.bytesToValue(u8, bytes)),
        .u16 => @floatFromInt(std.mem.bytesToValue(u16, bytes)),
        .u32 => @floatFromInt(std.mem.bytesToValue(u32, bytes)),
        .u64 => @floatFromInt(std.mem.bytesToValue(u64, bytes)),
        .boolean => @floatFromInt(@intFromBool(std.mem.bytesToValue(bool, bytes))),
    };
}

fn clampedInt(comptime T: type, value: f64) T {
    const lo: f64 = @floatFromInt(std.math.minInt(T));
    const hi: f64 = @floatFromInt(std.math.maxInt(T));
    const rounded = @round(value);
    if (!(rounded == rounded)) return 0; // NaN: leave the field alone-ish
    return @intFromFloat(std.math.clamp(rounded, lo, hi));
}

/// Write one field into a MUTABLE copy of the component bytes. The caller hands
/// the copy to `Editor.queueSetById`, which is what journals the edit.
pub fn write(raw: []u8, field: Field, value: f64) void {
    const size = scalarSize(field.scalar);
    if (field.offset + size > raw.len) return;
    switch (field.scalar) {
        .f32 => {
            var v: f32 = @floatCast(value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .i8 => {
            var v = clampedInt(i8, value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .i16 => {
            var v = clampedInt(i16, value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .i32 => {
            var v = clampedInt(i32, value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .i64 => {
            var v = clampedInt(i64, value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .u8 => {
            var v = clampedInt(u8, value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .u16 => {
            var v = clampedInt(u16, value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .u32 => {
            var v = clampedInt(u32, value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .u64 => {
            var v = clampedInt(u64, value);
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
        .boolean => {
            var v: bool = value >= 0.5;
            @memcpy(raw[field.offset..][0..size], std.mem.asBytes(&v));
        },
    }
}

/// How a value reads in a row: whole numbers for integers/enums, two decimals
/// for floats (a rotation of 0.3333333 in a 110 px row is noise, not data).
pub fn format(field: Field, value: f64, buf: []u8) []const u8 {
    const text = switch (field.kind) {
        .boolean => if (value >= 0.5) "on" else "off",
        .enumeration => blk: {
            const index = @min(
                @as(usize, @intFromFloat(@max(value, 0))),
                if (field.enum_labels.len == 0) 0 else field.enum_labels.len - 1,
            );
            break :blk if (field.enum_labels.len == 0) "—" else field.enum_labels[index];
        },
        .integer => std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(@round(value)))}) catch "0",
        .number => std.fmt.bufPrint(buf, "{d:.2}", .{value}) catch "0",
    };
    return text;
}

const testing = std.testing;

test "the schema is derived from the registry, not hand-written" {
    // Transform's authored fields, in declaration order and nested by struct.
    const transform = fieldsFor(registry.componentId(registry.Transform));
    try testing.expectEqual(@as(usize, 5), transform.len);
    try testing.expectEqualStrings("position.x", transform[0].path);
    try testing.expectEqualStrings("position.y", transform[1].path);
    try testing.expectEqualStrings("rotation", transform[2].path);
    try testing.expectEqualStrings("scale.x", transform[3].path);
    // The interpolation snapshots are not authored data.
    for (transform) |f| try testing.expect(!std.mem.startsWith(u8, f.label, "prev_"));
    try testing.expectEqual(@as(f64, 1), transform[3].default);
}

test "every registered component has a range, and ranges are dense" {
    var expected_start: u32 = 0;
    for (registry.entries, 0..) |_, id| {
        const range = ranges[id];
        try testing.expectEqual(expected_start, range.start);
        try testing.expectEqual(range.len, fieldsFor(@intCast(id)).len);
        expected_start += range.len;
    }
    try testing.expectEqual(fields.len, expected_start);
}

test "read and write round-trip through the raw component bytes" {
    var transform = registry.Transform{};
    const raw = std.mem.asBytes(&transform);
    const fields_t = fieldsFor(registry.componentId(registry.Transform));

    // Position X is field 0; writing must land on the real struct field.
    write(raw, fields_t[0], 12.5);
    try testing.expectApproxEqAbs(@as(f32, 12.5), transform.position.x, 0.0001);
    try testing.expectApproxEqAbs(@as(f64, 12.5), read(std.mem.asBytes(&transform), fields_t[0]), 0.0001);
    try testing.expectApproxEqAbs(@as(f64, 0), read(std.mem.asBytes(&transform), fields_t[1]), 0.0001);
}

test "bools, ints and enums are clamped to their real type" {
    var body = registry.RigidBody2D{};
    const id = registry.componentId(registry.RigidBody2D);
    const body_fields = fieldsFor(id);
    var found_body_type = false;
    var found_fixed_rotation = false;
    for (body_fields) |f| {
        if (std.mem.eql(u8, f.path, "body_type")) {
            found_body_type = true;
            try testing.expectEqual(Kind.integer, f.kind);
            write(std.mem.asBytes(&body), f, 99);
            // `body_type` is a u8: 99 survives, 999 would clamp to 255.
            try testing.expectEqual(@as(u8, 99), body.body_type);
            write(std.mem.asBytes(&body), f, 999);
            try testing.expectEqual(@as(u8, 255), body.body_type);
        }
        if (std.mem.eql(u8, f.path, "fixed_rotation")) {
            found_fixed_rotation = true;
            try testing.expectEqual(Kind.boolean, f.kind);
            write(std.mem.asBytes(&body), f, 1);
            try testing.expect(body.fixed_rotation);
            write(std.mem.asBytes(&body), f, 0);
            try testing.expect(!body.fixed_rotation);
        }
    }
    try testing.expect(found_body_type and found_fixed_rotation);

    // Sprite.shape is an enum: its labels come from the Zig tags.
    const sprite_id = registry.componentId(registry.Sprite);
    for (fieldsFor(sprite_id)) |f| {
        if (!std.mem.eql(u8, f.path, "shape")) continue;
        try testing.expectEqual(Kind.enumeration, f.kind);
        try testing.expect(f.enum_labels.len > 1);
        try testing.expectEqualStrings("quad", f.enum_labels[0]);
    }
}

test "system-owned fields stay out of the inspector" {
    const rb = fieldsFor(registry.componentId(registry.RigidBody2D));
    for (rb) |f| {
        try testing.expect(!std.mem.eql(u8, f.label, "body"));
        try testing.expect(!std.mem.eql(u8, f.label, "generation"));
        try testing.expect(!std.mem.eql(u8, f.label, "prev_position"));
    }
}
