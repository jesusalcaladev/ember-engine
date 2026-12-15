/* Generated wrapper for smaa_blend: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/smaa_blend.h"

const sg_shader_desc* ember_desc_smaa_blend(void) { return smaa_blend_shader_desc(sg_query_backend()); }

uint32_t ember_pack_smaa_blend(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        fs_params_t s;
        memset(&s, 0, sizeof(s));
        memcpy(s.texel, in + 0, sizeof(float) * 2);
        memcpy(s._inverse, in + 2, sizeof(float) * 2);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
