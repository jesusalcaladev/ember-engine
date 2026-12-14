#version 430 core
// M0 quad shader. Uniform: column-major MVP (matches core.math.Mat4).
uniform mat4 mvp;
in vec2 i_pos;
in vec4 i_color;
out vec4 v_color;
void main() {
    gl_Position = mvp * vec4(i_pos, 0.0, 1.0);
    v_color = i_color;
}
