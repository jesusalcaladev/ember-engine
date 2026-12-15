/* D3D11 device + DXGI swapchain ownership for the sokol D3D11 backend.
 *
 * sokol_gfx's D3D11 backend is bring-your-own-device: sg_setup needs a
 * live ID3D11Device/Context in the environment, and swapchain passes need
 * RTV/DSV views the app created from its own DXGI swapchain. This TU owns
 * that lifecycle behind four C functions the Zig backend calls; it is only
 * compiled into the d3d11 build variant (see build.zig -Dsokol-backend).
 */
#if defined(_WIN32)

#include <d3d11.h>
#include <dxgi.h>
#include <stddef.h>

typedef struct EmberSwap {
    IDXGISwapChain* chain;
    ID3D11RenderTargetView* rtv;
    ID3D11DepthStencilView* dsv;
    ID3D11Device* device;
} EmberSwap;

/* Create device+context (hardware, WARP fallback). Returns 1 on success. */
int ember_d3d11_create_device(void** device_out, void** context_out)
{
    ID3D11Device* device = NULL;
    ID3D11DeviceContext* context = NULL;
    D3D_FEATURE_LEVEL level;
    HRESULT hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0,
                                   D3D11_SDK_VERSION, &device, &level, &context);
    if (FAILED(hr)) {
        hr = D3D11CreateDevice(NULL, D3D_DRIVER_TYPE_WARP, NULL, 0, NULL, 0,
                               D3D11_SDK_VERSION, &device, &level, &context);
    }
    if (FAILED(hr)) return 0;
    *device_out = device;
    *context_out = context;
    return 1;
}

static int make_views(EmberSwap* sw, int width, int height)
{
    ID3D11Texture2D* back = NULL;
    HRESULT hr = sw->chain->lpVtbl->GetBuffer(sw->chain, 0, &IID_ID3D11Texture2D, (void**)&back);
    if (FAILED(hr)) return 0;
    hr = sw->device->lpVtbl->CreateRenderTargetView(sw->device, (ID3D11Resource*)back, NULL, &sw->rtv);
    back->lpVtbl->Release(back);
    if (FAILED(hr)) return 0;

    D3D11_TEXTURE2D_DESC dd;
    memset(&dd, 0, sizeof(dd));
    dd.Width = (UINT)width;
    dd.Height = (UINT)height;
    dd.MipLevels = 1;
    dd.ArraySize = 1;
    dd.Format = DXGI_FORMAT_D24_UNORM_S8_UINT;
    dd.SampleDesc.Count = 1;
    dd.Usage = D3D11_USAGE_DEFAULT;
    dd.BindFlags = D3D11_BIND_DEPTH_STENCIL;
    ID3D11Texture2D* depth = NULL;
    hr = sw->device->lpVtbl->CreateTexture2D(sw->device, &dd, NULL, &depth);
    if (FAILED(hr)) return 0;
    hr = sw->device->lpVtbl->CreateDepthStencilView(sw->device, (ID3D11Resource*)depth, NULL, &sw->dsv);
    depth->lpVtbl->Release(depth);
    return !FAILED(hr);
}

/* Create the swapchain over an HWND. Returns an opaque handle or NULL. */
void* ember_d3d11_swapchain_create(void* hwnd, void* device, int width, int height)
{
    EmberSwap* sw = (EmberSwap*)calloc(1, sizeof(EmberSwap));
    if (!sw) return NULL;
    sw->device = (ID3D11Device*)device;

    IDXGIDevice* dxgi_dev = NULL;
    if (FAILED(sw->device->lpVtbl->QueryInterface(sw->device, &IID_IDXGIDevice, (void**)&dxgi_dev))) { free(sw); return NULL; }
    IDXGIAdapter* adapter = NULL;
    dxgi_dev->lpVtbl->GetAdapter(dxgi_dev, &adapter);
    dxgi_dev->lpVtbl->Release(dxgi_dev);
    IDXGIFactory* factory = NULL;
    adapter->lpVtbl->GetParent(adapter, &IID_IDXGIFactory, (void**)&factory);
    adapter->lpVtbl->Release(adapter);
    if (!factory) { free(sw); return NULL; }

    DXGI_SWAP_CHAIN_DESC scd;
    memset(&scd, 0, sizeof(scd));
    scd.BufferDesc.Width = (UINT)width;
    scd.BufferDesc.Height = (UINT)height;
    scd.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    scd.SampleDesc.Count = 1;
    scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    scd.BufferCount = 1;
    scd.OutputWindow = (HWND)hwnd;
    scd.Windowed = TRUE;
    scd.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
    HRESULT hr = factory->lpVtbl->CreateSwapChain(factory, (IUnknown*)device, &scd, &sw->chain);
    factory->lpVtbl->Release(factory);
    if (FAILED(hr) || !make_views(sw, width, height)) { free(sw); return NULL; }
    return sw;
}

