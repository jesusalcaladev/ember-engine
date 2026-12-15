static float4 gl_Position;
static int gl_VertexIndex;
static float2 v_uv;

struct SPIRV_Cross_Input
{
    uint gl_VertexIndex : SV_VertexID;
};

struct SPIRV_Cross_Output
{
    float2 v_uv : TEXCOORD0;
    float4 gl_Position : SV_Position;
};

void vert_main()
{
    float _32 = (float((gl_VertexIndex << 1) & 2) * 4.0f) - 1.0f;
    float _37 = (float(gl_VertexIndex & 2) * 4.0f) - 1.0f;
    gl_Position = float4(_32, _37, 0.0f, 1.0f);
    v_uv = (float2(_32, _37) * 0.5f) + 0.5f.xx;
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    gl_VertexIndex = int(stage_input.gl_VertexIndex);
    vert_main();
    SPIRV_Cross_Output stage_output;
    stage_output.gl_Position = gl_Position;
    stage_output.v_uv = v_uv;
    return stage_output;
}
