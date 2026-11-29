//! Editor-facing component metadata. This is the single source of truth for
//! the Inspector: labels, kinds, defaults and enum spellings live here, not in
//! the RML markup. Adding a component / property to the engine is a change to
//! this registry, and the Details panel picks it up on the next frame.

const std = @import("std");

pub const Kind = enum { number, boolean, enumeration };
pub const Owner = enum { transform, sprite, rigid_body, collider };

pub const Field = struct {
    /// Container row id in editor.rml (used by the search filter).
    row: [*:0]const u8,
    /// Input id holding the numeric value; null for vector rows.
    input: ?[*:0]const u8,
    label: []const u8,
    kind: Kind,
    owner: Owner,
    default: f32,
    enum_labels: []const []const u8 = &.{},
};

const body_types = [_][]const u8{ "Static", "Dynamic", "Kinematic" };

/// Order here IS the order of the Details panel.
pub const fields = [_]Field{
    .{ .row = "row_pos",          .input = null,          .label = "Position",         .kind = .number,     .owner = .transform,   .default = 0 },
    .{ .row = "row_rot",          .input = "insp_rot",    .label = "Rotation",         .kind = .number,     .owner = .transform,   .default = 0 },
    .{ .row = "row_scale",        .input = null,          .label = "Scale",            .kind = .number,     .owner = .transform,   .default = 1 },
    .{ .row = "row_sprite_size",  .input = null,          .label = "Size",             .kind = .number,     .owner = .sprite,      .default = 1 },
    .{ .row = "row_sprite_layer", .input = "insp_sprite_layer", .label = "Layer",       .kind = .number,     .owner = .sprite,      .default = 0 },
    .{ .row = "row_sprite_order", .input = "insp_sprite_order", .label = "Order",       .kind = .number,     .owner = .sprite,      .default = 0 },
    .{ .row = "row_sprite_shape", .input = null,          .label = "Shape",            .kind = .enumeration, .owner = .sprite,      .default = 0 },
    .{ .row = "row_insp_f2",      .input = "insp_f2",     .label = "Gravity scale",    .kind = .number,     .owner = .rigid_body,  .default = 1 },
    .{ .row = "row_insp_f3",      .input = "insp_f3",     .label = "Linear damping",   .kind = .number,     .owner = .rigid_body,  .default = 0 },
    .{ .row = "row_insp_f4",      .input = "insp_f4",     .label = "Angular damping",  .kind = .number,     .owner = .rigid_body,  .default = 0 },
    .{ .row = "row_insp_f8",      .input = "insp_f8",     .label = "Body type",        .kind = .enumeration, .owner = .rigid_body,  .default = 2, .enum_labels = &body_types },
    .{ .row = "row_insp_f9",      .input = "insp_f9",     .label = "Fixed rotation",   .kind = .boolean,    .owner = .rigid_body,  .default = 0 },
    .{ .row = "row_insp_f10",     .input = "insp_f10",    .label = "Allow sleep",      .kind = .boolean,    .owner = .rigid_body,  .default = 1 },
    .{ .row = "row_insp_f11",     .input = "insp_f11",    .label = "Bullet",           .kind = .boolean,    .owner = .rigid_body,  .default = 0 },
    .{ .row = "row_insp_f5",      .input = "insp_f5",     .label = "Half size X",      .kind = .number,     .owner = .collider,    .default = 0.5 },
    .{ .row = "row_insp_f6",      .input = "insp_f6",     .label = "Half size Y",      .kind = .number,     .owner = .collider,    .default = 0.5 },
    .{ .row = "row_insp_f7",      .input = "insp_f7",     .label = "Restitution",      .kind = .number,     .owner = .collider,    .default = 0 },
    .{ .row = "row_insp_f12",     .input = "insp_f12",    .label = "Sensor",           .kind = .boolean,    .owner = .collider,    .default = 0 },
    .{ .row = "row_insp_f13",     .input = "insp_f13",    .label = "Friction",         .kind = .number,     .owner = .collider,    .default = 0.3 },
    .{ .row = "row_insp_f14",     .input = "insp_f14",    .label = "Density",          .kind = .number,     .owner = .collider,    .default = 1 },
};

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
    };
}


