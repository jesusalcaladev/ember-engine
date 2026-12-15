#define SOKOL_D3D11
#include "sokol_gfx.h"
#include "shaders_gen/quad_shdc.h"
const sg_shader_desc* ember_quad_desc(void) { return quad_shader_desc(sg_query_backend()); }
