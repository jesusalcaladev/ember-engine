@cs cs
//! The GPU particle simulation: one compute pass that spawns, one that
//! integrates.
//!
//! ## Why two passes and not one
//!
//! The spawn thread writes new particles; the integration advances the live
//! ones. If both ran in the same dispatch, a particle spawned by one thread
//! could be integrated by another in the same dispatch. Two dispatches in
//! the same compute pass are ordered with a memory barrier between them, so
//! the second pass sees the first one's writes.
//!
//! ## No atomics, by design (and why)
//!
//! The spawn pass runs ONE thread per emitter, serially — exactly like the
//! CPU system. Everything it needs is therefore single-writer state: the
//! scan cursor, the rate accumulator and the one-shot flag live in plain
//! uint buffers only that thread touches. Free slots are found by scanning
//! the emitter's slice for `alive == 0` from the cursor (wrapping), and the
//! live count is the scan itself. The integration pass only sets
//! `alive = 0` on death; the next spawn pass reclaims the slot.
//!
//! This matters beyond tidiness: atomics on SSBO struct members lower (via
//! SPIRV-Cross) to RWByteAddressBuffer Interlocked* ops in HLSL, which
//! Wine's HLSL compiler rejects outright (`E5005`). The atomic-free form
//! lowers to plain structured-buffer accesses that every HLSL compiler
//! accepts, and it is simpler: one writer per datum, no CAS retry loops.
//! Determinism holds: the scan order is fixed, so the same deaths produce
//! the same spawns on the same backend (spec §6).
//!
//! ## The semantics are the CPU's
//!
//! Every rule here is the CPU system's rule (see `render/particles.zig`):
//! the same drag (`v *= exp(-drag*dt)`), the same gravity, the same colour
//! interpolation, the same "the particle dies when its age reaches its life".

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
    uint _pad;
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
    uint _pad;
};

struct U32 { uint v; };

layout(std430, binding=0) buffer Particles { Particle particles[]; };
// Spawn-thread-only state (see header): cursor into the slice, the rate
// accumulator in 1/256ths of a particle, and the one-shot fired flag.
layout(std430, binding=1) buffer Cursor { U32 cursor[]; };
layout(std430, binding=2) buffer SpawnAccum { U32 spawn_accum[]; };
layout(std430, binding=3) buffer Fired { U32 fired[]; };
layout(std430, binding=4) readonly buffer ParamsBuf { Params params[]; };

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
        // Death is just a flag now: the spawn pass reclaims the slot by
        // scanning (see the header for why there is no free list).
        particles[idx].alive = 0u;
    }
}
@end

@program particle_sim_main cs
