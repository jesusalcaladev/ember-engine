/* Generated wrapper for particle_sim_main: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/particle_sim_main.h"

const sg_shader_desc* ember_desc_particle_sim_main(void) { return particle_sim_main_shader_desc(sg_query_backend()); }

uint32_t ember_pack_particle_sim_main(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        sim_params_t s;
        memset(&s, 0, sizeof(s));
        s.dt = in[0];
        s.time = in[1];
        s.emitter_count = (int)in[2];
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
