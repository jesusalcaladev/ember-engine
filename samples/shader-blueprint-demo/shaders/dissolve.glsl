// Dissolve — user shader (ember_shader_abi_v1, F2). The engine prepends
// ember_abi.frag, generates threshold()/edge_color() accessors from
// dissolve.ember's schema, and appends the stock fragment wrapper.
FragmentOut ember_fragment(FragmentIn fin) {
    vec4 c = fin.color * texture(atlas_tex, fin.uv);
    float n = ember_tex1_sample(fin.uv * 3.0).r;
    if (n < threshold()) { discard; }
    float edge = step(threshold(), n) * step(n, threshold() + 0.08);
    c = mix(edge_color(), c, edge);
    return FragmentOut(c, float(fin.layer) / 255.0, vec4(0.5, 0.5, 1.0, 0.0));
}
