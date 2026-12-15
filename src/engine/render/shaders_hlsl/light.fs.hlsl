cbuffer fs_params : register(b1)
{
    float2 _58_screen : packoffset(c0);
    float2 _58_inv_screen : packoffset(c0.z);
    float4 _58_ambient : packoffset(c1);
    float4 _58_mask_rect : packoffset(c2);
    float4 _58_surface : packoffset(c3);
};

Texture2DArray<float4> dir_shadow : register(t3);
SamplerState dir_shadow_smp : register(s3);
Texture2D<float4> layer_tex : register(t1);
SamplerState layer_tex_smp : register(s1);
Texture2D<float4> shadow_map : register(t0);
SamplerState shadow_map_smp : register(s0);
Texture2D<float4> normal_tex : register(t2);
SamplerState normal_tex_smp : register(s2);

static float4 gl_FragCoord;
static uint v_flags;
static float4 v_color;
static uint v_cull_mask;
static float4 o_light;
static float2 v_world;
static float2 v_light_pos;
static float v_radius;
static float v_angle;
static float v_cos_inner;
static float v_cos_outer;
static float v_atten;
static uint v_filter;
static float v_softness;
static float v_shadow_ratio;
static float v_energy;

struct SPIRV_Cross_Input
{
    float2 v_light_pos : TEXCOORD0;
    float2 v_world : TEXCOORD1;
    float v_radius : TEXCOORD2;
    float v_energy : TEXCOORD3;
    float v_atten : TEXCOORD4;
    float v_softness : TEXCOORD5;
    float v_cos_outer : TEXCOORD6;
    float v_cos_inner : TEXCOORD7;
    float v_angle : TEXCOORD8;
    float v_shadow_ratio : TEXCOORD9;
    nointerpolation uint v_flags : TEXCOORD10;
    nointerpolation uint v_filter : TEXCOORD11;
    nointerpolation float4 v_color : TEXCOORD12;
    nointerpolation uint v_cull_mask : TEXCOORD13;
    float4 gl_FragCoord : SV_Position;
};

struct SPIRV_Cross_Output
{
    float4 o_light : SV_Target0;
};

uint2 spvTextureSize(Texture2D<float4> Tex, uint Level, out uint Param)
{
    uint2 ret;
    Tex.GetDimensions(Level, ret.x, ret.y, Param);
    return ret;
}

uint3 spvTextureSize(Texture2DArray<float4> Tex, uint Level, out uint Param)
{
    uint3 ret;
    Tex.GetDimensions(Level, ret.x, ret.y, ret.z, Param);
    return ret;
}

float directionalVisibility(float2 world, uint layer, uint steps, float softness)
{
    bool _69 = _58_mask_rect.z <= 0.0f;
    bool _77;
    if (!_69)
    {
        _77 = _58_mask_rect.w <= 0.0f;
    }
    else
    {
        _77 = _69;
    }
    if (_77)
    {
        return 1.0f;
    }
    float2 _88 = (world - _58_mask_rect.xy) / _58_mask_rect.zw;
    float _90 = _88.x;
    bool _91 = _90 < 0.0f;
    bool _98;
    if (!_91)
    {
        _98 = _88.y < 0.0f;
    }
    else
    {
        _98 = _91;
    }
    bool _105;
    if (!_98)
    {
        _105 = _90 >= 1.0f;
    }
    else
    {
        _105 = _98;
    }
    bool _112;
    if (!_105)
    {
        _112 = _88.y >= 1.0f;
    }
    else
    {
        _112 = _105;
    }
    if (_112)
    {
        return 1.0f;
    }
    uint _132_dummy_parameter;
    int2 _133 = int3(spvTextureSize(dir_shadow, uint(0), _132_dummy_parameter)).xy;
    int2 _141 = _133 - int2(1, 1);
    int2 _147 = int2(floor(_88 * float2(_133)));
    int _151 = int(layer);
    float occ = dir_shadow.Load(int4(int3(clamp(_147, int2(0, 0), _141), _151), 0)).x;
    if (steps != 0u)
    {
        int _183 = max(((steps >= 2u) ? 2 : 1), int(round(max(softness, 0.0f) * 12.0f)));
        float sum = 0.0f;
        float n = 0.0f;
        int _188 = -_183;
        for (int dy = _188; dy <= _183; dy++)
        {
            for (int dx = _188; dx <= _183; dx++)
            {
                sum += dir_shadow.Load(int4(int3(clamp(_147 + int2(dx, dy), int2(0, 0), _141), _151), 0)).x;
                n += 1.0f;
            }
        }
        occ = sum / max(n, 1.0f);
    }
    return 1.0f - occ;
}

