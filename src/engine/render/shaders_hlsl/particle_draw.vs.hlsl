struct Particle
{
    float2 pos;
    float2 vel;
    float age;
    float life;
    float size0;
    float size1;
    float rot;
    float rot_v;
    uint color0;
    uint color1;
    uint alive;
    uint next;
    uint atlas;
    uint _pad;
};

ByteAddressBuffer _49 : register(t0);
cbuffer vs_params : register(b0)
{
    row_major float4x4 _194_vp : packoffset(c0);
};


static float4 gl_Position;
static int gl_VertexIndex;
static int gl_InstanceIndex;
static float4 v_color;

struct SPIRV_Cross_Input
{
    uint gl_VertexIndex : SV_VertexID;
    uint gl_InstanceIndex : SV_InstanceID;
};

struct SPIRV_Cross_Output
{
    float4 v_color : TEXCOORD0;
    float4 gl_Position : SV_Position;
};

float4 unpackColor(uint c)
{
    return float4(float((c >> 24u) & 255u) * 0.0039215688593685626983642578125f, float((c >> 16u) & 255u) * 0.0039215688593685626983642578125f, float((c >> 8u) & 255u) * 0.0039215688593685626983642578125f, float(c & 255u) * 0.0039215688593685626983642578125f);
}

void vert_main()
{
    Particle _57;
    _57.pos = asfloat(_49.Load2(gl_InstanceIndex * 64 + 0));
    _57.vel = asfloat(_49.Load2(gl_InstanceIndex * 64 + 8));
    _57.age = asfloat(_49.Load(gl_InstanceIndex * 64 + 16));
    _57.life = asfloat(_49.Load(gl_InstanceIndex * 64 + 20));
    _57.size0 = asfloat(_49.Load(gl_InstanceIndex * 64 + 24));
    _57.size1 = asfloat(_49.Load(gl_InstanceIndex * 64 + 28));
    _57.rot = asfloat(_49.Load(gl_InstanceIndex * 64 + 32));
    _57.rot_v = asfloat(_49.Load(gl_InstanceIndex * 64 + 36));
    _57.color0 = _49.Load(gl_InstanceIndex * 64 + 40);
    _57.color1 = _49.Load(gl_InstanceIndex * 64 + 44);
    _57.alive = _49.Load(gl_InstanceIndex * 64 + 48);
    _57.next = _49.Load(gl_InstanceIndex * 64 + 52);
    _57.atlas = _49.Load(gl_InstanceIndex * 64 + 56);
    _57._pad = _49.Load(gl_InstanceIndex * 64 + 60);
    if (_57.alive == 0u)
    {
        gl_Position = float4(0.0f, 0.0f, 0.0f, 1.0f);
        v_color = 0.0f.xxxx;
        return;
    }
    float _129 = clamp(_57.age / max(_57.life, 9.9999997473787516355514526367188e-05f), 0.0f, 1.0f);
    float2 _162 = ((float2(float(gl_VertexIndex & 1), float((gl_VertexIndex >> 1) & 1)) * 2.0f) - 1.0f.xx) * (lerp(_57.size0, _57.size1, _129).xx * 0.5f);
    float _166 = cos(_57.rot);
    float _170 = sin(_57.rot);
    float _173 = _162.x;
    float _177 = _162.y;
    gl_Position = mul(float4(_57.pos + float2((_173 * _166) - (_177 * _170), (_173 * _170) + (_177 * _166)), 0.0f, 1.0f), _194_vp);
    uint param = _57.color0;
    uint param_1 = _57.color1;
    v_color = lerp(unpackColor(param), unpackColor(param_1), _129.xxxx);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    gl_VertexIndex = int(stage_input.gl_VertexIndex);
    gl_InstanceIndex = int(stage_input.gl_InstanceIndex);
    vert_main();
    SPIRV_Cross_Output stage_output;
    stage_output.gl_Position = gl_Position;
    stage_output.v_color = v_color;
    return stage_output;
}
