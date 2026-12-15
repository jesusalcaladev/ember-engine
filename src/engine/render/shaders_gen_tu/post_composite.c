/* Generated wrapper for post_composite: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/post_composite.h"

const sg_shader_desc* ember_desc_post_composite(void) { return post_composite_shader_desc(sg_query_backend()); }

uint32_t ember_pack_post_composite(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        fs_params_t s;
        memset(&s, 0, sizeof(s));
        s.exposure = in[6];
        memcpy(s.fog, in + 8, sizeof(float) * 2);
        memcpy(s.fog_color, in + 12, sizeof(float) * 4);
        memcpy(s.flags, in + 16, sizeof(float) * 4);
        memcpy(s.grade, in + 22, sizeof(float) * 2);
        memcpy(s.fade, in + 24, sizeof(float) * 4);
        memcpy(s.tint, in + 28, sizeof(float) * 4);
        memcpy(s.tint_mode, in + 32, sizeof(float) * 4);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
