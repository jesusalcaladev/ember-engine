/*
 * ember_rmlui_shim.h — C ABI boundary for RmlUI. C only; no C++ types cross.
 *
 * The `rmlui_mod` module compiles this header and `ember_rmlui_shim.cpp` with
 * Zig's C++ toolchain + libc++; Zig consumes THIS header as plain C. Opaque
 * handles + POD structs only. No `Rml::*`, no `std::*`, no exceptions across.
 *
 * NOT YET LINKED into build.zig (Fase 0 skeleton). See docs/RMLUI-PLAN.md.
 */
#ifndef EMBER_RMLUI_SHIM_H
#define EMBER_RMLUI_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Which retained-mode context. One toolkit, two contexts. */
typedef enum EmberUiContextKind {
    EMBER_UI_CONTEXT_EDITOR = 0, /* full-screen editor chrome */
    EMBER_UI_CONTEXT_GAME   = 1, /* inside the scene render target */
    EMBER_UI_CONTEXT_DETACHED = 2 /* a second OS window */
} EmberUiContextKind;

/* Opaque, never dereferenced by Zig. */
typedef struct EmberUiContext EmberUiContext;
typedef struct EmberUiDocument EmberUiDocument;
typedef struct EmberUiElement  EmberUiElement;

/* Stable handles; 0 = invalid. */
typedef uint64_t EmberUiDocId;
typedef uint64_t EmberUiElementId;

/* A packed vertex, exactly the layout ui.wgsl expects (20 bytes). */
typedef struct EmberUiVertex {
    float x, y;
    unsigned char r, g, b, a; /* premultiplied */
    float u, v;
} EmberUiVertex;

/* A draw command for the renderer; POD. */
typedef struct EmberUiDrawCmd {
    uint32_t vertex_offset;
    uint32_t index_offset;
    uint32_t index_count;
    uint32_t texture_id;   /* stable registry id; 0 = 1x1 white */
    int32_t  scissor_x, scissor_y, scissor_w, scissor_h;
    float    translate_x, translate_y;
    uint32_t vertex_count;
} EmberUiDrawCmd;

/* Smoke-test / link probe. */
const char* ember_rmlui_version(void);
/* Debug: id of the topmost element under a point (empty string when none). */
const char* ember_rmlui_element_at(EmberUiContext* ctx, int x, int y);

/* Native Lua: attach RmlUI/RmlLua to the engine's EXISTING lua_State so game
 * logic and UI documents share one state. `replace_print` is disabled.
 * lua_State is opaque here; the engine's script module owns the state. */
void ember_rmlui_lua_attach(struct lua_State* L);
void ember_rmlui_shutdown(void);

/* ── lifecycle (not yet implemented) ──────────────────────────────────── */
EmberUiContext* ember_rmlui_context_create(EmberUiContextKind kind,
                                        uint32_t width, uint32_t height);
void            ember_rmlui_context_destroy(EmberUiContext* ctx);
void            ember_rmlui_context_resize(EmberUiContext* ctx,
                                        uint32_t width, uint32_t height);
void            ember_rmlui_context_size(EmberUiContext* ctx, int32_t* width, int32_t* height);
void            ember_rmlui_prewarm(EmberUiContext* ctx);
void            ember_rmlui_update(EmberUiContext* ctx, float dt_seconds);
void            ember_rmlui_render(EmberUiContext* ctx); /* append to draw list */

/* documents */
EmberUiDocId    ember_rmlui_load_document(EmberUiContext* ctx, const char* path);
void            ember_rmlui_unload_document(EmberUiContext* ctx, EmberUiDocId doc);
void            ember_rmlui_show(EmberUiContext* ctx, EmberUiDocId doc, int shown);

/* elements + data */
EmberUiElementId ember_rmlui_element(EmberUiContext* ctx, EmberUiDocId doc,
                                  const char* id);
const char*      ember_rmlui_get_text(EmberUiContext* ctx, EmberUiElementId el);
const char*      ember_rmlui_get_value(EmberUiContext* ctx, EmberUiElementId el);
void             ember_rmlui_set_value(EmberUiContext* ctx, EmberUiElementId el, const char* value);
void             ember_rmlui_set_text(EmberUiContext* ctx, EmberUiElementId el,
                                   const char* text);
void             ember_rmlui_set_class(EmberUiContext* ctx, EmberUiElementId el,
                                    const char* cls, int on);
void             ember_rmlui_set_style(EmberUiContext* ctx, EmberUiElementId el,
                                    const char* prop, const char* value);
void             ember_rmlui_set_visible(EmberUiContext* ctx, EmberUiElementId el,
                                      int visible);
void             ember_rmlui_set_checked(EmberUiContext* ctx, EmberUiElementId el,
                                      int checked);
int              ember_rmlui_get_checked(EmberUiContext* ctx, EmberUiElementId el);
void             ember_rmlui_set_focus(EmberUiContext* ctx, EmberUiElementId el);
/* Id of the element that owns the keyboard, or "" when nothing is focused.
 * Shortcuts need it: Enter in the find box searches, Enter elsewhere does not. */
void             ember_rmlui_focus_id(EmberUiContext* ctx, char* out, int capacity);
/// Releases the keyboard so the editor's own shortcuts work again (closing a
/// palette must not leave an invisible input eating every key).
void             ember_rmlui_clear_focus(EmberUiContext* ctx);

