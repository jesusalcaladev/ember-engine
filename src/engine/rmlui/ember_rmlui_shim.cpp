/*
 * ember_rmlui_shim.cpp — the ONLY Zig <-> RmlUi boundary.
 *
 * Fase 1 (in progress): a minimal RenderInterface that compiles geometry into
 * a preallocated pool, appends POD draw commands per frame, and tracks
 * scissor state. WebGPU submission is NOT here yet; Zig reads the draw list
 * and will consume it in the renderer.
 *
 * Built with Zig's C++ toolchain (libc++), NOT system g++/libstdc++: mixing
 * the two changes Rml::GetVersion's ABI tag and leaves libstdc++ symbols
 * unresolved. See libs/bootstrap.sh and docs/RMLUI-PLAN.md.
 */
#include "ember_rmlui_shim.h"

#include <RmlUi/Core/Context.h>
#include <RmlUi/Core/Core.h>
#include <RmlUi/Core/Log.h>
#include <RmlUi/Core/ElementDocument.h>
#include <RmlUi/Core/EventListener.h>
#include <RmlUi/Core/FileInterface.h>
#include <RmlUi/Core/Elements/ElementFormControlInput.h>
#include <RmlUi/Core/Elements/ElementFormControlTextArea.h>
#include <RmlUi/Core/RenderInterface.h>
#include <RmlUi/Lua/Lua.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

/* The host's file reader (see the header). When installed, RmlUI loads its
 * documents and fonts through the host's VFS instead of stdio. */
static EmberRmlFileReader g_file_reader = nullptr;
static void* g_file_reader_ctx = nullptr;

class EmberFileInterface : public Rml::FileInterface {
public:
    Rml::FileHandle Open(const Rml::String& path) override
    {
        if (!g_file_reader) return {};
        unsigned char* data = nullptr;
        size_t size = 0;
        if (!g_file_reader(g_file_reader_ctx, path.c_str(), &data, &size)) return {};
        return reinterpret_cast<Rml::FileHandle>(new Handle{data, size, 0});
    }
    void Close(Rml::FileHandle file) override
    {
        auto* handle = reinterpret_cast<Handle*>(file);
        if (!handle) return;
        free(handle->data);
        delete handle;
    }
    size_t Read(void* buffer, size_t size, Rml::FileHandle file) override
    {
        auto* handle = reinterpret_cast<Handle*>(file);
        if (!handle) return 0;
        const size_t left = handle->size - handle->pos;
        const size_t n = size < left ? size : left;
        memcpy(buffer, handle->data + handle->pos, n);
        handle->pos += n;
        return n;
    }
    bool Seek(Rml::FileHandle file, long offset, int origin) override
    {
        auto* handle = reinterpret_cast<Handle*>(file);
        if (!handle) return false;
        const long base = origin == SEEK_CUR ? (long)handle->pos
                        : origin == SEEK_END ? (long)handle->size
                                            : 0;
        const long next = base + offset;
        if (next < 0 || (size_t)next > handle->size) return false;
        handle->pos = (size_t)next;
        return true;
    }
    size_t Tell(Rml::FileHandle file) override
    {
        auto* handle = reinterpret_cast<Handle*>(file);
        return handle ? handle->pos : 0;
    }

private:
    struct Handle {
        unsigned char* data;
        size_t size;
        size_t pos;
    };
};

static EmberFileInterface g_file_interface;

extern "C" void ember_rmlui_set_file_reader(EmberRmlFileReader reader, void* ctx)
{
    g_file_reader = reader;
    g_file_reader_ctx = ctx;
    if (reader) Rml::SetFileInterface(&g_file_interface);
}

/* stb_image is compiled once by the assets module (assets/stb_image_impl.c);
 * declare the two calls we need instead of compiling a second copy. */
extern "C" unsigned char* stbi_load(const char* filename, int* x, int* y, int* comp, int req_comp);
extern "C" void stbi_image_free(void* retval_from_stbi_load);

/* GLFW's numeric key codes are part of the platform ABI (src/engine/platform/
 * glfw_bindings.zig). Mapping them here keeps Rml::Input::KeyIdentifier inside
 * this file, exactly like every other C++ type. */
static Rml::Input::KeyIdentifier convertKey(int key)
{
    if (key >= 'A' && key <= 'Z') return static_cast<Rml::Input::KeyIdentifier>(Rml::Input::KI_A + (key - 'A'));
    if (key >= '0' && key <= '9') return static_cast<Rml::Input::KeyIdentifier>(Rml::Input::KI_0 + (key - '0'));
    switch (key) {
        case 32: return Rml::Input::KI_SPACE;
        case 256: return Rml::Input::KI_ESCAPE;
        case 259: return Rml::Input::KI_BACK;
        case 258: return Rml::Input::KI_TAB;
        case 257: return Rml::Input::KI_RETURN;
        /* Shift/Ctrl/Alt arrive in the modifier mask, not as KI_* values. */
        case 263: return Rml::Input::KI_LEFT;
        case 265: return Rml::Input::KI_UP;
        case 262: return Rml::Input::KI_RIGHT;
        case 264: return Rml::Input::KI_DOWN;
        case 261: return Rml::Input::KI_DELETE;
        case 268: return Rml::Input::KI_HOME;
        case 269: return Rml::Input::KI_END;
        case 266: return Rml::Input::KI_PRIOR;
        case 267: return Rml::Input::KI_NEXT;
        default: break;
    }
    /* Function keys and the remaining navigation cluster. */
    if (key >= 290 && key <= 301) return static_cast<Rml::Input::KeyIdentifier>(Rml::Input::KI_F1 + (key - 290));
    if (key >= 320 && key <= 329) return static_cast<Rml::Input::KeyIdentifier>(Rml::Input::KI_NUMPAD0 + (key - 320));
    return Rml::Input::KI_UNKNOWN;
}

