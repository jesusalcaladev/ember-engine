cbuffer fs_params : register(b0)
{
    float2 _30_texel : packoffset(c0);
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
    float _53 = -_30_texel.x;
    float _57 = -_30_texel.y;
    float3 param = src_tex.Sample(src_tex_smp, v_uv + float2(_53, _57)).xyz;
    float _64 = luma(param);
    float3 param_1 = src_tex.Sample(src_tex_smp, v_uv + float2(_30_texel.x, _57)).xyz;
    float _80 = luma(param_1);
    float3 param_2 = src_tex.Sample(src_tex_smp, v_uv + float2(_53, _30_texel.y)).xyz;
    float _96 = luma(param_2);
    float3 param_3 = src_tex.Sample(src_tex_smp, v_uv + _30_texel).xyz;
    float _111 = luma(param_3);
    float3 param_4 = src_tex.Sample(src_tex_smp, v_uv).xyz;
    float _120 = luma(param_4);
    float _140 = max(_120, max(max(_64, _80), max(_96, _111)));
    if ((_140 - min(_120, min(min(_64, _80), min(_96, _111)))) < max(0.031199999153614044189453125f, _140 * 0.125f))
    {
        o_color = 0.0f.xxxx;
        return;
    }
    float _162 = abs(_120 - _64);
    float _167 = abs(_120 - _80);
    float _172 = abs(_120 - _96);
    float _185 = min(_162, min(min(_167, _172), abs(_120 - _111)));
    bool _192 = _162 == _162;
    o_color = float4((float2((_192 || (_172 <= _185)) ? (-1.0f) : 1.0f, (_192 || (_167 <= _185)) ? (-1.0f) : 1.0f) * 0.5f) + 0.5f.xx, 0.0f, 1.0f);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    return stage_output;
}
