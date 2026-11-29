//! Source-level debugger for Lua behaviors: line breakpoints, frame stacks and
//! local watches. All state is fixed-size and allocation-free, so the line
//! hook can run inside the measured frame without touching the allocator.

const std = @import("std");
const lua = @import("luajit.zig");

pub const max_breakpoints = 16;
pub const max_frames = 6;
pub const max_watches = 8;
pub const max_hits = 4;

pub const Breakpoint = struct {
    file: [96]u8 = @splat(0),
    file_len: u16 = 0,
    line: u32 = 0,
    enabled: bool = false,
};

pub const Frame = struct {
    name: [48]u8 = @splat(0),
    name_len: u16 = 0,
    source: [60]u8 = @splat(0),
    source_len: u16 = 0,
    line: u32 = 0,
};

pub const Watch = struct {
    name: [32]u8 = @splat(0),
    name_len: u16 = 0,
    value: [72]u8 = @splat(0),
    value_len: u16 = 0,
};

pub const Hit = struct {
    source: [60]u8 = @splat(0),
    source_len: u16 = 0,
    line: u32 = 0,
    serial: u32 = 0,
    frames: [max_frames]Frame = @splat(.{}),
    frame_count: u16 = 0,
    watches: [max_watches]Watch = @splat(.{}),
    watch_count: u16 = 0,
};

pub var breakpoints: [max_breakpoints]Breakpoint = @splat(.{});
pub var hits: [max_hits]Hit = @splat(.{});
pub var hit_count: usize = 0;
pub var total_hits: u32 = 0;
pub var paused: bool = false;
pub var stepping: bool = false;
/// Lua error string used to unwind an interrupted update to its pcall.
pub const break_signal = "__EMBER_BREAK__";
pub var last_hit_line: u32 = 0;
pub var last_hit_source: [60]u8 = @splat(0);
pub var source_filter: [96]u8 = @splat(0);
pub var source_filter_len: usize = 0;
/// Designer-typed expression evaluated at each breakpoint hit. Plain global
/// names or `self.field` are supported without loading the debug library.
pub var watch_expr: [96]u8 = @splat(0);
pub var watch_expr_len: usize = 0;
pub var watch_result: [96]u8 = @splat(0);
pub var watch_result_len: usize = 0;

fn copyInto(dst: []u8, len_field: *u16, text: []const u8) void {
    const n = @min(text.len, dst.len);
    @memcpy(dst[0..n], text[0..n]);
    len_field.* = @intCast(n);
}

pub fn addBreakpoint(file: []const u8, line: u32) bool {
    if (line == 0) return false;
    for (&breakpoints) |*bp| {
        if (!bp.enabled) {
            copyInto(&bp.file, &bp.file_len, file);
            bp.line = line;
            bp.enabled = true;
            return true;
        }
        if (bp.line == line and std.mem.eql(u8, bp.file[0..bp.file_len], file)) return true;
    }
    return false;
}

pub fn removeBreakpoint(file: []const u8, line: u32) bool {
    for (&breakpoints) |*bp| {
        if (bp.enabled and bp.line == line and std.mem.eql(u8, bp.file[0..bp.file_len], file)) {
            bp.enabled = false;
            return true;
        }
    }
    return false;
}

pub fn clearBreakpoints() void {
    breakpoints = @splat(.{});
    paused = false;
    stepping = false;
}

pub fn breakpointCount() usize {
    var n: usize = 0;
    for (breakpoints) |bp| {
        if (bp.enabled) n += 1;
    }
    return n;
}

pub fn setSourceFilter(file: []const u8) void {
    const n = @min(file.len, source_filter.len);
    @memcpy(source_filter[0..n], file[0..n]);
    source_filter_len = n;
}

pub fn setWatchExpr(text: []const u8) void {
    const n = @min(text.len, watch_expr.len - 1);
    @memcpy(watch_expr[0..n], text[0..n]);
    watch_expr[n] = 0;
    watch_expr_len = n;
}

fn copyWatch(text: []const u8) void {
    const n = @min(text.len, watch_result.len - 1);
    @memcpy(watch_result[0..n], text[0..n]);
    watch_result[n] = 0;
    watch_result_len = n;
}

