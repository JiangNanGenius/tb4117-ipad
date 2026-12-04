#include <metal_stdlib>
using namespace metal;

struct Geometry {
    float4 visibleOriginAndStep;
    float4 thermalOriginAndRight;
    float4 thermalDownAndStrength;
    float4 fieldScale;
};

constexpr sampler linearPixels(coord::pixel, address::clamp_to_edge, filter::linear);

kernel void renderThermalColor(texture2d<float, access::sample> visible [[texture(0)]],
                               texture2d<float, access::sample> thermal [[texture(1)]],
                               texture2d<float, access::write> output [[texture(2)]],
                               constant Geometry& g [[buffer(0)]],
                               uint2 index [[thread_position_in_grid]]) {
    if (index.x >= output.get_width() || index.y >= output.get_height()) return;
    const float2 pixel = float2(index) + 0.5f;
    const float2 v = g.visibleOriginAndStep.xy + pixel * g.visibleOriginAndStep.zw;
    const float2 t = g.thermalOriginAndRight.xy + pixel.x * g.thermalOriginAndRight.zw +
                     pixel.y * g.thermalDownAndStrength.xy;
    const float3 camera = visible.sample(linearPixels, v).rgb;
    const float4 field = thermal.sample(linearPixels, t * g.fieldScale.xy);
    const float3 heat = field.rgb / max(field.a, 0.00001f);
    const float3 weights(0.2126f, 0.7152f, 0.0722f);
    const float light = dot(camera, weights);
    const float3 chroma = mix(camera - light, heat - dot(heat, weights), g.thermalDownAndStrength.z * field.a);
    // Bound the chroma instead of clipping RGB channels, so the camera provides all luminance.
    const float positive = max(0.00001f, max(chroma.r, max(chroma.g, chroma.b)));
    const float negative = max(0.00001f, -min(chroma.r, min(chroma.g, chroma.b)));
    const float gamut = min(1.f, min(light / negative, (1.f - light) / positive));
    output.write(float4(light + chroma * gamut, 1.f), index);
}
