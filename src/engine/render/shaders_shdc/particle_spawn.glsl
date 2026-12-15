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
    uint emitter = gl_GlobalInvocationID.x;
    if (emitter >= emitter_count) return;
    Params prm = params[emitter];

    if ((prm.flags & 1u) == 0u) return;

    uint to_spawn = 0u;
    if ((prm.flags & 2u) != 0u) {
        // ONE SHOT: the whole capacity, once.
        if (fired[emitter].v == 0u) {
            fired[emitter].v = 1u;
            to_spawn = prm.capacity;
        }
    } else {
        if (prm.rate <= 0.0) return;
        uint scaled = uint(prm.rate * 256.0 * dt);
        if (scaled == 0u) return;
        uint total = spawn_accum[emitter].v + scaled;
        to_spawn = total / 256u;
        spawn_accum[emitter].v = total % 256u;
    }
    if (to_spawn == 0u) return;

    uint base = emitter * SLICE;
    // Live count by scan (also the capacity gate): the slice is 256 wide,
    // so this is a bounded, allocation-free count by construction.
    uint live = 0u;
    for (uint i = 0u; i < SLICE; i++) {
        if (particles[base + i].alive != 0u) live += 1u;
    }

    for (uint k = 0u; k < to_spawn; k++) {
        if (live >= prm.capacity || live >= SLICE) return;
        // Scan from the cursor (wrapping) for the next free slot.
        uint start = cursor[emitter].v;
        uint found = NO_SLOT;
        for (uint step = 0u; step < SLICE; step++) {
            uint cand = (start + step) % SLICE;
            if (particles[base + cand].alive == 0u) { found = cand; break; }
        }
        if (found == NO_SLOT) return;
        uint idx = base + found;
        cursor[emitter].v = found + 1u;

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
        live += 1u;
    }
}
@end

@program particle_spawn cs
