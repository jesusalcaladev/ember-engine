/* Generated wrapper for smaa_copy: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/smaa_copy.h"

const sg_shader_desc* ember_desc_smaa_copy(void) { return smaa_copy_shader_desc(sg_query_backend()); }

uint32_t ember_pack_smaa_copy(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    return 0;
}
