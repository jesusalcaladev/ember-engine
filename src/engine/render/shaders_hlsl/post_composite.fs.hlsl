cbuffer fs_params : register(b0)
{
    float _97_exposure : packoffset(c0);
    float2 _97_fog : packoffset(c0.z);
    float4 _97_fog_color : packoffset(c1);
    float4 _97_flags : packoffset(c2);
    float2 _97_grade : packoffset(c3);
    float4 _97_fade : packoffset(c4);
    float4 _97_tint : packoffset(c5);
    float4 _97_tint_mode : packoffset(c6);
};

Texture2D<float4> src_tex : register(t0);
SamplerState src_tex_smp : register(s0);
Texture2D<float4> bloom_tex : register(t1);
SamplerState bloom_tex_smp : register(s1);

static float2 v_uv;
static float4 o_color;

struct SPIRV_Cross_Input
{
    float2 v_uv : TEXCOORD0;
};

struct SPIRV_Cross_Output
{
    float4 o_color : SV_Target0;
};

float3 tonemap(float3 c)
{
    return clamp((c * ((c * 2.5099999904632568359375f) + 0.02999999932944774627685546875f.xxx)) / ((c * ((c * 2.4300000667572021484375f) + 0.589999973773956298828125f.xxx)) + 0.14000000059604644775390625f.xxx), 0.0f.xxx, 1.0f.xxx);
}

float grainAt(float2 uv)
{
    return frac(sin(dot(uv * float2(1920.0f, 1080.0f), float2(12.98980045318603515625f, 78.233001708984375f))) * 43758.546875f) - 0.5f;
}

void frag_main()
{
    float3 c = src_tex.Sample(src_tex_smp, v_uv).xyz;
    if (_97_grade.y > 0.0f)
    {
        float2 _117 = ((v_uv - 0.5f.xx) * _97_grade.y) * 0.0199999995529651641845703125f;
        c = float3(src_tex.Sample(src_tex_smp, v_uv + _117).x, c.y, src_tex.Sample(src_tex_smp, v_uv - _117).z);
    }
    if (_97_flags.w > 0.0f)
    {
        c += (bloom_tex.Sample(bloom_tex_smp, v_uv).xyz * _97_flags.y);
    }
    c *= _97_exposure;
    if (_97_fog.y > _97_fog.x)
    {
        float _196 = clamp((length((v_uv - 0.5f.xx) * 2.0f) - _97_fog.x) / max(_97_fog.y - _97_fog.x, 9.9999999747524270787835121154785e-07f), 0.0f, 1.0f);
        c = lerp(c, _97_fog_color.xyz, (((_196 * _196) * (3.0f - (2.0f * _196))) * _97_fog_color.w).xxx);
    }
    if (_97_flags.x > 0.0f)
    {
        float3 param = c;
        c = tonemap(param);
    }
    bool _229 = _97_tint_mode.x > 0.0f;
    bool _236;
    if (_229)
    {
        _236 = _97_tint.w > 0.0f;
    }
    else
    {
        _236 = _229;
    }
    if (_236)
    {
        float _242 = clamp(_97_tint.w, 0.0f, 1.0f);
        if (_97_tint_mode.x < 1.5f)
        {
            c *= lerp(1.0f.xxx, _97_tint.xyz, _242.xxx);
        }
        else
        {
            if (_97_tint_mode.x < 2.5f)
            {
                c += (_97_tint.xyz * _242);
            }
            else
            {
                c = lerp(c, _97_tint.xyz, _242.xxx);
            }
        }
    }
    if (_97_grade.x > 0.0f)
    {
        c *= (1.0f - (smoothstep(0.3499999940395355224609375f, 1.25f, length((v_uv - 0.5f.xx) * 2.0f)) * clamp(_97_grade.x, 0.0f, 1.0f)));
    }
    if (_97_tint_mode.y > 0.0f)
    {
        float2 param_1 = v_uv;
        c += (grainAt(param_1) * _97_tint_mode.y).xxx;
    }
    if (_97_fade.w > 0.0f)
    {
        c = lerp(c, _97_fade.xyz, _97_fade.w.xxx);
    }
    o_color = float4(c, 1.0f);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    return stage_output;
}
