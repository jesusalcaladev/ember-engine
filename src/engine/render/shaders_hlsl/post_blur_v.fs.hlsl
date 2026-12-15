cbuffer fs_params : register(b0)
{
    float2 _114_bloom_texel : packoffset(c0);
    float2 _114_fog : packoffset(c0.z);
    float4 _114_fade : packoffset(c1);
    float4 _114_tint : packoffset(c2);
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

float4 blur(float2 dir)
{
    return float4(((((src_tex.Sample(src_tex_smp, v_uv).xyz * 0.2270270287990570068359375f) + (src_tex.Sample(src_tex_smp, v_uv + (dir * 1.384615421295166015625f)).xyz * 0.3162162303924560546875f)) + (src_tex.Sample(src_tex_smp, v_uv - (dir * 1.384615421295166015625f)).xyz * 0.3162162303924560546875f)) + (src_tex.Sample(src_tex_smp, v_uv + (dir * 3.23076915740966796875f)).xyz * 0.0702702701091766357421875f)) + (src_tex.Sample(src_tex_smp, v_uv - (dir * 3.23076915740966796875f)).xyz * 0.0702702701091766357421875f), 1.0f);
}

void frag_main()
{
    float2 param = float2(0.0f, _114_bloom_texel.y);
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
