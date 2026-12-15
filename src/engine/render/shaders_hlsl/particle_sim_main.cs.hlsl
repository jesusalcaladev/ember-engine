// Hand-written HLSL compute (sim pass) for the D3D11 backend. See
// particle_spawn.cs.hlsl for why this is hand-written (Wine's HLSL compiler
// rejects the RWByteAddressBuffer accesses SPIRV-Cross emits).
// Bindings: u0 particles, t0 params, b0 sim_params (see spawn header).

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

RWStructuredBuffer<Particle> particles : register(u0);
StructuredBuffer<Params> params : register(t0);

cbuffer sim_params : register(b0) {
    float dt;
    float time_;
    int emitter_count;
    int _pad0;
};

static const uint SLICE = 256u;
static const uint POOL = 65536u;

[numthreads(64, 1, 1)]
void main(uint3 gid : SV_DispatchThreadID)
{
    uint idx = gid.x;
    if (idx >= POOL) return;
    uint emitter = idx / SLICE;
    if ((int)emitter >= emitter_count) return;
    Params prm = params[emitter];

    Particle p = particles[idx];
    if (p.alive == 0u) return;

    if ((prm.flags & 4u) != 0u)
    {
        p.pos += prm.pos - prm.prev_pos;
    }

    if (prm.drag != 0.0)
    {
        float decay = exp(-prm.drag * dt);
        p.vel *= decay;
    }
    p.vel += prm.gravity * dt;
    p.pos += p.vel * dt;
    p.age += dt;
    p.rot += p.rot_v * dt;
    if (p.age >= p.life)
    {
        p.alive = 0u;
    }
    particles[idx] = p;
}
