cbuffer fs_params : register(b0)
{
    float2 _95_texel : packoffset(c0);
    float _95_bleed : packoffset(c0.z);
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

float4 blur(float2 delta)
{
    return float4(((((src_tex.Sample(src_tex_smp, v_uv).xyz * 0.375f) + (src_tex.Sample(src_tex_smp, v_uv + delta).xyz * 0.25f)) + (src_tex.Sample(src_tex_smp, v_uv - delta).xyz * 0.25f)) + (src_tex.Sample(src_tex_smp, v_uv + (delta * 2.0f)).xyz * 0.0625f)) + (src_tex.Sample(src_tex_smp, v_uv - (delta * 2.0f)).xyz * 0.0625f), 1.0f);
}

void frag_main()
{
    float2 param = float2(_95_texel.x, 0.0f);
    o_color = blur(param);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    return stage_output;
}
