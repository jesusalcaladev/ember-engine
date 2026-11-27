//! `editor.sprite_editor` — a real, headless-testable pixel editor docked into
//! the main editor as its own workspace.
//!
//! The document is plain RGBA8 data and the tools are pure mutations, the same
//! split the code editor uses (`editor/doc` + `editor/lang/lua` under a thin
//! ImGui projection). Nothing here touches the renderer: the canvas is drawn
//! with ImDrawList rects, so the panel remains testable and a GPU failure in
//! the scene cannot take the sprite editor down with it.
//!
//! Painting is real: brush, eraser, line, rectangle, flood fill and eyedropper
//! all write the document; a stroke is one undo step; and Export writes a real
//! PNG (a stored-block zlib stream plus IHDR/IDAT/IEND and CRCs) that the asset
//! pipeline can import like any other image.

const std = @import("std");
const engine = @import("engine");
const ui = @import("ui");
const c = ui.cimgui;
const keys = ui.keys;

pub const Pixel = u32;

pub const RGBA = struct {
    r: u8 = 255,
    g: u8 = 255,
    b: u8 = 255,
    a: u8 = 255,

    pub fn pack(self: RGBA) Pixel {
        // The same byte order `ui.cimgui.Rgba.pack` hands ImGui, so a palette
        // swatch and a painted pixel use one convention.
        return (@as(Pixel, self.a) << 24) | (@as(Pixel, self.b) << 16) |
            (@as(Pixel, self.g) << 8) | @as(Pixel, self.r);
    }

    pub fn asRgba(self: RGBA) ui.Rgba {
        const f = struct {
            fn c8(v: u8) f32 {
                return @as(f32, @floatFromInt(v)) / 255.0;
            }
        }.c8;
        return .{ .r = f(self.r), .g = f(self.g), .b = f(self.b), .a = f(self.a) };
    }
};

pub const Tool = enum {
    brush,
    eraser,
    line,
    rect,
    fill,
    picker,

    pub fn label(self: Tool) []const u8 {
        return switch (self) {
            .brush => "Brush",
            .eraser => "Eraser",
            .line => "Line",
            .rect => "Rect",
            .fill => "Fill",
            .picker => "Pick",
        };
    }
    pub fn help(self: Tool) []const u8 {
        return switch (self) {
            .brush => "Paint pixels — drag to draw a continuous stroke",
            .eraser => "Erase pixels back to transparent",
            .line => "Drag from one point to another",
            .rect => "Drag two corners for an outlined rectangle",
            .fill => "Flood-fill the matching region",
            .picker => "Sample the colour under the cursor",
        };
    }
};

const Diff = struct { index: usize, before: Pixel, after: Pixel };
const Change = struct { diffs: []Diff };

