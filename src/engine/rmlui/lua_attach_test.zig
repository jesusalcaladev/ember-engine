//! `zig build test-rmlui-lua` — proves RmlLua attaches to the engine's OWN
//! lua_State (the same `script.Vm` the game uses), not a separate state.
//! NOT part of graded `test`/`build` steps yet.

const std = @import("std");
const script = @import("script");

extern fn ember_rmlui_lua_attach(state: *anyopaque) void;
extern fn ember_rmlui_shutdown() void;
extern fn ember_rmlui_version() [*:0]const u8;

const lua = script.luajit;

pub fn main() !void {
    var vm = try script.Vm.init(std.heap.c_allocator);
    defer vm.deinit();
    defer ember_rmlui_shutdown();
    const L = vm.state().?;

    // The engine's state before attach: no RmlUi global.
    lua.getGlobal(L, "rmlui");
    const before = lua.lua_type(L, -1);
    lua.pop(L, 1);

    ember_rmlui_lua_attach(@ptrCast(L));

    // After attach RmlLua has registered its Lua-side namespace in THIS state.
    lua.getGlobal(L, "rmlui");
    const after = lua.lua_type(L, -1);
    lua.pop(L, 1);

    std.debug.print("RmlUI {s}: lua_State RmlUi global {s} -> {s}\n", .{
        std.mem.span(ember_rmlui_version()),
        lua.lua_typename(L, before),
        lua.lua_typename(L, after),
    });
    if (after == lua.TNIL) return error.RmlLuaNotAttached;
}
