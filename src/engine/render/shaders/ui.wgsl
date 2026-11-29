// RmlUI UI pass. RmlUi emits positions in TARGET PIXELS and premultiplied
// RGBA colours; this shader maps pixels -> clip space and samples the atlas.
// Blend state: src = ONE, dst = ONE_MINUS_SRC_ALPHA (premultiplied).
// No depth. Scissor is set by the encoder per draw command.

struct Uniforms {
    // Width/height of the offscreen scene target, in pixels.
    target_size: vec2f,
}

@group(0) @binding(0) var<uniform> uniforms: Uniforms;
@group(0) @binding(1) var ui_texture: texture_2d<f32>;
@group(0) @binding(2) var ui_sampler: sampler;

struct VSOut {
    @builtin(position) pos: vec4f,
    @location(0) color: vec4f,
    @location(1) uv: vec2f,
}

@vertex
fn vs_main(
    @location(0) position: vec2f,
    @location(1) color: vec4f,
    @location(2) uv: vec2f,
) -> VSOut {
    var out: VSOut;
    let ndc = position / uniforms.target_size * 2.0 - vec2f(1.0, 1.0);
    // RmlUi's Y is down; WebGPU clip Y is up.
    out.pos = vec4f(ndc.x, -ndc.y, 0.0, 1.0);
    out.color = color;
    out.uv = uv;
    return out;
}

fn srgb_to_linear(c: f32) -> f32 {
    if (c <= 0.04045) { return c / 12.92; }
    return pow((c + 0.055) / 1.055, 2.4);
}

@fragment
fn fs_main(in: VSOut) -> @location(0) vec4f {
    let texel = textureSample(ui_texture, ui_sampler, in.uv);
    // RmlUi colours are authored in sRGB; the swapchain is BGRA8UnormSrgb and
    // hardware encodes linear writes back to sRGB. Convert here so a #202020
    // panel reads as #202020, not #636363.
    let rgb = vec3f(
        srgb_to_linear(in.color.r),
        srgb_to_linear(in.color.g),
        srgb_to_linear(in.color.b),
    );
    return vec4f(rgb * texel.rgb, in.color.a * texel.a);
}
