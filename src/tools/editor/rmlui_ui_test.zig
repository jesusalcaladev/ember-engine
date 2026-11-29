//! `zig build test-rmlui-ui` — typed ember.ui facade + REAL input routing.
//!
//! No display, no GLFW, no synthetic DOM click: the test moves the mouse to
//! the element's own RCSS box, sends button edges through the same C ABI the
//! editor's frame loop uses, and checks that a typed Zig callback ran. That
//! proves the whole chain — input → RmlUI → event → controller — is connected.

const std = @import("std");
const script = @import("script");
const rmlui_ui = @import("rmlui_ui.zig");

extern fn ember_rmlui_lua_attach(state: *anyopaque) void;
extern fn ember_rmlui_shutdown() void;
extern fn ember_rmlui_context_create(kind: c_int, w: u32, h: u32) ?*rmlui_ui.Context;
extern fn ember_rmlui_context_destroy(ctx: ?*rmlui_ui.Context) void;
extern fn ember_rmlui_load_document(ctx: ?*rmlui_ui.Context, path: [*:0]const u8) u64;
extern fn ember_rmlui_update(ctx: ?*rmlui_ui.Context, dt: f32) void;

var clicks: usize = 0;
var last_kind: [32:0]u8 = @splat(0);
fn countClick(_: ?*anyopaque, _: u64, _: u64, kind: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    clicks += 1;
    const text = std.mem.span(kind);
    const n = @min(text.len, last_kind.len - 1);
    @memcpy(last_kind[0..n], text[0..n]);
    last_kind[n] = 0;
}

pub fn main() !void {
    var vm = try script.Vm.init(std.heap.c_allocator);
    defer vm.deinit();
    ember_rmlui_lua_attach(@ptrCast(vm.state().?));
    defer ember_rmlui_shutdown();

    const ctx = ember_rmlui_context_create(0, 1280, 720) orelse
        return error.ContextCreationFailed;
    defer ember_rmlui_context_destroy(ctx);

    const doc = ember_rmlui_load_document(ctx, "src/tools/editor/ui/editor.rml");
    if (doc == 0) return error.DocumentLoadFailed;
    const view = rmlui_ui.DocumentView{ .ctx = ctx, .doc = doc };
    const router = rmlui_ui.InputRouter{ .ctx = ctx };
    ember_rmlui_update(ctx, 0);

    // 1. A typed controller writes and reads a live panel.
    const before = view.getText("inspector_name") orelse return error.MissingElement;
    std.debug.print("editor panel before: {s}\n", .{before});
    view.setText("inspector_name", "Player");
    const after = view.getText("inspector_name") orelse return error.MissingElement;
    std.debug.print("editor panel after:  {s}\n", .{after});
    if (!std.mem.eql(u8, after, "Player")) return error.BindingFailed;

    // 2. RCSS properties are readable/writable through the typed facade. The
    // dock geometry controller depends on this being a real style write.
    view.setStyle("panel_hierarchy", "width", "300px");
    ember_rmlui_update(ctx, 0);
    const width = view.getStyle("panel_hierarchy", "width") orelse return error.StyleFailed;
    if (!std.mem.eql(u8, width, "300px")) return error.StyleFailed;

    // 3. One listener, real event kind from the C++ EventListener.
    view.on("act_new_scene", "click", countClick, null);
    view.dispatchClick("act_new_scene");
    if (clicks != 1 or !std.mem.eql(u8, std.mem.sliceTo(last_kind[0..], 0), "click"))
        return error.EventBindingFailed;

    // 4. Real mouse input: open the File menu, then click its first item.
    //    The menu starts hidden, so a click on an invisible item would be a
    //    false positive; the button itself is the first target.
    // The editor's controller opens this dropdown; the facade test has no
    // controller, so it shows the same element directly before aiming at it.
    view.setVisible("dropdown_file", true);
    view.setStyle("dropdown_file", "display", "block");
    ember_rmlui_update(ctx, 0);

    const menu_box = view.box("menu_file") orelse return error.MissingBox;
    if (menu_box.w <= 0 or menu_box.h <= 0) return error.EmptyBox;
    router.mouseMove(@intFromFloat(menu_box.x + menu_box.w / 2), @intFromFloat(menu_box.y + menu_box.h / 2), 0);
    router.mouseButton(0, true, 0);
    router.mouseButton(0, false, 0);
    ember_rmlui_update(ctx, 0);
    if (!router.pointerOverUi()) return error.PointerRouterFailed;

    const item_box = view.box("act_new_scene") orelse return error.MissingBox;
    if (item_box.w <= 0 or item_box.h <= 0) return error.EmptyBox;
    router.mouseMove(@intFromFloat(item_box.x + item_box.w / 2), @intFromFloat(item_box.y + item_box.h / 2), 0);
    router.mouseButton(0, true, 0);
    router.mouseButton(0, false, 0);
    ember_rmlui_update(ctx, 0);
    std.debug.print("editor menu click callbacks: {d} (last event {s})\n", .{ clicks, std.mem.sliceTo(last_kind[0..], 0) });
    if (clicks < 2) return error.MouseRouterFailed;

    // 5. Keyboard routing: focus an inspector input and type through the
    //    router — exactly what happens when the frame pump sees GLFW text.
    view.setValue("pos_x", "");
    view.focus("pos_x");
    router.text("42");
    ember_rmlui_update(ctx, 0);
    const typed = view.getValue("pos_x") orelse return error.TextRouterFailed;
    std.debug.print("editor typed input value: {s}\n", .{typed});
    if (!std.mem.eql(u8, typed, "42")) return error.TextRouterFailed;
    if (!router.keyboardCaptured()) return error.FocusRouterFailed;

    // 6. Dynamic DOM: a registry-driven row is created and attached at runtime.
    const parent = view.element("panel_inspector") orelse return error.MissingElement;
    const dyn = view.create("div", "dyn_probe") orelse return error.DynamicDomFailed;
    if (!view.append(parent, dyn)) return error.DynamicDomFailed;
    view.setText("dyn_probe", "registry row");
    ember_rmlui_update(ctx, 0);
    const dyn_text = view.getText("dyn_probe") orelse return error.DynamicDomFailed;
    if (!std.mem.eql(u8, dyn_text, "registry row")) return error.DynamicDomFailed;
    _ = view.remove(dyn);
    std.debug.print("dynamic DOM row: created, attached, written, removed\n", .{});

    std.debug.print("RmlUI facade + input router: all checks passed\n", .{});
}
