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

    // 1b. An idle frame must not rebuild the DOM. The editor re-derives every
    //     row each frame; an identical write has to be a no-op, and the shim
    //     counters prove it (a different value still writes).
    view.setText("hierarchy_name_3", "Idle row");
    const writes_before = view.textWrites();
    const skips_before = view.textSkips();
    view.setText("hierarchy_name_3", "Idle row");
    view.setText("hierarchy_name_3", "Idle row");
    if (view.textWrites() != writes_before or view.textSkips() != skips_before + 2)
        return error.RedundantWriteNotSkipped;
    view.setText("hierarchy_name_3", "Changed row");
    if (view.textWrites() != writes_before + 1) return error.ChangedWriteNotApplied;
    std.debug.print("idle-frame DOM rebuilds skipped: 2/2\n", .{});

    // 1c. Blueprint workspace (F9): canvas elements exist in the real shell,
    // node titles round-trip, wire geometry (width + rotate) is writable.
    if (view.getText("bp_title") == null) return error.BlueprintMissing;
    view.setText("bp_node_t_0", "EventBeginPlay");
    const bp_node = view.getText("bp_node_t_0") orelse return error.BlueprintMissing;
    if (!std.mem.eql(u8, bp_node, "EventBeginPlay")) return error.BlueprintBindingFailed;
    view.setStyle("bp_wire_0", "width", "120px");
    view.setStyle("bp_wire_0", "transform", "rotate(30.0deg)");
    ember_rmlui_update(ctx, 0);
    const bw = view.getStyle("bp_wire_0", "width") orelse return error.BlueprintStyleFailed;
    if (!std.mem.eql(u8, bw, "120px")) return error.BlueprintStyleFailed;
    const bt = view.getStyle("bp_wire_0", "transform") orelse return error.BlueprintStyleFailed;
    std.debug.print("blueprint canvas: node '{s}' wire width {s} transform {s}\n", .{ bp_node, bw, bt });
    // Dragged-node geometry: a positioned node has a real box to grab.
    view.setVisible("bp_pane", true);
    view.setVisible("bp_node_0", true);
    view.setStyle("bp_node_0", "left", "40px");
    view.setStyle("bp_node_0", "top", "60px");
    ember_rmlui_update(ctx, 0);
    const node_box = view.box("bp_node_0") orelse return error.BlueprintNoBox;
    if (node_box.w <= 0 or node_box.h <= 0) return error.BlueprintNoBox;
    std.debug.print("blueprint node box: {d:.0}x{d:.0}\n", .{ node_box.w, node_box.h });

    // 1d. Shader workspace (F9): graph canvas elements in the real shell.
    if (view.getText("sh_title") == null) return error.ShaderMissing;
    view.setText("sh_node_t_0", "SpriteTex");
    const sh_node = view.getText("sh_node_t_0") orelse return error.ShaderMissing;
    if (!std.mem.eql(u8, sh_node, "SpriteTex")) return error.ShaderBindingFailed;
    view.setStyle("sh_wire_0", "width", "140px");
    ember_rmlui_update(ctx, 0);
    const sw = view.getStyle("sh_wire_0", "width") orelse return error.ShaderStyleFailed;
    if (!std.mem.eql(u8, sw, "140px")) return error.ShaderStyleFailed;
    if (view.getStyle("sh_node_0", "left") == null and view.box("sh_node_0") == null) return error.ShaderStyleFailed;
    std.debug.print("shader canvas: node '{s}' wire width {s}\n", .{ sh_node, sw });

    // 1e. Buffer-backed code pane (F5): caret + selection overlays exist in
    // the real shell and take positioned styles.
    view.setStyle("code_caret", "left", "123px");
    view.setStyle("code_caret", "top", "45px");
    ember_rmlui_update(ctx, 0);
    const caret_left = view.getStyle("code_caret", "left") orelse return error.CaretMissing;
    if (!std.mem.eql(u8, caret_left, "123px")) return error.CaretStyleFailed;
    if (view.getText("code_sel") == null) return error.CaretMissing;
    std.debug.print("code caret overlay: left {s}\n", .{caret_left});

    // 1f. VSCode refinements (F5): bracket highlight, extra carets, minimap.
    if (view.getText("code_bracket") == null and view.getStyle("code_bracket", "left") == null) return error.BracketMissing;
    view.setStyle("code_bracket", "left", "77px");
    view.setStyle("code_caret_x_0", "top", "33px");
    view.setStyle("mini_bar_0", "width", "20px");
    ember_rmlui_update(ctx, 0);
    const bl = view.getStyle("code_bracket", "left") orelse return error.BracketMissing;
    if (!std.mem.eql(u8, bl, "77px")) return error.BracketStyleFailed;
    const mw = view.getStyle("mini_bar_0", "width") orelse return error.MinimapMissing;
    if (!std.mem.eql(u8, mw, "20px")) return error.MinimapStyleFailed;
    std.debug.print("code refinements: bracket left {s}, minimap bar width {s}\n", .{ bl, mw });

    // 1g. Graph editing (F9): palette buttons + link preview exist and take styles.
    if (view.getText("bp_add_move") == null) return error.PaletteMissing;
    if (view.getText("sh_add_mix") == null) return error.PaletteMissing;
    view.setStyle("bp_link_preview", "width", "88px");
    view.setStyle("sh_link_preview", "left", "12px");
    ember_rmlui_update(ctx, 0);
    const lw = view.getStyle("bp_link_preview", "width") orelse return error.PreviewMissing;
    if (!std.mem.eql(u8, lw, "88px")) return error.PreviewStyleFailed;
    std.debug.print("graph editing: palette ok, link preview width {s}\n", .{lw});
    if (view.getStyle("code_sel_x_0", "left") == null and view.box("code_sel_x_0") == null) return error.SelXMissing;
    if (view.getText("bp_add_tick") == null) return error.PaletteMissing;
    std.debug.print("graph refinements: extra-selection and palette elements present\n", .{});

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

    // 6b. The content browser's tile menu and prompt are real elements and
    //     start closed: a right-click opens the menu, so it must never eat a
    //     click at boot. The tree rows are preallocated too.
    if (view.element("file_context") == null or view.element("file_prompt") == null)
        return error.MissingFileActions;
    for ([_][*:0]const u8{ "file_context", "file_prompt" }) |id| {
        const disp = view.getStyle(id, "display") orelse "block";
        if (!std.mem.eql(u8, disp, "none")) return error.FileActionsVisibleAtBoot;
    }
    if (view.element("folder_row_11") == null or view.element("folder_row_63") == null)
        return error.MissingFolderRows;
    if (view.element("file_row_127") == null) return error.MissingFileRows;
    // The browser chrome the driver syncs every frame must exist too.
    for ([_][*:0]const u8{
        "browser_search", "filter_all",    "filter_image", "crumb_0",       "crumb_5",
        "path_up",        "details_name",  "browser_sort", "browser_list",  "file_meta_0",
        "file_meta_127",  "asset_preview",  "preview_img",   "preview_meta",  "preview_close",
        "preview_guid",
        "import_picker",  "import_backdrop", "import_path",  "import_row_0",  "import_row_13",
        "import_go",      "import_up",      "import_apply",  "import_cancel", "import_browse",
        "import_status",  "import_dir",     "list_header",   "col_name",      "col_type",
        "browser_zoom",   "file_edit_0", "folder_edit_0", "folder_label_0",
        "col_size",       "col_date",
    }) |id| {
        if (view.element(id) == null) return error.MissingBrowserChrome;
    }
    std.debug.print("content browser actions: menu + prompt loaded hidden\n", .{});

    // 7. Every primary control must accept a REAL pointer click. Hidden
    //    controls are skipped by checking their computed box first.
    const click_ids = [_][*:0]const u8{
        "tool_cursor",    "tool_move",     "tool_rotate",    "tool_scale",   "tool_grid",    "tool_snap",
        "tool_play",      "tool_stop",     "tool_frame",     "dock_project", "dock_console", "dock_debug",
        "tab_scene",      "hierarchy_add", "folder_row_0",   "folder_row_1", "tab_game",     "tab_script",   "inspector_float",
        "inspector_lock", "code_edit",     "code_save",      "dbg_play",
    };
    // Mimic the driver's closed-menu state: hidden dropdowns must not eat clicks.
    const menus = [_][*:0]const u8{
        "dropdown_file",      "dropdown_edit", "dropdown_asset", "dropdown_object",
        "dropdown_component", "dropdown_view", "dropdown_help",  "layout_dropdown",
    };
    for (menus) |id| {
        view.setVisible(id, false);
        view.setStyle(id, "pointer-events", "none");
    }
    for (click_ids) |id| view.on(id, "click", countClick, null);
    var checked: usize = 0;
    // The code toolbar only exists in the Script workspace; without a driver
    // here, reveal it so its buttons are part of the click coverage too.
    view.setVisible("code_actions", true);
    ember_rmlui_update(ctx, 0);
    for (click_ids) |id| {
        const b = view.box(id) orelse continue;
        if (b.w <= 0 or b.h <= 0) continue;
        const before_clicks = clicks;
        const cx: c_int = @intFromFloat(b.x + b.w / 2);
        const cy: c_int = @intFromFloat(b.y + b.h / 2);
        router.mouseMove(cx, cy, 0);
        router.mouseButton(0, true, 0);
        router.mouseButton(0, false, 0);
        ember_rmlui_update(ctx, 0);
        if (clicks <= before_clicks) {
            std.debug.print("CLICK FAILED: {s} box {d},{d} {d}x{d}\n", .{ id, b.x, b.y, b.w, b.h });
            return error.ClickRoutingFailed;
        }
        checked += 1;
    }
    std.debug.print("live controls accepting clicks: {d}/{d}\n", .{ checked, click_ids.len });
    if (checked < 12) return error.TooFewClickTargets;

    // 7b. Native scrolling: scrollable overflow breaks child hit-testing in
    //     this RmlUI setup, so the browser keeps `overflow: hidden` and moves
    //     the content with SetScrollTop. Prove the offset applies, the rows
    //     move with it, and a row below the fold is clickable where it lands.
    if (view.box("folder_row_1")) |row_before| {
        view.setScrollTop("folder_tree", 20);
        ember_rmlui_update(ctx, 0);
        if (view.scrollTop("folder_tree") <= 0) return error.ScrollFailed;
        const row_after = view.box("folder_row_1") orelse return error.ScrollLostRow;
        if (row_after.y >= row_before.y) return error.ScrollDidNotMoveContent;
        const before_clicks = clicks;
        const cx: c_int = @intFromFloat(row_after.x + row_after.w / 2);
        const cy: c_int = @intFromFloat(row_after.y + row_after.h / 2);
        router.mouseMove(cx, cy, 0);
        router.mouseButton(0, true, 0);
        router.mouseButton(0, false, 0);
        ember_rmlui_update(ctx, 0);
        if (clicks <= before_clicks) return error.ScrolledClickFailed;
        view.setScrollTop("folder_tree", 0);
        std.debug.print("content browser scroll: offset applied, row moved and stayed clickable\n", .{});
    } else return error.ScrollLostRow;

    // 7c. A tile icon is markup, not plain text: the thumbnail path depends on
    //     RmlUI turning the string into a real <img> inside the icon cell.
    view.setText("file_icon_0", "<img id=\"thumb_probe\" src=\"assets/icons/camera.png\" class=\"tile-thumb\"/>");
    ember_rmlui_update(ctx, 0);
    if (view.element("thumb_probe") == null) return error.TileMarkupFailed;
    std.debug.print("content browser tile: icon markup became a DOM element\n", .{});

    // 8. The open-script strip: the slots are preallocated placeholders, so the
    //    check is that showing three of them lays them out in ONE row (the
    //    source pane stays where it is) instead of stacking them.
    view.setVisible("code_tabs", true);
    var tab_id: [24:0]u8 = undefined;
    var name_id: [24:0]u8 = undefined;
    for (0..3) |i| {
        const tab_text = std.fmt.bufPrint(tab_id[0 .. tab_id.len - 1], "code_tab_{d}", .{i}) catch continue;
        tab_id[tab_text.len] = 0;
        const name_text = std.fmt.bufPrint(name_id[0 .. name_id.len - 1], "code_tab_name_{d}", .{i}) catch continue;
        name_id[name_text.len] = 0;
        view.setText(&name_id, "player.lua");
        view.setStyle(&tab_id, "display", "inline-block");
    }
    ember_rmlui_update(ctx, 0);
    const first_tab = view.box("code_tab_0") orelse return error.MissingTab;
    const third_tab = view.box("code_tab_2") orelse return error.MissingTab;
    if (first_tab.w <= 0 or first_tab.h <= 0) return error.EmptyTab;
    if (@abs(first_tab.y - third_tab.y) > 0.5) return error.TabsNotInline;
    if (third_tab.x <= first_tab.x) return error.TabsNotRow;
    std.debug.print("script tabs in one row: 3 slots across {d} px\n", .{@as(u32, @intFromFloat(third_tab.x + third_tab.w - first_tab.x))});

    // 9. Quick Open: the overlay is a real panel with a filter box and eight
    //    preallocated rows. The driver shows/hides them, so the check here is
    //    that a shown row sits inside the panel and rows stack downwards.
    if (view.element("pal_input") == null) return error.MissingPaletteInput;
    view.setVisible("pal_backdrop", true);
    view.setVisible("pal_panel", true);
    view.setStyle("pal_panel", "left", "380px");
    view.setStyle("pal_panel", "top", "72px");
    var pal_id: [24:0]u8 = undefined;
    for (0..2) |i| {
        const pal_text = std.fmt.bufPrint(pal_id[0 .. pal_id.len - 1], "pal_row_{d}", .{i}) catch continue;
        pal_id[pal_text.len] = 0;
        view.setStyle(&pal_id, "display", "block");
    }
    ember_rmlui_update(ctx, 0);
    const panel = view.box("pal_panel") orelse return error.MissingPalette;
    if (panel.w < 400 or panel.h < 200) return error.EmptyPalette;
    const row0 = view.box("pal_row_0") orelse return error.MissingPaletteRow;
    const row1 = view.box("pal_row_1") orelse return error.MissingPaletteRow;
    if (row1.y <= row0.y) return error.PaletteRowsNotStacked;
    if (row0.x < panel.x or row0.x + row0.w > panel.x + panel.w + 1) return error.PaletteRowOutsidePanel;
    if (view.box("pal_row_7")) |spare| {
        if (spare.w > 0 and spare.h > 0) return error.PaletteRowNotHidden;
    }
    if (view.box("pal_backdrop")) |scrim| {
        if (scrim.w < 800 or scrim.h < 400) return error.PaletteBackdropTooSmall;
    } else return error.MissingPaletteBackdrop;
    std.debug.print("quick open overlay: panel {d}x{d}, rows stacked\n", .{ @as(u32, @intFromFloat(panel.w)), @as(u32, @intFromFloat(panel.h)) });

    std.debug.print("RmlUI facade + input router: all checks passed\n", .{});
}
