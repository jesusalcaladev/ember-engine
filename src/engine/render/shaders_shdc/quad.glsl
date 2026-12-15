@vs vs
layout(binding=0) uniform params {
    mat4 mvp;
};

in vec2 i_pos;
in vec4 i_color;

out vec4 v_color;

void main() {
    gl_Position = mvp * vec4(i_pos, 0.0, 1.0);
    v_color = i_color;
}
@end

@fs fs
in vec4 v_color;
layout(location=0) out vec4 o_color;

void main() {
    o_color = v_color;
}
@end

@program quad vs fs
