cbuffer fs_params : register(b0)
{
    float2 _30_texel : packoffset(c0);
    float2 _30_params : packoffset(c0.z);
};

Texture2D<float4> src_tex : register(t0);
SamplerState src_tex_smp : register(s0);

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

float luma(float3 c)
{
    return dot(c, float3(0.2989999949932098388671875f, 0.58700001239776611328125f, 0.114000000059604644775390625f));
}

void frag_main()
{
    float4 _49 = src_tex.Sample(src_tex_smp, v_uv);
    float2 _57 = (_49.xy * 2.0f) - 1.0f.xx;
    float2 _76 = float2(_57.y, -_57.x) * _30_texel;
    float3 param = src_tex.Sample(src_tex_smp, v_uv - _76).xyz;
    float _81 = luma(param);
    float3 param_1 = src_tex.Sample(src_tex_smp, v_uv + _76).xyz;
    float _94 = luma(param_1);
    float2 _102 = _57 * _30_texel;
    float3 param_2 = src_tex.Sample(src_tex_smp, v_uv + _102).xyz;
    float _107 = luma(param_2);
    float3 param_3 = src_tex.Sample(src_tex_smp, v_uv - _102).xyz;
    float _120 = luma(param_3);
    float3 param_4 = src_tex.Sample(src_tex_smp, v_uv).xyz;
    float _129 = luma(param_4);
    float _149 = max(_129, max(max(_81, _94), max(_107, _120)));
    bool _161 = dot(_57, _57) >= 0.25f;
    bool _171;
    if (_161)
    {
        _171 = (_149 - min(_129, min(min(_81, _94), min(_107, _120)))) >= max(0.031199999153614044189453125f, _149 * 0.125f);
    }
    else
    {
        _171 = _161;
    }
    float _176 = abs(_129 - _81);
    float _208;
    if (_171)
    {
        _208 = 0.5f - (0.5f * clamp(min(min(min(min(_176, _176), abs(_129 - _94)), abs(_129 - _107)), abs(_129 - _120)) / _30_params.x, 0.0f, 1.0f));
    }
    else
    {
        _208 = 0.0f;
    }
    o_color = float4(_208, _208, _208, 1.0f);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    return stage_output;
}
