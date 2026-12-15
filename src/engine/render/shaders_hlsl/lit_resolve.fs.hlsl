cbuffer fs_params : register(b0)
{
    float _61_bleed : packoffset(c0);
    float _61_ao : packoffset(c0.y);
    float4 _61_ambient : packoffset(c1);
};

Texture2D<float4> src_tex : register(t0);
SamplerState src_tex_smp : register(s0);
Texture2D<float4> light_tex : register(t1);
SamplerState light_tex_smp : register(s1);
Texture2D<float4> bleed_tex : register(t2);
SamplerState bleed_tex_smp : register(s2);
Texture2D<float4> ao_tex : register(t3);
SamplerState ao_tex_smp : register(s3);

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
    float4 _24 = src_tex.Sample(src_tex_smp, v_uv);
    float _88 = _24.w;
    o_color = float4((_24.xyz * ((light_tex.Sample(light_tex_smp, v_uv).xyz + (bleed_tex.Sample(bleed_tex_smp, v_uv).xyz * _61_bleed)) + (_61_ambient.xyz * _61_ambient.w))) * (1.0f - ((ao_tex.Sample(ao_tex_smp, v_uv).x * _61_ao) * (1.0f - _88))), _88);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    return stage_output;
}
