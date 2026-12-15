const std = @import("std");
// Zig 0.17 removed the built-in `@cImport`. The official translate-c package
// does the same job as a build-time dependency, with the translated headers
// cached like any other generated file.
const Translator = @import("translate_c").Translator;

/// Zig 0.17 removed `Build.args` in favour of an explicit passthrough arg.
/// One helper so the seven call sites cannot drift apart again.
fn addUserArgs(b: *std.Build, cmd: *std.Build.Step.Run) void {
    _ = b;
    cmd.addPassthruArgs();
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // A cold `zig build` must finish inside the CI budget (120 s). The default
    // is therefore Debug: Zig skips LLVM's optimisation passes, which is the
    // single largest cost when every module in the dependency graph is being
    // compiled for the first time. Debug keeps every safety check (bounds,
    // overflow, the no-allocation tracker), so tests and assertions are just
    // as strict — only the generated code is slower.
    //
    // The shipped, full-speed build is still one flag away, and every bench
    // already pins it explicitly: `-Doptimize=ReleaseSafe` (or `ReleaseFast`)
    // restores the old default for a release. The runtime/editor being 5-10x
    // slower in Debug is a deliberate trade for a build that cannot time out
    // on a clean machine.
    const optimize = b.option(
        std.builtin.Optimize,
        "optimize",
        "Prioritize performance, safety, or binary size (default: Debug; benches pin ReleaseSafe)",
    ) orelse .debug;

    // Where `bash libs/bootstrap.sh` installed Box2D: inside THIS repository's
    // `libs/`, reached with `b.path` so the build is relocatable. (It used to be
    // an absolute path into a sibling project — a time bomb that only defused
    // because that project happened to exist on the same machine.)

    // ── Feature flags ───────────────────────────────────────────────────────
    // `-Dsteering` publishes the M4.5 steering accumulator and the `world`
    // table behind `world.nearby`.
    //
    // ON by default, and it was not always: `world.nearby` measured ~16 us per
    // call, roughly 100x what a spatial grid should cost, and the cause was
    // NOT the query.
    //
    // The grid was rebuilt from EVERY sprite in the world, twice per frame, and
    // a radius query then walked those cells — so a query paid for the 50 000
    // sprites of a level to find the two hundred behaviours that actually have
    // neighbours. The grid now holds the behaviours' actors, and the cost is
    // what a grid query should cost.
    //
    // The flag stays for the record, and to turn the module off in a project
    // that does not want it.
    const steering = b.option(
        bool,
        "steering",
        "Enable the M4.5 steering accumulator and world.nearby (default: on)",
    ) orelse true;
    const options = b.addOptions();
    options.addOption(bool, "steering", steering);

    // Graphics backend variant: `gl` (default, Linux-verified) or `d3d11`
    // (Windows, generated-descriptor path under Wine smoke). The d3d11
    // variant cross-builds with -Dtarget=x86_64-windows-gnu and links the
    // libs/winbuild archives from `libs/bootstrap.sh --windows`.
    const sokol_backend_name = b.option([]const u8, "sokol-backend", "Sokol backend: gl (default) or d3d11 (Windows)") orelse "gl";
    const sokol_d3d11 = std.mem.eql(u8, sokol_backend_name, "d3d11");
    if (!std.mem.eql(u8, sokol_backend_name, "gl") and !sokol_d3d11) {
        @panic("sokol-backend must be 'gl' or 'd3d11'");
    }
    const is_windows = target.result.os.tag == .windows;
    const backend_options = b.addOptions();
    backend_options.addOption(bool, "d3d11", sokol_d3d11);

    // ── Core module (foundations, pure/testable) ─────────────────────────────
    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // Comptime reflection adapters for Zig 0.17 (struct/enum fields moved to
    // struct-of-arrays, fmt.bufPrintZ removed). A module of its own so every
    // subsystem can import it by name without dragging `core/root.zig` in and
    // without importing a file outside its module path.
    const compat_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/core/type_info_compat.zig"),
        .target = target,
        .optimize = optimize,
    });
    const fmt_compat_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/core/fmt_compat.zig"),
        .target = target,
        .optimize = optimize,
    });

    // ── ECS module (data-oriented core; tested without native dependencies) ──
    // Declared before the engine because the engine imports it by module name,
    // and both compile the same sources once instead of twice.
    const ecs_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/ecs/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    ecs_mod.addImport("core", core_mod);

    // ── C headers, translated once at build time (Zig 0.17) ─────────────────
    // `@cImport` is gone. Two headers need translating: Box2D's (the physics
    // backend) and miniaudio's decoder surface (the asset importer). The
    // generated modules are injected by name into the modules that compile the
    // corresponding Zig files, so a `@cImport({...})` becomes an ordinary
    // `@import("...")` — same symbols, no magic at compile time.
    const tc_dep = b.dependency("translate_c", .{});
    const box2d_all_h = b.addWriteFiles().add("box2d_all.h",
        \\#include "box2d/box2d.h"
        \\#include "box2d/collision.h"
        \\#include "box2d/math_functions.h"
        \\#include "box2d/id.h"
        \\
    );
    const box2d_c_mod = Translator.init(tc_dep, .{
        .name = "box2d_c",
        .c_source_file = box2d_all_h,
        .target = target,
        .optimize = optimize,
        .extra_args = &.{"-I./libs/box2d/install/include"},
    });

    // ── Sokol (graphics backend, replaces Dawn/WebGPU) ─────────────────────
    // Single-header C library vendored in `libs/sokol/` (pin:
    // `libs/sokol.commit`), translated like Box2D so every struct layout —
    // canary fields included — is the C compiler's, never hand-copied. The
    // hand-written Dawn bindings this replaces are the cautionary tale in
    // `webgpu.zig`: three layout bugs that looked right in Zig.
    const sokol_all_h = b.addWriteFiles().add("sokol_all.h", if (sokol_d3d11)
        \\#define SOKOL_D3D11 1
        \\#include "sokol_gfx.h"
        \\
    else
        \\#define SOKOL_GLCORE 1
        \\#include "sokol_gfx.h"
        \\
    );
    const sokol_c_mod = Translator.init(tc_dep, .{
        .name = "sokol_c",
        .c_source_file = sokol_all_h,
        .target = target,
        .optimize = optimize,
        .extra_args = &.{"-I./libs/sokol"},
    });
    // The miniaudio decoder ABI is declared by hand in `assets/audio.zig`:
    // translating the full 4 MB header crashed the 0.17 compiler, and a shim
    // module added nothing over eight `extern fn` declarations.

    // ── Physics module (M4) ─────────────────────────────────────────────────
    // The PORT (`physics.zig`) has no native dependency and is testable on its
    // own; the Box2D backend links the static library built by
    // `libs/bootstrap.sh` and is selected at comptime through
    // `physics.createWorld(.box2d, ...)`.
    const physics_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/physics/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    physics_mod.addImport("core", core_mod);
    // The sync system walks the ECS, so physics depends on the ECS — but not
    // the other way round: the ECS components are plain data and name no
    // solver, which is what keeps the port replaceable.
    physics_mod.addImport("ecs", ecs_mod);
    physics_mod.addImport("box2d_c", box2d_c_mod.mod);
    // Box2D's headers and static library, installed by `libs/bootstrap.sh`
    // into this repo's `libs/box2d/install`. `b.path` keeps the build
    // relocatable, unlike the absolute path this used to carry.
    physics_mod.addIncludePath(b.path("libs/box2d/install/include"));

    // An absolute -L as well as the library name: this version of Zig has no
    // per-library search path option, and `addLibraryPath` is module-wide.
    // ── Platform module (M0: window + input) ──────────────────────────────────
const platform_mod = b.createModule(.{
    .root_source_file = b.path("src/engine/platform/platform.zig"),
    .target = target,
    .optimize = optimize,
    .link_libc = true,
});
platform_mod.addImport("core", core_mod);

    // ── M3 asset module (images; PCM lives in the audio bank) ────────────────
    // Decoding is a native concern (stb_image), so this is its own module and
    // its own include path. Declared before `render_mod` and `script_mod`
    // because both reach the image type as a module, not as a file copy.
    const assets_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/assets/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    assets_mod.addImport("core", core_mod);
    assets_mod.addIncludePath(b.path("libs"));
    // The one translation unit that compiles stb_image. See the file: Zig 0.16's
    // translate-c cannot lower the whole header, so the implementation is C and
    // the Zig side declares the two externs it uses.
    assets_mod.addCSourceFile(.{
        .file = b.path("src/engine/assets/stb_image_impl.c"),
        .flags = &.{ "-I", "libs" },
    });
    // M14: the one translation unit that compiles stb_truetype (glyph
    // rasterizing for the game's own UI). Same pattern, same include path; the
    // extern surface it exposes is declared by `render/font.zig`. It needs
    // libm (sqrt/floor/ceil/pow), which every consumer of `assets` links
    // through this module.
    assets_mod.addCSourceFile(.{
        .file = b.path("src/engine/assets/stb_truetype_impl.c"),
        .flags = &.{ "-I", "libs" },
    });
    assets_mod.linkSystemLibrary("m", .{});

    // ── M8 audio module ─────────────────────────────────────────────────────
    // The port (`audio.zig`), the pure maths (`mixer.zig`), voices, buses, the
    // byte-budgeted bank, the SPSC command ring, the rate-limited event ring,
    // and the two backends. Headless by construction: the null backend opens no
    // device, so the whole mixing path is exercised in `zig build test` with no
    // sound card.
    const audio_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/audio/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    audio_mod.addImport("core", core_mod);
    audio_mod.addIncludePath(b.path("libs"));
    // The ONE translation unit that compiles miniaudio (the device and the
    // decoder). Zig 0.16's translate-c cannot lower the header, so it is C, and
    // `backend_miniaudio.zig` declares the small extern surface it exposes.
    audio_mod.addCSourceFile(.{
        .file = b.path("src/engine/audio/miniaudio_impl.c"),
        .flags = &.{ "-I", "libs" },
    });
    // miniaudio's own link requirements on Linux: the device backends use
    // dl/pthread (both in libc on any glibc this targets) and the resampler uses
    // libm.
    audio_mod.linkSystemLibrary("m", .{});
    if (is_windows) {
        audio_mod.linkSystemLibrary("winmm", .{});
        audio_mod.linkSystemLibrary("ole32", .{});
    }

    // ── Render module (M7) ─────────────────────────────────────────────────────
    // A module rather than part of the engine boundary because `script` reaches
    // the renderer too (camera view, render stats). Its root re-exports the
    // batcher/atlas/2d/light/driver so the engine can re-export them by name
    // without a relative import that would put a file in two modules.
