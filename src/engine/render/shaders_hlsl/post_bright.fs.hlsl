cbuffer fs_params : register(b0)
{
    float2 _47_fog : packoffset(c0);
    float4 _47_flags : packoffset(c1);
    float4 _47_fade : packoffset(c2);
    float4 _47_tint : packoffset(c3);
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
    return dot(c, float3(0.2125999927520751953125f, 0.715200006961822509765625f, 0.072200000286102294921875f));
}

void frag_main()
{
    float3 _38 = src_tex.Sample(src_tex_smp, v_uv).xyz;
    float3 param = _38;
    float _60 = max(_47_flags.z * 0.3300000131130218505859375f, 9.9999997473787516355514526367188e-05f);
    float _73 = clamp(((luma(param) - _47_flags.z) + _60) / (2.0f * _60), 0.0f, 1.0f);
    o_color = float4((_38 * _73) * _73, 1.0f);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    return stage_output;
}