/* ── Texture registry (filled at load/prewarm, never in a frame) ────────── */

struct UiTexture {
    int width = 0, height = 0;
    std::vector<Rml::byte> pixels;
};
static std::vector<UiTexture> g_textures;
static std::unordered_map<Rml::String, Rml::TextureHandle> g_texture_cache;
/* Click ids queued for the curated Lua facade; drained by ui.rml_click. */
static std::vector<Rml::String> g_click_queue;

/* ── Opaque types ─────────────────────────────────────────────────────────── */

struct EmberUiDocument {
    Rml::ElementDocument* doc = nullptr;
    /* Per-id caches owned by the document, not by a handle. Two reasons:
     *  - writing the same markup every frame re-parses it and rebuilds child
     *    nodes (the console/outliner/file grids did this at 60 Hz);
     *  - `display` must survive between the hide and the show call, and the
     *    element handle is a short-lived lookup result. */
    std::unordered_map<std::string, Rml::String> text;
    std::unordered_map<std::string, Rml::String> display;
    /* Last requested visibility (1 = shown). Repeating it is a no-op, so a
     * visible panel is not re-styled every frame. */
    std::unordered_map<std::string, int> shown;
    /* Id -> element. RmlUI's GetElementById is a breadth-first walk of the
     * WHOLE document (and allocates a queue per call), while the editor asks
     * for hundreds of ids per frame. Invalidated whenever the DOM can change:
     * create/append/remove, changed markup and attribute writes. */
    std::unordered_map<std::string, Rml::Element*> by_id;
};

static Rml::Element* elementById(EmberUiDocument* wrapper, const char* id)
{
    if (!wrapper || !id) return nullptr;
    auto it = wrapper->by_id.find(id);
    if (it != wrapper->by_id.end()) return it->second;
    Rml::Element* el = wrapper->doc->GetElementById(id);
    if (el) wrapper->by_id.emplace(id, el);
    return el;
}

/* Real DOM writes, for the redundant-write regression test. */
static uint64_t g_text_writes = 0;
static uint64_t g_text_skips = 0;

extern "C" uint64_t ember_rmlui_text_writes(void) { return g_text_writes; }
extern "C" uint64_t ember_rmlui_text_skips(void) { return g_text_skips; }
struct EmberUiElement {
    Rml::Element* element = nullptr;
    /* Saved so a hide/show cycle restores `flex` or `inline-block` instead of
     * forcing everything to `block` and wrecking the editor's grids. */
    Rml::String display;
    /* Ownership of an element created via ember_rmlui_create() stays here until
     * it is appended to a parent (or reclaimed by RemoveChild). */
    Rml::ElementPtr owned;
};
struct EmberUiContext {
    Rml::Context* context = nullptr;
    std::vector<EmberUiDrawCmd> draws;
    /* Per-context expanded vertex stream. Two contexts (editor + detached
     * window) must never share one stream: the first context's draw commands
     * would reference offsets past the second context's shorter stream. */
    std::vector<EmberUiVertex> frame_vertices;
    bool scissor_enabled = false;
    EmberUiDrawCmd scissor_cmd{};
};

/* ── Geometry pool + draw list ───────────────────────────────────────────── */

namespace {

struct Geometry {
    std::vector<Rml::Vertex> vertices;
    std::vector<int> indices;
    bool used = false;
};

class EmberRenderInterface final : public Rml::RenderInterface {
public:
    Rml::CompiledGeometryHandle CompileGeometry(
        Rml::Span<const Rml::Vertex> vertices,
        Rml::Span<const int> indices) override
    {
        // Never grow inside a frame: the pool is sized at boot. A full pool is
        // reported, not silently allocated around.
        for (size_t i = 0; i < pool_.size(); ++i) {
            if (pool_[i].used) continue;
            pool_[i].vertices.assign(vertices.begin(), vertices.end());
            pool_[i].indices.assign(indices.begin(), indices.end());
            pool_[i].used = true;
            live_++;
            return static_cast<Rml::CompiledGeometryHandle>(i + 1);
        }
        return 0;
    }

    /* RmlUI applies CSS transforms through the render interface, not in the
     * geometry it compiles: a backend that does not override SetTransform
     * silently draws every transformed element unrotated. That is exactly
     * what the gizmo box and its arrows did before this override existed. */
    void SetTransform(const Rml::Matrix4f* transform) override
    {
        if (transform) {
            transform_ = *transform;
            has_transform_ = true;
        } else {
            transform_ = Rml::Matrix4f::Identity();
            has_transform_ = false;
        }
    }

