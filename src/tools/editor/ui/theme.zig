//! Design tokens for the Unreal-inspired editor chrome. One source of truth
//! for the neutral palette; RCSS consumes the same hex values.

pub const Token = struct { name: []const u8, hex: []const u8 };

pub const tokens = [_]Token{
    .{ .name = "window", .hex = "#121212" },
    .{ .name = "panel", .hex = "#1b1b1b" },
    .{ .name = "header", .hex = "#232323" },
    .{ .name = "raised", .hex = "#2a2a2a" },
    .{ .name = "input", .hex = "#141414" },
    .{ .name = "hover", .hex = "#303030" },
    .{ .name = "active", .hex = "#3a3a3a" },
    .{ .name = "border", .hex = "#333333" },
    .{ .name = "text", .hex = "#d6d6d6" },
    .{ .name = "dim", .hex = "#9a9a9a" },
    .{ .name = "faint", .hex = "#6e6e6e" },
    .{ .name = "accent", .hex = "#2f8fff" },
    .{ .name = "accent-dim", .hex = "#1d4f8c" },
    .{ .name = "selection", .hex = "#1f4f8f" },
    .{ .name = "success", .hex = "#4caf78" },
    .{ .name = "warning", .hex = "#d9a441" },
    .{ .name = "error", .hex = "#e05a5a" },
    .{ .name = "axis-x", .hex = "#ee6b6b" },
    .{ .name = "axis-y", .hex = "#72d18c" },
    .{ .name = "viewport", .hex = "#202020" },
};

pub fn find(name: []const u8) ?[]const u8 {
    for (tokens) |t| if (std.mem.eql(u8, t.name, name)) return t.hex;
    return null;
}

const std = @import("std");

test "theme tokens are unique and usable" {
    try std.testing.expectEqualSlices(u8, "#2f8fff", find("accent").?);
    for (tokens, 0..) |a, i| {
        for (tokens[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.name, b.name));
        }
    }
}
