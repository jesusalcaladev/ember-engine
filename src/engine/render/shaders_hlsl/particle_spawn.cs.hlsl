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

RWByteAddressBuffer _66 : register(u1);
RWByteAddressBuffer _89 : register(u0);
cbuffer sim_params : register(b0)
{
    float _124_dt : packoffset(c0);
    float _124_time : packoffset(c0.y);
    int _124_emitter_count : packoffset(c0.z);
    int _124_pad : packoffset(c0.w);
};

ByteAddressBuffer _141 : register(t0);

static uint3 gl_GlobalInvocationID;
struct SPIRV_Cross_Input
{
    uint3 gl_GlobalInvocationID : SV_DispatchThreadID;
};

uint popFree(uint emitter)
{
    uint _73;
    _66.InterlockedAdd(emitter * 20 + 0, 0u, _73);
    uint head = _73;
    while (head != 4294967295u)
    {
        uint _99;
        _66.InterlockedCompareExchange(emitter * 20 + 0, head, _89.Load(head * 64 + 52), _99);
        if (_99 == head)
        {
            uint _108;
            _66.InterlockedAdd(emitter * 20 + 4, 4294967295u, _108);
            return head;
        }
        head = _99;
    }
    return 4294967295u;
}

uint hash32(uint v)
{
    uint _30 = (v ^ (v >> 16u)) * 2146121005u;
    uint _38 = (_30 ^ (_30 >> 15u)) * 2221713035u;
    return _38 ^ (_38 >> 16u);
}

float rand01(uint seed, uint salt)
{
    uint param = seed ^ (salt * 2654435769u);
    return float(hash32(param) >> 8u) * 5.9604644775390625e-08f;
}

