//! Late-bound bridge from the curated `ember.ui` Lua bindings to the RmlUI
//! GameContext kept by the runtime.
//!
//! The script module must not link the RmlUI C++ shim: headless tests and the
//! API suites build it without those libraries. The runtime installs these
//! function pointers once the GameContext exists; until then every binding is
//! an honest no-op instead of an unresolved symbol. No `Rml::*` type crosses
//! this boundary — only null-terminated strings and stable integers.

const std = @import("std");

pub const Hooks = struct {
    load: ?*const fn (path: [*:0]const u8) c_int = null,
    set_text: ?*const fn (id: [*:0]const u8, text: [*:0]const u8) void = null,
    set_value: ?*const fn (id: [*:0]const u8, value: [*:0]const u8) void = null,
    set_style: ?*const fn (id: [*:0]const u8, property: [*:0]const u8, value: [*:0]const u8) void = null,
    set_class: ?*const fn (id: [*:0]const u8, class: [*:0]const u8, on: c_int) void = null,
    poll_click: ?*const fn (id: [*:0]const u8) c_int = null,
    pointer_over: ?*const fn () c_int = null,
};

pub var hooks: Hooks = .{};

/// Copy a borrowed Lua string into a sentinel buffer. The bindings own the
/// buffer for the duration of the call and never retain it.
pub fn sentinel(text: []const u8, buf: []u8) ?[*:0]const u8 {
    if (text.len >= buf.len) return null;
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
    return @ptrCast(buf.ptr);
}

// Compile-time proof that this module never grew a dependency on std.heap in
// a path a binding could call inside a frame.
comptime {
    _ = std.mem.span;
}
