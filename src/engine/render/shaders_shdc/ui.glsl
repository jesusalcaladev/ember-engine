@vs vs
//! RmlUI UI pass vertex stage. Positions arrive in target pixels, y down;
//! clip space is y up, hence the flip. Premultiplied colours throughout.

layout(binding=0) uniform vs_params {
    vec2 target_size;
    vec2 _pad;
};

in vec2 i_pos;
in vec4 i_color;
in vec2 i_uv;

out vec4 v_color;
out vec2 v_uv;

void main() {
    vec2 ndc = i_pos / target_size * 2.0 - vec2(1.0);
    gl_Position = vec4(ndc.x, -ndc.y, 0.0, 1.0);
    v_color = i_color;
    v_uv = i_uv;
}
@end

@fs fs
//! RmlUI UI pass fragment stage. Blend: src ONE, dst ONE_MINUS_SRC_ALPHA
//! (premultiplied). RmlUi colours are authored in sRGB and the swapchain
//! here is a plain RGBA8 framebuffer, so the conversion below is what makes
//! a #202020 panel read as #202020 (the WGSL version relied on the srgb
//! swapchain format to do this in hardware; GL has no such format here).

layout(binding=0) uniform texture2D ui_texture;
layout(binding=0) uniform sampler ui_texture_smp;

in vec4 v_color;
in vec2 v_uv;
layout(location=0) out vec4 o_color;

float srgb_to_linear(float c) {
    if (c <= 0.04045) return c / 12.92;
    return pow((c + 0.055) / 1.055, 2.4);
}

void main() {
    vec4 texel = texture(sampler2D(ui_texture, ui_texture_smp), v_uv);
    vec3 rgb = vec3(srgb_to_linear(v_color.r), srgb_to_linear(v_color.g), srgb_to_linear(v_color.b));
    o_color = vec4(rgb * texel.rgb, v_color.a * texel.a);
}
@end

@program ui vs fs
