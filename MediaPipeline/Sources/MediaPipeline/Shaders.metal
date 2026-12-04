#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 scale;
    float2 padding;
    float4 red;
    float4 green;
    float4 blue;
};

struct Vertex {
    float4 position [[position]];
    float2 uv;
};

vertex Vertex videoVertex(uint id [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    constexpr float2 positions[] = {{-1, -1}, {1, -1}, {-1, 1}, {1, 1}};
    constexpr float2 coordinates[] = {{0, 1}, {1, 1}, {0, 0}, {1, 0}};
    return {float4(positions[id] * u.scale, 0, 1), coordinates[id]};
}

fragment float4 videoFragment(Vertex in [[stage_in]], texture2d<float> y [[texture(0)]],
                              texture2d<float> uv [[texture(1)]], constant Uniforms &u [[buffer(0)]]) {
    constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
    float4 sample = float4(y.sample(linearSampler, in.uv).r, uv.sample(linearSampler, in.uv).rg, 1);
    return float4(dot(sample, u.red), dot(sample, u.green), dot(sample, u.blue), 1);
}
