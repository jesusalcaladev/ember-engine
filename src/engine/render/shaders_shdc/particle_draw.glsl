@vs vs
layout(binding=0) uniform vs_params {
    mat4 vp;
};

//! GPU particle draw vertex stage: one instanced quad per particle, read
//! straight out of the SSBO the compute simulation wrote. Dead particles
//! collapse to a degenerate quad the rasteriser throws away.


struct Particle {
    vec2 pos;
    vec2 vel;
    float age;
    float life;
    float size0;
    float size1;
    float rot;
    float rot_v;
    uint color0;
    uint color1;
    uint alive;
    uint next;
    uint atlas;
    uint _pad;
};

layout(std430, binding=0) readonly buffer Particles { Particle particles[]; };

out vec4 v_color;

vec4 unpackColor(uint c) {
    return vec4(
        float((c >> 24u) & 0xffu) / 255.0,
        float((c >> 16u) & 0xffu) / 255.0,
        float((c >> 8u) & 0xffu) / 255.0,
        float(c & 0xffu) / 255.0);
}

void main() {
    Particle p = particles[gl_InstanceIndex];
    if (p.alive == 0u) {
        gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
        v_color = vec4(0.0);
        return;
    }
    float t = clamp(p.age / max(p.life, 0.0001), 0.0, 1.0);
    float size = mix(p.size0, p.size1, t);
    vec2 half_ext = vec2(size, size) * 0.5;
    int vi = gl_VertexIndex;
    vec2 corner = vec2(float(vi & 1), float((vi >> 1) & 1)) * 2.0 - 1.0;
    vec2 local = corner * half_ext;
    float c = cos(p.rot);
    float s = sin(p.rot);
    vec2 turned = vec2(local.x * c - local.y * s, local.x * s + local.y * c);
    gl_Position = vp * vec4(p.pos + turned, 0.0, 1.0);
    v_color = mix(unpackColor(p.color0), unpackColor(p.color1), t);
}
@end

@fs fs
in vec4 v_color;
layout(location=0) out vec4 o_color;
void main() { o_color = v_color; }
@end

@program particle_draw vs fs
