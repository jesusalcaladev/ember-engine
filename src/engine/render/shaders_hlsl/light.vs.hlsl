cbuffer vs_params : register(b0)
{
    row_major float4x4 _41_vp : packoffset(c0);
};


static float4 gl_Position;
static int gl_VertexIndex;
static float2 i_pos;
static float2 i_half;
static float2 v_light_pos;
static float2 v_world;
static float v_radius;
static float2 i_radius_extent;
static float v_shadow_ratio;
static float v_energy;
static float2 i_cos_inner_energy;
static float v_atten;
static float2 i_atten_soft;
static float v_softness;
static float v_cos_outer;
static float2 i_angle_cos;
static float v_cos_inner;
static float v_angle;
static uint v_flags;
static uint i_flags;
static uint v_filter;
static float4 v_color;
static float4 i_color;
static uint v_cull_mask;
static uint i_cull_mask;

struct SPIRV_Cross_Input
{
    float2 i_pos : TEXCOORD0;
    float2 i_radius_extent : TEXCOORD1;
    float2 i_half : TEXCOORD2;
    float2 i_angle_cos : TEXCOORD3;
    float2 i_cos_inner_energy : TEXCOORD4;
    float4 i_color : TEXCOORD5;
    float2 i_atten_soft : TEXCOORD6;
    uint i_flags : TEXCOORD7;
    uint i_cull_mask : TEXCOORD8;
    uint gl_VertexIndex : SV_VertexID;
};

struct SPIRV_Cross_Output
{
    float2 v_light_pos : TEXCOORD0;
    float2 v_world : TEXCOORD1;
    float v_radius : TEXCOORD2;
    float v_energy : TEXCOORD3;
    float v_atten : TEXCOORD4;
    float v_softness : TEXCOORD5;
    float v_cos_outer : TEXCOORD6;
    float v_cos_inner : TEXCOORD7;
    float v_angle : TEXCOORD8;
    float v_shadow_ratio : TEXCOORD9;
    nointerpolation uint v_flags : TEXCOORD10;
    nointerpolation uint v_filter : TEXCOORD11;
    nointerpolation float4 v_color : TEXCOORD12;
    nointerpolation uint v_cull_mask : TEXCOORD13;
    float4 gl_Position : SV_Position;
};

void vert_main()
{
    float2 _52 = i_pos + (((float2(float(gl_VertexIndex & 1), float((gl_VertexIndex >> 1) & 1)) * 2.0f) - 1.0f.xx) * i_half);
    gl_Position = mul(float4(_52, 0.0f, 1.0f), _41_vp);
    v_light_pos = i_pos;
    v_world = _52;
    v_radius = i_radius_extent.x;
    v_shadow_ratio = i_radius_extent.y;
    v_energy = i_cos_inner_energy.y;
    v_atten = i_atten_soft.x;
    v_softness = i_atten_soft.y;
    v_cos_outer = i_angle_cos.y;
    v_cos_inner = i_cos_inner_energy.x;
    v_angle = i_angle_cos.x;
    v_flags = i_flags;
    v_filter = (i_flags >> uint(5)) & 3u;
    v_color = i_color;
    v_cull_mask = i_cull_mask;
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    gl_VertexIndex = int(stage_input.gl_VertexIndex);
    i_pos = stage_input.i_pos;
    i_half = stage_input.i_half;
    i_radius_extent = stage_input.i_radius_extent;
    i_cos_inner_energy = stage_input.i_cos_inner_energy;
    i_atten_soft = stage_input.i_atten_soft;
    i_angle_cos = stage_input.i_angle_cos;
    i_flags = stage_input.i_flags;
    i_color = stage_input.i_color;
    i_cull_mask = stage_input.i_cull_mask;
    vert_main();
    SPIRV_Cross_Output stage_output;
    stage_output.gl_Position = gl_Position;
    stage_output.v_light_pos = v_light_pos;
    stage_output.v_world = v_world;
    stage_output.v_radius = v_radius;
    stage_output.v_shadow_ratio = v_shadow_ratio;
    stage_output.v_energy = v_energy;
    stage_output.v_atten = v_atten;
    stage_output.v_softness = v_softness;
    stage_output.v_cos_outer = v_cos_outer;
    stage_output.v_cos_inner = v_cos_inner;
    stage_output.v_angle = v_angle;
    stage_output.v_flags = v_flags;
    stage_output.v_filter = v_filter;
    stage_output.v_color = v_color;
    stage_output.v_cull_mask = v_cull_mask;
    return stage_output;
}