/// The document. No renderer types, no UI types: tools mutate pixels through
/// `put` so every write is recorded for undo. History is bounded and reserved
/// with the allocator, never grown inside a frame after the first stroke.
pub const SpriteDoc = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    pixels: []Pixel,
    colour: Pixel = (RGBA{ .r = 255, .g = 255, .b = 255, .a = 255 }).pack(),
    brush_size: u32 = 1,

    stroke_diffs: std.ArrayListUnmanaged(Diff) = .empty,
    undo_stack: std.ArrayListUnmanaged(Change) = .empty,
    redo_stack: std.ArrayListUnmanaged(Change) = .empty,
    max_history: usize = 64,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !Self {
        if (width == 0 or height == 0) return error.InvalidSize;
        const n = @as(usize, width) * @as(usize, height);
        const pixels = try allocator.alloc(Pixel, n);
        @memset(pixels, 0);
        return .{ .allocator = allocator, .width = width, .height = height, .pixels = pixels };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.pixels);
        for (self.undo_stack.items) |ch| self.allocator.free(ch.diffs);
        for (self.redo_stack.items) |ch| self.allocator.free(ch.diffs);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
        self.stroke_diffs.deinit(self.allocator);
    }

    pub fn inBounds(self: *const Self, x: i32, y: i32) bool {
        return x >= 0 and y >= 0 and
            @as(u32, @intCast(x)) < self.width and @as(u32, @intCast(y)) < self.height;
    }

    pub fn index(self: *const Self, x: i32, y: i32) usize {
        return @as(usize, @intCast(y)) * @as(usize, self.width) + @as(usize, @intCast(x));
    }

    fn put(self: *Self, x: i32, y: i32, colour: Pixel) void {
        if (!self.inBounds(x, y)) return;
        const idx = self.index(x, y);
        const after = self.pixels[idx];
        for (self.stroke_diffs.items) |*d| {
            if (d.index == idx) {
                if (colour == d.before) {
                    d.* = self.stroke_diffs.items[self.stroke_diffs.items.len - 1];
                    _ = self.stroke_diffs.pop();
                } else d.after = colour;
                self.pixels[idx] = colour;
                return;
            }
        }
        if (after == colour) return;
        self.stroke_diffs.append(self.allocator, .{ .index = idx, .before = after, .after = colour }) catch return;
        self.pixels[idx] = colour;
    }

    pub fn beginStroke(self: *Self) void {
        self.stroke_diffs.clearRetainingCapacity();
    }

    pub fn endStroke(self: *Self) void {
        if (self.stroke_diffs.items.len == 0) return;
        const diffs = self.allocator.dupe(Diff, self.stroke_diffs.items) catch return;
        if (self.undo_stack.items.len >= self.max_history) {
            const old = self.undo_stack.orderedRemove(0);
            self.allocator.free(old.diffs);
        }
        self.undo_stack.append(self.allocator, .{ .diffs = diffs }) catch {
            self.allocator.free(diffs);
            return;
        };
        for (self.redo_stack.items) |ch| self.allocator.free(ch.diffs);
        self.redo_stack.clearRetainingCapacity();
    }

    /// Paints a square brush. The eraser writes transparent (0).
    pub fn brush(self: *Self, cx: i32, cy: i32, eraser: bool) void {
        const r: i32 = @intCast(self.brush_size / 2);
        var y = -r;
        while (y <= r) : (y += 1) {
            var x = -r;
            while (x <= r) : (x += 1) {
                self.put(cx + x, cy + y, if (eraser) 0 else self.colour);
            }
        }
    }

    /// Bresenham. Also interpolates fast drags so a quick move leaves no gaps.
    pub fn line(self: *Self, x0: i32, y0: i32, x1: i32, y1: i32, eraser: bool) void {
        var x = x0;
        var y = y0;
        const dx: i32 = @intCast(@abs(x1 - x0));
        const dy: i32 = @intCast(@abs(y1 - y0));
        const sx: i32 = if (x0 < x1) 1 else -1;
        const sy: i32 = if (y0 < y1) 1 else -1;
        var err = dx - dy;
        while (true) {
            self.put(x, y, if (eraser) 0 else self.colour);
            if (x == x1 and y == y1) break;
            const e2 = 2 * err;
            if (e2 > -dy) {
                err -= dy;
                x += sx;
            }
            if (e2 < dx) {
                err += dx;
                y += sy;
            }
        }
    }

    pub fn rect(self: *Self, x0: i32, y0: i32, x1: i32, y1: i32, eraser: bool) void {
        self.line(x0, y0, x1, y0, eraser);
        self.line(x1, y0, x1, y1, eraser);
        self.line(x1, y1, x0, y1, eraser);
        self.line(x0, y1, x0, y0, eraser);
    }

    pub fn fill(self: *Self, sx: i32, sy: i32) !void {
        if (!self.inBounds(sx, sy)) return;
        const target = self.pixels[self.index(sx, sy)];
        if (target == self.colour) return;
        const n = @as(usize, self.width) * @as(usize, self.height);
        const stack = try self.allocator.alloc(usize, n);
        defer self.allocator.free(stack);
        var top: usize = 0;
        stack[top] = self.index(sx, sy);
        top += 1;
        while (top > 0) {
            top -= 1;
            const idx = stack[top];
            if (self.pixels[idx] != target) continue;
            self.put(@intCast(idx % @as(usize, self.width)), @intCast(idx / @as(usize, self.width)), self.colour);
            const x: i32 = @intCast(idx % @as(usize, self.width));
            const y: i32 = @intCast(idx / @as(usize, self.width));
            const neighbours = [_]struct { dx: i32, dy: i32 }{
                .{ .dx = 1, .dy = 0 }, .{ .dx = -1, .dy = 0 },
                .{ .dx = 0, .dy = 1 }, .{ .dx = 0, .dy = -1 },
            };
            for (neighbours) |nb| {
                const nx = x + nb.dx;
                const ny = y + nb.dy;
                if (self.inBounds(nx, ny)) {
                    const ni = self.index(nx, ny);
                    if (self.pixels[ni] == target and top < n) {
                        stack[top] = ni;
                        top += 1;
                    }
                }
            }
        }
    }

    pub fn undo(self: *Self) void {
        if (self.undo_stack.items.len == 0) return;
        const ch = self.undo_stack.pop().?;
        for (ch.diffs) |d| self.pixels[d.index] = d.before;
        if (self.undo_stack.items.len < self.max_history) {
            self.redo_stack.append(self.allocator, ch) catch self.allocator.free(ch.diffs);
        } else self.allocator.free(ch.diffs);
    }

    pub fn redo(self: *Self) void {
        if (self.redo_stack.items.len == 0) return;
        const ch = self.redo_stack.pop().?;
        for (ch.diffs) |d| self.pixels[d.index] = d.after;
        self.undo_stack.append(self.allocator, ch) catch self.allocator.free(ch.diffs);
    }
};

