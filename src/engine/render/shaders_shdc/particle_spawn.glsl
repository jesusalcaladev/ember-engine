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
    uint emitter = gl_GlobalInvocationID.x;
    if (emitter >= emitter_count) return;
    Params prm = params[emitter];

    if ((prm.flags & 1u) == 0u) return;

    uint to_spawn = 0u;
    if ((prm.flags & 2u) != 0u) {
        if (atomicExchange(states[emitter].fired, 1u) == 0u) {
            to_spawn = prm.capacity;
        }
    } else {
        if (prm.rate <= 0.0) return;
        uint scaled = uint(prm.rate * 256.0 * dt);
        if (scaled == 0u) return;
        uint old = atomicAdd(states[emitter].spawn_accum, scaled);
        uint total = old + scaled;
        to_spawn = total / 256u;
        atomicExchange(states[emitter].spawn_accum, total % 256u);
    }

    for (uint k = 0u; k < to_spawn; k++) {
        if (atomicAdd(states[emitter].free_count, 0u) == 0u) return;
        if (SLICE - atomicAdd(states[emitter].free_count, 0u) >= prm.capacity) return;
        uint idx = popFree(emitter);
        if (idx == NO_SLOT) return;
        uint salt = hash32(idx * 2654435761u + emitter);
        float ex = 0.0;
        float ey = 0.0;
        if (prm.shape == 1u) {
            ex = (rand01(prm.seed, salt) * 2.0 - 1.0) * prm.extent.x;
            ey = (rand01(prm.seed, salt + 1u) * 2.0 - 1.0) * prm.extent.y;
        } else if (prm.shape == 2u) {
            float r = prm.extent.x * sqrt(rand01(prm.seed, salt));
            float a = rand01(prm.seed, salt + 1u) * 6.28318530718;
            ex = cos(a) * r;
            ey = sin(a) * r;
        }
        float ang = prm.angle.x + rand01(prm.seed, salt + 2u) * (prm.angle.y - prm.angle.x);
        float spd = prm.speed.x + rand01(prm.seed, salt + 3u) * (prm.speed.y - prm.speed.x);

        particles[idx].pos = prm.pos + vec2(ex, ey);
        particles[idx].vel = vec2(cos(ang) * spd, sin(ang) * spd);
        particles[idx].age = 0.0;
        particles[idx].life = prm.life.x + rand01(prm.seed, salt + 4u) * (prm.life.y - prm.life.x);
        particles[idx].size0 = prm.size.x;
        particles[idx].size1 = prm.size.y;
        particles[idx].rot = 0.0;
        particles[idx].rot_v = prm.spin;
        particles[idx].color0 = prm.color0;
        particles[idx].color1 = prm.color1;
        particles[idx].atlas = 0u;
        particles[idx].alive = 1u;
    }
}
@end

@program particle_spawn cs