float intervalVis(float2 se, float r01, float w)
{
    return 1.0f - (smoothstep(se.x - w, se.x, r01) * (1.0f - smoothstep(se.y, se.y + w, r01)));
}

void frag_main()
{
    uint _248 = v_flags & 7u;
    int2 _257 = int2(gl_FragCoord.xy);
    _257.y = (int(_58_screen.y) - 1) - _257.y;
    if (v_cull_mask != 4294967295u)
    {
        uint _292 = uint((layer_tex.Load(int3(_257, 0)).x * 255.0f) + 0.5f);
        if ((_292 != 255u) && (((v_cull_mask >> _292) & 1u) == 0u))
        {
            o_light = 0.0f.xxxx;
            return;
        }
    }
    float2 _316 = v_world - v_light_pos;
    float _319 = length(_316);
    float _329 = _319 / max(v_radius, 9.9999997473787516355514526367188e-05f);
    float falloff = 0.0f;
    if (_248 == 3u)
    {
        falloff = 1.0f - smoothstep(0.800000011920928955078125f, 1.0f, _329);
    }
    else
    {
        if (_248 == 0u)
        {
            falloff = 1.0f - min(_329, 1.0f);
        }
        else
        {
            float _365 = dot(float2(cos(v_angle), sin(v_angle)), _316 / max(_319, 9.9999999747524270787835121154785e-07f).xx);
            if (_365 >= v_cos_inner)
            {
                falloff = 1.0f - min(_329, 1.0f);
            }
            else
            {
                if (_365 <= v_cos_outer)
                {
                    falloff = 0.0f;
                }
                else
                {
                    float _391 = (_365 - v_cos_outer) / max(v_cos_inner - v_cos_outer, 9.9999999747524270787835121154785e-07f);
                    falloff = ((_391 * _391) * (3.0f - (2.0f * _391))) * (1.0f - min(_329, 1.0f));
                }
            }
        }
    }
    if (falloff <= 0.0f)
    {
        o_light = 0.0f.xxxx;
        return;
    }
    falloff = pow(max(falloff, 0.0f), max(v_atten, 0.0f));
    float vis = 1.0f;
    if ((v_flags & 128u) != 0u)
    {
        uint _428 = (v_flags >> 8u) & 15u;
        if (_248 == 2u)
        {
            float2 param = v_world;
            uint param_1 = _428;
            uint param_2 = v_filter;
            float param_3 = v_softness;
            float _443 = directionalVisibility(param, param_1, param_2, param_3);
            vis = _443;
            if (_443 <= 0.0f)
            {
                o_light = 0.0f.xxxx;
                return;
            }
        }
        else
        {
            float _455 = atan2(_316.y, _316.x);
            float theta = _455;
            if (_455 < 0.0f)
            {
                theta += 6.283185482025146484375f;
            }
            uint _470_dummy_parameter;
            int2 _470 = int2(spvTextureSize(shadow_map, uint(0), _470_dummy_parameter));
            int _471 = _470.x;
            uint _484 = min(uint(theta / (6.283185482025146484375f / float(_471))), uint(_471 - 1));
            float _490 = _329 / max(v_shadow_ratio, 9.9999997473787516355514526367188e-05f);
            float _495 = max(v_softness * _490, 9.9999997473787516355514526367188e-05f);
            int _503 = int(_428);
            float2 param_4 = shadow_map.Load(int3(int2(int(_484), _503), 0)).xy;
            float param_5 = _490;
            float param_6 = _495;
            vis = intervalVis(param_4, param_5, param_6);
            if (v_filter != 0u)
            {
                uint _521 = uint(_471);
                uint _528 = _484 + _521;
                float2 param_7 = shadow_map.Load(int3(int2(int((_528 - 1u) % _521), _503), 0)).xy;
                float param_8 = _490;
                float param_9 = _495;
                float _561 = intervalVis(param_7, param_8, param_9);
                float2 param_10 = shadow_map.Load(int3(int2(int((_484 + 1u) % _521), _503), 0)).xy;
                float param_11 = _490;
                float param_12 = _495;
                float _569 = intervalVis(param_10, param_11, param_12);
                if (v_filter == 1u)
                {
                    vis = ((_561 * 0.25f) + (vis * 0.5f)) + (_569 * 0.25f);
                }
                else
                {
                    if (v_filter == 2u)
                    {
                        vis = 0.5f * (vis + _569);
                    }
                    else
                    {
                        float2 param_13 = shadow_map.Load(int3(int2(int((_528 - 2u) % _521), _503), 0)).xy;
                        float param_14 = _490;
                        float param_15 = _495;
                        float2 param_16 = shadow_map.Load(int3(int2(int((_484 + 2u) % _521), _503), 0)).xy;
                        float param_17 = _490;
                        float param_18 = _495;
                        vis = ((((intervalVis(param_13, param_14, param_15) * 0.1500000059604644775390625f) + (_561 * 0.20000000298023223876953125f)) + (vis * 0.300000011920928955078125f)) + (_569 * 0.20000000298023223876953125f)) + (intervalVis(param_16, param_17, param_18) * 0.1500000059604644775390625f);
                    }
                }
            }
        }
    }
    float a = ((falloff * vis) * v_energy) * v_color.w;
    float spec = 0.0f;
    float4 _674 = normal_tex.Load(int3(_257, 0));
    if (_674.w > 0.0f)
    {
        float factor = 1.0f;
        if (_248 != 3u)
        {
            float2 _692 = (_674.xy * 2.0f) - 1.0f.xx;
            float2 ldir;
            if ((_248 == 0u) || (_248 == 1u))
            {
                ldir = normalize(v_light_pos - v_world);
            }
            else
            {
                ldir = float2(cos(v_angle), sin(v_angle));
            }
            float _723 = float((v_flags >> 12u) & 255u);
            float _724 = _723 * 0.0039215688593685626983642578125f;
            float3 L;
            if (_248 == 2u)
            {
                float _732 = _723 * 0.0061599859036505222320556640625f;
                L = normalize(float3(ldir * cos(_732), max(sin(_732), 0.0500000007450580596923828125f)));
            }
            else
            {
                float zl = _724 / max(_329, 0.0199999995529651641845703125f);
                if (_724 <= 0.0f)
                {
                    zl = 0.5f;
                }
                L = normalize(float3(ldir, max(zl, 0.0500000007450580596923828125f)));
            }
            float3 _771 = float3(_692, sqrt(max(0.0f, 1.0f - dot(_692, _692))));
            factor = pow(clamp((dot(_771, L) + 0.5f) * 0.666666686534881591796875f, 0.0f, 1.0f), 1.5f);
            if (_58_surface.x > 0.0f)
            {
                float _805 = clamp(_674.z, 0.0199999995529651641845703125f, 1.0f);
                float _809 = _805 * _805;
                spec = _58_surface.x * pow(max(dot(_771, normalize(L + float3(0.0f, 0.0f, 1.0f))), 0.0f), max((2.0f / (_809 * _809)) - 2.0f, 0.0f));
            }
        }
        a *= factor;
    }
    o_light = float4(v_color.xyz * (a + spec), a);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    gl_FragCoord = stage_input.gl_FragCoord;
    gl_FragCoord.w = 1.0 / gl_FragCoord.w;
    v_flags = stage_input.v_flags;
    v_color = stage_input.v_color;
    v_cull_mask = stage_input.v_cull_mask;
    v_world = stage_input.v_world;
    v_light_pos = stage_input.v_light_pos;
    v_radius = stage_input.v_radius;
    v_angle = stage_input.v_angle;
    v_cos_inner = stage_input.v_cos_inner;
    v_cos_outer = stage_input.v_cos_outer;
    v_atten = stage_input.v_atten;
    v_filter = stage_input.v_filter;
    v_softness = stage_input.v_softness;
    v_shadow_ratio = stage_input.v_shadow_ratio;
    v_energy = stage_input.v_energy;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_light = o_light;
    return stage_output;
}