fn stringifyTop(L: ?*lua.lua_State) void {
    watch_result_len = 0;
    const tp = lua.lua_type(L, -1);
    if (tp == lua.TNUMBER) {
        var buf: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d:.4}", .{lua.lua_tonumber(L, -1)}) catch return;
        copyWatch(text);
    } else if (tp == lua.TSTRING) {
        var len: usize = 0;
        const text = lua.lua_tolstring(L, -1, &len) orelse return;
        copyWatch(std.mem.span(text));
    } else if (tp != lua.TNIL) {
        copyWatch(std.mem.span(lua.lua_typename(L, tp)));
    } else {
        copyWatch("nil");
    }
}

/// Evaluate the designer's watch expression in the interrupted frame. Never
/// allocations: one temporary field lookup and a bounded string conversion.
fn baseName(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| return path[slash + 1 ..];
    return path;
}

fn matches(bp: Breakpoint, short_src: []const u8, line: u32) bool {
    if (!bp.enabled or bp.line != line) return false;
    const wanted = baseName(bp.file[0..bp.file_len]);
    return wanted.len != 0 and std.mem.indexOf(u8, short_src, wanted) != null;
}

pub fn resumeRun() void {
    paused = false;
    stepping = false;
}

/// Execute exactly one more Lua line, then halt at the next line event.
pub fn stepOne() void {
    paused = false;
    stepping = true;
}

fn recordWatch(L: ?*lua.lua_State, frame: *const lua.lua_Debug, slot: usize, out: *Watch) void {
    const name = lua.lua_getlocal(L, frame, @intCast(slot + 1)) orelse return;
    defer lua.pop(L, 1);
    copyInto(&out.name, &out.name_len, std.mem.span(name));
    const tp = lua.lua_type(L, -1);
    if (tp == lua.TNUMBER) {
        var buf: [72]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d:.4}", .{lua.lua_tonumber(L, -1)}) catch return;
        copyInto(&out.value, &out.value_len, text);
    } else if (tp == lua.TSTRING) {
        var len: usize = 0;
        const text = lua.lua_tolstring(L, -1, &len) orelse return;
        copyInto(&out.value, &out.value_len, std.mem.span(text));
    } else {
        copyInto(&out.value, &out.value_len, std.mem.span(lua.lua_typename(L, tp)));
    }
}

fn evaluateWatch(L: ?*lua.lua_State) void {
    if (watch_expr_len == 0) return;
    // Arbitrary Lua expression support: compile a tiny chunk with `self`
    // bound to the instance the behavior driver published, then call it.
    // The hook is detached while the chunk runs so its own line events do
    // not re-enter the debugger.
    var code: [512]u8 = undefined;
    const prefix = "local self = __dbg_self; return (";
    @memcpy(code[0..prefix.len], prefix);
    const n = @min(watch_expr_len, code.len - prefix.len - 4);
    @memcpy(code[prefix.len .. prefix.len + n], watch_expr[0..n]);
    code[prefix.len + n] = ')';
    code[prefix.len + n + 1] = 0;

    _ = lua.lua_sethook(L, null, 0, 0);
    defer _ = lua.lua_sethook(L, lineHook, lua.LUA_MASKLINE, 0);
    // Reuse the interrupted function's environment (the sandbox), so the
    // expression sees the same globals the behavior sees.
    lua.lua_getfenv(L, -1); // stack: fn, env
    lua.lua_remove(L, -2);  // stack: env
    defer lua.pop(L, 1);    // env stays until the expression is compiled
    if (lua.luaL_loadstring(L, @ptrCast(&code)) != 0) {
        var len: usize = 0;
        const msg = lua.lua_tolstring(L, -1, &len) orelse "bad expression";
        copyWatch(std.mem.span(msg));
        lua.pop(L, 1);
        return;
    }
    lua.lua_pushvalue(L, -2); // duplicate env
    _ = lua.lua_setfenv(L, -2); // chunk now uses the behavior's sandbox
    lua.lua_remove(L, -2);      // drop original env, leave only the chunk
    if (lua.lua_pcall(L, 0, 1, 0) != 0) {
        var len: usize = 0;
        const msg = lua.lua_tolstring(L, -1, &len) orelse "evaluation failed";
        copyWatch(std.mem.span(msg));
        lua.pop(L, 1);
        return;
    }
    stringifyTop(L);
    lua.pop(L, 1);
}

