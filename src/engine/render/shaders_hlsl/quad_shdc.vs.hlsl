cbuffer params : register(b0)
{
    row_major float4x4 _19_mvp : packoffset(c0);
};


static float4 gl_Position;
static float2 i_pos;
static float4 v_color;
static float4 i_color;

struct SPIRV_Cross_Input
{
    float2 i_pos : TEXCOORD0;
    float4 i_color : TEXCOORD1;
};

struct SPIRV_Cross_Output
{
    float4 v_color : TEXCOORD0;
    float4 gl_Position : SV_Position;
};

void vert_main()
{
    gl_Position = mul(float4(i_pos, 0.0f, 1.0f), _19_mvp);
    v_color = i_color;
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    i_pos = stage_input.i_pos;
    i_color = stage_input.i_color;
    vert_main();
    SPIRV_Cross_Output stage_output;
    stage_output.gl_Position = gl_Position;
    stage_output.v_color = v_color;
    return stage_output;
}
