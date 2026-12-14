#version 430 core
// Fullscreen triangle: 3 vertices generated from gl_VertexID, no vertex
// buffer. uv is bottom-left origin (GL clip space), which is the texture
// space of every target this engine renders (row 0 in memory = v 0).
out vec2 v_uv;
void main() {
    vec2 p = vec2(float((gl_VertexID << 1) & 2), float(gl_VertexID & 2));
    // Triangle corners (-1,-1) (3,-1) (-1,3): one covers the clip square.
    vec2 pos = vec2(p.x * 4.0 - 1.0, p.y * 4.0 - 1.0);
    gl_Position = vec4(pos, 0.0, 1.0);
    v_uv = pos * 0.5 + 0.5;
}
