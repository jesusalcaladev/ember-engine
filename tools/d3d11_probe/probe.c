/* D3D11 smoke probe: sokol_gfx (SOKOL_D3D11) + shdc-generated shader descs
 * (quad + sprite_textured MRT), rendered to a real swapchain under Wine,
 * read back via a staging texture. Prints pixel evidence and exits.
 * Build: zig build probe-d3d11   Run: wine zig-out/probe-d3d11.exe
 */
#define SOKOL_D3D11
#define SOKOL_IMPL
#include "sokol_gfx.h"

#include <windows.h>
#include <d3d11.h>
#include <dxgi.h>
#include <stdio.h>
#include <string.h>

extern const sg_shader_desc* ember_quad_desc(void);
extern const sg_shader_desc* ember_sprite_desc(void);
/* generated params structs (mirror of the headers, see shaders_gen) */
typedef struct { float mvp[16]; } params_t;
typedef struct { float vp[16]; } vs_params_t;
typedef struct { float texel[2]; float _inverse[2]; float pad[2]; unsigned char _pad_24[8]; } fs_params_t;
#define UB_vs_params (0)
#define UB_fs_params (1)
#define UB_params (0)
#define VIEW_atlas_tex (0)
#define VIEW_atlas_normal_tex (1)
#define SMP_atlas_tex_smp (0)
#define SMP_atlas_normal_tex_smp (1)
#define ATTR_quad_i_pos (0)
#define ATTR_quad_i_color (1)
#define ATTR_sprite_textured_i_pos (0)
#define ATTR_sprite_textured_i_half (1)
#define ATTR_sprite_textured_i_uv (2)
#define ATTR_sprite_textured_i_color (3)
#define ATTR_sprite_textured_i_packed (4)
#define ATTR_sprite_textured_i_rot (5)

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "gdi32.lib")

static void slog_(const char* tag, uint32_t level, uint32_t item, const char* msg, uint32_t line, const char* file, void* ud) {
    (void)tag; (void)line; (void)file; (void)ud;
    if (level <= 2) printf("[sokol lvl%u item%u] %s\n", level, item, msg ? msg : "?");
}

static LRESULT CALLBACK wndproc(HWND w, UINT m, WPARAM wp, LPARAM lp) {
    if (m == WM_DESTROY) { PostQuitMessage(0); return 0; }
    return DefWindowProcW(w, m, wp, lp);
}

