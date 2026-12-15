cbuffer fs_params : register(b1)
{
    float2 _54_texel : packoffset(c0);
    float2 _54_inverse : packoffset(c0.z);
    float2 _54_pad : packoffset(c1);
};

Texture2D<float4> atlas_tex : register(t0);
SamplerState atlas_tex_smp : register(s0);
Texture2D<float4> atlas_normal_tex : register(t1);
SamplerState atlas_normal_tex_smp : register(s1);

static float2 v_uv;
static uint v_shape;
static float2 v_local;
static float4 v_uv_rect;
static float4 o_color;
static float4 v_color;
static float o_layer;
static uint v_layer;
static float v_normal_strength;
static float4 o_normal;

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

float rect_alpha(float2 uv, float4 rect)
{
    return atlas_tex.Sample(atlas_tex_smp, clamp(uv, rect.xy, rect.zw)).w;
}

void frag_main()
{
    float2 _86 = clamp(v_uv + (min(0.5f, min(min(v_uv.x, 1.0f - v_uv.x) * _54_texel.x, min(v_uv.y, 1.0f - v_uv.y) * _54_texel.y)).xx * sign(v_uv - 0.5f.xx)), 0.0f.xx, 1.0f.xx);
    if (v_shape == 1u)
    {
        if (dot(v_local, v_local) > 1.0f)
        {
            discard;
        }
    }
    float4 _122 = atlas_normal_tex.Sample(atlas_normal_tex_smp, clamp(_86, v_uv_rect.xy, v_uv_rect.zw));
    o_color = v_color * atlas_tex.Sample(atlas_tex_smp, _86);
    o_layer = float(v_layer) * 0.0039215688593685626983642578125f;
    float _140 = clamp(v_normal_strength, 0.0f, 2.0f);
    float2 _150 = float2(_54_inverse.x, 0.0f);
    float2 param = _86 - _150;
    float4 param_1 = v_uv_rect;
    float _155 = rect_alpha(param, param_1);
    float2 param_2 = _86 + _150;
    float4 param_3 = v_uv_rect;
    float _165 = rect_alpha(param_2, param_3);
    float2 _170 = float2(0.0f, _54_inverse.y);
    float2 param_4 = _86 - _170;
    float4 param_5 = v_uv_rect;
    float _175 = rect_alpha(param_4, param_5);
    float2 param_6 = _86 + _170;
    float4 param_7 = v_uv_rect;
    float _185 = rect_alpha(param_6, param_7);
    float2 _193 = float2(_165 - _155, _185 - _175);
    float _196 = length(_193);
    float2 dir = 0.0f.xx;
    if (_196 > 9.9999997473787516355514526367188e-06f)
    {
        dir = _193 / _196.xx;
    }
    float2 enc = clamp(0.5f.xx + ((dir * 0.5f) * _140), 0.0f.xx, 1.0f.xx);
    if (_122.w > 0.5f)
    {
        enc = clamp(((((_122.xy * 2.0f) - 1.0f.xx) * _140) * 0.5f) + 0.5f.xx, 0.0f.xx, 1.0f.xx);
    }
    o_normal = float4(enc, _122.z, _140);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    v_uv = stage_input.v_uv;
    v_shape = stage_input.v_shape;
    v_local = stage_input.v_local;
    v_uv_rect = stage_input.v_uv_rect;
    v_color = stage_input.v_color;
    v_layer = stage_input.v_layer;
    v_normal_strength = stage_input.v_normal_strength;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output.o_color = o_color;
    stage_output.o_layer = o_layer;
    stage_output.o_normal = o_normal;
    return stage_output;
}
