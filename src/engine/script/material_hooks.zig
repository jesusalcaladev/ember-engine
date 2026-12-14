//! Late-bound bridge from `material.set_param` to the runtime's material
//! instances (F2). Same pattern as `rmlui_hooks`/`data`: the script module
//! must not own GPU objects, so the runtime installs one function pointer
//! at boot; until then `set_param` honestly returns false.

const std = @import("std");

pub const Hooks = struct {
    /// Writes one named param on a material instance and pushes the new
    /// block to the GPU. Returns false for an unknown slot/param.
    set_param: ?*const fn (ctx: ?*anyopaque, slot: u32, name: [*:0]const u8, v0: f64, v1: f64, v2: f64, v3: f64) bool = null,
    ctx: ?*anyopaque = null,
};

pub var hooks: Hooks = .{};

comptime {
    _ = std.mem.span;
}
