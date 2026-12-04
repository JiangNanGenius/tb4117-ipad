#include <metal_stdlib>
using namespace metal;

struct Geometry {
    float4 visibleOriginAndStep;
    float4 thermalOriginAndRight;
    float4 thermalDownAndDetail;
    float4 guideOriginAndRight;
    float4 guideDownAndPadding;
};

constexpr sampler linearPixels(coord::pixel, address::clamp_to_edge, filter::linear);

static float luma(float3 color) {
    return dot(color, float3(0.2126f, 0.7152f, 0.0722f));
}

static float visibleLuma(texture2d<float> image, float2 point) {
    return luma(image.sample(linearPixels, point).rgb);
}

static float localAverage(texture2d<float> visible, float2 point, float center, float radius) {
    float horizontal = visibleLuma(visible, point - float2(radius, 0)) + visibleLuma(visible, point + float2(radius, 0));
    float vertical = visibleLuma(visible, point - float2(0, radius)) + visibleLuma(visible, point + float2(0, radius));
    return center * 0.4f + (horizontal + vertical) * 0.15f;
}

kernel void renderThermalDetail(texture2d<float, access::sample> visible [[texture(0)]],
                                texture2d<float, access::sample> thermal [[texture(1)]],
                                texture2d<float, access::write> output [[texture(2)]],
                                constant Geometry& g [[buffer(0)]],
                                uint2 index [[thread_position_in_grid]]) {
    if (index.x >= output.get_width() || index.y >= output.get_height()) return;
    float2 pixel = float2(index) + 0.5f;
    float2 v = g.visibleOriginAndStep.xy + pixel * g.visibleOriginAndStep.zw;
    float2 t = g.thermalOriginAndRight.xy + pixel.x * g.thermalOriginAndRight.zw + pixel.y * g.thermalDownAndDetail.xy;
    float center = visibleLuma(visible, v);
    float2 base = floor(t - 0.5f) + 0.5f;
    float3 heat = 0;
    float total = 0;
    float3 original = thermal.sample(linearPixels, t).rgb;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float2 sample = base + float2(x, y);
            float2 registered = g.guideOriginAndRight.xy + sample.x * g.guideOriginAndRight.zw +
                                sample.y * g.guideDownAndPadding.xy;
            float3 temperatureColor = thermal.sample(linearPixels, sample).rgb;
            float intensityDifference = visibleLuma(visible, registered) - center;
            float3 colorDifference = temperatureColor - original;
            float2 distance = sample - t;
            float weight = fast::exp(-1.25f * dot(distance, distance) - 16.f * intensityDifference * intensityDifference -
                                     1.8f * dot(colorDifference, colorDifference));
            heat += temperatureColor * weight;
            total += weight;
        }
    }
    heat = mix(original, heat / max(total, 0.001f), 0.62f);

    float fine = localAverage(visible, v, center, 1.6f);
    float coarse = localAverage(visible, v, center, 5.0f);
    float2 visibleEdge = float2(visibleLuma(visible, v + float2(2, 0)) - visibleLuma(visible, v - float2(2, 0)),
                                visibleLuma(visible, v + float2(0, 2)) - visibleLuma(visible, v - float2(0, 2)));
    float2 dx = normalize(g.thermalOriginAndRight.zw);
    float2 dy = normalize(g.thermalDownAndDetail.xy);
    float2 thermalEdge = float2(luma(thermal.sample(linearPixels, t + dx).rgb - thermal.sample(linearPixels, t - dx).rgb),
                                luma(thermal.sample(linearPixels, t + dy).rgb - thermal.sample(linearPixels, t - dy).rgb));
    float agreement = abs(dot(visibleEdge, thermalEdge)) / max(length(visibleEdge) * length(thermalEdge), 0.002f);
    float weight = mix(0.18f, 0.88f, clamp(agreement, 0.0f, 1.0f));
    float detail = clamp(0.85f * (center - fine) + 0.28f * (fine - coarse), -0.13f, 0.13f);
    float delta = detail * weight * g.thermalDownAndDetail.z;
    // Adding equal RGB detail changes luminance while retaining the thermal palette.
    delta = clamp(delta, -min(heat.r, min(heat.g, heat.b)), 1.f - max(heat.r, max(heat.g, heat.b)));
    output.write(float4(heat + delta, 1.f), index);
}