    void RenderGeometry(Rml::CompiledGeometryHandle geometry,
                        Rml::Vector2f translation,
                        Rml::TextureHandle texture) override
    {
        const auto index = static_cast<size_t>(geometry) - 1;
        if (geometry == 0 || index >= pool_.size() || !pool_[index].used) return;

        EmberUiDrawCmd cmd{};
        cmd.texture_id = static_cast<uint32_t>(texture);
        cmd.translate_x = translation.x;
        cmd.translate_y = translation.y;
        cmd.scissor_x = scissor_.Left();
        cmd.scissor_y = scissor_.Top();
        cmd.scissor_w = scissor_.Width();
        cmd.scissor_h = scissor_.Height();
        // Expand indices into a NON-indexed stream with translation baked in.
        // The WebGPU pass uses draw(), so no index buffer is needed and no
        // per-draw uniform for translation.
        cmd.vertex_offset = static_cast<uint32_t>(active_->frame_vertices.size());
        const auto& geo = pool_[index];
        for (int idx : geo.indices) {
            if (idx < 0 || static_cast<size_t>(idx) >= geo.vertices.size()) continue;
            const auto& v = geo.vertices[static_cast<size_t>(idx)];
            EmberUiVertex out{};
            /* Translation first, then the matrix: the order RmlUI's own
             * backends use (`_transform * vec4(position + _translate, ...)`). */
            float px = v.position.x + translation.x;
            float py = v.position.y + translation.y;
            if (has_transform_)
            {
                const Rml::Vector4f p = transform_ * Rml::Vector4f(px, py, 0.0f, 1.0f);
                const float w = (p.w != 0.0f) ? p.w : 1.0f;
                px = p.x / w;
                py = p.y / w;
            }
            out.x = px;
            out.y = py;
            out.r = v.colour.red; out.g = v.colour.green;
            out.b = v.colour.blue; out.a = v.colour.alpha;
            out.u = v.tex_coord.x; out.v = v.tex_coord.y;
            active_->frame_vertices.push_back(out);
        }
        cmd.vertex_count = static_cast<uint32_t>(active_->frame_vertices.size()) - cmd.vertex_offset;
        active_->draws.push_back(cmd);
        draws_total_++;
    }

    void ReleaseGeometry(Rml::CompiledGeometryHandle geometry) override
    {
        const auto index = static_cast<size_t>(geometry) - 1;
        if (geometry == 0 || index >= pool_.size()) return;
        if (pool_[index].used) { pool_[index].used = false; live_--; }
    }

    Rml::TextureHandle LoadTexture(Rml::Vector2i& dimensions,
                                   const Rml::String& source) override
    {
        // RmlUi resolves <img src> relative to the .rml file, which lands us
        // in src/tools/editor/ui/. Icons live at the project root, so strip
        // everything before `assets/icons/` first (same trick the font loader
        // uses for project cwd).
        Rml::String resolved = source;
        const size_t icon_pos = source.find("assets/icons/");
        if (icon_pos != Rml::String::npos) resolved = source.substr(icon_pos);

        // One texture per icon path: the editor references the same PNGs from
        // the toolbar, docks, tree and inspector on every sync frame.
        const auto cached = g_texture_cache.find(source);
        if (cached != g_texture_cache.end()) {
            const UiTexture& tex = g_textures[cached->second - 1];
            dimensions.x = tex.width;
            dimensions.y = tex.height;
            return cached->second;
        }

        int w = 0, h = 0, n = 0;
        unsigned char* pixels = nullptr;
        for (const char* prefix : { "", "../", "../../" }) {
            Rml::String path = prefix;
            path += resolved;
            pixels = stbi_load(path.c_str(), &w, &h, &n, 4);
            if (pixels) break;
        }
        if (!pixels || w <= 0 || h <= 0) {
            if (pixels) stbi_image_free(pixels);
            Rml::Log::Message(Rml::Log::LT_WARNING, "ui icon not found: %s", source.c_str());
            return 0;
        }

        // The bundled icon PNGs are black-on-alpha (RGB ~= 0, alpha carrying
        // the shape) and the UI shader multiplies colour * texel. Normalise
        // monochrome icons to WHITE so `image-color` can tint them by state;
        // keep genuinely coloured artwork intact.
        int lo = 255, hi = 0;
        for (size_t i = 0; i < static_cast<size_t>(w) * h * 4; i += 4) {
            for (int c = 0; c < 3; ++c) {
                lo = std::min(lo, static_cast<int>(pixels[i + c]));
                hi = std::max(hi, static_cast<int>(pixels[i + c]));
            }
        }
        const bool monochrome = (hi - lo) <= 12;

        // Sources are 240x240; downsample once with a box filter to 32x32.
        // This is crisper than letting the GPU minify an un-mipmapped texture
        // and cuts the UI texture memory by ~56x.
        const int tw = std::min(w, 32);
        const int th = std::min(h, 32);
        std::vector<unsigned char> out(static_cast<size_t>(tw) * th * 4, 0);
        for (int y = 0; y < th; ++y) {
            const int y0 = y * h / th;
            const int y1 = std::max(y0 + 1, (y + 1) * h / th);
            for (int x = 0; x < tw; ++x) {
                const int x0 = x * w / tw;
                const int x1 = std::max(x0 + 1, (x + 1) * w / tw);
                int sr = 0, sg = 0, sb = 0, sa = 0, count = 0;
                for (int sy = y0; sy < y1; ++sy) {
                    for (int sx = x0; sx < x1; ++sx) {
                        const size_t k = (static_cast<size_t>(sy) * w + sx) * 4;
                        sr += pixels[k]; sg += pixels[k + 1];
                        sb += pixels[k + 2]; sa += pixels[k + 3];
                        ++count;
                    }
                }
                const unsigned char a = static_cast<unsigned char>(sa / count);
                const size_t k = (static_cast<size_t>(y) * tw + x) * 4;
                out[k]     = static_cast<unsigned char>((monochrome ? 255 : sr / count) * a / 255);
                out[k + 1] = static_cast<unsigned char>((monochrome ? 255 : sg / count) * a / 255);
                out[k + 2] = static_cast<unsigned char>((monochrome ? 255 : sb / count) * a / 255);
                out[k + 3] = a;
            }
        }
        stbi_image_free(pixels);

        UiTexture tex;
        tex.width = tw;
        tex.height = th;
        tex.pixels = std::move(out);
        g_textures.push_back(std::move(tex));
        const Rml::TextureHandle handle = static_cast<Rml::TextureHandle>(g_textures.size());
        g_texture_cache.emplace(source, handle);
        dimensions.x = tw;
        dimensions.y = th;
        return handle;
    }

