cbuffer vs_params : register(b0)
{
    row_major float4x4 _81_vp : packoffset(c0);
};


static float4 gl_Position;
static int gl_VertexIndex;
static float2 i_half;
static float i_rot;
static float2 i_pos;
static float2 v_uv;
static float4 i_uv;
static float4 v_color;
static float4 i_color;
static float2 v_local;
static uint v_shape;
static uint4 i_packed;
static uint v_layer;
static float4 v_uv_rect;
static float v_normal_strength;

struct SPIRV_Cross_Input
{
    float2 i_pos : TEXCOORD0;
    float2 i_half : TEXCOORD1;
    float4 i_uv : TEXCOORD2;
    float4 i_color : TEXCOORD3;
    uint4 i_packed : TEXCOORD4;
    float i_rot : TEXCOORD5;
    uint gl_VertexIndex : SV_VertexID;
};

struct SPIRV_Cross_Output
{
    float2 v_uv : TEXCOORD0;
    float4 v_color : TEXCOORD1;
    float2 v_local : TEXCOORD2;
    nointerpolation uint v_shape : TEXCOORD3;
    nointerpolation uint v_layer : TEXCOORD4;
    nointerpolation float4 v_uv_rect : TEXCOORD5;
    nointerpolation float v_normal_strength : TEXCOORD6;
    float4 gl_Position : SV_Position;
};

void vert_main()
{
    float2 _29 = float2(float(gl_VertexIndex & 1), float((gl_VertexIndex >> 1) & 1));
    float2 _34 = (_29 * 2.0f) - 1.0f.xx;
    float2 _40 = _34 * i_half;
    float _45 = cos(i_rot);
    float _48 = sin(i_rot);
    float _53 = _40.x;
    float _58 = _40.y;
    gl_Position = mul(float4(i_pos + float2((_53 * _45) - (_58 * _48), (_53 * _48) + (_58 * _45)), 0.0f, 1.0f), _81_vp);
    v_uv = lerp(i_uv.xy, i_uv.zw, _29);
    v_color = i_color;
    v_local = _34;
    v_shape = i_packed.y;
    v_layer = i_packed.z;
    v_uv_rect = i_uv;
    v_normal_strength = float(i_packed.w) * 0.0078125f;
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    gl_VertexIndex = int(stage_input.gl_VertexIndex);
    i_half = stage_input.i_half;
    i_rot = stage_input.i_rot;
    i_pos = stage_input.i_pos;
    i_uv = stage_input.i_uv;
    i_color = stage_input.i_color;
    i_packed = stage_input.i_packed;
    vert_main();
    SPIRV_Cross_Output stage_output;
    stage_output.gl_Position = gl_Position;
    stage_output.v_uv = v_uv;
    stage_output.v_color = v_color;
    stage_output.v_local = v_local;
    stage_output.v_shape = v_shape;
    stage_output.v_layer = v_layer;
    stage_output.v_uv_rect = v_uv_rect;
    stage_output.v_normal_strength = v_normal_strength;
    return stage_output;
}