// ── PNG export ─────────────────────────────────────────────────────────────
//
// A small, dependency-free PNG writer: IHDR + one IDAT + IEND. The IDAT is a
// zlib stream made of uncompressed ("stored") DEFLATE blocks, which is valid
// PNG and far simpler than a real compressor. Sprites are tiny, so the size is
// irrelevant and the absence of a C dependency is worth more.

fn putU32BE(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: u32) !void {
    try out.appendSlice(alloc, &[_]u8{
        @truncate(v >> 24), @truncate(v >> 16), @truncate(v >> 8), @truncate(v),
    });
}

fn pngChunk(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, kind: *const [4]u8, data: []const u8) !void {
    try putU32BE(out, alloc, @intCast(data.len));
    const start = out.items.len;
    try out.appendSlice(alloc, kind);
    try out.appendSlice(alloc, data);
    const crc = std.hash.Crc32.hash(out.items[start..]);
    try putU32BE(out, alloc, crc);
}

fn adler32(data: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    for (data) |byte| {
        a = (a + byte) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

/// Encodes the document as a RGBA8 PNG. Returns the bytes; the caller writes
/// them wherever the project keeps its art.
pub fn encodePng(alloc: std.mem.Allocator, doc: *const SpriteDoc) ![]u8 {
    const w = doc.width;
    const h = doc.height;

    // Scanlines: a filter byte (0 = None) followed by the 4 bytes of each
    // pixel in r,g,b,a order. `Pixel` is packed AABBGGRR, so decode it here.
    var raw = try std.ArrayListUnmanaged(u8).initCapacity(alloc, (@as(usize, w) * 4 + 1) * h);
    defer raw.deinit(alloc);
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        try raw.append(alloc, 0);
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const p = doc.pixels[@as(usize, y) * w + x];
            try raw.append(alloc, @truncate(p)); // red   (low byte)
            try raw.append(alloc, @truncate(p >> 8)); // green
            try raw.append(alloc, @truncate(p >> 16)); // blue
            try raw.append(alloc, @truncate(p >> 24)); // alpha
        }
    }

    // zlib wrapper + stored DEFLATE blocks (max 65535 bytes payload each).
    var z: std.ArrayListUnmanaged(u8) = .empty;
    errdefer z.deinit(alloc);
    try z.appendSlice(alloc, &[_]u8{ 0x78, 0x01 });
    var off: usize = 0;
    while (off < raw.items.len) {
        const len: usize = @min(65535, raw.items.len - off);
        const final: u8 = if (off + len == raw.items.len) 1 else 0;
        try z.append(alloc, final); // BFINAL=final, BTYPE=00, pad to byte
        try z.append(alloc, @truncate(len));
        try z.append(alloc, @truncate(len >> 8));
        const inv: u16 = ~@as(u16, @intCast(len));
        try z.append(alloc, @truncate(inv));
        try z.append(alloc, @truncate(inv >> 8));
        try z.appendSlice(alloc, raw.items[off .. off + len]);
        off += len;
    }
    try putU32BE(&z, alloc, adler32(raw.items));

    var png: std.ArrayListUnmanaged(u8) = .empty;
    errdefer png.deinit(alloc);
    try png.appendSlice(alloc, &[_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A });

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // colour type: RGBA
    ihdr[10] = 0; // compression: deflate
    ihdr[11] = 0; // filter method: adaptive
    ihdr[12] = 0; // interlace: none
    try pngChunk(&png, alloc, "IHDR", &ihdr);
    try pngChunk(&png, alloc, "IDAT", z.items);
    try pngChunk(&png, alloc, "IEND", &[_]u8{});

    z.deinit(alloc);
    return try png.toOwnedSlice(alloc);
}