    Rml::TextureHandle GenerateTexture(Rml::Span<const Rml::byte> source,
                                       Rml::Vector2i dimensions) override
    {
        // Called by the FreeType font engine. The engine prewarms glyphs BEFORE
        // the frame loop; this stores pixels for Zig to upload once.
        UiTexture tex;
        tex.width = dimensions.x;
        tex.height = dimensions.y;
        tex.pixels.assign(source.begin(), source.end());
        g_textures.push_back(std::move(tex));
        return static_cast<Rml::TextureHandle>(g_textures.size());
    }

    void ReleaseTexture(Rml::TextureHandle /*texture*/) override {}

    void EnableScissorRegion(bool enable) override { scissor_enabled_ = enable; }

    void SetScissorRegion(Rml::Rectanglei region) override { scissor_ = region; }

    void BeginFrame(EmberUiContext* ctx) {
        active_ = ctx;
        ctx->draws.clear();
        ctx->frame_vertices.clear();
        // RmlUI assumes the render interface starts each frame with scissoring
        // OFF. Without this reset the last scissor of the PREVIOUS frame (the
        // inspector, rendered last) stayed active and clipped every panel
        // drawn before it — the editor looked like one floating inspector.
        scissor_enabled_ = false;
        scissor_ = Rml::Rectanglei();
    }
    void EndFrame() { active_ = nullptr; }

    void reserve(size_t n) { pool_.resize(n); }

    uint32_t live() const { return live_; }
    uint64_t drawsTotal() const { return draws_total_; }
    uint32_t vertexCount(const EmberUiContext* ctx) const {
        return ctx ? static_cast<uint32_t>(ctx->frame_vertices.size()) : 0;
    }
    const EmberUiVertex* vertexData(const EmberUiContext* ctx) const {
        return ctx && !ctx->frame_vertices.empty() ? ctx->frame_vertices.data() : nullptr;
    }

private:
    std::vector<Geometry> pool_;
    uint32_t live_ = 0;
    uint64_t draws_total_ = 0;
    bool scissor_enabled_ = false;
    Rml::Rectanglei scissor_{};
    Rml::Matrix4f transform_ = Rml::Matrix4f::Identity();
    bool has_transform_ = false;
    EmberUiContext* active_ = nullptr;
};

EmberRenderInterface g_renderer;

} // namespace

namespace {
class EmberEventListener final : public Rml::EventListener {
public:
    EmberEventListener(EmberUiDocId d, EmberUiElementId e,
                       EmberUiEventFn callback, void* user)
        : doc(d), element(e), fn(callback), user_data(user) {}

    void ProcessEvent(Rml::Event& event) override {
        // The typed controller gets the REAL event type and target id, so one
        // handler can serve click / dblclick / change without a second ABI.
        static Rml::String kind;
        static Rml::String detail;
        kind = event.GetType();
        auto* target = event.GetTargetElement();
        detail = target ? target->GetId() : Rml::String();
        if (kind == "click" and !detail.empty()) g_click_queue.push_back(detail);
        if (fn) fn(user_data, doc, element, kind.c_str(), detail.c_str());
    }

private:
    EmberUiDocId doc;
    EmberUiElementId element;
    EmberUiEventFn fn;
    void* user_data;
};
} // namespace

