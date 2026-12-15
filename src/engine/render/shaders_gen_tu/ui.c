/* Generated wrapper for ui: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/ui.h"

const sg_shader_desc* ember_desc_ui(void) { return ui_shader_desc(sg_query_backend()); }

uint32_t ember_pack_ui(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    if (slot == 0) {
        vs_params_t s;
        memset(&s, 0, sizeof(s));
        memcpy(s.target_size, in + 0, sizeof(float) * 2);
        memcpy(o, &s, sizeof(s));
        return (uint32_t)sizeof(s);
    }
    return 0;
}
