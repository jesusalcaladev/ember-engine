Texture2D<float4> atlas_normal_tex : register(t0);
SamplerState atlas_normal_tex_smp : register(s0);

static float2 v_uv;
static float4 o_color;
static float4 v_color;
static float o_layer;
static uint v_layer;
static float4 o_normal;
static float2 v_local;
static uint v_shape;
static float4 v_uv_rect;
static float v_normal_strength;

struct SPIRV_Cross_Input
{
    float2 v_uv : TEXCOORD0;
    float4 v_color : TEXCOORD1;
    float2 v_local : TEXCOORD2;
    nointerpolation uint v_shape : TEXCOORD3;
    nointerpolation uint v_layer : TEXCOORD4;
    nointerpolation float4 v_uv_rect : TEXCOORD5;
    nointerpolation float v_normal_strength : TEXCOORD6;
};

struct SPIRV_Cross_Output
{
    float4 o_color : SV_Target0;
    float o_layer : SV_Target1;
    float4 o_normal : SV_Target2;
};

void frag_main()
{
    o_color = v_color;
    o_layer = float(v_layer) * 0.0039215688593685626983642578125f;
    o_normal = float4(0.5f, 0.5f, atlas_normal_tex.Sample(atlas_normal_tex_smp, v_uv).z, 0.0f);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    v_color = stage_input.v_color;
    v_layer = stage_input.v_layer;
    v_local = stage_input.v_local;
    v_shape = stage_input.v_shape;
    v_uv_rect = stage_input.v_uv_rect;
    v_normal_strength = stage_input.v_normal_strength;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    stage_output.o_layer = o_layer;
    stage_output.o_normal = o_normal;
    return stage_output;
}