/* ── C ABI ───────────────────────────────────────────────────────────────── */
extern "C" {

extern "C" const char* ember_rmlui_version(void)
{
    static std::string version = Rml::GetVersion();
    return version.c_str();
}

// Allocation layering (spec §3.1): RmlUi allocates on its own C++ heap —
// the vendored version exposes no public custom-allocator hook (only its
// internal stack/robin-hood pools and malloc), and replacing the global
// operator new to count it would conflate RmlUi with every other C++
// subsystem in the process. So RmlUi bytes are deliberately outside the
// Zig tracked allocator: the shell is budgeted by TIME in the editor
// (<= 2 ms overlay, spec §2) and its heap growth surfaces in process RSS.
// "0 allocations in frame" describes the Zig core only; do not "fix"
// RmlUi allocations by routing them through the tracker.
void ember_rmlui_lua_attach(lua_State* L)
{
    Rml::Lua::Options opts;
    opts.replace_print = false;
    Rml::Lua::Initialise(L, opts);
    // RegisterPlugin only runs OnInitialise() inside Rml::Initialise().
    // Install the render interface first so documents can draw.
    Rml::SetRenderInterface(&g_renderer);
    Rml::Initialise();
    // The editor may be launched from a project subdirectory; try the repo
    // paths in order so text is never silently dropped.
    auto load_face = [](const char* file, bool fallback, Rml::Style::FontWeight weight) {
        for (const char* dir : {"libs/fonts/", "../libs/fonts/", "../../libs/fonts/"}) {
            const std::string path = std::string(dir) + file;
            if (Rml::LoadFontFace(path, fallback, weight)) return true;
        }
        return false;
    };
    load_face("Inter-Regular.ttf", true, Rml::Style::FontWeight::Normal);
    // The code view is a monospace surface: JetBrains Mono keeps the gutter,
    // the indentation guides and every column of a table literal aligned.
    // A missing file degrades to Inter (fallback above) instead of blank text.
    load_face("JetBrainsMono-Regular.ttf", false, Rml::Style::FontWeight::Normal);
    load_face("JetBrainsMono-Bold.ttf", false, Rml::Style::FontWeight::Bold);
    g_renderer.reserve(4096);
}

void ember_rmlui_shutdown(void)
{
    Rml::Shutdown();
}

EmberUiContext* ember_rmlui_context_create(EmberUiContextKind kind,
                                        uint32_t width, uint32_t height)
{
    if (width == 0 || height == 0) return nullptr;
    const char* name = kind == EMBER_UI_CONTEXT_EDITOR ? "editor" :
                       (kind == EMBER_UI_CONTEXT_GAME ? "game" : "detached");
    auto* ctx = new EmberUiContext();
    ctx->context = Rml::CreateContext(name, Rml::Vector2i(
        static_cast<int>(width), static_cast<int>(height)));
    if (!ctx->context) { delete ctx; return nullptr; }
    return ctx;
}

void ember_rmlui_context_destroy(EmberUiContext* ctx)
{
    if (!ctx) return;
    if (ctx->context) Rml::RemoveContext(ctx->context->GetName());
    delete ctx;
}

void ember_rmlui_context_size(EmberUiContext* ctx, int32_t* width, int32_t* height)
{
    if (!ctx || !ctx->context) return;
    const Rml::Vector2i size = ctx->context->GetDimensions();
    if (width) *width = size.x;
    if (height) *height = size.y;
}

void ember_rmlui_context_resize(EmberUiContext* ctx, uint32_t width, uint32_t height)
{
    if (ctx && ctx->context && width && height)
        ctx->context->SetDimensions(Rml::Vector2i(
            static_cast<int>(width), static_cast<int>(height)));
}

EmberUiDocId ember_rmlui_load_document(EmberUiContext* ctx, const char* path)
{
    if (!ctx || !ctx->context || !path) return 0;
    Rml::ElementDocument* doc = ctx->context->LoadDocument(path);
    if (!doc) return 0;
    doc->Show();
    auto* wrapper = new EmberUiDocument{ doc };
    const EmberUiDocId id = reinterpret_cast<EmberUiDocId>(wrapper);
    // One document-level listener feeds the curated `ui.rml_click(id)` queue.
    // It does not replace element listeners; it only records the target id.
    static auto noop = [](void*, EmberUiDocId, EmberUiElementId,
                          const char*, const char*) {};
    doc->AddEventListener("click", new EmberEventListener(id, 0, noop, nullptr));
    return id;
}

EmberUiElementId ember_rmlui_create(EmberUiContext* /*ctx*/, EmberUiDocId doc,
                                    const char* tag, const char* id)
{
    if (doc == 0 || !tag || !id) return 0;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::ElementPtr owned = wrapper->doc->CreateElement(tag);
    if (!owned) return 0;
    Rml::Element* raw = owned.get();
    raw->SetAttribute("id", id);
    // A new id exists now: the index must not answer "not found" from before.
    wrapper->by_id.clear();
    auto* box = new EmberUiElement{raw, Rml::String(), std::move(owned)};
    return reinterpret_cast<EmberUiElementId>(box);
}

int ember_rmlui_append(EmberUiContext* /*ctx*/, EmberUiDocId doc,
                       EmberUiElementId parent, EmberUiElementId child)
{
    if (!parent || !child) return 0;
    if (doc != 0) reinterpret_cast<EmberUiDocument*>(doc)->by_id.clear();
    auto* p = reinterpret_cast<EmberUiElement*>(parent);
    auto* c = reinterpret_cast<EmberUiElement*>(child);
    if (!p->element || !c->element) return 0;
    if (!c->owned) {
        // Existing document element: detach it from its current parent so the
        // ElementPtr can be transferred (used for dock-tab reordering).
        if (Rml::Element* old_parent = c->element->GetParentNode())
            c->owned = old_parent->RemoveChild(c->element);
    }
    if (c->owned) {
        p->element->AppendChild(std::move(c->owned));
        c->owned.reset();
    }
    return 1;
}

int ember_rmlui_remove(EmberUiContext* /*ctx*/, EmberUiDocId doc,
                       EmberUiElementId child)
{
    if (!child) return 0;
    // The node (and its descendants) are about to die: drop every cached pointer.
    if (doc != 0) reinterpret_cast<EmberUiDocument*>(doc)->by_id.clear();
    auto* c = reinterpret_cast<EmberUiElement*>(child);
    if (!c->element) return 0;
    if (Rml::Element* parent = c->element->GetParentNode())
        c->owned = parent->RemoveChild(c->element);
    // The handle is single-use: deleting it releases the ElementPtr, which
    // destroys the detached node before RmlUI shuts its element pool down.
    delete c;
    return 1;
}

int ember_rmlui_set_attr(EmberUiContext* /*ctx*/, EmberUiDocId doc,
                         EmberUiElementId el, const char* name, const char* value)
{
    if (!el || !name || !value) return 0;
    auto* box = reinterpret_cast<EmberUiElement*>(el);
    if (!box->element) return 0;
    // `id` is an indexed attribute: any write may move it.
    if (doc != 0) reinterpret_cast<EmberUiDocument*>(doc)->by_id.clear();
    box->element->SetAttribute(name, value);
    return 1;
}

const char* ember_rmlui_element_at(EmberUiContext* ctx, int x, int y)
{
    if (!ctx || !ctx->context) return "";
    Rml::Element* el = ctx->context->GetElementAtPoint(Rml::Vector2f((float)x, (float)y));
    return el ? el->GetId().c_str() : "";
}

EmberUiElementId ember_rmlui_element(EmberUiContext* /*ctx*/, EmberUiDocId doc,
                                      const char* id)
{
    if (doc == 0 || !id) return 0;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* found = elementById(wrapper, id);
    if (!found) return 0;
    return reinterpret_cast<EmberUiElementId>(new EmberUiElement{ found });
}

static std::string g_last_text;

const char* ember_rmlui_get_text(EmberUiContext* /*ctx*/, EmberUiElementId el)
{
    if (el == 0) return nullptr;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    g_last_text = wrapper->element->GetInnerRML().c_str();
    return g_last_text.c_str();
}

static std::string g_last_value;

const char* ember_rmlui_get_value(EmberUiContext* /*ctx*/, EmberUiElementId el)
{
    if (el == 0) return nullptr;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    auto* input = dynamic_cast<Rml::ElementFormControlInput*>(wrapper->element);
    auto* area = dynamic_cast<Rml::ElementFormControlTextArea*>(wrapper->element);
    if (!input and !area) return nullptr;
    g_last_value = input ? input->GetValue().c_str() : area->GetValue().c_str();
    return g_last_value.c_str();
}

void ember_rmlui_set_value(EmberUiContext* /*ctx*/, EmberUiElementId el, const char* value)
{
    if (el == 0 || !value) return;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    auto* input = dynamic_cast<Rml::ElementFormControlInput*>(wrapper->element);
    auto* area = dynamic_cast<Rml::ElementFormControlTextArea*>(wrapper->element);
    if (input) input->SetValue(value);
    if (area) area->SetValue(value);
}

void ember_rmlui_set_text(EmberUiContext* /*ctx*/, EmberUiElementId el,
                          const char* text)
{
    if (el == 0 || !text) return;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    wrapper->element->SetInnerRML(text);
}

void ember_rmlui_set_class(EmberUiContext* /*ctx*/, EmberUiElementId el,
                           const char* cls, int on)
{
    if (el == 0 || !cls) return;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    wrapper->element->SetClass(cls, on != 0);
}

void ember_rmlui_set_style(EmberUiContext* /*ctx*/, EmberUiElementId el,
                           const char* prop, const char* value)
{
    if (el == 0 || !prop || !value) return;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    wrapper->element->SetProperty(prop, value);
}

void ember_rmlui_release(EmberUiElementId el)
{
    if (el == 0) return;
    delete reinterpret_cast<EmberUiElement*>(el);
}

void ember_rmlui_set_visible(EmberUiContext* /*ctx*/, EmberUiElementId el, int visible)
{
    if (el == 0) return;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    if (!visible) {
        if (wrapper->display.empty()) {
            const Rml::Property* prop = wrapper->element->GetProperty("display");
            /* A hidden placeholder (`display: none` in its class) must not
             * teach the restore path that `none` IS its display: the next
             * show would write `none` back and the element could never
             * appear. Fall back to `block`, which is what the show path
             * already assumes when it has no saved value. */
            if (prop) {
                Rml::String shown = prop->ToString();
                if (shown != "none") wrapper->display = shown;
            }
        }
        wrapper->element->SetProperty("display", "none");
    } else {
        wrapper->element->SetProperty("display", wrapper->display.empty() ? "block" : wrapper->display);
    }
}

void ember_rmlui_set_checked(EmberUiContext* /*ctx*/, EmberUiElementId el, int checked)
{
    if (el == 0) return;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    if (checked) wrapper->element->SetAttribute("checked", "checked");
    else wrapper->element->RemoveAttribute("checked");
}

int ember_rmlui_get_checked(EmberUiContext* /*ctx*/, EmberUiElementId el)
{
    if (el == 0) return 0;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    return wrapper->element->HasAttribute("checked") ? 1 : 0;
}

void ember_rmlui_element_box(EmberUiContext* /*ctx*/, EmberUiElementId el,
                             float* x, float* y, float* width, float* height)
{
    if (el == 0) return;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    const Rml::Vector2f offset = wrapper->element->GetAbsoluteOffset(Rml::BoxArea::Border);
    const Rml::Vector2f size = wrapper->element->GetBox().GetSize(Rml::BoxArea::Border);
    if (x) *x = offset.x;
    if (y) *y = offset.y;
    if (width) *width = size.x;
    if (height) *height = size.y;
}

static Rml::String g_last_style;
const char* ember_rmlui_get_style(EmberUiContext* /*ctx*/, EmberUiElementId el,
                                  const char* prop)
{
    if (el == 0 || !prop) return nullptr;
    auto* wrapper = reinterpret_cast<EmberUiElement*>(el);
    const Rml::Property* p = wrapper->element->GetProperty(prop);
    if (!p) return nullptr;
    g_last_style = p->ToString();
    return g_last_style.c_str();
}

void ember_rmlui_set_focus(EmberUiContext* /*ctx*/, EmberUiElementId el)
{
    if (el == 0) return;
    reinterpret_cast<EmberUiElement*>(el)->element->Focus();
}

void ember_rmlui_unload_document(EmberUiContext* ctx, EmberUiDocId id)
{
    if (!id) return;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(id);
    if (ctx && ctx->context && wrapper->doc) wrapper->doc->Close();
    delete wrapper;
}

void ember_rmlui_dispatch_click(EmberUiContext* /*ctx*/, EmberUiDocId doc,
                                const char* element_id)
{
    if (doc == 0 || !element_id) return;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* el = elementById(wrapper, element_id);
    if (el) el->DispatchEvent("click", Rml::Dictionary());
}

static EmberUiElementId findElement(EmberUiDocId doc, const char* id)
{
    if (doc == 0 || !id) return 0;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* el = elementById(wrapper, id);
    return el ? reinterpret_cast<EmberUiElementId>(new EmberUiElement{ el }) : 0;
}

int ember_rmlui_text_by_id(EmberUiContext* /*ctx*/, EmberUiDocId doc, const char* id,
                           const char* text)
{
    if (doc == 0 || !id || !text) return 0;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* el = elementById(wrapper, id);
    if (!el) return 0;
    /* The editor re-derives every row each frame. Writing the same markup
     * again makes RmlUI re-parse it and rebuild its children, which was the
     * single biggest cost of an idle frame. Identical text is a no-op. */
    auto it = wrapper->text.find(id);
    if (it != wrapper->text.end() && it->second == text) {
        ++g_text_skips;
        return 1;
    }
    wrapper->text[id] = text;
    ++g_text_writes;
    // Markup can add or drop children with ids: the index is stale now.
    wrapper->by_id.clear();
    el->SetInnerRML(text);
    return 1;
}

int ember_rmlui_visible_by_id(EmberUiContext* /*ctx*/, EmberUiDocId doc, const char* id,
                              int visible)
{
    if (doc == 0 || !id) return 0;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* el = elementById(wrapper, id);
    if (!el) return 0;
    /* Unlike text, visibility has no cheap read-back that matches what the
     * last call asked for, so it keeps its own one-bit state. */
    const int want = visible ? 1 : 0;
    auto state = wrapper->shown.find(id);
    if (state != wrapper->shown.end() && state->second == want) return 1;
    /* First "show" on an element that is already laid out must not stamp
     * `block` over its own `flex`/`inline-block`: leave the computed display
     * alone unless the element is actually hidden. */
    if (want == 1 && state == wrapper->shown.end()) {
        const Rml::Property* prop = el->GetProperty("display");
        if (prop && prop->ToString() != "none") {
            wrapper->shown[id] = want;
            return 1;
        }
    }
    wrapper->shown[id] = want;
    auto& saved = wrapper->display[id];
    if (!visible) {
        if (saved.empty()) {
            const Rml::Property* prop = el->GetProperty("display");
            /* A placeholder hidden by its class must not teach the restore
             * path that `none` is its display, or it can never appear. */
            if (prop) {
                Rml::String shown = prop->ToString();
                if (shown != "none") saved = shown;
            }
        }
        el->SetProperty("display", "none");
    } else {
        el->SetProperty("display", saved.empty() ? Rml::String("block") : saved);
    }
    return 1;
}

int ember_rmlui_set_scroll_top_by_id(EmberUiContext* /*ctx*/, EmberUiDocId doc, const char* id, float top)
{
    if (doc == 0 || !id) return 0;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* el = elementById(wrapper, id);
    if (!el) return 0;
    el->SetScrollTop(top);
    return 1;
}

float ember_rmlui_scroll_top_by_id(EmberUiContext* /*ctx*/, EmberUiDocId doc, const char* id)
{
    if (doc == 0 || !id) return 0.0f;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* el = elementById(wrapper, id);
    if (!el) return 0.0f;
    return el->GetScrollTop();
}

int ember_rmlui_value_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id, const char* value)
{
    const auto el = findElement(doc, id);
    if (!el) return 0;
    ember_rmlui_set_value(ctx, el, value);
    delete reinterpret_cast<EmberUiElement*>(el);
    return 1;
}