// ── The panel ──────────────────────────────────────────────────────────────

const Cell = struct { x: i32, y: i32 };

const default_palette = [_]RGBA{
    .{ .r = 0, .g = 0, .b = 0, .a = 0 }, // transparent
    .{ .r = 255, .g = 255, .b = 255 }, // white
    .{ .r = 26, .g = 26, .b = 26 }, // ink
    .{ .r = 255, .g = 140, .b = 43 }, // ember
    .{ .r = 255, .g = 199, .b = 92 },
    .{ .r = 248, .g = 81, .b = 73 }, // red
    .{ .r = 214, .g = 153, .b = 34 }, // amber
    .{ .r = 63, .g = 185, .b = 80 }, // green
    .{ .r = 56, .g = 198, .b = 242 }, // cyan
    .{ .r = 89, .g = 107, .b = 255 }, // indigo
    .{ .r = 199, .g = 106, .b = 255 }, // violet
    .{ .r = 255, .g = 121, .b = 168 }, // pink
    .{ .r = 139, .g = 92, .b = 62 }, // brown
    .{ .r = 160, .g = 160, .b = 160 },
    .{ .r = 92, .g = 92, .b = 92 },
    .{ .r = 40, .g = 40, .b = 40 },
};

pub const Panel = struct {
    allocator: std.mem.Allocator,
    doc: SpriteDoc,
    tool: Tool = .brush,
    zoom: f32 = 12.0,
    palette: [16]Pixel = blk: {
        var p: [16]Pixel = undefined;
        for (default_palette, 0..) |col, i| p[i] = col.pack();
        break :blk p;
    },
    colour_index: usize = 3,
    brush_size: u32 = 1,
    dirty: bool = false,
    draws: usize = 0,

    hover: ?Cell = null,
    drag: ?Cell = null,
    last: ?Cell = null,
    drawing: bool = false,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !Panel {
        var doc = try SpriteDoc.init(allocator, width, height);
        doc.colour = default_palette[3].pack();
        return .{ .allocator = allocator, .doc = doc };
    }

    pub fn deinit(self: *Panel) void {
        self.doc.deinit();
    }

    pub fn setColour(self: *Panel, index: usize) void {
        if (index >= self.palette.len) return;
        self.colour_index = index;
        self.doc.colour = self.palette[index];
    }

    fn canvasRect(pos: ui.cimgui.Vec2, avail: ui.cimgui.Vec2, self: *const Panel) ui.cimgui.Rect {
        const cw = @as(f32, @floatFromInt(self.doc.width)) * self.zoom;
        const ch = @as(f32, @floatFromInt(self.doc.height)) * self.zoom;
        const ox = pos.x + @max((avail.x - cw) * 0.5, 0);
        const oy = pos.y + @max((avail.y - ch) * 0.5, 0);
        return ui.draw.rect(ox, oy, ox + cw, oy + ch);
    }

    fn pointerCell(self: *const Panel, r: ui.cimgui.Rect, mouse_x: f32, mouse_y: f32) ?Cell {
        const x: i32 = @intFromFloat(@floor((mouse_x - r.min.x) / self.zoom));
        const y: i32 = @intFromFloat(@floor((mouse_y - r.min.y) / self.zoom));
        if (!self.doc.inBounds(x, y)) return null;
        return .{ .x = x, .y = y };
    }

    /// The whole panel: toolbar, palette, canvas and status. `ctx.window`
    /// gives the mouse without a second input path — the mouse is intended to
    /// be owned by the window, not copied into the editor state.
    pub fn draw(self: *Panel, ctx: *ui.Context) void {
        self.draws += 1;
        const t = &ctx.theme;
        const list = ui.draw.windowList();
        const pos = ui.draw.cursorScreenPos();
        const mouse = &ctx.window.input.mouse;

        // ── Tool strip ────────────────────────────────────────────────────
        inline for ([_]Tool{ .brush, .eraser, .line, .rect, .fill, .picker }) |tool| {
            const id: []const u8 = switch (tool) {
                .brush => "sprite.tool.brush",
                .eraser => "sprite.tool.eraser",
                .line => "sprite.tool.line",
                .rect => "sprite.tool.rect",
                .fill => "sprite.tool.fill",
                .picker => "sprite.tool.picker",
            };
            if (ui.button.icon(.{
                .ctx = ctx,
                .id = id,
                .icon = switch (tool) {
                    .brush, .eraser, .fill, .picker => .panel_tilemap,
                    .line => .link,
                    .rect => .grid,
                },
                .variant = if (self.tool == tool) .primary else .ghost,
                .tooltip = tool.help(),
            })) self.tool = tool;
            c.ember_ui_same_line(0, 4);
        }
        c.ember_ui_same_line(0, 10);
        if (ui.button.icon(.{ .ctx = ctx, .id = "sprite.undo", .icon = .undo, .variant = .ghost, .tooltip = "Undo (Ctrl+Z)" })) {
            self.doc.undo();
        }
        c.ember_ui_same_line(0, 2);
        if (ui.button.icon(.{ .ctx = ctx, .id = "sprite.redo", .icon = .redo, .variant = .ghost, .tooltip = "Redo (Ctrl+Y)" })) {
            self.doc.redo();
        }
        c.ember_ui_same_line(0, 10);
        if (ui.button.icon(.{ .ctx = ctx, .id = "sprite.zoom_out", .icon = .minus, .variant = .ghost, .tooltip = "Zoom out" })) {
            self.zoom = @max(self.zoom - 2, 2);
        }
        c.ember_ui_same_line(0, 2);
        if (ui.button.icon(.{ .ctx = ctx, .id = "sprite.zoom_in", .icon = .plus, .variant = .ghost, .tooltip = "Zoom in" })) {
            self.zoom = @min(self.zoom + 2, 64);
        }
        c.ember_ui_same_line(0, 10);
        if (ui.button.icon(.{ .ctx = ctx, .id = "sprite.export", .icon = .save, .variant = .ghost, .tooltip = "Export PNG to assets/sprites/painted.png" })) {
            self.exportPng() catch {};
        }

        // ── Palette ───────────────────────────────────────────────────────
        const swatch: f32 = 20;
        for (self.palette, 0..) |px, i| {
            const r = ui.draw.rect(pos.x + @as(f32, @floatFromInt(i)) * (swatch + 2), pos.y + 34, pos.x + @as(f32, @floatFromInt(i)) * (swatch + 2) + swatch, pos.y + 34 + swatch);
            var rgba_bytes: [4]u8 = .{ @truncate(px), @truncate(px >> 8), @truncate(px >> 16), @truncate(px >> 24) };
            // The list wants float channels, so go through RGBA.
            const col = (RGBA{ .r = rgba_bytes[0], .g = rgba_bytes[1], .b = rgba_bytes[2], .a = rgba_bytes[3] }).asRgba();
            list.rect(r, col, t.metrics.radius_sm());
            if (i == self.colour_index) list.rectOutline(r, t.colors.border_focus, t.metrics.radius_sm(), 2);
            _ = &rgba_bytes;
        }

        // ── Canvas ────────────────────────────────────────────────────────
        const span = ui.draw.cursorScreenPos();
        const canvas_avail = ui.draw.contentAvail();
        const cr = canvasRect(.{ .x = span.x, .y = span.y + 24 }, .{ .x = canvas_avail.x, .y = canvas_avail.y - 24 }, self);

        list.rect(ui.draw.expand(cr, 2), t.colors.surface_hi, t.metrics.radius_sm());
        // Checkerboard makes transparency legible: a painted sprite is not a
        // black rectangle until you actually paint one.
        var gy: u32 = 0;
        while (gy < self.doc.height) : (gy += 1) {
            var gx: u32 = 0;
            while (gx < self.doc.width) : (gx += 1) {
                const cell_rect = ui.draw.rect(
                    cr.min.x + @as(f32, @floatFromInt(gx)) * self.zoom,
                    cr.min.y + @as(f32, @floatFromInt(gy)) * self.zoom,
                    cr.min.x + @as(f32, @floatFromInt(gx + 1)) * self.zoom,
                    cr.min.y + @as(f32, @floatFromInt(gy + 1)) * self.zoom,
                );
                const idx: usize = @as(usize, gy) * self.doc.width + gx;
                const px = self.doc.pixels[idx];
                const b: [4]u8 = .{ @truncate(px), @truncate(px >> 8), @truncate(px >> 16), @truncate(px >> 24) };
                var col = (RGBA{ .r = b[0], .g = b[1], .b = b[2], .a = b[3] }).asRgba();
                if (b[3] == 0) {
                    const checker: u8 = if ((gx / 4 + gy / 4) % 2 == 0) 40 else 27;
                    col = (RGBA{ .r = checker, .g = checker, .b = checker, .a = 255 }).asRgba();
                }
                list.rect(cell_rect, col, 0);
                // Grid seams, only when the pixels are big enough to see them.
                if (self.zoom >= 8) list.rectOutline(cell_rect, t.colors.border.withAlpha(0.45), 0, 1);
            }
        }
        list.rectOutline(cr, t.colors.border_strong, t.metrics.radius_sm(), 1);

        // ── Interaction ───────────────────────────────────────────────────
        self.hover = self.pointerCell(cr, mouse.x, mouse.y);
        if (self.hover) |cell| {
            if (mouse.wheel_y != 0) {
                self.zoom = std.math.clamp(self.zoom + (if (mouse.wheel_y > 0) @as(f32, 2) else -2), 2, 64);
            }
            const hr = ui.draw.rect(
                cr.min.x + @as(f32, @floatFromInt(cell.x)) * self.zoom,
                cr.min.y + @as(f32, @floatFromInt(cell.y)) * self.zoom,
                cr.min.x + @as(f32, @floatFromInt(cell.x + 1)) * self.zoom,
                cr.min.y + @as(f32, @floatFromInt(cell.y + 1)) * self.zoom,
            );
            list.rectOutline(hr, t.colors.accent, 0, 1.5);

            if (mouse.justPressed(0)) {
                self.doc.beginStroke();
                self.drag = cell;
                self.last = cell;
                self.drawing = true;
                switch (self.tool) {
                    .brush => self.doc.brush(cell.x, cell.y, false),
                    .eraser => self.doc.brush(cell.x, cell.y, true),
                    .fill => {
                        self.doc.fill(cell.x, cell.y) catch {};
                        self.doc.endStroke();
                        self.drawing = false;
                    },
                    .picker => {
                        self.setColourFromPixel(cell);
                        self.drawing = false;
                    },
                    .line, .rect => {}, // applied on release, using both ends
                }
                self.dirty = true;
            } else if (self.drawing and mouse.down(0)) {
                if (self.last) |prev| {
                    if (prev.x != cell.x or prev.y != cell.y) {
                        switch (self.tool) {
                            .brush => self.doc.line(prev.x, prev.y, cell.x, cell.y, false),
                            .eraser => self.doc.line(prev.x, prev.y, cell.x, cell.y, true),
                            else => {},
                        }
                        self.last = cell;
                    }
                }
            }
            if (!mouse.down(0) and self.drawing) {
                if (self.drag) |anchor| {
                    switch (self.tool) {
                        .line => self.doc.line(anchor.x, anchor.y, cell.x, cell.y, false),
                        .rect => self.doc.rect(anchor.x, anchor.y, cell.x, cell.y, false),
                        else => {},
                    }
                }
                self.doc.endStroke();
                self.drawing = false;
                self.drag = null;
                self.last = null;
            }
        } else if (self.drawing and !mouse.down(0)) {
            self.doc.endStroke();
            self.drawing = false;
            self.drag = null;
            self.last = null;
        }

        // ── Keyboard shortcuts ────────────────────────────────────────────
        if (mouse.ctrl) {
            if (c.ember_ui_is_key_pressed(@intFromEnum(keys.Key.Z), 0) != 0) self.doc.undo();
            if (c.ember_ui_is_key_pressed(@intFromEnum(keys.Key.Y), 0) != 0) self.doc.redo();
        }

        // ── Status ────────────────────────────────────────────────────────
        var buf: [128]u8 = undefined;
        const hx: i32 = if (self.hover) |h| h.x else -1;
        const hy: i32 = if (self.hover) |h| h.y else -1;
        const s = std.fmt.bufPrint(&buf, "{d}x{d}  ·  {s}  ·  zoom {d:.0}  ·  x {d} y {d}", .{
            self.doc.width, self.doc.height, self.tool.label(), self.zoom, hx, hy,
        }) catch "";
        list.text(.{ .x = cr.min.x, .y = cr.max.y + 8 }, t.colors.text_dim, s);
    }

    fn setColourFromPixel(self: *Panel, cell: Cell) void {
        const px = self.doc.pixels[self.doc.index(cell.x, cell.y)];
        for (self.palette, 0..) |p, i| {
            if (p == px) {
                self.setColour(i);
                return;
            }
        }
        self.palette[self.colour_index] = px;
    }

    fn exportPng(self: *Panel) !void {
        const bytes = try encodePng(self.allocator, &self.doc);
        defer self.allocator.free(bytes);
        const io = std.Io.Threaded.global_single_threaded.io();
        try std.Io.Dir.cwd().createDirPath(io, "assets/sprites");
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "assets/sprites/painted.png", .data = bytes });
        engine.core.log.scoped("editor.sprite").info("exported {d}x{d} PNG ({d} bytes) to assets/sprites/painted.png", .{
            self.doc.width, self.doc.height, bytes.len,
        });
        self.dirty = false;
    }
};

// ── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "sprite editor: a stroke is one undo step and redo replays it" {
    var d = try SpriteDoc.init(testing.allocator, 8, 8);
    defer d.deinit();
    const red = (RGBA{ .r = 255, .a = 255 }).pack();
    d.colour = red;
    d.beginStroke();
    d.brush(2, 2, false);
    d.brush(3, 2, false);
    d.endStroke();
    try testing.expectEqual(red, d.pixels[d.index(2, 2)]);
    d.undo();
    try testing.expectEqual(@as(Pixel, 0), d.pixels[d.index(2, 2)]);
    d.redo();
    try testing.expectEqual(red, d.pixels[d.index(2, 2)]);
}

test "sprite editor: flood fill covers the region and undo clears it" {
    var d = try SpriteDoc.init(testing.allocator, 4, 4);
    defer d.deinit();
    d.colour = (RGBA{ .g = 255, .a = 255 }).pack();
    d.beginStroke();
    try d.fill(0, 0);
    d.endStroke();
    for (d.pixels) |p| try testing.expectEqual(d.colour, p);
    d.undo();
    for (d.pixels) |p| try testing.expectEqual(@as(Pixel, 0), p);
}

test "sprite editor: line interpolation leaves no gaps on a fast drag" {
    var d = try SpriteDoc.init(testing.allocator, 8, 8);
    defer d.deinit();
    d.colour = (RGBA{ .r = 255, .a = 255 }).pack();
    d.beginStroke();
    d.line(0, 0, 7, 0, false);
    d.endStroke();
    for (0..8) |x| try testing.expectEqual(d.colour, d.pixels[x]);
}

