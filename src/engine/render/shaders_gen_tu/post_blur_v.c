/* Generated wrapper for post_blur_v: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/post_blur_v.h"

const sg_shader_desc* ember_desc_post_blur_v(void) { return post_blur_v_shader_desc(sg_query_backend()); }

uint32_t ember_pack_post_blur_v(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        fs_params_t s;
        memset(&s, 0, sizeof(s));
        memcpy(s.bloom_texel, in + 4, sizeof(float) * 2);
        memcpy(s.fog, in + 8, sizeof(float) * 2);
        memcpy(s.fade, in + 24, sizeof(float) * 4);
        memcpy(s.tint, in + 28, sizeof(float) * 4);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