const render_mod = b.createModule(.{
    .root_source_file = b.path("src/engine/render/render.zig"),
    .target = target,
    .optimize = optimize,
    .link_libc = true,
});
render_mod.addImport("core", core_mod);
render_mod.addImport("ecs", ecs_mod);
render_mod.addImport("physics", physics_mod);
render_mod.addImport("platform", platform_mod);
// The atlas bridge borrows `assets.Image`, so the renderer sees the image type
// as a module rather than a second copy of the file.
render_mod.addImport("assets", assets_mod);
render_mod.addImport("sokol_c", sokol_c_mod.mod);
render_mod.addOptions("backend_opts", backend_options);

    // ── M3 scripting module (LuaJIT; depends on core + ecs, no Dawn) ─────────
    // Declared before the engine because the engine imports it by module name,
    // and both compile the same sources once. Headless by construction: the only
    // native dependency is LuaJIT itself (spec §9: every feature ships a test).
    const script_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/script/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    script_mod.addImport("core", core_mod);
    script_mod.addImport("ecs", ecs_mod);
    // Physics, for the raycast/impulse bindings. Declared before `physics_mod`
    // because the import name must resolve to the same module instance the
    // runtime passes the `World` through — two instances of the same file would
    // produce two incompatible `physics.World` types.
    script_mod.addImport("physics", physics_mod);
    script_mod.addImport("render", render_mod);
    // M8: the `audio.*` bindings reach the audio system directly, exactly as the
    // `physics.*` bindings reach the solver. `audio` imports neither `script`
    // nor `ecs`, so there is no module-file conflict here.
    script_mod.addImport("audio", audio_mod);
    script_mod.addImport("assets", assets_mod);
    script_mod.addImport("platform", platform_mod);
    // Feature flags reach the code through this, not through build-time source
    // rewriting: `zig build -Dsteering` has to be the ONLY way the feature
    // changes, so a stale build can never disagree with what was asked for.
    script_mod.addOptions("options", options);

    if (is_windows) {
        // Cross build: Box2D has no prebuilt archive for the Windows target
        // in-tree; compile its sources directly (the bootstrap builds the
        // Linux archive with CMake for the host target).
        physics_mod.addCSourceFiles(.{
            .root = b.path("libs/box2d/src"),
            .files = &.{
                "aabb.c",        "arena_allocator.c", "array.c",        "bitset.c",
                "body.c",        "broad_phase.c",     "constraint_graph.c", "contact.c",
                "contact_solver.c", "core.c",         "distance.c",     "distance_joint.c",
                "dynamic_tree.c", "geometry.c",       "hull.c",         "id_pool.c",
                "island.c",      "joint.c",           "manifold.c",     "math_functions.c",
                "motor_joint.c", "mouse_joint.c",     "mover.c",        "prismatic_joint.c",
                "revolute_joint.c", "sensor.c",       "shape.c",        "solver.c",
                "solver_set.c",  "table.c",           "timer.c",        "types.c",
                "weld_joint.c",  "wheel_joint.c",     "world.c",
            },
        });
        physics_mod.addIncludePath(b.path("libs/box2d/include"));
        physics_mod.addIncludePath(b.path("libs/box2d/src"));
        physics_mod.addCSourceFile(.{ .file = b.path("src/engine/physics/aligned_alloc_shim.c") });
    } else {
        physics_mod.addLibraryPath(b.path("libs/box2d/install/lib"));
        physics_mod.linkSystemLibrary("box2d", .{ .preferred_link_mode = .static });
    }
    // LuaJIT 2.1 (Lua 5.1 API) from the system. The include path is where the
    // distro headers live; the linker resolves `-lluajit-5.1`. `cwd_relative`
    // because it is an absolute path outside the build root.
    addLuajit(b, script_mod, sokol_d3d11);

    // ── Project config module (M-project) ────────────────────────────────────
    // The `project.config` system: comptime registry, runtime Config, parser,
    // key bindings. Pure Zig, no native deps, tested like core/ecs.
    const project_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/project/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    project_mod.addImport("core", core_mod);
    // Declared above `render_mod`'s imports on purpose, so that the renderer can
    // name it: `Driver.applyLightingConfig` is the only path by which a
    // project's `lighting` section reaches the driver, and it cannot exist
    // without this. It is attached here rather than at the renderer's own
    // declaration because `project_mod` did not exist yet at that point — the
    // ordering is the constraint and the import is the consequence.
    render_mod.addImport("project", project_mod);

    // ── Editor module (M5.5: the non-UI half of the code editor) ─────────────
    // Depends on nothing but itself. A document, a cursor, a highlighter, a
    // parser and a find engine are pure Zig, which is exactly why they are
    // built and tested here rather than inside the editor UI: no Dawn, no
    // window, no ImGui. The UI half of M5.5 consumes this the way the renderer
    // consumes a batcher.
    //
    // The one exception is the API metadata, reached as its own module: the
    // engine-aware diagnostics check a call's arguments against the signature
    // every binding is documented with, and a check that hand-copied the table
    // would drift. metadata.zig imports only std, so the editor still compiles
    // and tests with no LuaJIT, no Box2D and no Dawn in sight.
    const api_meta_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/script/metadata.zig"),
        .target = target,
        .optimize = optimize,
    });
    // `script` reaches the SAME module rather than importing `metadata.zig` by
    // path, and that is not a style choice — it is the only shape that compiles
    // when `script` and a second importer of the metadata share a compilation.
    //
    // Zig allows a file to belong to exactly ONE module. `metadata.zig` is the
    // root of `api_meta`, so the moment any module that also pulls in `script`
    // (the editor tool needs both) is compiled, the relative import inside
    // `script/` makes the same file belong to `script` too, and the build fails
    // with "file exists in modules 'script' and 'api_meta'". Declaring the
    // module dependency here means `script`'s three uses of the registry resolve
    // to the one owner, for every consumer, without touching any of them.
    script_mod.addImport("api_meta", api_meta_mod);

    // M5: the editing session (Play/Stop, undo/redo, the node graph, the
    // editing document). Headless like the editor core: no Lua, no window,
    // just the state and the rules, so it tests in milliseconds.
    const session_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/session/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    session_mod.addImport("core", core_mod);
    session_mod.addImport("ecs", ecs_mod);

    // ── Engine module (public boundary: core + platform + render) ───────────
    // Declared here, ABOVE the first use: `runtime_mod` and every test target
    // import `engine`, and a Zig build script is executed top to bottom, so a
    // declaration that lands after its use is a compile error rather than a
    // declaration at all.
    const engine_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    // ── ember runtime ───────────────────────────────────────────────────────
    const runtime_mod = b.createModule(.{
        .root_source_file = b.path("src/runtime/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        // M14R: RmlUI is built with Zig's C++/libc++; the shim lives in the
        // same binary as the game. Built by libs/bootstrap.sh.
        .link_libcpp = true,
    });
    runtime_mod.addImport("engine", engine_mod);
    runtime_mod.addImport("core", core_mod);
    runtime_mod.addImport("project", project_mod);
    runtime_mod.addImport("audio", audio_mod);
    runtime_mod.addImport("assets", assets_mod);
    runtime_mod.addImport("render", render_mod);
    runtime_mod.addImport("platform", platform_mod);

    const editor_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/editor/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    editor_mod.addImport("api_meta", api_meta_mod);
    editor_mod.addImport("runtime", runtime_mod);
    editor_mod.addImport("session", session_mod);
    editor_mod.addImport("core", core_mod);
    editor_mod.addImport("ecs", ecs_mod);
    editor_mod.addImport("assets", assets_mod);
    editor_mod.addImport("physics", physics_mod);

    // The 0.17 comptime adapters are imported by several subsystems. One loop
    // keeps the list from drifting the way seven copy-pasted lines would.
    for ([_]*std.Build.Module{
        core_mod, ecs_mod, physics_mod, platform_mod, assets_mod, audio_mod,
        render_mod, script_mod, project_mod, api_meta_mod, session_mod,
        engine_mod, runtime_mod, editor_mod,
    }) |m| {
        m.addImport("type_info", compat_mod);
        m.addImport("fmt_compat", fmt_compat_mod);
    }
    // NOT `render`: importing it drags `render/atlas_bridge.zig` into a module
    // where its Dawn types do not resolve — the "file exists in modules
    // 'script' and 'api_meta'" clash's sibling, and the same class of wall. The
    // editor declares its own `Vec2`/`Camera` placeholders for the two render
    // types it names, which is the same arrangement it already uses for the
    // parked TileMap physics system.
    // Separate modules: each subsystem compiles and tests on its own.
    engine_mod.addImport("core", core_mod);
    engine_mod.addImport("ecs", ecs_mod);
    engine_mod.addImport("physics", physics_mod);
    // M3: the LuaJIT scripting layer. It links LuaJIT but NOT Dawn, so the
    // scripting tests and the M3 bench run headless like the ECS ones do.
    engine_mod.addImport("script", script_mod);
    // M-project: `project.config`. The engine boundary re-exports it as
    // `engine.project`, so the import must resolve here — an engine that
    // cannot see the project module cannot honor its own root.zig.
    engine_mod.addImport("project", project_mod);
    // M8/M7: the engine boundary re-exports `render` and `platform` as MODULES
    // (see `src/engine/root.zig`), plus audio and the asset layer. A module
    // import must resolve here for the boundary's own `@import` to work.
    engine_mod.addImport("render", render_mod);
    engine_mod.addImport("platform", platform_mod);
    engine_mod.addImport("audio", audio_mod);
    engine_mod.addImport("assets", assets_mod);

    if (!is_windows) engine_mod.linkSystemLibrary("X11", .{});
    // Sokol implementation TU (see src/engine/render/sokol_impl.c). Declared
    // on engine_mod — the one module every windowed binary already imports —
    // so the C file compiles once per binary, like the Dawn libraries did.
    addSokolImpl(b, engine_mod, sokol_d3d11);


    // GLFW 3.4 built statically: X11 on Linux, Win32/WGL on Windows.
    if (is_windows) {
        runtime_mod.addCSourceFiles(.{
            .root = b.path("libs/glfw/src"),
            .files = &.{
                "context.c",        "egl_context.c",  "init.c",
                "input.c",          "monitor.c",      "null_init.c",
                "null_joystick.c",  "null_monitor.c", "null_window.c",
                "osmesa_context.c", "platform.c",     "posix_poll.c",
                "posix_thread.c",   "posix_time.c",   "vulkan.c",
                "wgl_context.c",    "window.c",       "win32_init.c",
                "win32_joystick.c", "win32_module.c", "win32_monitor.c",
                "win32_thread.c",   "win32_time.c",   "win32_window.c",
            },
            .flags = &.{"-D_GLFW_WIN32"},
        });
        runtime_mod.addIncludePath(b.path("libs/glfw/include"));
        runtime_mod.addIncludePath(b.path("libs/glfw/src"));
        inline for (.{ "user32", "gdi32", "shell32", "ole32", "uuid" }) |lib| {
            runtime_mod.linkSystemLibrary(lib, .{});
        }
    } else {
        const glfw_files = [_][]const u8{
            "context.c",        "init.c",         "input.c",
            "monitor.c",        "platform.c",     "vulkan.c",
            "window.c",         "glx_context.c",  "egl_context.c",
            "osmesa_context.c", "x11_init.c",     "x11_monitor.c",
            "x11_window.c",     "xkb_unicode.c",  "posix_module.c",
            "posix_poll.c",     "posix_thread.c", "posix_time.c",
            "linux_joystick.c", "null_init.c",    "null_joystick.c",
            "null_monitor.c",   "null_window.c",
        };
        const glfw_flags = [_][]const u8{"-D_GLFW_X11"};
        runtime_mod.addCSourceFiles(.{
            .root = b.path("libs/glfw/src"),
            .files = &glfw_files,
            .flags = &glfw_flags,
        });
        runtime_mod.addIncludePath(b.path("libs/glfw/include"));
        runtime_mod.addIncludePath(b.path("libs/glfw/src"));

        // System deps of GLFW's X11 backend.
        inline for (.{ "X11", "Xrandr", "Xcursor", "Xinerama", "Xi", "m", "dl", "pthread" }) |lib| {
            runtime_mod.linkSystemLibrary(lib, .{});
        }
    }

    // M3: the runtime drives the LuaJIT behavior system. Declared here (like
    // Dawn) because anything that links the engine whole needs the library, and
    // it is exported so the binary finds `libluajit-5.1.so` at runtime.
    addLuajit(b, runtime_mod, sokol_d3d11);
    runtime_mod.addIncludePath(b.path("src/engine/rmlui"));
    runtime_mod.addIncludePath(b.path("libs/rmlui/install/include"));
    if (sokol_d3d11) {
        runtime_mod.addIncludePath(b.path("libs/winbuild/freetype/build/include"));
        runtime_mod.addIncludePath(b.path("libs/freetype/include"));
    } else {
        runtime_mod.addIncludePath(b.path("libs/freetype/install/include/freetype2"));
    }
    runtime_mod.addCSourceFile(.{
        .file = b.path("src/engine/rmlui/ember_rmlui_shim.cpp"),
        .language = .cpp,
        .flags = if (sokol_d3d11) &.{ "-std=c++17", "-DRMLUI_STATIC_LIB" } else &.{"-std=c++17"},
    });
    if (sokol_d3d11) {
        runtime_mod.addLibraryPath(b.path("libs/winbuild/rmlui/build"));
        runtime_mod.addLibraryPath(b.path("libs/winbuild/freetype/build"));
    } else {
        runtime_mod.addLibraryPath(b.path("libs/rmlui/install/lib"));
        runtime_mod.addLibraryPath(b.path("libs/freetype/install/lib"));
    }
    runtime_mod.linkSystemLibrary("rmlui_lua", .{});
    runtime_mod.linkSystemLibrary("rmlui", .{});
    runtime_mod.linkSystemLibrary("freetype", .{});

    const ember = b.addExecutable(.{
        .name = "ember",
        .root_module = runtime_mod,
    });
    b.installArtifact(ember);

    // ── RmlUI probe (Fase 0/1, NOT graded) ─────────────────────────────────
    // RmlUI/RmlLua are built with Zig's C++ compiler by libs/bootstrap.sh so
    // they share libc++ with the shim (mixing libstdc++/libc++ breaks ABI).
    const rmlui_probe_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/rmlui/probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    rmlui_probe_mod.addIncludePath(b.path("src/engine/rmlui"));
    rmlui_probe_mod.addIncludePath(b.path("libs/rmlui/install/include"));
    rmlui_probe_mod.addIncludePath(b.path("libs/freetype/install/include/freetype2"));
    addLuajit(b, rmlui_probe_mod, sokol_d3d11);
    rmlui_probe_mod.addCSourceFile(.{
        .file = b.path("src/engine/rmlui/ember_rmlui_shim.cpp"),
        .language = .cpp,
        .flags = &.{"-std=c++17"},
    });
    rmlui_probe_mod.addLibraryPath(b.path("libs/rmlui/install/lib"));
    rmlui_probe_mod.addLibraryPath(b.path("libs/freetype/install/lib"));
    rmlui_probe_mod.linkSystemLibrary("rmlui_lua", .{});
    rmlui_probe_mod.linkSystemLibrary("rmlui", .{});
    rmlui_probe_mod.linkSystemLibrary("freetype", .{});
    const rmlui_probe = b.addExecutable(.{
        .name = "ember-rmlui-probe",
        .root_module = rmlui_probe_mod,
    });
    const rmlui_probe_step = b.step("rmlui-probe", "Link probe for RmlUI + RmlLua + FreeType");
    rmlui_probe_step.dependOn(&b.addRunArtifact(rmlui_probe).step);

    // RmlLua shared-state test: attaches to the engine VM's OWN lua_State.
    const rml_lua_test_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/rmlui/lua_attach_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    rml_lua_test_mod.addImport("script", script_mod);
    rml_lua_test_mod.addIncludePath(b.path("src/engine/rmlui"));
    rml_lua_test_mod.addIncludePath(b.path("libs/rmlui/install/include"));
    rml_lua_test_mod.addIncludePath(b.path("libs/freetype/install/include/freetype2"));
    addLuajit(b, rml_lua_test_mod, sokol_d3d11);
    rml_lua_test_mod.addCSourceFile(.{
        .file = b.path("src/engine/rmlui/ember_rmlui_shim.cpp"),
        .language = .cpp,
        .flags = &.{"-std=c++17"},
    });
    rml_lua_test_mod.addLibraryPath(b.path("libs/rmlui/install/lib"));
    rml_lua_test_mod.addLibraryPath(b.path("libs/freetype/install/lib"));
    rml_lua_test_mod.linkSystemLibrary("rmlui_lua", .{});
    rml_lua_test_mod.linkSystemLibrary("rmlui", .{});
    rml_lua_test_mod.linkSystemLibrary("freetype", .{});
    const rml_lua_test = b.addExecutable(.{
        .name = "ember-rmlui-lua-test",
        .root_module = rml_lua_test_mod,
    });
    const rml_lua_step = b.step("test-rmlui-lua", "RmlLua attaches to the engine lua_State");
    rml_lua_step.dependOn(&b.addRunArtifact(rml_lua_test).step);

    // RenderInterface smoke: a static .rml produces POD draw commands.
    const rml_render_test_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/rmlui/render_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    rml_render_test_mod.addImport("script", script_mod);
    rml_render_test_mod.addIncludePath(b.path("src/engine/rmlui"));
    rml_render_test_mod.addIncludePath(b.path("libs/rmlui/install/include"));
    rml_render_test_mod.addIncludePath(b.path("libs/freetype/install/include/freetype2"));
    addLuajit(b, rml_render_test_mod, sokol_d3d11);
    rml_render_test_mod.addCSourceFile(.{
        .file = b.path("src/engine/rmlui/ember_rmlui_shim.cpp"),
        .language = .cpp,
        .flags = &.{"-std=c++17"},
    });
    rml_render_test_mod.addLibraryPath(b.path("libs/rmlui/install/lib"));
    rml_render_test_mod.addLibraryPath(b.path("libs/freetype/install/lib"));
    rml_render_test_mod.linkSystemLibrary("rmlui_lua", .{});
    rml_render_test_mod.linkSystemLibrary("rmlui", .{});
    rml_render_test_mod.linkSystemLibrary("freetype", .{});
    const rml_render_test = b.addExecutable(.{
        .name = "ember-rmlui-render-test",
        .root_module = rml_render_test_mod,
    });
    const rml_render_step = b.step("test-rmlui-render", "Render a static .rml via the C++ RenderInterface");
    rml_render_step.dependOn(&b.addRunArtifact(rml_render_test).step);

    // ── M1 benchmark suite (acceptance criteria, measured) ───────────────────
    // ReleaseSafe regardless of the build flag: budgets in spec.md are about
    // what a shipped game does, and a Debug build measures the compiler.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/main.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    // `core`, `ecs` and `script`: headless by construction, so it never links
    // Dawn nor needs a window to measure (spec §9: every feature ships a
    // benchmark). `script` brings LuaJIT for the M3 behavior criteria.
    bench_mod.addImport("core", core_mod);
    bench_mod.addImport("ecs", ecs_mod);
    bench_mod.addImport("script", script_mod);
    bench_mod.addImport("session", session_mod);
    addLuajit(b, bench_mod, sokol_d3d11);
    const bench = b.addExecutable(.{ .name = "ember-bench", .root_module = bench_mod });
    const bench_cmd = b.addRunArtifact(bench);
    addUserArgs(b, bench_cmd);
    const bench_step = b.step("bench", "Run the M1 ECS benchmark suite");
    bench_step.dependOn(&bench_cmd.step);

    // ── M8 audio benchmark: the M8 criteria, as numbers a test can fail ─────
    // 64 simultaneous emitters, zero main-thread allocations while they play,
    // latency ≤ 20 ms and xruns == 0 — all against the null backend, so it runs
    // anywhere `zig build test` does.
    const audio_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/audio.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    audio_bench_mod.addImport("core", core_mod);
    audio_bench_mod.addImport("audio", audio_mod);
    const audio_bench = b.addExecutable(.{ .name = "ember-bench-audio", .root_module = audio_bench_mod });
    const audio_bench_cmd = b.addRunArtifact(audio_bench);
    addUserArgs(b, audio_bench_cmd);
    const audio_bench_step = b.step("bench-audio", "M8: 64 emitters, zero-alloc frame path, latency <= 20 ms");
    audio_bench_step.dependOn(&audio_bench_cmd.step);

    // ── M13 animation benchmark: the ROADMAP criterion, as numbers ──────────
    // Headless (core + ecs only) so the renderer can be mid-edit without
    // blocking the measurement, and ReleaseSafe so the number is the shipped
    // code's and not the safety checks'. It is part of `zig build bench` as
    // well as its own step: "the animation system costs <= 0.05 ms/frame for 100
    // clips" is a gate, not a report.
    const anim_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/animation.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    anim_bench_mod.addImport("core", core_mod);
    anim_bench_mod.addImport("ecs", ecs_mod);
    const anim_bench = b.addExecutable(.{ .name = "ember-bench-animation", .root_module = anim_bench_mod });
    const anim_bench_cmd = b.addRunArtifact(anim_bench);
    addUserArgs(b, anim_bench_cmd);
    const anim_bench_step = b.step("bench-animation", "M13: 100 clips, p50 <= 0.05 ms/frame, zero-alloc frame path");
    anim_bench_step.dependOn(&anim_bench_cmd.step);
    bench_step.dependOn(&anim_bench_cmd.step);

    // ── M7 lighting benchmark: the CPU half, measured ───────────────────────
    // A separate artifact from `bench` on purpose: the M1 suite must keep
    // running while the renderer is mid-edit, and the lighting bench needs the
    // engine module. It links the same headless modules and nothing else — no
    // Dawn, no window — so it runs anywhere `zig build test` does.
    // Rooted at `bench_root.zig` and not at the engine boundary, for the same
    // reason `render/test_root.zig` exists: the boundary re-exports modules that
    // are being edited, and a benchmark that cannot compile is a benchmark whose
    // last number is from whenever it last worked.
    //
    // ReleaseSafe, matching the bench module that consumes it. Inheriting the
    // build's `optimize` here means a default Debug build measures Debug code,
    // which is a timing of the compiler's safety checks rather than of the engine.
    const bench_engine_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/bench_root.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    bench_engine_mod.addImport("core", core_mod);
    bench_engine_mod.addImport("ecs", ecs_mod);
    bench_engine_mod.addImport("render", render_mod);
    bench_engine_mod.addImport("platform", platform_mod);
    bench_engine_mod.addImport("assets", assets_mod);

    const light_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/light.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    light_bench_mod.addImport("core", core_mod);
    light_bench_mod.addImport("ecs", ecs_mod);
    light_bench_mod.addImport("engine", bench_engine_mod);
    // `project`, so the acceptance can ask `project.config` for the shipped
    // default rather than reconstructing it. Without it the acceptance measured
    // the tier's built-in `shadow_resolution` and kept reporting 2048 after the
    // default moved to 1024 — a benchmark of a configuration nobody ships.
    light_bench_mod.addImport("project", project_mod);
    // The light bench links the render module without the engine boundary,
    // so it needs the Sokol TU on its own root (see addSokolImpl).
    addSokolImpl(b, light_bench_mod, sokol_d3d11);
    const light_bench = b.addExecutable(.{
        .name = "ember-bench-light",
        .root_module = light_bench_mod,
    });
    const light_bench_cmd = b.addRunArtifact(light_bench);
    const light_bench_step = b.step("bench-light", "Run the M7 lighting benchmark");
    light_bench_step.dependOn(&light_bench_cmd.step);

    // ── M3 benchmark suite (LuaJIT): acceptance criteria of ROADMAP M3 ──────
    // A SEPARATE artifact because it links LuaJIT: the M1 bench must stay
    // runnable while the renderer or the script layer is mid-edit. `zig build
    // bench` runs both, so there is still one command (spec §9).
    const script_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/script.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    script_bench_mod.addImport("core", core_mod);
    script_bench_mod.addImport("ecs", ecs_mod);
    script_bench_mod.addImport("script", script_mod);
    const script_bench = b.addExecutable(.{ .name = "ember-bench-script", .root_module = script_bench_mod });
    const script_bench_cmd = b.addRunArtifact(script_bench);
    addUserArgs(b, script_bench_cmd);
    bench_step.dependOn(&script_bench_cmd.step);

    // ── M4.5 steering benchmark (LuaJIT) ───────────────────────────────────
    // Separate artifact for the same reason as the script bench above, and a
    // separate STEP because it is a one-off measurement of a design decision
    // rather than a regression gate: it must not fail CI, just report.
    const steer_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/steer.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    steer_bench_mod.addImport("core", core_mod);
    steer_bench_mod.addImport("ecs", ecs_mod);
    steer_bench_mod.addImport("script", script_mod);
    steer_bench_mod.addOptions("options", options);
    const steer_bench = b.addExecutable(.{ .name = "ember-bench-steer", .root_module = steer_bench_mod });
    const steer_bench_cmd = b.addRunArtifact(steer_bench);
    addUserArgs(b, steer_bench_cmd);
    // ── M4 physics benchmark ────────────────────────────────────────────────
    // An executable, for the same reason as the others: it links Box2D and
    // measures the determinism criterion (spec §6), which needs a real solver.
    const phys_bench_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/physics.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    phys_bench_mod.addImport("core", core_mod);
    phys_bench_mod.addImport("ecs", ecs_mod);
    phys_bench_mod.addImport("physics", physics_mod);
    const phys_bench = b.addExecutable(.{ .name = "ember-bench-physics", .root_module = phys_bench_mod });
    const phys_step = b.step("bench-physics", "M4: physics determinism (2 runs -> same hash) and the 2.0 ms budget");
    phys_step.dependOn(&b.addRunArtifact(phys_bench).step);

    // The M4 milestone's own criterion (ROADMAP M4), as an executable for the
    // same reason as the physics bench: it needs a real solver.
    const plat_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/platformer.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    plat_mod.addImport("core", core_mod);
    plat_mod.addImport("ecs", ecs_mod);
    plat_mod.addImport("physics", physics_mod);
    const plat_exe = b.addExecutable(.{ .name = "ember-demo-platformer", .root_module = plat_mod });
    const plat_step = b.step("demo-platformer", "M4: the platformer demo — runs, and runs the same way twice");
    plat_step.dependOn(&b.addRunArtifact(plat_exe).step);

    // The open-world bench (M5): the acceptance test for distance-based
    // activity. An executable for the same reason as the others.
    const ow_mod = b.createModule(.{
        .root_source_file = b.path("src/bench/openworld.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    ow_mod.addImport("core", core_mod);
    ow_mod.addImport("ecs", ecs_mod);
    ow_mod.addImport("physics", physics_mod);
    const ow_exe = b.addExecutable(.{ .name = "ember-bench-openworld", .root_module = ow_mod });
    const ow_step = b.step("bench-openworld", "M5: 200k bodies, camera walk — is the frame cost a function of what is NEAR?");
    ow_step.dependOn(&b.addRunArtifact(ow_exe).step);

    const steer_step = b.step("bench-steer", "Measure the M4.5 steering + spatial path against spec §2");
    // Refuses to run without the feature rather than reporting the disabled
    // path's numbers: a benchmark of a subsystem that is compiled out is worse
    // than no benchmark, because it looks like a result.
    if (steering) {
        steer_step.dependOn(&steer_bench_cmd.step);
    }

    const run_cmd = b.addRunArtifact(ember);
    run_cmd.step.dependOn(b.getInstallStep());
    addUserArgs(b, run_cmd); // `zig build run -- --frames N`
    const run_step = b.step("run", "Run the ember runtime");
    run_step.dependOn(&run_cmd.step);

    // ── ember-profile (the CI gate: reads report.json, roadmap M11) ─────────
    const profile_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/profile/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    profile_mod.addImport("engine", engine_mod);
    const profile_exe = b.addExecutable(.{
        .name = "ember-profile",
        .root_module = profile_mod,
    });
    // Kept off the DEFAULT install: it is a CI gate driven by the `profile`
    // step below (which builds and runs it), not a product a clean `zig build`
    // needs to ship. Leaving every helper on install made a cold build compile
    // and link seven full executables and blew the 120 s check budget.
    const profile_cmd = b.addRunArtifact(profile_exe);
    addUserArgs(b, profile_cmd);
    const profile_step = b.step("profile", "Print and gate a report.json from a run");
    profile_step.dependOn(&profile_cmd.step);

    // ── ember-pak + export (M10: one binary, one .pak) ─────────────────────
    // The packer is the ONE writer of the format the runtime's VFS reads, so
    // it links the same `assets` module instead of re-implementing it.
    const pak_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/pak/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    pak_mod.addImport("assets", assets_mod);
    const pak_exe = b.addExecutable(.{ .name = "ember-pak", .root_module = pak_mod });
    // Off the default install for the same reason as `ember-profile`: the
    // export step builds and runs it, a clean `zig build` does not need it.
    // `zig build pak` puts it in zig-out/bin for manual use.
    const pak_step = b.step("pak", "Build the .pak tool (ember-pak)");
    pak_step.dependOn(&b.addInstallArtifact(pak_exe, .{}).step);

    // `zig build export` = the runtime binary + game.pak + project.config in
    // zig-out/dist. The pak holds the project content by its project-relative
    // names, which is exactly what the runtime asks the VFS for.
    const bake = b.addRunArtifact(pak_exe);
    bake.addArg("build");
    const pak_file = bake.addOutputFileArg("game.pak");
    // Fonts are assets the runtime opens by path: an export must carry them
    // or the UI silently falls back to no text.
    bake.addArgs(&.{ "assets", "scripts", "prefabs", "libs/fonts", "samples/scene.zson", "project.config" });
    bake.setCwd(b.path("."));
    const pak_install = b.addInstallFile(pak_file, "dist/game.pak");
    const runtime_install = b.addInstallArtifact(ember, .{
        .dest_dir = .{ .override = .{ .custom = "dist" } },
    });
    const config_install = b.addInstallFileWithDir(b.path("project.config"), .prefix, "dist/project.config");
    const export_step = b.step("export", "Package the project: runtime + game.pak + project.config");
    export_step.dependOn(&bake.step);
    export_step.dependOn(&pak_install.step);
    export_step.dependOn(&runtime_install.step);
    export_step.dependOn(&config_install.step);

    // ── Tests ───────────────────────────────────────────────────────────────
    // ── GLSL validation: every shader program, every build ───────────────────
    //
    // A shader that does not compile is a runtime validation failure -- a
    // blank screen with nothing in the log to explain it -- so `zig build
    // test` runs glslangValidator over every program below (linking the
    // vertex+fragment pair, not just compiling stages), and a new shader has
    // to be added to this list to be built at all. That is the guard: an
    // unlisted shader is not silently unchecked, it is absent. (This step
    // replaces the Dawn tint pass that validated the old WGSL set.)
    const shaders_step = b.step("shaders", "Validate every GLSL shader program with glslangValidator");
    const shader_dir = "src/engine/render/shaders/";
    inline for (.{
        .{ "quad.vert", "quad.frag" },
        .{ "sprite.vert", "sprite_textured.frag" },
        .{ "sprite.vert", "sprite_solid.frag" },
        .{ "light.vert", "light.frag" },
        .{ "fullscreen.vert", "post_bright.frag" },
        .{ "fullscreen.vert", "post_blur_h.frag" },
        .{ "fullscreen.vert", "post_blur_v.frag" },
        .{ "fullscreen.vert", "post_composite.frag" },
        .{ "fullscreen.vert", "post_copy.frag" },
        .{ "fullscreen.vert", "smaa_edge.frag" },
        .{ "fullscreen.vert", "smaa_weights.frag" },
        .{ "fullscreen.vert", "smaa_blend.frag" },
        .{ "fullscreen.vert", "smaa_copy.frag" },
        .{ "fullscreen.vert", "lit_blur_h.frag" },
        .{ "fullscreen.vert", "lit_blur_v.frag" },
        .{ "fullscreen.vert", "lit_resolve.frag" },
        .{ "particle_draw.vert", "particle_draw.frag" },
        .{ "ui.vert", "ui.frag" },
    }) |pair| {
        const run = b.addSystemCommand(&.{"glslangValidator"});
        run.addFileArg(b.path(shader_dir ++ pair[0]));
        run.addFileArg(b.path(shader_dir ++ pair[1]));
        run.expectExitCode(0);
        shaders_step.dependOn(&run.step);
    }
    // The compute simulation ships two entry points from one source
    // (selected by a define the backend prepends); validate both shapes.
    {
        const sim_run = b.addSystemCommand(&.{ "glslangValidator", "-l" });
        sim_run.addFileArg(b.path(shader_dir ++ "particle_sim.comp"));
        sim_run.expectExitCode(0);
        shaders_step.dependOn(&sim_run.step);
        const spawn_run = b.addSystemCommand(&.{ "glslangValidator", "-l", "-DPARTICLE_SPAWN_MAIN" });
        spawn_run.addFileArg(b.path(shader_dir ++ "particle_sim.comp"));
        spawn_run.expectExitCode(0);
        shaders_step.dependOn(&spawn_run.step);
    }

    // ── shdc-generated headers: compile-verify for GL + D3D11 ─────────────────
    //
    // `src/engine/render/shaders_shdc/` holds the annotated-GLSL sources and
    // `shaders_gen/` the headers sokol-shdc generated from them (GLSL 430,
    // HLSL5 and Metal variants in every header). This step compile-checks
    // every generated header against sokol_gfx for the desktop GL backend
    // and for D3D11 (cross-compiled with `zig cc -target x86_64-windows-gnu`),
    // one translation unit per header (the generated sources use generic
    // names and cannot be included together). It is deliberately NOT part
    // of `test`: 40 sokol_gfx parses are minutes of work, and the GL path
    // is already covered by the runtime smoke gate. Run it after touching
    // anything shdc-related: `zig build check-shdc`.
    const check_shdc_step = b.step("check-shdc", "Compile-verify every shdc-generated header for GL and D3D11");
    {
        const tu = b.addWriteFiles();
        inline for (.{
            "quad_shdc.h",      "sprite_textured.h", "sprite_solid.h", "light.h",
            "post_bright.h",    "post_blur_h.h",     "post_blur_v.h",  "post_composite.h",
            "post_copy.h",      "smaa_edge.h",       "smaa_weights.h", "smaa_blend.h",
            "smaa_copy.h",      "lit_blur_h.h",      "lit_blur_v.h",   "lit_resolve.h",
            "particle_draw.h",  "particle_spawn.h",  "particle_sim_main.h", "ui.h",
        }) |hdr| {
            const stem = hdr[0 .. hdr.len - 2];
            const gl_c = tu.add(stem ++ "_gl.c",
                "#define SOKOL_GLCORE\n#define SOKOL_IMPL\n#include \"sokol_gfx.h\"\n#include \"shaders_gen/" ++ hdr ++ "\"\n");
            const gl_run = b.addSystemCommand(&.{ "zig", "cc", "-I", "libs/sokol", "-I", "src/engine/render" });
            gl_run.addFileArg(gl_c);
            gl_run.addArgs(&.{ "-c", "-o", "/dev/null" });
            gl_run.expectExitCode(0);
            check_shdc_step.dependOn(&gl_run.step);

            const d3d_c = tu.add(stem ++ "_d3d.c",
                "#define SOKOL_D3D11\n#define SOKOL_IMPL\n#include \"sokol_gfx.h\"\n#include \"shaders_gen/" ++ hdr ++ "\"\n");
            const d3d_run = b.addSystemCommand(&.{ "zig", "cc", "-target", "x86_64-windows-gnu", "-I", "libs/sokol", "-I", "src/engine/render" });
            d3d_run.addFileArg(d3d_c);
            d3d_run.addArgs(&.{ "-c", "-o", "/dev/null" });
            d3d_run.expectExitCode(0);
            check_shdc_step.dependOn(&d3d_run.step);
        }
    }

    // ── D3D11 smoke probe (Windows shader path, cross-compiled) ─────────────
    //
    // tools/d3d11_probe/probe.c renders the shdc-generated quad + sprite
    // (MRT) pipelines through sokol's D3D11 backend to a real swapchain and
    // reads the result back. Cross-compiled here; run it under Wine:
    //   zig build probe-d3d11 && wine zig-out/probe-d3d11.exe
    // Expected: "D3D11 PROBE OK" (nonzero=19200 for the 320x240 quad).
    const probe_d3d11_step = b.step("probe-d3d11", "Cross-compile the D3D11/generated-shader smoke probe (run under Wine)");
    {
        const run = b.addSystemCommand(&.{
            "zig",          "cc", "-target", "x86_64-windows-gnu",
            "-I",           "libs/sokol",
            "-I",           "src/engine/render",
            "-I",           "tools/d3d11_probe",
            "tools/d3d11_probe/probe.c",
            "tools/d3d11_probe/quad_tu.c",
            "tools/d3d11_probe/sprite_tu.c",
            "-o",           "zig-out/probe-d3d11.exe",
            "-ld3d11",      "-ldxgi", "-luser32", "-lgdi32",
        });
        run.expectExitCode(0);
        probe_d3d11_step.dependOn(&run.step);
    }

    const test_step = b.step("test", "Run the engine core and ECS tests");
    // Every shader is validated before the tests run: a GLSL file that does not
    // compile is a runtime validation failure, which is a blank screen with
    // nothing in the log to explain it, so this is not optional.
    test_step.dependOn(shaders_step);

    // M5.5: the editor core, before anything else in the list, because it is the
    // one that has to stay green while the UI is being designed — and because it
    // runs in milliseconds with no window, so there is no excuse for not running
    // it on every change.
    const editor_tests = b.addTest(.{ .root_module = editor_mod });
    test_step.dependOn(&b.addRunArtifact(editor_tests).step);

    // The content browser's project scan: std only, so it runs with the core
    // suite and can be pointed at a temporary tree.
    const asset_scan_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tools/editor/asset_scan.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(asset_scan_tests).step);

    // The content browser's rename/delete/import, against a temporary tree.
    const asset_actions_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tools/editor/asset_actions.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(asset_actions_tests).step);

    const session_tests = b.addTest(.{ .root_module = session_mod });
    test_step.dependOn(&b.addRunArtifact(session_tests).step);

    const core_tests = b.addTest(.{ .root_module = core_mod });
    test_step.dependOn(&b.addRunArtifact(core_tests).step);

    const ecs_tests = b.addTest(.{ .root_module = ecs_mod });
    test_step.dependOn(&b.addRunArtifact(ecs_tests).step);

    // ember-profile (the CI gate): its report parser must never crash on
    // the failure path it exists to print. Headless and quick.
    const profile_tests = b.addTest(.{ .root_module = profile_mod });
    test_step.dependOn(&b.addRunArtifact(profile_tests).step);

    // M-project: `project.config`. Pure Zig (core only), milliseconds, no
    // window — so it gets its OWN step as well as a seat in `test`: the
    // parser/schema loop is where most of the editing happens, and waiting on
    // Dawn's shaders to learn that a field name broke is a bad trade.
    const project_tests = b.addTest(.{ .root_module = project_mod });
    test_step.dependOn(&b.addRunArtifact(project_tests).step);
    const project_step = b.step("test-project", "Run the project.config suite (parse, validate, round-trip)");
    project_step.dependOn(&b.addRunArtifact(project_tests).step);

    // M3 scripting: the VM, the sandbox, the behavior lifecycle (actors AND the
    // globals), the bindings and the metadata gate. LuaJIT but no Dawn, so it
    // is headless and quick — its own step for the same reason `test-project`
    // is: iterating on behavior.zig should not wait on the render suite.
    const script_tests_only = b.addTest(.{ .root_module = script_mod });
    test_step.dependOn(&b.addRunArtifact(script_tests_only).step);
    const script_step = b.step("test-script", "Run the scripting suite (VM, behaviors, globals, bindings, metadata)");
    script_step.dependOn(&b.addRunArtifact(script_tests_only).step);


    const physics_tests = b.addTest(.{ .root_module = physics_mod });
    test_step.dependOn(&b.addRunArtifact(physics_tests).step);

    // Streaming: pure ECS + the ZSON prefab path, no window and no solver, so
    // it runs in milliseconds and gets its own step while the state machine is
    // being iterated on.
    const streaming_test_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/streaming/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    streaming_test_mod.addImport("core", core_mod);
    streaming_test_mod.addImport("ecs", ecs_mod);
    const streaming_tests = b.addTest(.{ .root_module = streaming_test_mod });
    test_step.dependOn(&b.addRunArtifact(streaming_tests).step);
    const streaming_step = b.step("test-streaming", "Run the entity streaming + dormancy suite");
    streaming_step.dependOn(&b.addRunArtifact(streaming_tests).step);

    // M8 audio: the port, the mixer maths, the rate-limited rings, the bus
    // registry, the byte-budgeted bank and both backends. Headless — the null
    // backend opens no device — so this runs on CI with no sound card.
    const audio_tests = b.addTest(.{ .root_module = audio_mod });
    test_step.dependOn(&b.addRunArtifact(audio_tests).step);

    // M3/M9 assets: the image decoder and the LRU/budget contracts.
    const assets_tests = b.addTest(.{ .root_module = assets_mod });
    test_step.dependOn(&b.addRunArtifact(assets_tests).step);
    // The asset pipeline (M6) is pure Zig + stb_image and needs no window, no
    // LuaJIT and no Box2D, so it gets its own step the way `project` does:
    // iterating on an importer or the .pak format should not wait on the rest
    // of the engine to compile.
    const assets_step = b.step("test-assets", "Run the asset pipeline suite (import, .pak, VFS, hot reload)");
    assets_step.dependOn(&b.addRunArtifact(assets_tests).step);

    // M8 asset hot-reload: the inotify watchers. The directory watch is the
    // shape the audio bank's `reload` is driven from, so its events and its
    // (Linux-only) read path are tested rather than assumed.
    const platform_tests = b.addTest(.{ .root_module = platform_mod });
    test_step.dependOn(&b.addRunArtifact(platform_tests).step);

    // The project.config → engine glue (`project_hook.zig`): the section is
    // validated before it is half-applied, and the mixer is rebuilt only when
    // the audio section actually changed.
    const hook_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/runtime/project_hook.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    hook_tests_mod.addImport("core", core_mod);
    hook_tests_mod.addImport("project", project_mod);
    hook_tests_mod.addImport("audio", audio_mod);
    const hook_tests = b.addTest(.{ .root_module = hook_tests_mod });
    test_step.dependOn(&b.addRunArtifact(hook_tests).step);

    // M3 API acceptance: an EXECUTABLE, not a `zig test`. LuaJIT installs its
    // own signal/`longjmp` handling, which does not survive Zig's test runner
    // (the identical code segfaults inside `lua_pcall` under `zig test` and
    // runs clean here) — so every live-VM check in this repo goes through an
    // artifact, exactly like the M3 bench does. Exit 0 = green.
    const api_acceptance_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/script/api_acceptance_test.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    api_acceptance_mod.addImport("core", core_mod);
    api_acceptance_mod.addImport("ecs", ecs_mod);
    api_acceptance_mod.addImport("script", script_mod);
    api_acceptance_mod.addImport("physics", physics_mod);
    // The acceptance runner drives the real audio system and the asset
    // manager, so both modules must resolve here.
    api_acceptance_mod.addImport("audio", audio_mod);
    api_acceptance_mod.addImport("assets", assets_mod);
    api_acceptance_mod.addImport("render", render_mod);
    api_acceptance_mod.addImport("platform", platform_mod);
    // `api_acceptance_test.zig` pulls `bindings.zig` in BY PATH, so that file
    // is compiled into THIS module rather than into `script_mod`. Its own
    // `@import("api_meta")` therefore resolves against this module's imports,
    // and without this line the acceptance runner fails to build with "no
    // module named 'api_meta'".
    api_acceptance_mod.addImport("api_meta", api_meta_mod);
    api_acceptance_mod.addOptions("options", options);
    const api_acceptance_exe = b.addExecutable(.{ .name = "ember-api-test", .root_module = api_acceptance_mod });
    // Built and run by `test-api` / `test` below; not part of the default
    // install (see the note on `profile_exe` above).
    const api_acceptance_run = b.addRunArtifact(api_acceptance_exe);
    api_acceptance_run.has_side_effects = true;
    const api_acceptance_step = b.step("test-api", "Run the Lua API acceptance suites");
    api_acceptance_step.dependOn(&api_acceptance_run.step);
    test_step.dependOn(&api_acceptance_run.step);

    // The M3 surface (actor + math + vec2 + spatial), kept as its OWN runner so
    // it never collides with the suites that grew in api_acceptance_test.zig.
    const m3_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/script/m3_api_test.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    m3_mod.addImport("core", core_mod);
    m3_mod.addImport("ecs", ecs_mod);
    m3_mod.addImport("script", script_mod);
    const m3_exe = b.addExecutable(.{ .name = "ember-m3-test", .root_module = m3_mod });
    // Built and run by `test-api` / `test` below; not part of the default
    // install (see the note on `profile_exe` above).
    const m3_run = b.addRunArtifact(m3_exe);
    m3_run.has_side_effects = true;
    api_acceptance_step.dependOn(&m3_run.step);
    test_step.dependOn(&m3_run.step);

    // The stubs are written by the TOOL itself (it owns the output path), so
    // the build step just runs it. CI diffs `meta/ember.lua`, which is
    // committed, so a drift between the registry and the stubs is a build
    // failure rather than a stale autocomplete.
    const stubs_mod = b.createModule(.{
        .root_source_file = b.path("src/engine/script/stubs_main.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    stubs_mod.addImport("script", script_mod);
    stubs_mod.addImport("core", core_mod);
    const stubs_exe = b.addExecutable(.{ .name = "ember-stubs", .root_module = stubs_mod });
    const stubs_cmd = b.addRunArtifact(stubs_exe);
    stubs_cmd.has_side_effects = true;
    const stubs_step = b.step("stubs", "Generate the LuaLS/EmmyLua stubs from the binding metadata");
    stubs_step.dependOn(&stubs_cmd.step);

    // The external-editor bridge. It shares the SAME `editor.external` module as
    // the in-engine editor, so "open in VS Code" and the CLI cannot drift into
    // two definitions of a command or a diagnostics file.
    const bridge_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/ember_bridge/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    bridge_mod.addImport("editor", editor_mod);
    bridge_mod.addImport("core", core_mod);
    const bridge_exe = b.addExecutable(.{ .name = "ember-bridge", .root_module = bridge_mod });
    const bridge_install = b.addInstallArtifact(bridge_exe, .{});
    const bridge_step = b.step("bridge", "Build the ember-bridge external-editor CLI");
    bridge_step.dependOn(&bridge_install.step);

    // ── ember-editor (the in-engine editor) ───────────────────────────────────
    // The editor requires a window and Dawn, so it's not headless.
    const editor_ui_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/editor/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    editor_ui_mod.addImport("engine", engine_mod);
    editor_ui_mod.addImport("core", core_mod);
    editor_ui_mod.addImport("ecs", ecs_mod);
    editor_ui_mod.addImport("physics", physics_mod);
    editor_ui_mod.addImport("script", script_mod);
    editor_ui_mod.addImport("render", render_mod);
    editor_ui_mod.addImport("platform", platform_mod);
    editor_ui_mod.addImport("audio", audio_mod);
    editor_ui_mod.addImport("assets", assets_mod);
    editor_ui_mod.addImport("session", session_mod);
    editor_ui_mod.addImport("project", project_mod);
    // LuaJIT
    addLuajit(b, editor_ui_mod, sokol_d3d11);
    // GLFW: the editor's root module imports `runtime`, and `runtime_mod` is
    // where GLFW's sources are compiled (see the block above). Compiling them
    // a second time here produced 375 duplicate-symbol link errors — one per
    // exported GLFW function — so only the include paths are needed, for
    // main.zig's `@cImport("glfw3.h")` to resolve.
    editor_ui_mod.addIncludePath(b.path("libs/glfw/include"));
    editor_ui_mod.addIncludePath(b.path("libs/glfw/src"));
    // System deps of GLFW's backend (X11 on Linux, Win32 on Windows).
    if (is_windows) {
        inline for (.{ "user32", "gdi32", "shell32", "ole32", "uuid", "m" }) |lib| {
            editor_ui_mod.linkSystemLibrary(lib, .{});
        }
    } else {
        inline for (.{ "X11", "Xrandr", "Xcursor", "Xinerama", "Xi", "m", "dl", "pthread" }) |lib| {
            editor_ui_mod.linkSystemLibrary(lib, .{});
        }
    }
    editor_ui_mod.addIncludePath(b.path("libs"));
    editor_ui_mod.linkSystemLibrary("m", .{});

    // M14R Phase 4: typed ember.ui facade test, headless, optional.
    const ui_facade_test_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/editor/rmlui_ui_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    ui_facade_test_mod.addImport("script", script_mod);
    ui_facade_test_mod.addIncludePath(b.path("src/engine/rmlui"));
    ui_facade_test_mod.addIncludePath(b.path("libs/rmlui/install/include"));
    ui_facade_test_mod.addIncludePath(b.path("libs/freetype/install/include/freetype2"));
    addLuajit(b, ui_facade_test_mod, sokol_d3d11);
    ui_facade_test_mod.addCSourceFile(.{
        .file = b.path("src/engine/rmlui/ember_rmlui_shim.cpp"),
        .language = .cpp,
        .flags = &.{"-std=c++17"},
    });
    ui_facade_test_mod.addLibraryPath(b.path("libs/rmlui/install/lib"));
    ui_facade_test_mod.addLibraryPath(b.path("libs/freetype/install/lib"));
    ui_facade_test_mod.linkSystemLibrary("rmlui_lua", .{});
    ui_facade_test_mod.linkSystemLibrary("rmlui", .{});
    ui_facade_test_mod.linkSystemLibrary("freetype", .{});
    const ui_facade_test = b.addExecutable(.{
        .name = "ember-rmlui-ui-test",
        .root_module = ui_facade_test_mod,
    });
    const ui_facade_step = b.step("test-rmlui-ui", "Typed ember.ui facade binds .rml panel text");
    ui_facade_step.dependOn(&b.addRunArtifact(ui_facade_test).step);

    const editor_exe = b.addExecutable(.{
        .name = "ember-editor",
        .root_module = editor_ui_mod,
    });
    b.installArtifact(editor_exe);
    // `editor` BUILDS; `run-editor` runs. An editor has no natural exit, so a
    // step that both compiled and ran it could never be used from a script or
    // CI — it would hang, and a hang reads as a broken build rather than as an
    // application that is doing its job.
    const editor_step = b.step("editor", "Build and install the ember editor");
    // Depends on the INSTALL step, not just the compile step: depending on the
    // compile alone left `zig-out/bin/ember-editor` at whatever an older build
    // left there, so a "successful" build could still be a stale binary.
    editor_step.dependOn(b.getInstallStep());
    // The editor alone, without install's list of every other tool. `editor`
    // still depends on the global install (the documented behaviour), but a
    // broken profile/demo binary must not stop someone from getting a working
    // editor on disk.
    const editor_only_step = b.step("editor-only", "Build just ember-editor");
    const editor_install = b.addInstallArtifact(editor_exe, .{});
    editor_only_step.dependOn(&editor_install.step);
    const editor_run_step = b.step("run-editor", "Run the ember editor");
    const editor_cmd = b.addRunArtifact(editor_exe);
    addUserArgs(b, editor_cmd); // `zig build run-editor -- --smaa on --project ...`
    editor_run_step.dependOn(&editor_cmd.step);

    // The editor TOOLS' own tests: the tilemap Store's chunk bookkeeping, the
    // collision-layer name table and every pure helper the panels keep. They
    // run with no window and no GPU — they test state, not pixels — and they
    // belong in `test` for the same reason the UI suite does: the editor is
    // served by the same suite every other panel is, or by none.
    const editor_tools_tests = b.addTest(.{ .root_module = editor_ui_mod });
    test_step.dependOn(&b.addRunArtifact(editor_tools_tests).step);

    // Render/lighting tests: the batcher, the atlas packer, the Dawn binding
    // layouts and M7's lighting. `render_only_tests` below is the ONE source of
    // truth — its root lives inside `src/engine/render/` and carries guards
    // against a subsystem reached as a module (a module's tests are not
    // collected by a root outside it). The old `engine_mod` + filters target
    // was removed: a filter is a GREEN SUITE THAT MEASURES NOTHING when a test
    // name drifts, which is exactly the failure the guards were written for.

    // They are the ones this milestone owns, and they run
    // in milliseconds with no window and no GPU, so there is no excuse for
    // waiting on the rest of the suite to find out whether a light still works.
    //
    // The test root lives INSIDE `src/engine/render/` on purpose — see the long
    // comment at the top of that file. Rooted outside the directory it cannot
    // see the renderer's tests at all: `render/` is its own module, and Zig
    // collects tests from the root module's own files. This step therefore builds
    // its own module rooted there, with `core`/`ecs` as module imports, which is
    // why `render_mod` is NOT an input: within this compilation the files belong
    // to the test module, and claiming them twice is the "file exists in two
    // modules" error.
    //
    // Rooted at the engine boundary instead? That boundary re-exports the project
    // config and the scripting layer, so a file being edited over there takes the
    // renderer's tests down with it, and a suite that cannot run stops being run.
    const render_test_root = "src/engine/render/test_root.zig";

    // THE GUARD. Not a style check — this exact mistake shipped, and the failure
    // mode was the worst kind available: `zig build test-light` printed
    // "1 passed", the build went green, and eighty-five tests never ran. Nobody
    // noticed for months because a suite that silently disappears and a suite
    // that passes look identical from the outside.
    //
    // It lives HERE, in the build script, rather than as a test inside
    // `test_root.zig`, because of where the mistake was. A test guarding the
    // module layout has to live in the module whose layout it guards — so when
    // the layout regresses, the guard stops being collected too, and a guard
    // that disarms in the same moment as the thing it guards is not a guard.
    // That was not a hypothesis: putting the check in `test_root.zig` and then
    // re-introducing the bug produced 85 passing tests with the tripwire nowhere
    // in the run. The check has to be somewhere the bug cannot reach, and the
    // bug was in this file.
    //
    // A comptime string compare, run once when the build script is analysed. It
    // cannot drift: the thing it reads is the very string passed to
    // `root_source_file` three lines below, so there is no second copy of the
    // path to fall out of sync.
    comptime {
        if (!std.mem.endsWith(u8, render_test_root, "render/test_root.zig")) {
            @panic("test-light's root must live inside src/engine/render/: Zig collects tests from the root module's own files only, so a root anywhere else compiles every renderer test and runs none of them");
        }
    }

    const render_test_mod = b.createModule(.{
        .root_source_file = b.path(render_test_root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    render_test_mod.addImport("core", core_mod);
    render_test_mod.addImport("ecs", ecs_mod);
    // `assets` because `atlas_bridge` imports it, and `atlas_bridge` is in the
    // suite because it is where the automatic-occluder coverage path is actually
    // wired -- the test that proves coverage is reachable goes through a real
    // atlas upload. This is a deliberate widening of the isolation the comment
    // below describes, and it is worth naming the trade: the render suite now
    // stops compiling if `assets` stops compiling. `assets` is a plain module
    // with no host coupling, which is the line this draws; the graphics backends are
    // excluded because it pulls in GLFW, X11 and inotify, and those are edited
    // far more often than the renderer is.
    render_test_mod.addImport("assets", assets_mod);
    // `project`, because `lighting_driver.applyLightingConfig` takes a
    // `project.config.Lighting` and there are tests here that call it. The
    // parameter is spelled out rather than generic precisely so that the
    // compiler is the thing holding the field names honest; making it generic
    // again to avoid this import would also remove the only check that caught
    // the original `backend`/`gi_backend` mismatch.
    render_test_mod.addImport("project", project_mod);
    // `render.zig` re-exports both graphics backends; in this compilation
    // they resolve their module imports against THIS module's imports.
    render_test_mod.addImport("platform", platform_mod);
    render_test_mod.addImport("physics", physics_mod);
    render_test_mod.addImport("sokol_c", sokol_c_mod.mod);

    const render_only_tests = b.addTest(.{
        .root_module = render_test_mod,
    });
    const light_only_step = b.step("test-light", "Run only the render and lighting tests");
    light_only_step.dependOn(&b.addRunArtifact(render_only_tests).step);
    light_only_step.dependOn(shaders_step);
    // `zig build test` must run the SAME guarded suite. Wiring only the
    // standalone step let the full suite go green while 85 lighting tests
    // compiled and never executed — the bug recorded in render/test_root.zig.
    test_step.dependOn(&b.addRunArtifact(render_only_tests).step);
    // Fast inner loop (F9 build speed): every CPU suite that compiles in
    // seconds warm — assets, project, script, render/light — without the
    // API-acceptance executables, which relink the full engine + Dawn.
    const check_step = b.step("check", "Fast loop: assets+project+script+light suites (no API exes)");
    check_step.dependOn(assets_step);
    check_step.dependOn(project_step);
    check_step.dependOn(script_step);
    check_step.dependOn(light_only_step);

    // M14R: the legacy ImGui widget framework, gallery and its test suite were
    // deleted. The editor is now backed by RmlUI (EditorContext) only.
    editor_ui_mod.addImport("editor", editor_mod);
    for ([_]*std.Build.Module{
        render_test_mod, editor_ui_mod,
        api_meta_mod, api_acceptance_mod, stubs_mod,
        bench_mod, audio_bench_mod, anim_bench_mod, bench_engine_mod,
        light_bench_mod, script_bench_mod, steer_bench_mod, phys_bench_mod,
        plat_mod, ow_mod, profile_mod, hook_tests_mod,
    }) |m| {
        m.addImport("type_info", compat_mod);
        m.addImport("fmt_compat", fmt_compat_mod);
    }
}

/// The Sokol implementation TU + its system libraries, for a module rooting
/// a windowed binary. One translation unit (`sokol_impl.c`: `SOKOL_IMPL`
/// over the vendored header in `libs/sokol/`) — the same shape as the
/// miniaudio and stb_image units. The GL backend wants libGL at link time;
/// `dl`/`pthread` ride along for the loader sokol uses on some platforms.
fn addSokolImpl(b: *std.Build, mod: *std.Build.Module, d3d11: bool) void {
    mod.addCSourceFile(.{
        .file = b.path("src/engine/render/sokol_impl.c"),
        .flags = if (d3d11) &.{"-I", "libs/sokol", "-DEMBER_SOKOL_D3D11"} else &.{ "-I", "libs/sokol" },
    });
    if (d3d11) {
        // Generated-descriptor wrappers (one TU per program; the headers
        // cannot be co-included). See shaders_gen_tu/ and backend_sokol.zig.
        mod.addCSourceFiles(.{
            .root = b.path("src/engine/render/shaders_gen_tu"),
            .files = &.{
                "quad_shdc.c",      "sprite_textured.c", "sprite_solid.c", "light.c",
                "post_bright.c",    "post_blur_h.c",     "post_blur_v.c",  "post_composite.c",
                "post_copy.c",      "smaa_edge.c",       "smaa_weights.c", "smaa_blend.c",
                "smaa_copy.c",      "lit_blur_h.c",      "lit_blur_v.c",   "lit_resolve.c",
                "particle_draw.c",  "particle_spawn.c",  "particle_sim_main.c", "ui.c",
            },
            .flags = &.{ "-I", "libs/sokol", "-I", "src/engine/render", "-DSOKOL_D3D11" },
        });
        mod.addCSourceFile(.{ .file = b.path("src/engine/render/d3d11_swapchain.c") });
        mod.linkSystemLibrary("d3d11", .{});
        mod.linkSystemLibrary("dxgi", .{});
        mod.linkSystemLibrary("user32", .{});
        mod.linkSystemLibrary("gdi32", .{});
    } else {
        mod.linkSystemLibrary("GL", .{});
        mod.linkSystemLibrary("dl", .{});
        mod.linkSystemLibrary("pthread", .{});
    }
    mod.linkSystemLibrary("m", .{});
}

/// LuaJIT headers+library for a module: the distro package on Linux, the
/// `libs/winbuild` cross build (libs/bootstrap.sh --windows) for Windows.
fn addLuajit(b: *std.Build, mod: *std.Build.Module, d3d11: bool) void {
    if (d3d11) {
        mod.addIncludePath(b.path("libs/winbuild/luajit/LuaJIT/src"));
        mod.addLibraryPath(b.path("libs/winbuild/luajit/LuaJIT/src"));
    } else {
        mod.addIncludePath(.{ .cwd_relative = "/usr/include/luajit-2.1" });
    }
    mod.linkSystemLibrary("luajit-5.1", .{});
}

/// The GLFW + miniaudio + stb wiring every windowed binary needs.
///
/// A function because the editor step and the UI gallery both need it and the
/// editor's copy was written as a literal block: the second binary to need
/// windowing either duplicated the file list (and fixed the next GLFW
/// problem in one of the two) or, worse, added a file to one list and not the
/// other and got a link error nobody could explain.
fn copyPlatformSources(b: *std.Build, mod: *std.Build.Module) void {
    const glfw_files = [_][]const u8{
        "context.c",        "init.c",         "input.c",
        "monitor.c",        "platform.c",     "vulkan.c",
        "window.c",         "glx_context.c",  "egl_context.c",
        "osmesa_context.c", "x11_init.c",     "x11_monitor.c",
        "x11_window.c",     "xkb_unicode.c",  "posix_module.c",
        "posix_poll.c",     "posix_thread.c", "posix_time.c",
        "linux_joystick.c", "null_init.c",    "null_joystick.c",
        "null_monitor.c",   "null_window.c",
    };
    const glfw_flags = [_][]const u8{"-D_GLFW_X11"};
    mod.addCSourceFiles(.{
        .root = b.path("libs/glfw/src"),
        .files = &glfw_files,
        .flags = &glfw_flags,
    });
    mod.addIncludePath(b.path("libs/glfw/include"));
    mod.addIncludePath(b.path("libs/glfw/src"));
    inline for (.{ "X11", "Xrandr", "Xcursor", "Xinerama", "Xi", "m", "dl", "pthread" }) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }
    mod.addIncludePath(b.path("libs"));
}
