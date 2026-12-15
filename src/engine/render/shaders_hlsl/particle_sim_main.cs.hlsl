struct State
{
    uint free_head;
    uint free_count;
    uint spawn_accum;
    uint fired;
    int _pad;
};

struct Particle
{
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
    int _pad;
};

struct Params
{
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
    int _pad;
};

static const uint3 gl_WorkGroupSize = uint3(64u, 1u, 1u);

RWByteAddressBuffer _19 : register(u1);
RWByteAddressBuffer _40 : register(u0);
cbuffer sim_params : register(b0)
{
    float _84_dt : packoffset(c0);
    float _84_time : packoffset(c0.y);
    int _84_emitter_count : packoffset(c0.z);
    int _84_pad : packoffset(c0.w);
};

ByteAddressBuffer _101 : register(t0);

static uint3 gl_GlobalInvocationID;
struct SPIRV_Cross_Input
{
    uint3 gl_GlobalInvocationID : SV_DispatchThreadID;
};

void pushFree(uint emitter, uint idx)
{
    uint _26;
    _19.InterlockedAdd(emitter * 20 + 0, 0u, _26);
    uint head = _26;
    for (;;)
    {
        _40.Store(idx * 64 + 52, head);
        uint _50;
        _19.InterlockedCompareExchange(emitter * 20 + 0, head, idx, _50);
        if (_50 == head)
        {
            uint _59;
            _19.InterlockedAdd(emitter * 20 + 4, 1u, _59);
            return;
        }
        head = _50;
        continue;
    }
}

void comp_main()
{
    uint _70;
    _40.GetDimensions(_70);
    _70 = (_70 - 0) / 64;
    if (gl_GlobalInvocationID.x >= uint(int(_70)))
    {
        return;
    }
    uint _80 = gl_GlobalInvocationID.x / 256u;
    if (_80 >= uint(_84_emitter_count))
    {
        return;
    }
    Params _105;
    _105.pos = asfloat(_101.Load2(_80 * 104 + 0));
    _105.prev_pos = asfloat(_101.Load2(_80 * 104 + 8));
    _105.angle = asfloat(_101.Load2(_80 * 104 + 16));
    _105.speed = asfloat(_101.Load2(_80 * 104 + 24));
    _105.life = asfloat(_101.Load2(_80 * 104 + 32));
    _105.size = asfloat(_101.Load2(_80 * 104 + 40));
    _105.gravity = asfloat(_101.Load2(_80 * 104 + 48));
    _105.extent = asfloat(_101.Load2(_80 * 104 + 56));
    _105.drag = asfloat(_101.Load(_80 * 104 + 64));
    _105.spin = asfloat(_101.Load(_80 * 104 + 68));
    _105.rate = asfloat(_101.Load(_80 * 104 + 72));
    _105.shape = _101.Load(_80 * 104 + 76);
    _105.seed = _101.Load(_80 * 104 + 80);
    _105.color0 = _101.Load(_80 * 104 + 84);
    _105.color1 = _101.Load(_80 * 104 + 88);
    _105.capacity = _101.Load(_80 * 104 + 92);
    _105.flags = _101.Load(_80 * 104 + 96);
    _105._pad = int(_101.Load(_80 * 104 + 100));
    if (_40.Load(gl_GlobalInvocationID.x * 64 + 48) == 0u)
    {
        return;
    }
    if ((_105.flags & 4u) != 0u)
    {
        _40.Store2(gl_GlobalInvocationID.x * 64 + 0, asuint(asfloat(_40.Load2(gl_GlobalInvocationID.x * 64 + 0)) + (_105.pos - _105.prev_pos)));
    }
    if (_105.drag != 0.0f)
    {
        _40.Store2(gl_GlobalInvocationID.x * 64 + 8, asuint(asfloat(_40.Load2(gl_GlobalInvocationID.x * 64 + 8)) * exp((-_105.drag) * _84_dt)));
    }
    _40.Store2(gl_GlobalInvocationID.x * 64 + 8, asuint(asfloat(_40.Load2(gl_GlobalInvocationID.x * 64 + 8)) + (_105.gravity * _84_dt)));
    _40.Store2(gl_GlobalInvocationID.x * 64 + 0, asuint(asfloat(_40.Load2(gl_GlobalInvocationID.x * 64 + 0)) + (asfloat(_40.Load2(gl_GlobalInvocationID.x * 64 + 8)) * _84_dt)));
    _40.Store(gl_GlobalInvocationID.x * 64 + 16, asuint(asfloat(_40.Load(gl_GlobalInvocationID.x * 64 + 16)) + _84_dt));
    _40.Store(gl_GlobalInvocationID.x * 64 + 32, asuint(asfloat(_40.Load(gl_GlobalInvocationID.x * 64 + 32)) + (asfloat(_40.Load(gl_GlobalInvocationID.x * 64 + 36)) * _84_dt)));
    if (asfloat(_40.Load(gl_GlobalInvocationID.x * 64 + 16)) >= asfloat(_40.Load(gl_GlobalInvocationID.x * 64 + 20)))
    {
        _40.Store(gl_GlobalInvocationID.x * 64 + 48, 0u);
        uint param = _80;
        uint param_1 = gl_GlobalInvocationID.x;
        pushFree(param, param_1);
    }
}

[numthreads(64, 1, 1)]
void main(SPIRV_Cross_Input stage_input)
{
    gl_GlobalInvocationID = stage_input.gl_GlobalInvocationID;
    comp_main();
}
