/* Generated wrapper for lit_resolve: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/lit_resolve.h"

const sg_shader_desc* ember_desc_lit_resolve(void) { return lit_resolve_shader_desc(sg_query_backend()); }

uint32_t ember_pack_lit_resolve(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        fs_params_t s;
        memset(&s, 0, sizeof(s));
        s.bleed = in[2];
        s.ao = in[3];
        memcpy(s.ambient, in + 4, sizeof(float) * 4);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