int ember_rmlui_style_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id,
                            const char* prop, const char* value)
{
    const auto el = findElement(doc, id);
    if (!el) return 0;
    ember_rmlui_set_style(ctx, el, prop, value);
    delete reinterpret_cast<EmberUiElement*>(el);
    return 1;
}

int ember_rmlui_class_by_id(EmberUiContext* ctx, EmberUiDocId doc, const char* id,
                            const char* cls, int on)
{
    const auto el = findElement(doc, id);
    if (!el) return 0;
    ember_rmlui_set_class(ctx, el, cls, on);
    delete reinterpret_cast<EmberUiElement*>(el);
    return 1;
}

int ember_rmlui_poll_click(EmberUiContext* /*ctx*/, EmberUiDocId /*doc*/, const char* id)
{
    if (!id) return 0;
    for (auto it = g_click_queue.begin(); it != g_click_queue.end(); ++it) {
        if (*it == id) {
            g_click_queue.erase(it);
            return 1;
        }
    }
    return 0;
}

void ember_rmlui_dispatch_event(EmberUiContext* /*ctx*/, EmberUiDocId doc,
                                const char* element_id, const char* kind)
{
    if (doc == 0 || !element_id || !kind) return;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* el = elementById(wrapper, element_id);
    if (el) el->DispatchEvent(kind, Rml::Dictionary());
}