/// The Lua line hook. Called by LuaJIT on every executed source line; it only
/// writes bounded records and never allocates or calls into the engine.
fn lineHook(L: ?*lua.lua_State, ar: *lua.lua_Debug) callconv(.c) void {
    if (ar.event != lua.LUA_HOOKLINE or ar.currentline <= 0) return;
    var info = ar.*;
    _ = lua.lua_getinfo(L, "Sl", &info);
    const short_src: []const u8 = std.mem.sliceTo(&info.short_src, 0);
    var hit = stepping;
    if (!hit) {
        for (breakpoints) |bp| {
            if (matches(bp, short_src, @intCast(info.currentline))) hit = true;
        }
    }
    if (!hit) return;
    // A line executes many times inside a loop; one record per line transition
    // keeps the ring useful and avoids flooding the editor.
    if (info.currentline == last_hit_line and
        std.mem.eql(u8, short_src, std.mem.sliceTo(&last_hit_source, 0))) return;

    const slot = hit_count % max_hits;
    var rec = &hits[slot];
    rec.* = .{};
    copyInto(&rec.source, &rec.source_len, short_src);
    rec.line = @intCast(info.currentline);
    rec.serial = total_hits + 1;
    @memcpy(&last_hit_source, &info.short_src);
    last_hit_line = @intCast(info.currentline);

    var level: c_int = 0;
    while (level < max_frames) : (level += 1) {
        var fr: lua.lua_Debug = .{};
        if (lua.lua_getstack(L, level, &fr) == 0) break;
        _ = lua.lua_getinfo(L, "nSl", &fr);
        const dst = &rec.frames[rec.frame_count];
        if (fr.name) |n| copyInto(&dst.name, &dst.name_len, std.mem.span(n));
        copyInto(&dst.source, &dst.source_len, std.mem.sliceTo(&fr.short_src, 0));
        dst.line = @intCast(@max(fr.currentline, 0));
        rec.frame_count += 1;
        if (level == 0) {
            // "f" pushes the frame's function, which lua_getlocal needs in
            // order to resolve local slots. Pop it after the walk.
            if (lua.lua_getinfo(L, "f", &fr) != 0) {
                var wi: usize = 0;
                while (wi < max_watches) : (wi += 1) {
                    recordWatch(L, &fr, wi, &rec.watches[rec.watch_count]);
                    rec.watch_count += 1;
                }
                evaluateWatch(L);
                lua.pop(L, 1);
            }
        }
    }
    hit_count += 1;
    total_hits += 1;
    paused = true;
    stepping = false;
    // Unwind the interrupted behavior to its pcall. The Lua driver recognises
    // this exact string and stops iterating without reporting a script error.
    lua.lua_pushstring(L, break_signal);
    _ = lua.lua_error(L);
}

var syntax_buf: [256]u8 = @splat(0);
var syntax_len: usize = 0;

/// Compile the source in a throwaway VM to obtain the real Lua syntax error.
/// Called on load and after a save, never inside the frame's hot path.
pub fn checkSyntax(source: []const u8) ?[]const u8 {
    syntax_len = 0;
    const L = lua.luaL_newstate() orelse return "Lua VM unavailable";
    defer lua.lua_close(L);
    var code: [16384:0]u8 = undefined;
    const n = @min(source.len, code.len - 1);
    @memcpy(code[0..n], source[0..n]);
    code[n] = 0;
    if (lua.luaL_loadstring(L, &code) == 0) return null;
    var len: usize = 0;
    const msg = lua.lua_tolstring(L, -1, &len) orelse return "syntax error";
    const m = @min(len, syntax_buf.len - 1);
    @memcpy(syntax_buf[0..m], msg[0..m]);
    syntax_buf[m] = 0;
    syntax_len = m;
    return syntax_buf[0..syntax_len];
}

pub fn install(L: ?*lua.lua_State) void {
    _ = lua.lua_sethook(L, lineHook, lua.LUA_MASKLINE, 0);
}

pub fn uninstall(L: ?*lua.lua_State) void {
    _ = lua.lua_sethook(L, null, 0, 0);
}

pub fn latest() ?*const Hit {
    if (hit_count == 0) return null;
    return &hits[(hit_count - 1) % max_hits];
}
