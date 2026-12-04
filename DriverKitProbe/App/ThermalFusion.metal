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
    const float3 weights(0.2126f, 0.7152f, 0.0722f);
    const float light = dot(camera, weights);
    float3 heat = field.rgb / max(field.a, 0.00001f);
    float amount = g.thermalDownAndStrength.z * field.a;
    if (g.thermalDownAndStrength.w > 0.5f && amount > 0.f) {
        const float2 vX = v + float2(3.f * g.visibleOriginAndStep.z, 0.f);
        const float2 vY = v + float2(0.f, 3.f * g.visibleOriginAndStep.w);
        const float2 tX = (t + 3.f * g.thermalOriginAndRight.zw) * g.fieldScale.xy;
        const float2 tY = (t + 3.f * g.thermalDownAndStrength.xy) * g.fieldScale.xy;
        const float2 u(dot(visible.sample(linearPixels, vX).rgb - camera, weights),
                       dot(visible.sample(linearPixels, vY).rgb - camera, weights));
        const float2 h(dot(thermal.sample(linearPixels, tX).rgb - field.rgb, weights),
                       dot(thermal.sample(linearPixels, tY).rgb - field.rgb, weights));
        const float support = smoothstep(0.045f, 0.14f, min(length(u), length(h)));
        const float parallel = abs(dot(u, h)) / max(0.00001f, length(u) * length(h));
        amount *= 1.f - 0.48f * support * (1.f - smoothstep(0.35f, 0.8f, parallel));
    }
    const float style = g.fieldScale.z;
    const float polarity = g.fieldScale.w;
    if (style > 0.5f) {
        const float luma = dot(heat, weights);
        const float level = polarity > 0.5f ? luma : (polarity < -0.5f ? 1.f - luma : clamp(luma + 0.30f * (heat.r - heat.b), 0.f, 1.f));
        if (style < 1.5f) {
            amount *= smoothstep(0.32f, 0.78f, level);
            heat = mix(float3(0.91f, 0.40f, 0.13f), float3(1.f, 0.71f, 0.25f), smoothstep(0.52f, 1.f, level));
        } else {
            amount *= 0.68f;
            heat = mix(float3(0.25f, 0.52f, 0.68f), float3(0.99f, 0.48f, 0.17f), smoothstep(0.15f, 0.89f, level));
        }
    }
    const float3 chroma = mix(camera - light, heat - dot(heat, weights), amount);
    // Bound the chroma instead of clipping RGB channels, so the camera provides all luminance.
    const float positive = max(0.00001f, max(chroma.r, max(chroma.g, chroma.b)));
    const float negative = max(0.00001f, -min(chroma.r, min(chroma.g, chroma.b)));
    const float gamut = min(1.f, min(light / negative, (1.f - light) / positive));
    output.write(float4(light + chroma * gamut, 1.f), index);
}
