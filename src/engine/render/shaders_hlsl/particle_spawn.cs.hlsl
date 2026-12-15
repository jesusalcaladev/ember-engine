// Hand-written HLSL compute (spawn pass) for the D3D11 backend.
//
// Why hand-written: sokol-shdc (SPIRV-Cross) lowers every SSBO in our GLSL
// to RWByteAddressBuffer byte accesses, and Wine's HLSL compiler rejects
// Load/Load2/GetDimensions/Interlocked* on byte buffers (E5005). This file
// uses RWStructuredBuffer directly, which every HLSL compiler accepts.
// The algorithm is the atomic-free scan version of particle_sim.comp:
// one thread per emitter, single-writer state, slot search by scanning.
// Bindings must match the generated desc (VIEW_Particles=0, VIEW_Cursor=1,
// VIEW_SpawnAccum=2, VIEW_Fired=3, VIEW_ParamsBuf=4, UB_sim_params=0).

struct Params {
    float2 pos;
    float2 prev_pos;
    float2 angle;
    float2 speed;
    float2 life;
    float2 size;
    float2 gravity;
    float2 extent;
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
    float2 pos;
    float2 vel;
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

RWStructuredBuffer<Particle> particles : register(u0);
RWStructuredBuffer<U32> cursor : register(u1);
RWStructuredBuffer<U32> spawn_accum : register(u2);
RWStructuredBuffer<U32> fired : register(u3);
StructuredBuffer<Params> params : register(t0);

cbuffer sim_params : register(b0) {
    float dt;
    float time_;
    int emitter_count;
    int _pad0;
};

static const uint SLICE = 256u;

uint hash32(uint v)
{
    uint x = v;
    x ^= x >> 16u;
    x *= 0x7feb352du;
    x ^= x >> 15u;
    x *= 0x846ca68bu;
    x ^= x >> 16u;
    return x;
}

float rand01(uint seed, uint salt)
{
    return float(hash32(seed ^ (salt * 2654435769u)) >> 8u) * (1.0 / 16777216.0);
}

[numthreads(64, 1, 1)]
void main(uint3 gid : SV_DispatchThreadID)
{
    uint emitter = gid.x;
    if ((int)emitter >= emitter_count) return;
    Params prm = params[emitter];

    if ((prm.flags & 1u) == 0u) return;

    uint to_spawn = 0u;
    if ((prm.flags & 2u) != 0u)
    {
        if (fired[emitter].v == 0u)
        {
            fired[emitter].v = 1u;
            to_spawn = prm.capacity;
        }
    }
    else
    {
        if (prm.rate <= 0.0) return;
        uint scaled = uint(prm.rate * 256.0 * dt);
        if (scaled == 0u) return;
        uint total = spawn_accum[emitter].v + scaled;
        to_spawn = total / 256u;
        spawn_accum[emitter].v = total % 256u;
    }
    if (to_spawn == 0u) return;

    uint base = emitter * SLICE;
    uint live = 0u;
    for (uint i = 0u; i < SLICE; i++)
    {
        if (particles[base + i].alive != 0u) live += 1u;
    }

    for (uint k = 0u; k < to_spawn; k++)
    {
        if (live >= prm.capacity || live >= SLICE) return;
        uint start = cursor[emitter].v;
        uint found = 0xffffffffu;
        for (uint step = 0u; step < SLICE; step++)
        {
            uint cand = (start + step) % SLICE;
            if (particles[base + cand].alive == 0u) { found = cand; break; }
        }
        if (found == 0xffffffffu) return;
        uint idx = base + found;
        cursor[emitter].v = found + 1u;

        uint salt = hash32(idx * 2654435761u + emitter);
        float ex = 0.0;
        float ey = 0.0;
        if (prm.shape == 1u)
        {
            ex = (rand01(prm.seed, salt) * 2.0 - 1.0) * prm.extent.x;
            ey = (rand01(prm.seed, salt + 1u) * 2.0 - 1.0) * prm.extent.y;
        }
        else if (prm.shape == 2u)
        {
            float r = prm.extent.x * sqrt(rand01(prm.seed, salt));
            float a = rand01(prm.seed, salt + 1u) * 6.28318530718;
            ex = cos(a) * r;
            ey = sin(a) * r;
        }
        float ang = prm.angle.x + rand01(prm.seed, salt + 2u) * (prm.angle.y - prm.angle.x);
        float spd = prm.speed.x + rand01(prm.seed, salt + 3u) * (prm.speed.y - prm.speed.x);

        Particle p;
        p.pos = prm.pos + float2(ex, ey);
        p.vel = float2(cos(ang) * spd, sin(ang) * spd);
        p.age = 0.0;
        p.life = prm.life.x + rand01(prm.seed, salt + 4u) * (prm.life.y - prm.life.x);
        p.size0 = prm.size.x;
        p.size1 = prm.size.y;
        p.rot = 0.0;
        p.rot_v = prm.spin;
        p.color0 = prm.color0;
        p.color1 = prm.color1;
        p.atlas = 0u;
        p.alive = 1u;
        p.next = 0u;
        p._pad = 0u;
        particles[idx] = p;
        live += 1u;
    }
}