void ember_rmlui_on(EmberUiContext* /*ctx*/, EmberUiDocId doc,
                    const char* element_id, const char* kind,
                    EmberUiEventFn fn, void* user)
{
    if (doc == 0 || !element_id || !kind || !fn) return;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(doc);
    Rml::Element* el = elementById(wrapper, element_id);
    if (!el) return;
    // Listeners live for the session; freed with Rml::Shutdown at exit.
    auto* listener = new EmberEventListener(
        doc, reinterpret_cast<EmberUiElementId>(el), fn, user);
    el->AddEventListener(kind, listener);
}

void ember_rmlui_show(EmberUiContext* /*ctx*/, EmberUiDocId id, int shown)
{
    if (!id) return;
    auto* wrapper = reinterpret_cast<EmberUiDocument*>(id);
    if (shown) wrapper->doc->Show(); else wrapper->doc->Hide();
}

void ember_rmlui_input_mouse_move(EmberUiContext* ctx, int x, int y, int mods)
{
    if (!ctx || !ctx->context) return;
    ctx->context->ProcessMouseMove(x, y, mods);
}

void ember_rmlui_input_mouse_button(EmberUiContext* ctx, int button, int down, int mods)
{
    if (!ctx || !ctx->context) return;
    if (down) ctx->context->ProcessMouseButtonDown(button, mods);
    else ctx->context->ProcessMouseButtonUp(button, mods);
}

