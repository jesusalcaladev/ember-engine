#define SOKOL_D3D11
#include "sokol_gfx.h"
#include "shaders_gen/sprite_textured.h"
const sg_shader_desc* ember_sprite_desc(void) { return sprite_textured_shader_desc(sg_query_backend()); }
