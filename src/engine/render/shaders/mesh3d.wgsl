// 3D-ready mesh shader — INSTANCED model matrices.
//
// One 80-byte instance record (64 B column-major model matrix + RGBA tint)
// and 36 generated cube corners, so there is no vertex buffer for geometry:
// the same trick the 2D sprite shader uses, extended to a third axis. WebGPU
// depth is [0, 1], matching core.math3d's projections.

struct Globals {
    // Column-major view-projection, written once per scene pass.
    vp: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> globals: Globals;

struct Instance {
    @location(0) col0: vec4f,
    @location(1) col1: vec4f,
    @location(2) col2: vec4f,
    @location(3) col3: vec4f,
    @location(4) color: vec4f,
};

struct Out {
    @builtin(position) position: vec4f,
    @location(0) color: vec4f,
    @location(1) layer: f32,
    @location(2) normal: vec4f,
};

// Six faces, two triangles each. WGSL has no geometry shader; generating the
// corners from vertex_index keeps the CPU upload to matrices only.
const corners = array<vec3f, 36>(
    // +X
    vec3f(0.5, -0.5, -0.5), vec3f(0.5, 0.5, -0.5), vec3f(0.5, 0.5, 0.5),
    vec3f(0.5, -0.5, -0.5), vec3f(0.5, 0.5, 0.5), vec3f(0.5, -0.5, 0.5),
    // -X
    vec3f(-0.5, -0.5, 0.5), vec3f(-0.5, 0.5, 0.5), vec3f(-0.5, 0.5, -0.5),
    vec3f(-0.5, -0.5, 0.5), vec3f(-0.5, 0.5, -0.5), vec3f(-0.5, -0.5, -0.5),
    // +Y
    vec3f(-0.5, 0.5, -0.5), vec3f(-0.5, 0.5, 0.5), vec3f(0.5, 0.5, 0.5),
    vec3f(-0.5, 0.5, -0.5), vec3f(0.5, 0.5, 0.5), vec3f(0.5, 0.5, -0.5),
    // -Y
    vec3f(-0.5, -0.5, 0.5), vec3f(-0.5, -0.5, -0.5), vec3f(0.5, -0.5, -0.5),
    vec3f(-0.5, -0.5, 0.5), vec3f(0.5, -0.5, -0.5), vec3f(0.5, -0.5, 0.5),
    // +Z
    vec3f(-0.5, -0.5, 0.5), vec3f(0.5, -0.5, 0.5), vec3f(0.5, 0.5, 0.5),
    vec3f(-0.5, -0.5, 0.5), vec3f(0.5, 0.5, 0.5), vec3f(-0.5, 0.5, 0.5),
    // -Z
    vec3f(0.5, -0.5, -0.5), vec3f(-0.5, -0.5, -0.5), vec3f(-0.5, 0.5, -0.5),
    vec3f(0.5, -0.5, -0.5), vec3f(-0.5, 0.5, -0.5), vec3f(0.5, 0.5, -0.5),
);

@vertex
fn vs_main(@builtin(vertex_index) vi: u32, inst: Instance) -> Out {
    let model = mat4x4f(inst.col0, inst.col1, inst.col2, inst.col3);
    let world = model * vec4f(corners[vi], 1.0);
    var out: Out;
    out.position = globals.vp * world;
    out.color = inst.color;
    // The light-layer target uses 1.0 as WILDCARD; a mesh has no 2D layer.
    out.layer = 1.0;
    out.normal = vec4f(0.5, 0.5, 0.0, 0.0);
    return out;
}

struct FragOut {
    @location(0) color: vec4f,
    @location(1) layer: f32,
    @location(2) normal: vec4f,
};

@fragment
fn fs_main(in: Out) -> FragOut {
    var out: FragOut;
    out.color = in.color;
    out.layer = in.layer;
    out.normal = in.normal;
    return out;
}
