//! `zig build test-rmlui-render` — a static .rml document produces draw
//! commands from the C++ RenderInterface. NOT part of graded `test`/`build`.
//! WebGPU consumption of the draw list is the next step.

const std = @import("std");
const script = @import("script");

const EmberUiContext = opaque {};
const EmberUiContextKind = c_int;
const GAME: EmberUiContextKind = 1;

extern fn ember_rmlui_lua_attach(state: *anyopaque) void;
extern fn ember_rmlui_shutdown() void;
extern fn ember_rmlui_context_create(kind: EmberUiContextKind, w: u32, h: u32) ?*EmberUiContext;
extern fn ember_rmlui_context_destroy(ctx: ?*EmberUiContext) void;
extern fn ember_rmlui_load_document(ctx: *EmberUiContext, path: [*:0]const u8) u64;
extern fn ember_rmlui_unload_document(ctx: *EmberUiContext, id: u64) void;
extern fn ember_rmlui_update(ctx: *EmberUiContext, dt: f32) void;
extern fn ember_rmlui_render(ctx: *EmberUiContext) void;
extern fn ember_rmlui_draw_count(ctx: *EmberUiContext) u32;
extern fn ember_rmlui_gpu_creates_in_frame(ctx: *EmberUiContext) u32;
extern fn ember_rmlui_vertex_count(ctx: *EmberUiContext) u32;

pub fn main() !void {
    var vm = try script.Vm.init(std.heap.c_allocator);
    defer vm.deinit();
    ember_rmlui_lua_attach(@ptrCast(vm.state().?));
    defer ember_rmlui_shutdown();

    const ctx = ember_rmlui_context_create(GAME, 1280, 720) orelse
        return error.ContextCreationFailed;
    defer ember_rmlui_context_destroy(ctx);

    const document = ember_rmlui_load_document(ctx, "src/engine/rmlui/test.rml");
    if (document == 0) return error.DocumentLoadFailed;
    defer ember_rmlui_unload_document(ctx, document);

    ember_rmlui_update(ctx, 1.0 / 60.0);
    ember_rmlui_render(ctx);

    const draws = ember_rmlui_draw_count(ctx);
    const gpu = ember_rmlui_gpu_creates_in_frame(ctx);
    const vertices = ember_rmlui_vertex_count(ctx);
    std.debug.print("rmlui render: {d} draw(s), {d} vertex/ices, {d} GPU creation(s) in frame\n", .{ draws, vertices, gpu });
    if (draws == 0) return error.NoDrawCommands;
    if (vertices == 0) return error.NoVertices;
    if (gpu != 0) return error.GpuCreatedInFrame;
}
