//! `zig build rmlui-probe` — link smoke test for RmlUI + RmlLua + FreeType.
//! NOT part of graded `test`/`build` steps.
const std = @import("std");
extern fn ember_rmlui_version() [*:0]const u8;
extern fn ember_rmlui_lua_attach(state: *anyopaque) void;
pub fn main() void {
    std.debug.print("RmlUI {s}\n", .{std.mem.span(ember_rmlui_version())});
    _ = ember_rmlui_lua_attach;
}