test "sprite editor: PNG export writes a valid signature, IHDR and IEND" {
    var d = try SpriteDoc.init(testing.allocator, 2, 2);
    defer d.deinit();
    d.pixels[0] = (RGBA{ .r = 255, .a = 255 }).pack();
    const bytes = try encodePng(testing.allocator, &d);
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len > 45);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A }, bytes[0..8]);
    try testing.expectEqualSlices(u8, "IHDR", bytes[12..16]);
    try testing.expectEqualSlices(u8, "IEND", bytes[bytes.len - 8 .. bytes.len - 4]);
}

test "sprite editor: an exported PNG decodes back through the asset pipeline" {
    // A PNG that merely has the right magic bytes is not a PNG. Round-trip the
    // bytes through the engine's own stb_image path so a broken zlib block, a
    // bad CRC or a channel-order mistake fails here instead of in a game.
    var d = try SpriteDoc.init(testing.allocator, 3, 2);
    defer d.deinit();
    const red = (RGBA{ .r = 255, .g = 12, .b = 34, .a = 255 }).pack();
    const green = (RGBA{ .r = 7, .g = 200, .b = 9, .a = 255 }).pack();
    d.pixels[0] = red;
    d.pixels[5] = green;
    const bytes = try encodePng(testing.allocator, &d);
    defer testing.allocator.free(bytes);
    var img = try engine.assets.image.decodeMemory(testing.allocator, bytes);
    defer testing.allocator.free(img.pixels);
    try testing.expectEqual(@as(u32, 3), img.width);
    try testing.expectEqual(@as(u32, 2), img.height);
    try testing.expectEqualSlices(u8, &[_]u8{ 255, 12, 34, 255 }, img.pixels[0..4]);
    try testing.expectEqualSlices(u8, &[_]u8{ 7, 200, 9, 255 }, img.pixels[20..24]);
}
