//! Zig 0.17 changed `@typeInfo(T).@"struct"` from an array of field records to
//! a struct-of-arrays (`field_names`, `field_types`, `field_attrs`). Most of
//! the engine iterates fields at comptime to build its own reflection tables —
//! the component registry, `.zson` codecs and `project.config` schema.
//!
//! This helper restores the old, readable shape for those loops. It is a
//! comptime-only adapter: no runtime cost, no allocation, and the field's
//! default-value pointer survives so the "every component field has a default"
//! assertion still works.

const std = @import("std");

pub const Field = struct {
    name: [:0]const u8,
    @"type": type,
    default_value_ptr: ?*const anyopaque,
};

fn count(comptime T: type) usize {
    return @typeInfo(T).@"struct".field_names.len;
}

/// The fields of `T` in declaration order, in the shape Zig 0.16 exposed
/// directly. Iterate with `inline for (type_info_compat.fields(T)) |f| ...`.
pub fn fields(comptime T: type) [count(T)]Field {
    @setEvalBranchQuota(1_000_000);
    const info = @typeInfo(T).@"struct";
    var out: [info.field_names.len]Field = undefined;
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, field_type, attrs, i| {
        out[i] = .{
            .name = name,
            .@"type" = field_type,
            .default_value_ptr = attrs.default_value_ptr,
        };
    }
    return out;
}

pub const EnumField = struct {
    name: [:0]const u8,
    value: comptime_int,
};

fn enumCount(comptime T: type) usize {
    return @typeInfo(T).@"enum".field_names.len;
}

/// Same adapter for enums: 0.17 split `fields` into `field_names` and
/// `field_values`. Several codecs and the tween easing table iterate both.
pub fn enumFields(comptime T: type) [enumCount(T)]EnumField {
    @setEvalBranchQuota(1_000_000);
    const info = @typeInfo(T).@"enum";
    var out: [info.field_names.len]EnumField = undefined;
    inline for (info.field_names, info.field_values, 0..) |name, value, i| {
        out[i] = .{ .name = name, .value = value };
    }
    return out;
}