void comp_main()
{
    if (gl_GlobalInvocationID.x >= uint(_124_emitter_count))
    {
        return;
    }
    Params _145;
    _145.pos = asfloat(_141.Load2(gl_GlobalInvocationID.x * 104 + 0));
    _145.prev_pos = asfloat(_141.Load2(gl_GlobalInvocationID.x * 104 + 8));
    _145.angle = asfloat(_141.Load2(gl_GlobalInvocationID.x * 104 + 16));
    _145.speed = asfloat(_141.Load2(gl_GlobalInvocationID.x * 104 + 24));
    _145.life = asfloat(_141.Load2(gl_GlobalInvocationID.x * 104 + 32));
    _145.size = asfloat(_141.Load2(gl_GlobalInvocationID.x * 104 + 40));
    _145.gravity = asfloat(_141.Load2(gl_GlobalInvocationID.x * 104 + 48));
    _145.extent = asfloat(_141.Load2(gl_GlobalInvocationID.x * 104 + 56));
    _145.drag = asfloat(_141.Load(gl_GlobalInvocationID.x * 104 + 64));
    _145.spin = asfloat(_141.Load(gl_GlobalInvocationID.x * 104 + 68));
    _145.rate = asfloat(_141.Load(gl_GlobalInvocationID.x * 104 + 72));
    _145.shape = _141.Load(gl_GlobalInvocationID.x * 104 + 76);
    _145.seed = _141.Load(gl_GlobalInvocationID.x * 104 + 80);
    _145.color0 = _141.Load(gl_GlobalInvocationID.x * 104 + 84);
    _145.color1 = _141.Load(gl_GlobalInvocationID.x * 104 + 88);
    _145.capacity = _141.Load(gl_GlobalInvocationID.x * 104 + 92);
    _145.flags = _141.Load(gl_GlobalInvocationID.x * 104 + 96);
    _145._pad = int(_141.Load(gl_GlobalInvocationID.x * 104 + 100));
    if ((_145.flags & 1u) == 0u)
    {
        return;
    }
    uint to_spawn = 0u;
    if ((_145.flags & 2u) != 0u)
    {
        uint _216;
        _66.InterlockedExchange(gl_GlobalInvocationID.x * 20 + 12, 1u, _216);
        if (_216 == 0u)
        {
            to_spawn = _145.capacity;
        }
    }
    else
    {
        if (_145.rate <= 0.0f)
        {
            return;
        }
        uint _239 = uint((_145.rate * 256.0f) * _124_dt);
        if (_239 == 0u)
        {
            return;
        }
        uint _249;
        _66.InterlockedAdd(gl_GlobalInvocationID.x * 20 + 8, _239, _249);
        uint _253 = _249 + _239;
        to_spawn = _253 / 256u;
        uint _261;
        _66.InterlockedExchange(gl_GlobalInvocationID.x * 20 + 8, _253 % 256u, _261);
    }
    for (uint k = 0u; k < to_spawn; k++)
    {
        uint _273;
        _66.InterlockedAdd(gl_GlobalInvocationID.x * 20 + 4, 0u, _273);
        if (_273 == 0u)
        {
            return;
        }
        uint _280;
        _66.InterlockedAdd(gl_GlobalInvocationID.x * 20 + 4, 0u, _280);
        if ((256u - _280) >= _145.capacity)
        {
            return;
        }
        uint param = gl_GlobalInvocationID.x;
        uint _291 = popFree(param);
        if (_291 == 4294967295u)
        {
            return;
        }
        uint param_1 = (_291 * 2654435761u) + gl_GlobalInvocationID.x;
        uint _304 = hash32(param_1);
        float ex = 0.0f;
        float ey = 0.0f;
        if (_145.shape == 1u)
        {
            uint param_2 = _145.seed;
            uint param_3 = _304;
            ex = ((rand01(param_2, param_3) * 2.0f) - 1.0f) * _145.extent.x;
            uint param_4 = _145.seed;
            uint param_5 = _304 + 1u;
            ey = ((rand01(param_4, param_5) * 2.0f) - 1.0f) * _145.extent.y;
        }
        else
        {
            if (_145.shape == 2u)
            {
                uint param_6 = _145.seed;
                uint param_7 = _304;
                float _353 = _145.extent.x * sqrt(rand01(param_6, param_7));
                uint param_8 = _145.seed;
                uint param_9 = _304 + 1u;
                float _363 = rand01(param_8, param_9) * 6.283185482025146484375f;
                ex = cos(_363) * _353;
                ey = sin(_363) * _353;
            }
        }
        uint param_10 = _145.seed;
        uint param_11 = _304 + 2u;
        float _388 = _145.angle.x + (rand01(param_10, param_11) * (_145.angle.y - _145.angle.x));
        uint param_12 = _145.seed;
        uint param_13 = _304 + 3u;
        float _406 = _145.speed.x + (rand01(param_12, param_13) * (_145.speed.y - _145.speed.x));
        _89.Store2(_291 * 64 + 0, asuint(_145.pos + float2(ex, ey)));
        _89.Store2(_291 * 64 + 8, asuint(float2(cos(_388) * _406, sin(_388) * _406)));
        _89.Store(_291 * 64 + 16, asuint(0.0f));
        uint param_14 = _145.seed;
        uint param_15 = _304 + 4u;
        _89.Store(_291 * 64 + 20, asuint(_145.life.x + (rand01(param_14, param_15) * (_145.life.y - _145.life.x))));
        _89.Store(_291 * 64 + 24, asuint(_145.size.x));
        _89.Store(_291 * 64 + 28, asuint(_145.size.y));
        _89.Store(_291 * 64 + 32, asuint(0.0f));
        _89.Store(_291 * 64 + 36, asuint(_145.spin));
        _89.Store(_291 * 64 + 40, _145.color0);
        _89.Store(_291 * 64 + 44, _145.color1);
        _89.Store(_291 * 64 + 56, 0u);
        _89.Store(_291 * 64 + 48, 1u);
    }
}

[numthreads(64, 1, 1)]
void main(SPIRV_Cross_Input stage_input)
{
    gl_GlobalInvocationID = stage_input.gl_GlobalInvocationID;
    comp_main();
}
