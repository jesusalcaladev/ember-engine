//! `weave_layout` — pure graph layout for the Blueprint workspace (F9).
//!
//! Nodes carry their exec depth (events are depth 0; each exec link adds
//! one) and stack vertically inside their column. A node that brings its
//! own `x`/`y` (authored in the `.ember`) keeps them verbatim; the layout
//! only fills in what the author did not place. No allocation, no DOM —
//! the driver copies the result into its fixed pools and positions divs.

const std = @import("std");

pub const NodeIn = struct {
    id: u32,
    kind: []const u8,
    has_xy: bool = false,
    x: f32 = 0,
    y: f32 = 0,
};

pub const LinkIn = struct {
    from_node: u32,
    to_node: u32,
};

pub const Placed = struct {
    id: u32,
    x: f32,
    y: f32,
    depth: u32,
};

pub const column_step: f32 = 230;
pub const row_step: f32 = 86;

/// Computes a placement per input node (same order as `nodes`, capped at
/// `out.len`). Returns how many were placed.
pub fn layout(nodes: []const NodeIn, links: []const LinkIn, out: []Placed) usize {
    const n = @min(nodes.len, out.len);
    if (n == 0) return 0;
    // Depth relaxation: events start at 0, every link pushes its target at
    // least one deeper than its source. Bounded passes keep a cyclic graph
    // (invalid, but the editor must still draw it) from spinning forever.
    var depth: [512]u32 = @splat(0);
    const capped = @min(n, depth.len);
    var changed = true;
    var pass: usize = 0;
    while (changed and pass < capped + 1) : (pass += 1) {
        changed = false;
        for (links) |link| {
            const from_idx = indexOf(nodes, capped, link.from_node) orelse continue;
            const to_idx = indexOf(nodes, capped, link.to_node) orelse continue;
            const want = depth[from_idx] + 1;
            if (want > depth[to_idx]) {
                depth[to_idx] = want;
                changed = true;
            }
        }
    }
    var row_in_depth: [512]u32 = @splat(0);
    for (nodes[0..capped], 0..) |node, i| {
        var placed = Placed{ .id = node.id, .x = 0, .y = 0, .depth = depth[i] };
        if (node.has_xy) {
            placed.x = node.x;
            placed.y = node.y;
        } else {
            const row = row_in_depth[depth[i]];
            row_in_depth[depth[i]] += 1;
            const fx: f32 = @floatFromInt(depth[i]);
            const fy: f32 = @floatFromInt(row);
            placed.x = fx * column_step;
            placed.y = fy * row_step;
        }
        out[i] = placed;
    }
    return capped;
}

fn indexOf(nodes: []const NodeIn, count: usize, id: u32) ?usize {
    for (nodes[0..count], 0..) |node, i| {
        if (node.id == id) return i;
    }
    return null;
}

const testing = std.testing;

test "exec chains lay out left-to-right by depth" {
    const nodes = [_]NodeIn{
        .{ .id = 1, .kind = "EventBeginPlay" },
        .{ .id = 2, .kind = "SetVariable" },
        .{ .id = 3, .kind = "MoveBy" },
        .{ .id = 4, .kind = "EventTick" },
        .{ .id = 5, .kind = "Branch" },
        .{ .id = 6, .kind = "DestroySelf" },
    };
    const links = [_]LinkIn{
        .{ .from_node = 1, .to_node = 2 },
        .{ .from_node = 2, .to_node = 3 },
        .{ .from_node = 4, .to_node = 5 },
        .{ .from_node = 5, .to_node = 6 },
    };
    var out: [8]Placed = undefined;
    const placed = layout(&nodes, &links, &out);
    try testing.expectEqual(@as(usize, 6), placed);
    try testing.expectEqual(@as(u32, 0), out[0].depth);
    try testing.expectEqual(@as(u32, 1), out[1].depth);
    try testing.expectEqual(@as(u32, 2), out[2].depth);
    try testing.expectEqual(@as(u32, 0), out[3].depth);
    try testing.expectEqual(@as(u32, 1), out[4].depth);
    try testing.expectEqual(@as(u32, 2), out[5].depth);
    // Same-depth nodes stack vertically instead of overlapping.
    try testing.expect(out[1].y != out[4].y);
}

test "authored x/y wins over the computed column" {
    const nodes = [_]NodeIn{
        .{ .id = 1, .kind = "EventTick" },
        .{ .id = 2, .kind = "MoveBy", .has_xy = true, .x = 500, .y = 120 },
    };
    const links = [_]LinkIn{.{ .from_node = 1, .to_node = 2 }};
    var out: [4]Placed = undefined;
    _ = layout(&nodes, &links, &out);
    try testing.expectEqual(@as(f32, 500), out[1].x);
    try testing.expectEqual(@as(f32, 120), out[1].y);
}
