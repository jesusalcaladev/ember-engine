#version 430 core
//! RmlUI UI pass fragment stage. Blend: src ONE, dst ONE_MINUS_SRC_ALPHA
//! (premultiplied). RmlUi colours are authored in sRGB and the swapchain
//! here is a plain RGBA8 framebuffer, so the conversion below is what makes
//! a #202020 panel read as #202020 (the WGSL version relied on the srgb
//! swapchain format to do this in hardware; GL has no such format here).

uniform sampler2D ui_texture;

in vec4 v_color;
in vec2 v_uv;
layout(location=0) out vec4 o_color;

float srgb_to_linear(float c) {
    if (c <= 0.04045) return c / 12.92;
    return pow((c + 0.055) / 1.055, 2.4);
}

void main() {
    vec4 texel = texture(ui_texture, v_uv);
    vec3 rgb = vec3(srgb_to_linear(v_color.r), srgb_to_linear(v_color.g), srgb_to_linear(v_color.b));
    o_color = vec4(rgb * texel.rgb, v_color.a * texel.a);
}
