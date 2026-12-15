/* Generated wrapper for particle_draw: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/particle_draw.h"

const sg_shader_desc* ember_desc_particle_draw(void) { return particle_draw_shader_desc(sg_query_backend()); }

uint32_t ember_pack_particle_draw(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        vs_params_t s;
        memset(&s, 0, sizeof(s));
        memcpy(s.vp, in + 0, sizeof(float) * 16);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
