#version 430 core
//! RmlUI UI pass vertex stage. Positions arrive in target pixels, y down;
//! clip space is y up, hence the flip. Premultiplied colours throughout.

uniform vec2 target_size; vec2 _pad;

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
