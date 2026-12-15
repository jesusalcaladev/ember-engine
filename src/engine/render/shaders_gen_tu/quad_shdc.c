/* Generated wrapper for quad_shdc: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/quad_shdc.h"

const sg_shader_desc* ember_desc_quad_shdc(void) { return quad_shader_desc(sg_query_backend()); }

uint32_t ember_pack_quad_shdc(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        params_t s;
        memset(&s, 0, sizeof(s));
        memcpy(s.mvp, in + 0, sizeof(float) * 16);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