/* Dynamic DOM: the registry-driven inspector creates property rows at runtime.
 * Elements stay alive until explicitly removed (or the document is unloaded). */
EmberUiElementId ember_rmlui_create(EmberUiContext* ctx, EmberUiDocId doc,
                                    const char* tag, const char* id);
int              ember_rmlui_append(EmberUiContext* ctx, EmberUiDocId doc,
                                    EmberUiElementId parent, EmberUiElementId child);
int              ember_rmlui_remove(EmberUiContext* ctx, EmberUiDocId doc,
                                    EmberUiElementId child);
int              ember_rmlui_set_attr(EmberUiContext* ctx, EmberUiDocId doc,
                                      EmberUiElementId el, const char* name,
                                      const char* value);
const char*      ember_rmlui_get_style(EmberUiContext* ctx, EmberUiElementId el,
                                     const char* prop);
void             ember_rmlui_element_box(EmberUiContext* ctx, EmberUiElementId el,
                                       float* x, float* y, float* width, float* height);
void             ember_rmlui_set_variable(EmberUiContext* ctx, EmberUiDocId doc,
                                       const char* name, const char* value);
/* Releases a handle returned by ember_rmlui_element(). The document keeps the
 * element; this frees the lookup wrapper. Getters use it so a per-frame read
 * does not allocate for the life of the process. */
void             ember_rmlui_release(EmberUiElementId el);

/* events: one callback, kind string; no C++ across. */
typedef void (*EmberUiEventFn)(void* user, EmberUiDocId doc,
                               EmberUiElementId el, const char* kind,
                               const char* detail);
void ember_rmlui_dispatch_click(EmberUiContext* ctx, EmberUiDocId doc, const char* element_id);
void ember_rmlui_dispatch_event(EmberUiContext* ctx, EmberUiDocId doc, const char* element_id, const char* kind);

/* The host's file reader: fills `out_data` (malloc'd, freed by RmlUI's Close)
 * and `out_size` for `path`, returning 0 on failure. Installed before RmlUI is
 * initialised, it makes every document/font load go through the host's VFS
 * instead of stdio. */
typedef int (*EmberRmlFileReader)(void* ctx, const char* path,
                                  unsigned char** out_data, size_t* out_size);
void ember_rmlui_set_file_reader(EmberRmlFileReader reader, void* ctx);

/* Curated ember.ui facade (no Rml::* crosses this boundary). */
int  ember_rmlui_text_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id, const char* text);
int  ember_rmlui_value_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id, const char* value);
int  ember_rmlui_style_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id, const char* prop, const char* value);
int  ember_rmlui_class_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id, const char* cls, int on);
/* Visibility keyed by id: the saved `display` lives in the document, so a
 * hide/show pair cannot lose the element's real layout value. */
int  ember_rmlui_visible_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id, int visible);
/* Programmatic scroll of a clipped container. The browser keeps
 * `overflow: hidden` because scrollable overflow breaks RmlUI's child
 * hit-testing here, so the wheel moves the content through these instead. */
int  ember_rmlui_set_scroll_top_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id, float top);
float ember_rmlui_scroll_top_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id);
/* Diagnostics: how many text writes actually reached the DOM. A frame that
 * writes identical strings must not grow this (see test-rmlui-ui). */
uint64_t ember_rmlui_text_writes(void);
uint64_t ember_rmlui_text_skips(void);
int  ember_rmlui_poll_click(EmberUiContext* ctx, EmberUiDocId doc, const char* id);
void ember_rmlui_on(EmberUiContext* ctx, EmberUiDocId doc, const char* element_id,
                 const char* kind, EmberUiEventFn fn, void* user);

/* input (router order documented in the plan) */
void ember_rmlui_input_mouse_move(EmberUiContext* ctx, int x, int y, int mods);
void ember_rmlui_input_mouse_button(EmberUiContext* ctx, int button, int down, int mods);
void ember_rmlui_input_wheel(EmberUiContext* ctx, float dx, float dy, int mods);
void ember_rmlui_input_key(EmberUiContext* ctx, int glfw_key, int down, int mods);
void ember_rmlui_input_text(EmberUiContext* ctx, const char* utf8);
int  ember_rmlui_pointer_over_ui(EmberUiContext* ctx);
int  ember_rmlui_keyboard_captured(EmberUiContext* ctx);

/* draw list out; caller submits to WebGPU. */
uint32_t              ember_rmlui_texture_count(void);
const unsigned char*  ember_rmlui_texture_pixels(uint32_t id, int32_t* width, int32_t* height);

uint32_t              ember_rmlui_draw_count(EmberUiContext* ctx);
const EmberUiDrawCmd* ember_rmlui_draw_data(EmberUiContext* ctx);

/* Expanded vertex stream (indices baked in, translation applied), rebuilt
 * every Render(). Borrowed; valid until the next Render(). */
uint32_t                ember_rmlui_vertex_count(EmberUiContext* ctx);
const EmberUiVertex*    ember_rmlui_vertex_data(EmberUiContext* ctx);

/* diagnostics; all allocations are counted. */
uint64_t ember_rmlui_allocs_in_frame(EmberUiContext* ctx);
uint32_t ember_rmlui_gpu_creates_in_frame(EmberUiContext* ctx);
uint32_t ember_rmlui_draw_calls(EmberUiContext* ctx);

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* EMBER_RMLUI_SHIM_H */
