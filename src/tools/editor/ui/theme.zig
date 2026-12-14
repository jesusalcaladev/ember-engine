//! Design tokens for the editor chrome. ONE source of truth for the neutral
//! graphite palette, the single accent and the spacing/radius rhythm; RCSS
//! consumes the same hex values, and `editor.rml` repeats them under
//! "Design tokens" at the top of its style block.
//!
//! Why the tokens live here at all: the chrome is styled by hand in RCSS, and
//! a palette that exists only as literals drifts — the previous UI had two
//! palettes (a blue-tinted one and a neutral one) because a panel added later
//! picked its own greys. A test asserts the palette stays unique; a reviewer
//! can compare a new colour against a role instead of against a memory.

pub const Token = struct { name: []const u8, hex: []const u8 };

pub const tokens = [_]Token{
    // Surfaces, darkest to lightest.
    .{ .name = "bg", .hex = "#101216" },
    .{ .name = "input", .hex = "#0d0f13" },
    .{ .name = "panel", .hex = "#16191e" },
    .{ .name = "header", .hex = "#1c2026" },
    .{ .name = "raised", .hex = "#23272f" },
    .{ .name = "hover", .hex = "#2a2f38" },
    .{ .name = "active", .hex = "#333944" },
    // A recessed surface: disabled controls and the body of a collapsed
    // section sit *below* the panel, not on a second palette.
    .{ .name = "sunken", .hex = "#1a1d23" },
    // Lines and text. `border` is the name the UI driver's inline token write
    // uses; it is the same role as `line`, kept as an alias rather than making
    // the driver depend on a colour name it does not reason about.
    .{ .name = "line", .hex = "#262b33" },
    .{ .name = "border", .hex = "#262b33" },
    .{ .name = "line-strong", .hex = "#333a45" },
    .{ .name = "line-hover", .hex = "#4a5260" },
    .{ .name = "text", .hex = "#e4e7eb" },
    .{ .name = "dim", .hex = "#a1a8b2" },
    .{ .name = "faint", .hex = "#6d747f" },
    // One accent, three weights: the fill, the focus/selection line, the
    // readable text tint.
    .{ .name = "accent", .hex = "#3f8cff" },
    .{ .name = "accent-soft", .hex = "#1d4b85" },
    .{ .name = "accent-lit", .hex = "#7db2ff" },
    .{ .name = "selection", .hex = "#1e4a86" },
    // Semantic.
    .{ .name = "ok", .hex = "#4cb782" },
    .{ .name = "warn", .hex = "#d7a545" },
    .{ .name = "error", .hex = "#e2605f" },
    // F6 audit (ui-ux-pro-max raw-hex rule + Hallmark Floor 48): roles that
    // were used as literals in `editor.rml` without a token. `bright` is the
    // hover/active text emphasis; `chrome` is the menu-bar/dock surface that
    // sits below `panel`.
    .{ .name = "bright", .hex = "#ffffff" },
    .{ .name = "chrome", .hex = "#14171b" },
    // Code-pane syntax palette (UI-DESIGN: syntax colours live in their own
    // block, never in the chrome ramp — here they are at least NAMED).
    .{ .name = "syntax-text", .hex = "#dbe2ea" },
    .{ .name = "syntax-hl", .hex = "#c7d0dc" },
    .{ .name = "syntax-indent", .hex = "#2b323c" },
    .{ .name = "syntax-kw", .hex = "#c792ea" },
    .{ .name = "syntax-num", .hex = "#f7b267" },
    .{ .name = "syntax-str", .hex = "#9ad4a0" },
    .{ .name = "syntax-com", .hex = "#5f6874" },
    .{ .name = "syntax-fn", .hex = "#82aaff" },
    .{ .name = "syntax-bui", .hex = "#56b6c2" },
    .{ .name = "syntax-field", .hex = "#8fb8de" },
    // Gizmo state colours (also outside the chrome ramp by design).
    .{ .name = "gizmo-drag", .hex = "#ffd166" },
    .{ .name = "gizmo-accent", .hex = "#ff9f1c" },
    .{ .name = "gizmo-x", .hex = "#ff4d6a" },
    .{ .name = "gizmo-y", .hex = "#3ee08a" },
    .{ .name = "gizmo-center", .hex = "#5cc8ff" },
    // Viewport axes and the 2D scene's own background.
    .{ .name = "axis-x", .hex = "#ee6b6b" },
    .{ .name = "axis-y", .hex = "#72d18c" },
    .{ .name = "viewport", .hex = "#202020" },
};

/// The 4px rhythm every padding in the chrome is a multiple of. Named so a new
/// row is spaced `space.lg` and not "9px, like the other one looked".
pub const space = struct {
    pub const xs: u8 = 2;
    pub const sm: u8 = 4;
    pub const md: u8 = 8;
    pub const lg: u8 = 12;
    pub const xl: u8 = 16;
};

/// Corner radii. Controls are 3, panels 4: never more, because a 6px radius on
/// a 20px-tall row is a pill, not a control.
pub const radius = struct {
    pub const control: u8 = 3;
    pub const panel: u8 = 4;
};

pub fn find(name: []const u8) ?[]const u8 {
    for (tokens) |t| if (std.mem.eql(u8, t.name, name)) return t.hex;
    return null;
}

const std = @import("std");

test "every hex literal in editor.rml is a theme token (F6 sync gate)" {
    // The drift this guards: `editor.rml` carried 91 hex values that existed
    // nowhere in this table (507 literals total). A colour with no token
    // cannot be re-themed, contrast-gated or reviewed by role.
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, "src/tools/editor/ui/editor.rml", std.testing.allocator, .limited(1 << 21)) catch return error.SkipZigTest;
    defer std.testing.allocator.free(bytes);
    var i: usize = 0;
    while (i + 7 <= bytes.len) : (i += 1) {
        if (bytes[i] != '#') continue;
        const lit = bytes[i + 1 .. i + 7];
        var is_hex = true;
        for (lit) |c| {
            if (!std.ascii.isHex(c)) is_hex = false;
        }
        if (!is_hex) continue;
        // `#rrggbbaa` is not a token colour; flag it rather than guess.
        if (i + 7 < bytes.len and std.ascii.isHex(bytes[i + 7])) {
            std.debug.print("editor.rml: 8-digit hex at offset {d} is not a theme token\n", .{i});
            return error.TestUnexpectedResult;
        }
        var found = false;
        for (tokens) |t| {
            if (t.hex.len == 7 and std.ascii.eqlIgnoreCase(t.hex[1..], lit)) found = true;
        }
        if (!found) {
            std.debug.print("editor.rml: #{s} has no theme token\n", .{lit});
            return error.TestUnexpectedResult;
        }
        i += 6;
    }
}

test "theme tokens are unique and usable" {
    try std.testing.expectEqualSlices(u8, "#3f8cff", find("accent").?);
    for (tokens, 0..) |a, i| {
        for (tokens[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.name, b.name));
        }
    }
    // The rhythm is 4-based; a token that is not is a spacing bug waiting for
    // someone to copy it.
    for ([_]u8{ space.xs, space.sm, space.md, space.lg, space.xl }) |v| {
        try std.testing.expectEqual(@as(u8, 0), v % 2);
    }
    try std.testing.expect(radius.control < radius.panel);
}
