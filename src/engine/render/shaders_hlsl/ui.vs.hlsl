cbuffer vs_params : register(b0)
{
    float2 _15_target_size : packoffset(c0);
    float2 _15_pad : packoffset(c0.z);
};


static float4 gl_Position;
static float2 i_pos;
static float4 v_color;
static float4 i_color;
static float2 v_uv;
static float2 i_uv;

struct SPIRV_Cross_Input
{
    float2 i_pos : TEXCOORD0;
    float4 i_color : TEXCOORD1;
    float2 i_uv : TEXCOORD2;
};

struct SPIRV_Cross_Output
{
    float4 v_color : TEXCOORD0;
    float2 v_uv : TEXCOORD1;
    float4 gl_Position : SV_Position;
};

void vert_main()
{
    float2 _26 = ((i_pos / _15_target_size) * 2.0f) - 1.0f.xx;
    gl_Position = float4(_26.x, -_26.y, 0.0f, 1.0f);
    v_color = i_color;
    v_uv = i_uv;
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    i_pos = stage_input.i_pos;
    i_color = stage_input.i_color;
    i_uv = stage_input.i_uv;
    vert_main();
    SPIRV_Cross_Output stage_output;
    stage_output.gl_Position = gl_Position;
    stage_output.v_color = v_color;
    stage_output.v_uv = v_uv;
    return stage_output;
}