void ember_d3d11_swapchain_views(void* handle, void** rtv_out, void** dsv_out)
{
    EmberSwap* sw = (EmberSwap*)handle;
    *rtv_out = sw ? sw->rtv : NULL;
    *dsv_out = sw ? sw->dsv : NULL;
}

void ember_d3d11_swapchain_resize(void* handle, int width, int height)
{
    EmberSwap* sw = (EmberSwap*)handle;
    if (!sw || !sw->chain) return;
    if (sw->rtv) { sw->rtv->lpVtbl->Release(sw->rtv); sw->rtv = NULL; }
    if (sw->dsv) { sw->dsv->lpVtbl->Release(sw->dsv); sw->dsv = NULL; }
    sw->chain->lpVtbl->ResizeBuffers(sw->chain, 1, (UINT)width, (UINT)height, DXGI_FORMAT_R8G8B8A8_UNORM, 0);
    make_views(sw, width, height);
}

void ember_d3d11_swapchain_present(void* handle)
{
    EmberSwap* sw = (EmberSwap*)handle;
    if (sw && sw->chain) sw->chain->lpVtbl->Present(sw->chain, 0, 0);
}

/* Frame capture readback: copy the current backbuffer (BEFORE Present —
 * DISCARD swap effects drop it) into a staging texture and Map it out as
 * tightly packed RGBA8, top-down rows. Returns 1 on success. */
int ember_d3d11_capture(void* handle, void* device_, void* context_, unsigned char* out_rgba, int width, int height)
{
    EmberSwap* sw = (EmberSwap*)handle;
    ID3D11Device* device = (ID3D11Device*)device_;
    ID3D11DeviceContext* context = (ID3D11DeviceContext*)context_;
    if (!sw || !sw->chain || !device || !context || !out_rgba || width <= 0 || height <= 0) return 0;

    ID3D11Texture2D* back = NULL;
    if (FAILED(sw->chain->lpVtbl->GetBuffer(sw->chain, 0, &IID_ID3D11Texture2D, (void**)&back))) return 0;
    D3D11_TEXTURE2D_DESC desc;
    back->lpVtbl->GetDesc(back, &desc);
    if ((int)desc.Width != width || (int)desc.Height != height) { back->lpVtbl->Release(back); return 0; }

    D3D11_TEXTURE2D_DESC sd = desc;
    sd.Usage = D3D11_USAGE_STAGING;
    sd.BindFlags = 0;
    sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    sd.MiscFlags = 0;
    ID3D11Texture2D* staging = NULL;
    HRESULT hr = device->lpVtbl->CreateTexture2D(device, &sd, NULL, &staging);
    if (FAILED(hr)) { back->lpVtbl->Release(back); return 0; }
    context->lpVtbl->CopyResource(context, (ID3D11Resource*)staging, (ID3D11Resource*)back);
    back->lpVtbl->Release(back);

    D3D11_MAPPED_SUBRESOURCE map;
    hr = context->lpVtbl->Map(context, (ID3D11Resource*)staging, 0, D3D11_MAP_READ, 0, &map);
    if (FAILED(hr)) { staging->lpVtbl->Release(staging); return 0; }
    const unsigned char* rows = (const unsigned char*)map.pData;
    const size_t row_bytes = (size_t)width * 4;
    for (int y = 0; y < height; y++) {
        memcpy(out_rgba + (size_t)y * row_bytes, rows + (size_t)y * map.RowPitch, row_bytes);
    }
    context->lpVtbl->Unmap(context, (ID3D11Resource*)staging, 0);
    staging->lpVtbl->Release(staging);
    return 1;
}

void ember_d3d11_swapchain_destroy(void* handle)
{
    EmberSwap* sw = (EmberSwap*)handle;
    if (!sw) return;
    if (sw->rtv) sw->rtv->lpVtbl->Release(sw->rtv);
    if (sw->dsv) sw->dsv->lpVtbl->Release(sw->dsv);
    if (sw->chain) sw->chain->lpVtbl->Release(sw->chain);
    free(sw);
}

#else
/* Non-Windows: never compiled into the GL build (guarded in build.zig). */
int ember_d3d11_create_device(void** a, void** b) { (void)a; (void)b; return 0; }
void* ember_d3d11_swapchain_create(void* a, void* b, int c, int d) { (void)a; (void)b; (void)c; (void)d; return NULL; }
void ember_d3d11_swapchain_views(void* a, void** b, void** c) { (void)a; (void)b; (void)c; }
void ember_d3d11_swapchain_resize(void* a, int b, int c) { (void)a; (void)b; (void)c; }
void ember_d3d11_swapchain_present(void* a) { (void)a; }
void ember_d3d11_swapchain_destroy(void* a) { (void)a; }
int ember_d3d11_capture(void* a, void* b, void* c, unsigned char* d, int e, int f) { (void)a; (void)b; (void)c; (void)d; (void)e; (void)f; return 0; }
#endif