void ember_rmlui_input_wheel(EmberUiContext* ctx, float dx, float dy, int mods)
{
    if (!ctx || !ctx->context) return;
    ctx->context->ProcessMouseWheel(Rml::Vector2f(dx, dy), mods);
}

void ember_rmlui_input_key(EmberUiContext* ctx, int glfw_key, int down, int mods)
{
    if (!ctx || !ctx->context) return;
    const Rml::Input::KeyIdentifier key = convertKey(glfw_key);
    if (key == Rml::Input::KI_UNKNOWN) return;
    if (down) ctx->context->ProcessKeyDown(key, mods);
    else ctx->context->ProcessKeyUp(key, mods);
}

void ember_rmlui_input_text(EmberUiContext* ctx, const char* utf8)
{
    if (!ctx || !ctx->context || !utf8 || !*utf8) return;
    ctx->context->ProcessTextInput(Rml::String(utf8));
}

int ember_rmlui_pointer_over_ui(EmberUiContext* ctx)
{
    return ctx && ctx->context && ctx->context->IsMouseInteracting() ? 1 : 0;
}

int ember_rmlui_keyboard_captured(EmberUiContext* ctx)
{
    return ctx && ctx->context && ctx->context->GetFocusElement() ? 1 : 0;
}

void ember_rmlui_clear_focus(EmberUiContext* ctx)
{
    if (!ctx || !ctx->context) return;
    if (Rml::Element* el = ctx->context->GetFocusElement()) el->Blur();
}

void ember_rmlui_focus_id(EmberUiContext* ctx, char* out, int capacity)
{
    if (!out || capacity <= 0) return;
    out[0] = '\0';
    if (!ctx || !ctx->context) return;
    Rml::Element* el = ctx->context->GetFocusElement();
    if (!el) return;
    const Rml::String& id = el->GetId();
    const size_t n = std::min(id.size(), static_cast<size_t>(capacity - 1));
    std::memcpy(out, id.data(), n);
    out[n] = '\0';
}

void ember_rmlui_update(EmberUiContext* ctx, float dt_seconds)
{
    if (ctx && ctx->context) ctx->context->Update();
    (void)dt_seconds;
}

void ember_rmlui_render(EmberUiContext* ctx)
{
    if (!ctx || !ctx->context) return;
    g_renderer.BeginFrame(ctx);
    ctx->context->Render();
    g_renderer.EndFrame();
}

uint32_t ember_rmlui_draw_count(EmberUiContext* ctx)
{
    return ctx ? static_cast<uint32_t>(ctx->draws.size()) : 0;
}

const EmberUiDrawCmd* ember_rmlui_draw_data(EmberUiContext* ctx)
{
    return ctx && !ctx->draws.empty() ? ctx->draws.data() : nullptr;
}

uint64_t ember_rmlui_allocs_in_frame(EmberUiContext* /*ctx*/)
{
    // Pool accounting comes in the custom-allocator phase; honest zero until
    // the arenas exist (the pool is reserved at init, never in a frame).
    return 0;
}

uint32_t ember_rmlui_gpu_creates_in_frame(EmberUiContext* /*ctx*/)
{
    return 0; // no GPU calls at all yet
}

uint32_t ember_rmlui_draw_calls(EmberUiContext* ctx)
{
    return ember_rmlui_draw_count(ctx);
}

uint32_t ember_rmlui_vertex_count(EmberUiContext* ctx)
{
    return g_renderer.vertexCount(ctx);
}

const EmberUiVertex* ember_rmlui_vertex_data(EmberUiContext* ctx)
{
    return g_renderer.vertexData(ctx);
}

void ember_rmlui_prewarm(EmberUiContext* ctx)
{
    if (!ctx || !ctx->context) return;
    // Force layout/glyph rasterisation while textures can still be registered.
    // RenderGeometry needs an active frame context; start/end one here.
    g_renderer.BeginFrame(ctx);
    ctx->context->Update();
    ctx->context->Render();
    g_renderer.EndFrame();
}

uint32_t ember_rmlui_texture_count(void)
{
    return static_cast<uint32_t>(g_textures.size());
}

const Rml::byte* ember_rmlui_texture_pixels(uint32_t id, int32_t* width, int32_t* height)
{
    if (id == 0 || id > g_textures.size()) return nullptr;
    const auto& tex = g_textures[id - 1];
    if (width) *width = tex.width;
    if (height) *height = tex.height;
    return tex.pixels.empty() ? nullptr : tex.pixels.data();
}

} // extern "C"
