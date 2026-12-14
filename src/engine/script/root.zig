//! `engine.script` — the LuaJIT scripting layer (M3).
//!
//! Layer map:
//! - `luajit`: the Lua 5.1/LuaJIT C ABI, the only file that talks to it. A Web
//!   Lua 5.4 backend (ROADMAP Risks) swaps this file and nothing above it.
//! - `vm`: VM lifecycle, the sandbox whitelist, and the incremental GC step
//!   (spec §3.2: ≤ 0.4 ms/frame, no full GC during play).
//! - `scripts`: the chunk cache and O(1) state-preserving hot-reload.
//! - `bindings`: the zero-allocation-per-call engine API handed to Lua, each
//!   function documented in `metadata`.
//! - `metadata`: the single comptime source of truth for autocomplete, help and
//!   the EmmyLua stubs. No metadata → the binding does not merge.
//! - `stubs`: LuaLS/EmmyLua `.lua` annotation generation from `metadata`.
//! - `input`: the action-based input snapshot Lua reads (never raw keys).
//! - `behavior`: the Behaviors system — start/update/fixed_update/on_signal/
//!   on_destroy over a dense instance array, driving the 10k-update budget.
//! - `statemachine`: declarative states + transitions behind a handle component
//!   (M4.5). One implementation serves enemy AI, the player, spawners, UI screens
//!   and game flow; only the declaring script differs.
//!
//! The public API is the `Behaviors` system plus the `Input` snapshot; the ECS
//! stays hidden behind the Actor facade (spec §7).

const std = @import("std");

/// Build-time feature flags (`-Dsteering`, see build.zig). Read through this so
/// the reason a subsystem is gated is in one place rather than scattered.
pub const options = @import("options");

/// Whether the steering accumulator and `world.nearby` are compiled in.
pub const steering_enabled = options.steering;

pub const luajit = @import("luajit.zig");
pub const vm = @import("vm.zig");
pub const scripts = @import("scripts.zig");
pub const bindings = @import("bindings.zig");
// The registry is reached as its own MODULE, not by relative path: see the
// comment on `script_mod.addImport("api_meta", ...)` in build.zig. A relative
// import here would make `metadata.zig` belong to this module as well as to
// `api_meta`, and Zig allows a file exactly one module.
pub const metadata = @import("api_meta");
pub const stubs = @import("stubs.zig");
pub const input = @import("input.zig");
pub const rmlui_hooks = @import("rmlui_hooks.zig");
pub const debug = @import("debug.zig");
pub const behavior = @import("behavior.zig");
pub const context = @import("context.zig");
pub const statemachine = @import("statemachine.zig");
pub const tween = @import("tween.zig");
pub const nav = @import("nav.zig");
pub const save = @import("save.zig");
pub const fields = @import("fields.zig");
pub const spatial = @import("spatial.zig");
pub const steer = @import("steer.zig");
pub const batch = @import("batch.zig");
/// Per-worker write buffers, applied deterministically on the main thread.
pub const commands = @import("commands.zig");
/// Real-thread Lua behavior dispatch over read-only snapshots + command buffers.
pub const parallel_behaviors = @import("parallel_behaviors.zig");
/// Real-thread, isolated-VM script validation (load time, not frame time).
pub const lua_parallel = @import("lua_parallel.zig");
/// F4/F9: Weave graph (`.ember`) compiler to Lua behaviors. `blueprint`
/// remains as a compatibility alias for the pre-rename name.
pub const weave = @import("weave.zig");
pub const blueprint = @import("weave.zig");
/// F8: gameplay Data resources (`.ember`) for Lua, via an installed registry.
pub const data = @import("data.zig");
/// F2: late-bound `material.set_param` host hooks (runtime installs).
pub const material_hooks = @import("material_hooks.zig");
pub const render = @import("render");

// Short names for what the runtime imports constantly.
pub const Vm = vm.Vm;
pub const Scripts = scripts.Scripts;
pub const ScriptId = scripts.ScriptId;
pub const Behaviors = behavior.Behaviors;
pub const Input = input.Input;
pub const Context = context.Context;
pub const StateMachines = statemachine.Registry;

test {
    @import("std").testing.refAllDecls(@This());
}
