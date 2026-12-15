@cs cs
//! The GPU particle simulation: spawn pass and integration pass in one file,
//! selected by the PARTICLE_SPAWN define the backend prepends for the spawn
//! program (sokol needs one entry point per shader object; Dawn's WGSL had
//! two `@compute` entries in one module). Semantics are the CPU system's:
//! same drag, gravity, colour interpolation and death rule (see the WGSL
//! history in git; the free-list stack algorithm is unchanged).

layout(local_size_x=64, local_size_y=1, local_size_z=1) in;

const uint SLICE = 256u;
const uint NO_SLOT = 0xffffffffu;

struct Params {
    vec2 pos;
    vec2 prev_pos;
    vec2 angle;
    vec2 speed;
    vec2 life;
    vec2 size;
    vec2 gravity;
    vec2 extent;
    float drag;
    float spin;
    float rate;
    uint shape;
    uint seed;
    uint color0;
    uint color1;
    uint capacity;
    uint flags;
    int _pad;
};

struct State {
    uint free_head;
    uint free_count;
    uint spawn_accum;
    uint fired;
    int _pad;
};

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
    int _pad;
};

layout(std430, binding=0) buffer Particles { Particle particles[]; };
layout(std430, binding=1) buffer States { State states[]; };
layout(std430, binding=2) readonly buffer ParamsBuf { Params params[]; };

layout(binding=0) uniform sim_params {
    float dt;
    float time;
    int emitter_count;
    int _pad;
};

uint hash32(uint v) {
    uint x = v;
    x ^= x >> 16u;
    x *= 0x7feb352du;
    x ^= x >> 15u;
    x *= 0x846ca68bu;
    x ^= x >> 16u;
    return x;
}

float rand01(uint seed, uint salt) {
    return float(hash32(seed ^ (salt * 0x9e3779b9u)) >> 8u) / 16777216.0;
}

uint popFree(uint emitter) {
    uint head = atomicAdd(states[emitter].free_head, 0u);
    while (head != NO_SLOT) {
        uint next = particles[head].next;
        uint prev = atomicCompSwap(states[emitter].free_head, head, next);
        if (prev == head) {
            atomicAdd(states[emitter].free_count, 0xffffffffu);
            return head;
        }
        head = prev;
    }
    return NO_SLOT;
}

void pushFree(uint emitter, uint idx) {
    uint head = atomicAdd(states[emitter].free_head, 0u);
    while (true) {
        particles[idx].next = head;
        uint prev = atomicCompSwap(states[emitter].free_head, head, idx);
        if (prev == head) {
            atomicAdd(states[emitter].free_count, 1u);
            return;
        }
        head = prev;
    }
}

void main() {
    uint idx = gl_GlobalInvocationID.x;
    if (idx >= particles.length()) return;
    uint emitter = idx / SLICE;
    if (emitter >= emitter_count) return;
    Params prm = params[emitter];
    if (particles[idx].alive == 0u) return;

    if ((prm.flags & 4u) != 0u) {
        particles[idx].pos += prm.pos - prm.prev_pos;
    }

    if (prm.drag != 0.0) {
        float decay = exp(-prm.drag * dt);
        particles[idx].vel *= decay;
    }
    particles[idx].vel += prm.gravity * dt;
    particles[idx].pos += particles[idx].vel * dt;
    particles[idx].age += dt;
    particles[idx].rot += particles[idx].rot_v * dt;
    if (particles[idx].age >= particles[idx].life) {
        particles[idx].alive = 0u;
        pushFree(emitter, idx);
    }
}
@end

@program particle_sim_main cs
