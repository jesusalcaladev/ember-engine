// Dissolve — user shader (ember_shader_abi_v1, F2). The engine prepends
// ember_abi.wgsl, generates threshold()/edge_color()/noise_tex accessors
// from dissolve.ember's schema, and appends the stock fragment wrapper.
fn ember_fragment(in: FragmentIn) -> FragmentOut {
    var c = in.color * textureSample(atlas_tex, atlas_smp, in.uv);
    let n = ember_tex1_sample(in.uv * 3.0).r;
    if (n < threshold()) { discard; }
    let edge = step(threshold(), n) * step(n, threshold() + 0.08);
    c = mix(edge_color(), c, edge);
    return FragmentOut(c, f32(in.layer) / 255.0, vec4f(0.5, 0.5, 1.0, 0.0));
}