int main(void) {
    /* --- Win32 window + D3D11 device/swapchain (manual environment) --- */
    HINSTANCE hinst = GetModuleHandleW(NULL);
    WNDCLASSW wc = {0};
    wc.lpfnWndProc = wndproc;
    wc.hInstance = hinst;
    wc.lpszClassName = L"SokolProbe";
    RegisterClassW(&wc);
    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"sokol d3d11 probe", WS_OVERLAPPEDWINDOW,
                                100, 100, 320, 240, NULL, NULL, hinst, NULL);
    if (!hwnd) { printf("window failed %lu\n", GetLastError()); return 1; }
    ShowWindow(hwnd, SW_SHOW);

    ID3D11Device* device = NULL;
    ID3D11DeviceContext* context = NULL;
    D3D_FEATURE_LEVEL fl;
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0,
                                   D3D11_SDK_VERSION, &device, &fl, &context);
    if (FAILED(hr)) {
        printf("D3D11CreateDevice HARDWARE failed 0x%lx, trying WARP\n", hr);
        hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_WARP, NULL, 0, NULL, 0,
                               D3D11_SDK_VERSION, &device, &fl, &context);
    }
    if (FAILED(hr)) { printf("D3D11CreateDevice failed 0x%lx\n", hr); return 2; }
    printf("device ok, feature level 0x%x\n", fl);

    IDXGIDevice* dxgi_dev = NULL;
    device->lpVtbl->QueryInterface(device, &IID_IDXGIDevice, (void**)&dxgi_dev);
    IDXGIAdapter* adapter = NULL;
    dxgi_dev->lpVtbl->GetAdapter(dxgi_dev, &adapter);
    IDXGIFactory* factory = NULL;
    adapter->lpVtbl->GetParent(adapter, &IID_IDXGIFactory, (void**)&factory);
    DXGI_SWAP_CHAIN_DESC scd = {0};
    scd.BufferDesc.Width = 320;
    scd.BufferDesc.Height = 240;
    scd.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    scd.SampleDesc.Count = 1;
    scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    scd.BufferCount = 1;
    scd.OutputWindow = hwnd;
    scd.Windowed = TRUE;
    scd.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
    IDXGISwapChain* swapchain = NULL;
    hr = factory->lpVtbl->CreateSwapChain(factory, (IUnknown*)device, &scd, &swapchain);
    if (FAILED(hr)) { printf("CreateSwapChain failed 0x%lx\n", hr); return 3; }
    ID3D11Texture2D* backbuf = NULL;
    swapchain->lpVtbl->GetBuffer(swapchain, 0, &IID_ID3D11Texture2D, (void**)&backbuf);
    ID3D11RenderTargetView* rtv = NULL;
    device->lpVtbl->CreateRenderTargetView(device, (ID3D11Resource*)backbuf, NULL, &rtv);
    D3D11_TEXTURE2D_DESC dd = {0};
    dd.Width = 320; dd.Height = 240; dd.MipLevels = 1; dd.ArraySize = 1;
    dd.Format = DXGI_FORMAT_D24_UNORM_S8_UINT; dd.SampleDesc.Count = 1;
    dd.Usage = D3D11_USAGE_DEFAULT; dd.BindFlags = D3D11_BIND_DEPTH_STENCIL;
    ID3D11Texture2D* depthtex = NULL;
    device->lpVtbl->CreateTexture2D(device, &dd, NULL, &depthtex);
    ID3D11DepthStencilView* dsv = NULL;
    device->lpVtbl->CreateDepthStencilView(device, (ID3D11Resource*)depthtex, NULL, &dsv);

    /* --- sokol setup with the manual D3D11 environment --- */
    sg_setup(&(sg_desc){
        .environment = {
            .d3d11 = { .device = device, .device_context = context },
        },
        .logger = { .func = slog_ },
    });
    printf("sokol backend=%d (D3D11=%d), compute=%d\n", (int)sg_query_backend(), (int)SG_BACKEND_D3D11, (int)sg_query_features().compute);

    /* --- generated quad pipeline --- */
    sg_shader quad_shd = sg_make_shader(ember_quad_desc());
    printf("quad shader state=%d (VALID=%d)\n", (int)sg_query_shader_state(quad_shd), (int)SG_RESOURCESTATE_VALID);
    sg_pipeline quad_pip = sg_make_pipeline(&(sg_pipeline_desc){
        .shader = quad_shd,
        .index_type = SG_INDEXTYPE_UINT16,
        .layout = {
            .buffers = { [0] = { .stride = 24, .step_func = SG_VERTEXSTEP_PER_VERTEX } },
            .attrs = {
                [ATTR_quad_i_pos] = { .format = SG_VERTEXFORMAT_FLOAT2, .offset = 0, .buffer_index = 0 },
                [ATTR_quad_i_color] = { .format = SG_VERTEXFORMAT_FLOAT4, .offset = 8, .buffer_index = 0 },
            },
        },
        .depth = { .pixel_format = SG_PIXELFORMAT_DEPTH_STENCIL, .compare = SG_COMPAREFUNC_ALWAYS },
        .label = "probe.quad",
    });
    printf("quad pipeline state=%d\n", (int)sg_query_pipeline_state(quad_pip));

    /* quad verts: pos2+color4, engine order */
    static const float verts[] = {
        -0.5f,-0.5f, 1,0,0,1,
         0.5f,-0.5f, 0,1,0,1,
         0.5f, 0.5f, 0,0,1,1,
        -0.5f, 0.5f, 1,1,0,1,
    };
    static const unsigned short idx[] = { 0,1,2, 0,2,3 };
    sg_buffer vb = sg_make_buffer(&(sg_buffer_desc){ .data = { .ptr = verts, .size = sizeof(verts) } });
    sg_buffer ib = sg_make_buffer(&(sg_buffer_desc){ .usage.index_buffer = true, .data = { .ptr = idx, .size = sizeof(idx) } });

    /* --- generated sprite pipeline (MRT) --- */
    sg_shader spr_shd = sg_make_shader(ember_sprite_desc());
    printf("sprite shader state=%d\n", (int)sg_query_shader_state(spr_shd));
    /* instance record mirrors render.SpriteInstance (36 bytes) */
    unsigned char inst[36];
    memset(inst, 0, sizeof(inst));
    float pos[2] = { 0.0f, 0.0f }, half[2] = { 0.4f, 0.4f };
    unsigned short uv[4] = { 0, 0, 65535, 65535 };
    unsigned char tint[4] = { 255, 255, 255, 255 };
    memcpy(inst + 0, pos, 8); memcpy(inst + 8, half, 8); memcpy(inst + 16, uv, 8); memcpy(inst + 24, tint, 4);
    inst[28] = 0; inst[29] = 0; inst[30] = 0; inst[31] = 128;
    float zero_f = 0.0f; memcpy(inst + 32, &zero_f, 4);

    sg_buffer instbuf = sg_make_buffer(&(sg_buffer_desc){
        .usage = { .vertex_buffer = true, .write_transient = true },
        .size = sizeof(inst),
    });
    sg_pipeline spr_pip = sg_make_pipeline(&(sg_pipeline_desc){
        .shader = spr_shd,
        .primitive_type = SG_PRIMITIVETYPE_TRIANGLE_STRIP,
        .color_count = 3,
        .colors = {
            [0] = { .pixel_format = SG_PIXELFORMAT_RGBA8, .blend = { .enabled = true, .src_factor_rgb = SG_BLENDFACTOR_SRC_ALPHA, .dst_factor_rgb = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA, .src_factor_alpha = SG_BLENDFACTOR_ONE, .dst_factor_alpha = SG_BLENDFACTOR_ONE_MINUS_SRC_ALPHA } },
            [1] = { .pixel_format = SG_PIXELFORMAT_R8 },
            [2] = { .pixel_format = SG_PIXELFORMAT_RGBA8 },
        },
        .layout = {
            .buffers = { [0] = { .stride = 36, .step_func = SG_VERTEXSTEP_PER_INSTANCE } },
            .attrs = {
                [ATTR_sprite_textured_i_pos] = { .format = SG_VERTEXFORMAT_FLOAT2, .offset = 0, .buffer_index = 0 },
                [ATTR_sprite_textured_i_half] = { .format = SG_VERTEXFORMAT_FLOAT2, .offset = 8, .buffer_index = 0 },
                [ATTR_sprite_textured_i_uv] = { .format = SG_VERTEXFORMAT_USHORT4N, .offset = 16, .buffer_index = 0 },
                [ATTR_sprite_textured_i_color] = { .format = SG_VERTEXFORMAT_UBYTE4N, .offset = 24, .buffer_index = 0 },
                [ATTR_sprite_textured_i_packed] = { .format = SG_VERTEXFORMAT_UBYTE4, .offset = 28, .buffer_index = 0 },
                [ATTR_sprite_textured_i_rot] = { .format = SG_VERTEXFORMAT_FLOAT, .offset = 32, .buffer_index = 0 },
            },
        },
        .depth = { .pixel_format = SG_PIXELFORMAT_NONE, .compare = SG_COMPAREFUNC_ALWAYS },
        .label = "probe.sprite",
    });
    printf("sprite pipeline state=%d\n", (int)sg_query_pipeline_state(spr_pip));

    /* offscreen MRT targets */
    sg_image imgs[3];
    sg_view atts[3];
    const sg_pixel_format fmts[3] = { SG_PIXELFORMAT_RGBA8, SG_PIXELFORMAT_R8, SG_PIXELFORMAT_RGBA8 };
    const char* names[3] = { "probe.color", "probe.layer", "probe.normal" };
    for (int i = 0; i < 3; i++) {
        imgs[i] = sg_make_image(&(sg_image_desc){
            .width = 320, .height = 240, .pixel_format = fmts[i],
            .usage = { .color_attachment = true }, .label = names[i],
        });
        sg_view_desc vd = {0};
        vd.color_attachment.image = imgs[i];
        atts[i] = sg_make_view(&vd);
    }
    unsigned char white_px[4] = { 255, 255, 255, 255 };
    unsigned char flat_px[4] = { 128, 128, 255, 0 };
    sg_image white = sg_make_image(&(sg_image_desc){ .width = 1, .height = 1, .pixel_format = SG_PIXELFORMAT_RGBA8, .data = { .ptr = white_px, .size = 4 } });
    sg_image flatn = sg_make_image(&(sg_image_desc){ .width = 1, .height = 1, .pixel_format = SG_PIXELFORMAT_RGBA8, .data = { .ptr = flat_px, .size = 4 } });
    sg_view white_v = sg_make_view(&(sg_view_desc){ .texture = { .image = white } });
    sg_view flat_v = sg_make_view(&(sg_view_desc){ .texture = { .image = flatn } });
    sg_sampler smp = sg_make_sampler(&(sg_sampler_desc){ .min_filter = SG_FILTER_LINEAR, .mag_filter = SG_FILTER_LINEAR });

    /* --- frame: sprite MRT pass, then quad to swapchain --- */
    sg_write_buffer_transient(&(sg_write_buffer_desc){
        .src = { .data = { .ptr = inst, .size = sizeof(inst) } },
        .dst = { .buffer = instbuf },
    });
    sg_begin_pass(&(sg_pass){
        .attachments = { .colors = { atts[0], atts[1], atts[2] } },
        .action.colors[0] = { .load_action = SG_LOADACTION_CLEAR, .clear_value = { 0.05f, 0.05f, 0.1f, 1 } },
        .action.colors[1] = { .load_action = SG_LOADACTION_CLEAR, .clear_value = { 1, 0, 0, 1 } },
        .action.colors[2] = { .load_action = SG_LOADACTION_CLEAR, .clear_value = { 0.5f, 0.5f, 0, 0 } },
        .label = "probe.scene",
    });
    sg_apply_pipeline(spr_pip);
    {
        vs_params_t vp = {0};
        vp.vp[0] = 1; vp.vp[5] = 1; vp.vp[10] = 1; vp.vp[15] = 1;
        sg_apply_uniforms(UB_vs_params, &((sg_range){ .ptr = &vp, .size = sizeof(vp) }));
        fs_params_t fp = {0};
        fp.texel[0] = 1.0f / 320.0f; fp.texel[1] = 1.0f / 240.0f;
        fp._inverse[0] = 320.0f; fp._inverse[1] = 240.0f;
        sg_apply_uniforms(UB_fs_params, &((sg_range){ .ptr = &fp, .size = sizeof(fp) }));
    }
    sg_apply_bindings(&(sg_bindings){
        .vertex_buffers = { [0] = instbuf },
        .views = { [VIEW_atlas_tex] = white_v, [VIEW_atlas_normal_tex] = flat_v },
        .samplers = { [SMP_atlas_tex_smp] = smp, [SMP_atlas_normal_tex_smp] = smp },
    });
    sg_draw(0, 4, 1);
    sg_end_pass();

    sg_begin_pass(&(sg_pass){
        .swapchain = { .width = 320, .height = 240, .sample_count = 1, .d3d11 = { .render_view = rtv, .depth_stencil_view = dsv } },
        .action.colors[0] = { .load_action = SG_LOADACTION_CLEAR, .clear_value = { 0.02f, 0.02f, 0.04f, 1 } },
        .label = "probe.swap",
    });
    sg_apply_pipeline(quad_pip);
    {
        params_t up = {0};
        up.mvp[0] = 1; up.mvp[5] = 1; up.mvp[10] = 1; up.mvp[15] = 1;
        sg_apply_uniforms(UB_params, &((sg_range){ .ptr = &up, .size = sizeof(up) }));
    }
    sg_apply_bindings(&(sg_bindings){ .vertex_buffers = { [0] = vb }, .index_buffer = ib });
    sg_draw(0, 6, 1);
    sg_end_pass();
    sg_commit();

    /* readback BEFORE Present (DISCARD swap effect drops the buffer) */
    D3D11_TEXTURE2D_DESC bd;
    backbuf->lpVtbl->GetDesc(backbuf, &bd);
    D3D11_TEXTURE2D_DESC sd_ = bd;
    sd_.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    sd_.Usage = D3D11_USAGE_STAGING;
    sd_.BindFlags = 0;
    sd_.MiscFlags = 0;
    ID3D11Texture2D* staging = NULL;
    device->lpVtbl->CreateTexture2D(device, &sd_, NULL, &staging);
    context->lpVtbl->CopyResource(context, (ID3D11Resource*)staging, (ID3D11Resource*)backbuf);
    D3D11_MAPPED_SUBRESOURCE map;
    hr = context->lpVtbl->Map(context, (ID3D11Resource*)staging, 0, D3D11_MAP_READ, 0, &map);
    if (FAILED(hr)) { printf("Map failed 0x%lx\n", hr); return 4; }
    int nonzero = 0, center_nonbg = 0;
    unsigned char* rows = (unsigned char*)map.pData;
    for (UINT y = 0; y < bd.Height; y++) {
        unsigned char* row = rows + y * map.RowPitch;
        for (UINT x = 0; x < bd.Width; x++) {
            unsigned char* px = row + x * 4;
            if (px[0] > 40 || px[1] > 40 || px[2] > 40) nonzero++;
            if (x > 140 && x < 180 && y > 100 && y < 140 && (px[0] > 40 || px[1] > 40)) center_nonbg++;
        }
    }
    context->lpVtbl->Unmap(context, (ID3D11Resource*)staging, 0);
    swapchain->lpVtbl->Present(swapchain, 0, 0);
    printf("READBACK nonzero=%d center_nonbg=%d of %d px\n", nonzero, center_nonbg, bd.Width * bd.Height);
    printf(nonzero > 1000 && center_nonbg > 100 ? "D3D11 PROBE OK\n" : "D3D11 PROBE FAIL (nothing drawn)\n");

    sg_shutdown();
    return (nonzero > 1000 && center_nonbg > 100) ? 0 : 5;
}
