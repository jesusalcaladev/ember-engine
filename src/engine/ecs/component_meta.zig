//! Editor-facing component metadata. This is the single source of truth for
//! the Inspector: labels, kinds, defaults and enum spellings live here, not in
//! the RML markup. Adding a component / property to the engine is a change to
//! this registry, and the Details panel picks it up on the next frame.

const std = @import("std");

pub const Kind = enum { number, boolean, enumeration };
pub const Owner = enum { transform, sprite, rigid_body, collider, streamable };

pub const Field = struct {
    /// Container row id in editor.rml (used by the search filter).
    row: [*:0]const u8,
    /// Input id holding the numeric value; null for vector rows.
    input: ?[*:0]const u8,
    /// Index into UiDriver.componentValue/applyField (legacy numeric store).
    fi: usize = 0,
    label: []const u8,
    kind: Kind,
    owner: Owner,
    default: f32,
    enum_labels: []const []const u8 = &.{},
};

const body_types = [_][]const u8{ "Static", "Dynamic", "Kinematic" };
const stream_classes = [_][]const u8{ "Streamed", "Persistent" };

/// Order here IS the order of the Details panel.
pub const fields = [_]Field{
    .{ .row = "row_pos", .fi = 0,          .input = "pos_x",       .label = "Position X",       .kind = .number,     .owner = .transform,   .default = 0 },
    .{ .row = "row_pos", .fi = 1,          .input = "pos_y",       .label = "Position Y",       .kind = .number,     .owner = .transform,   .default = 0 },
    .{ .row = "row_rot", .fi = 15,          .input = "insp_rot",    .label = "Rotation",         .kind = .number,     .owner = .transform,   .default = 0 },
    .{ .row = "row_scale", .fi = 16,        .input = "insp_sx",     .label = "Scale X",          .kind = .number,     .owner = .transform,   .default = 1 },
    .{ .row = "row_scale", .fi = 17,        .input = "insp_sy",     .label = "Scale Y",          .kind = .number,     .owner = .transform,   .default = 1 },
    .{ .row = "row_sprite_size", .fi = 18,  .input = null,          .label = "Size",             .kind = .number,     .owner = .sprite,      .default = 1 },
    .{ .row = "row_sprite_layer", .fi = 20, .input = "insp_sprite_layer", .label = "Layer",       .kind = .number,     .owner = .sprite,      .default = 0 },
    .{ .row = "row_sprite_order", .fi = 21, .input = "insp_sprite_order", .label = "Order",       .kind = .number,     .owner = .sprite,      .default = 0 },
    .{ .row = "row_sprite_shape", .fi = 22, .input = null,          .label = "Shape",            .kind = .enumeration, .owner = .sprite,      .default = 0 },
    .{ .row = "row_sprite_normal", .fi = 23, .input = "insp_sprite_normal", .label = "Auto Normal", .kind = .boolean, .owner = .sprite, .default = 1 },
    .{ .row = "row_sprite_normal_strength", .fi = 24, .input = "insp_sprite_normal_strength", .label = "Normal strength", .kind = .number, .owner = .sprite, .default = 1 },
    .{ .row = "row_insp_f2", .fi = 2,      .input = "insp_f2",     .label = "Gravity scale",    .kind = .number,     .owner = .rigid_body,  .default = 1 },
    .{ .row = "row_insp_f3", .fi = 3,      .input = "insp_f3",     .label = "Linear damping",   .kind = .number,     .owner = .rigid_body,  .default = 0 },
    .{ .row = "row_insp_f4", .fi = 4,      .input = "insp_f4",     .label = "Angular damping",  .kind = .number,     .owner = .rigid_body,  .default = 0 },
    .{ .row = "row_insp_f8", .fi = 8,      .input = "insp_f8",     .label = "Body type",        .kind = .enumeration, .owner = .rigid_body,  .default = 2, .enum_labels = &body_types },
    .{ .row = "row_insp_f9", .fi = 9,      .input = "insp_f9",     .label = "Fixed rotation",   .kind = .boolean,    .owner = .rigid_body,  .default = 0 },
    .{ .row = "row_insp_f10", .fi = 10,     .input = "insp_f10",    .label = "Allow sleep",      .kind = .boolean,    .owner = .rigid_body,  .default = 1 },
    .{ .row = "row_insp_f11", .fi = 11,     .input = "insp_f11",    .label = "Bullet",           .kind = .boolean,    .owner = .rigid_body,  .default = 0 },
    .{ .row = "row_insp_f5", .fi = 5,      .input = "insp_f5",     .label = "Half size X",      .kind = .number,     .owner = .collider,    .default = 0.5 },
    .{ .row = "row_insp_f6", .fi = 6,      .input = "insp_f6",     .label = "Half size Y",      .kind = .number,     .owner = .collider,    .default = 0.5 },
    .{ .row = "row_insp_f7", .fi = 7,      .input = "insp_f7",     .label = "Restitution",      .kind = .number,     .owner = .collider,    .default = 0 },
    .{ .row = "row_insp_f12", .fi = 12,     .input = "insp_f12",    .label = "Sensor",           .kind = .boolean,    .owner = .collider,    .default = 0 },
    .{ .row = "row_insp_f13", .fi = 13,     .input = "insp_f13",    .label = "Friction",         .kind = .number,     .owner = .collider,    .default = 0.3 },
    .{ .row = "row_insp_f14", .fi = 14,     .input = "insp_f14",    .label = "Density",          .kind = .number,     .owner = .collider,    .default = 1 },
    // Streaming. The row ids are deliberately not present in editor.rml: the
    // rows are built at runtime inside `generated_streaming`, and the per-row
    // visibility pass only hides the legacy rows it knows about.
    .{ .row = "row_stream_class", .fi = 25, .input = null, .label = "Stream class", .kind = .enumeration, .owner = .streamable, .default = 0, .enum_labels = &stream_classes },
    .{ .row = "row_stream_pinned", .fi = 26, .input = null, .label = "Pinned", .kind = .boolean, .owner = .streamable, .default = 0 },
    .{ .row = "row_stream_hz", .fi = 27, .input = null, .label = "Dormant Hz", .kind = .number, .owner = .streamable, .default = 0 },
};

pub fn byFi(fi: usize) ?Field {
    for (fields) |field| if (field.fi == fi) return field;
    return null;
}

pub fn byInput(id: []const u8) ?Field {
    for (fields) |field| {
        const input = field.input orelse continue;
        if (std.mem.eql(u8, std.mem.span(input), id)) return field;
    }
    return null;
}

pub fn section(owner: Owner) u8 {
    return switch (owner) {
        .transform => 0,
        .sprite => 1,
        .rigid_body, .collider => 2,
        .streamable => 3,
    };
}


