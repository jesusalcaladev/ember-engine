//! The Box2D C surface, translated at build time.
//!
//! Zig 0.17 removed `@cImport`: `build.zig` now uses the official
//! `translate-c` package to translate the four pinned headers into a module
//! injected here as `box2d_c`. The symbol names are the same ones the C API
//! has always had, so the rest of the physics backend did not change.

pub const c = @import("box2d_c");
