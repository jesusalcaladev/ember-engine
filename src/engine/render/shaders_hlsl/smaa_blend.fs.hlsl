cbuffer fs_params : register(b0)
{
    float2 _12_texel : packoffset(c0);
    float2 _12_inverse : packoffset(c0.z);
};

Texture2D<float4> weights_tex : register(t1);
SamplerState weights_tex_smp : register(s1);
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

void frag_main()
{
    float4 _36 = weights_tex.Sample(weights_tex_smp, v_uv);
    float _39 = _36.x;
    float2 _51 = float2(_12_inverse.y, -_12_inverse.x) * _12_texel;
    float4 _60 = src_tex.Sample(src_tex_smp, v_uv);
    float4 _68 = src_tex.Sample(src_tex_smp, v_uv - _51);
    float4 _76 = src_tex.Sample(src_tex_smp, v_uv + _51);
    float4 _83;
    if (_39 >= 0.031199999153614044189453125f)
    {
        _83 = lerp(_68, _76, _39.xxxx);
    }
    else
    {
        _83 = _60;
    }
    o_color = _83;
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    return stage_output;
}
