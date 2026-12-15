Texture2D<float4> ui_texture : register(t0);
SamplerState ui_texture_smp : register(s0);

static float2 v_uv;
static float4 v_color;
static float4 o_color;

struct SPIRV_Cross_Input
{
    float4 v_color : TEXCOORD0;
    float2 v_uv : TEXCOORD1;
};

struct SPIRV_Cross_Output
{
    float4 o_color : SV_Target0;
};

float srgb_to_linear(float c)
{
    if (c <= 0.040449999272823333740234375f)
    {
        return c * 0.077399380505084991455078125f;
    }
    return pow((c + 0.054999999701976776123046875f) * 0.947867333889007568359375f, 2.400000095367431640625f);
}

void frag_main()
{
    float4 _48 = ui_texture.Sample(ui_texture_smp, v_uv);
    float param = v_color.x;
    float param_1 = v_color.y;
    float param_2 = v_color.z;
    o_color = float4(float3(srgb_to_linear(param), srgb_to_linear(param_1), srgb_to_linear(param_2)) * _48.xyz, v_color.w * _48.w);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    v_color = stage_input.v_color;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    return stage_output;
}
