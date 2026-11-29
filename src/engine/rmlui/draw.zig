//! POD draw list crossing the C ABI from RmlUi's RenderInterface.
//!
//! The C++ shim owns the geometry pool and appends one command per
//! `RenderGeometry` call. This file is a pure view over that list; the WebGPU
//! pass will turn each command into a draw + scissor without allocating.

pub const Context = opaque {};

/// Mirrors `EmberUiDrawCmd` in ember_rmlui_shim.h exactly. `texture_id == 0`
/// means the 1x1 white texture (untextured geometry).
pub const Command = extern struct {
    vertex_offset: u32 = 0,
    index_offset: u32 = 0,
    index_count: u32 = 0,
    texture_id: u32 = 0,
    scissor_x: i32 = 0,
    scissor_y: i32 = 0,
    scissor_w: i32 = 0,
    scissor_h: i32 = 0,
    translate_x: f32 = 0,
    translate_y: f32 = 0,
    vertex_count: u32 = 0,
};

/// Mirrors `EmberUiVertex`: 20 bytes, position + premultiplied unorm8x4 + uv.
pub const Vertex = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 0,
    u: f32 = 0,
    v: f32 = 0,
};

extern fn ember_rmlui_draw_count(ctx: *Context) u32;
extern fn ember_rmlui_draw_data(ctx: *Context) ?[*]const Command;
extern fn ember_rmlui_vertex_count(ctx: *Context) u32;
extern fn ember_rmlui_vertex_data(ctx: *Context) ?[*]const Vertex;

/// A borrowed slice. Valid only until the next `ember_rmlui_render`; the renderer
/// must consume it inside the frame, never cache the pointer.
pub fn commands(ctx: *Context) []const Command {
    const count = ember_rmlui_draw_count(ctx);
    if (count == 0) return &.{};
    const ptr = ember_rmlui_draw_data(ctx) orelse return &.{};
    return ptr[0..count];
}

/// Non-indexed vertex stream. Indices are expanded and translations baked by
/// the C++ RenderInterface, so the WebGPU pass only needs `draw()`.
pub fn vertices(ctx: *Context) []const Vertex {
    const count = ember_rmlui_vertex_count(ctx);
    if (count == 0) return &.{};
    const ptr = ember_rmlui_vertex_data(ctx) orelse return &.{};
    return ptr[0..count];
}
