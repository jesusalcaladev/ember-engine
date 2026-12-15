/* Generated wrapper for light: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/light.h"

const sg_shader_desc* ember_desc_light(void) { return light_shader_desc(sg_query_backend()); }

uint32_t ember_pack_light(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        vs_params_t s;
        memset(&s, 0, sizeof(s));
        memcpy(s.vp, in + 0, sizeof(float) * 16);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    else if (slot == 1) {
        fs_params_t s;
        memset(&s, 0, sizeof(s));
        memcpy(s.screen, in + 16, sizeof(float) * 2);
        memcpy(s.inv_screen, in + 18, sizeof(float) * 2);
        memcpy(s.ambient, in + 20, sizeof(float) * 4);
        memcpy(s.mask_rect, in + 24, sizeof(float) * 4);
        memcpy(s.surface, in + 28, sizeof(float) * 4);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
