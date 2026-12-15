# Dependencies

Native dependencies fetched by `libs/bootstrap.sh` and used by the build.

| Dependency | Version | License | Use |
|---|---|---|---|
| Zig | 0.17.0 | MIT | compiler + std |
| translate-c | 2.0.2 | MIT | C headers → Zig at build time (replaces `@cImport`) |
| GLFW | 3.4 (tag `3.4`) | zlib/libpng license | window + input (platform layer) |
| Sokol (floooh/sokol) | pinned in `libs/sokol.commit` | zlib/libpng | Graphics backend (`sokol_gfx`, OpenGL 4.3 core) |
| CMake / Ninja | latest | BSD-3-Clause / Apache-2.0 | Box2D/FreeType/RmlUI builds (dev-only, in `.tools/`) |
| glslangValidator | system package | Khronos BSD-style | `zig build shaders` GLSL validation (dev-only) |
| miniaudio | `9634bedb5b5a2ca38c1ee7108a9358a4e233f14d` (pinned in `libs/miniaudio.commit`) | MIT / Unlicense (public domain) | audio device + decode (M8) |
| stb_image | 2.30 | MIT / Unlicense (public domain) | PNG/JPEG decode for the asset pipeline (`libs/stb_image.h`, committed in-tree) |
| stb_truetype | 1.26 | MIT / Unlicense (public domain) | TrueType rasterizing + metrics for text (`libs/stb_truetype.h`, committed in-tree) |

Pinned versions are authoritative in `libs/sokol.commit` (Sokol), `libs/miniaudio.commit` (miniaudio) and in the bootstrap script (GLFW tag). The two stb headers are vendored directly in `libs/` rather than fetched, because both are single headers whose version is the file's first line; each is compiled by exactly one C translation unit under `src/engine/assets/` (`stb_image_impl.c`, `stb_truetype_impl.c`).

## Planned for later milestones (not fetched yet)

| Dependency | Milestone | License |
|---|---|---|
| Box2D v3 | M4 | BSD-2-Clause |
| LuaJIT | M3 | MIT |
| Dear ImGui | M5 | MIT |
| ImGuizmo | M5 | MIT |

The engine is proprietary; see [LICENSE](LICENSE). Third-party licenses apply
only to the dependencies listed above.
