/* Generated wrapper for post_copy: desc getter + canonical->generated uniform pack. */
#include "sokol_gfx.h"
#include <string.h>
#include "shaders_gen/post_copy.h"

const sg_shader_desc* ember_desc_post_copy(void) { return post_copy_shader_desc(sg_query_backend()); }

uint32_t ember_pack_post_copy(uint32_t slot, void* out, const float* in) {
    unsigned char* o = (unsigned char*)out;
    return 0;
}
