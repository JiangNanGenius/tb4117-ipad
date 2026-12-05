#include <metal_stdlib>
using namespace metal;

struct Geometry {
    float4 visibleOriginAndStep;
    float4 thermalOriginAndRight;
    float4 thermalDownAndStyle;
    float4 fieldToVisible;
    float4 guidance;
    float4 nearOffsetAndRight;
    float4 nearDown;
    float4 mesh;
    float4 palette[5];
};

constexpr sampler linearPixels(coord::pixel, address::clamp_to_edge, filter::linear);
constant float3 luminance = float3(0.2126f, 0.7152f, 0.0722f);

static float2 registration(float2 visible, constant Geometry& g, constant float2* knots) {
    const int columns = int(g.mesh.z), rows = int(g.mesh.w);
    const float2 p = clamp(visible * g.mesh.xy, float2(0.f), g.mesh.zw - 1.f);
    const int2 cell = min(int2(p), int2(columns - 2, rows - 2));
    const float2 f = p - float2(cell);
    const int start = cell.y * columns + cell.x;
    const float4 weights = float4((1.f - f.x) * (1.f - f.y), f.x * (1.f - f.y), (1.f - f.x) * f.y, f.x * f.y);
    float2 reference = knots[start + (f.x >= 0.5f ? 1 : 0) + (f.y >= 0.5f ? columns : 0)];
    if (reference.y == 0.f) {
        float strength = 0.06f;
        for (int i = 0; i < 4; ++i) {
            const float2 knot = knots[start + i % 2 + (i / 2) * columns];
            const float support = knot.y * weights[i];
            if (support > strength) { reference = knot; strength = support; }
        }
    }
    float2 sum = 0.f;
    float support = 0.f;
    for (int y = 0; y < 2; ++y) {
        for (int x = 0; x < 2; ++x) {
            const float2 sample = knots[start + x + y * columns];
            if (abs(sample.x - reference.x) > g.guidance.w) continue;
            const float weight = weights[x + y * 2];
            sum += sample * weight;
            support += weight;
        }
    }
    return float2(sum.x / max(0.0001f, support), sum.y);
}

static float4 guidedField(texture2d<float, access::sample> visible, texture2d<float, access::sample> thermal,
                          float2 v, float2 t, float light, constant Geometry& g) {
    const float2 base = floor(t - 0.5f) + 0.5f;
    const float2 fraction = t - base;
    float4 value = float4(0.f);
    float total = 0.f;
    float low = 1.f, high = 0.f;
    for (int y = 0; y <= 1; ++y) {
        for (int x = 0; x <= 1; ++x) {
            const float2 p = base + float2(x, y);
            const float2 offset = p - t;
            const float2 guide = v + float2(dot(g.fieldToVisible.xy, offset), dot(g.fieldToVisible.zw, offset));
            const float difference = dot(visible.sample(linearPixels, guide).rgb, luminance) - light;
            const float blend = (x ? fraction.x : 1.f - fraction.x) * (y ? fraction.y : 1.f - fraction.y);
            const float weight = blend / (1.f + 24.f * difference * difference);
            const float4 sampleValue = thermal.sample(linearPixels, p);
            value += weight * sampleValue;
            total += weight;
            if (sampleValue.a > 0.8f) {
                const float level = sampleValue.r / sampleValue.a;
                low = min(low, level);
                high = max(high, level);
            }
        }
    }
    const float4 linear = thermal.sample(linearPixels, t);
    // Camera texture steers interpolation where the thermal samples already contain a transition.
    const float edge = smoothstep(0.025f, 0.14f, high - low);
    return mix(linear, value / max(total, 0.00001f), edge * 0.82f);
}

kernel void renderThermalColor(texture2d<float, access::sample> visible [[texture(0)]],
                               texture2d<float, access::sample> thermal [[texture(1)]],
                               texture2d<float, access::write> output [[texture(2)]],
                               constant Geometry& g [[buffer(0)]],
                               constant float2* knots [[buffer(1)]],
                               uint2 index [[thread_position_in_grid]]) {
    if (index.x >= output.get_width() || index.y >= output.get_height()) return;
    const float2 pixel = float2(index) + 0.5f;
    const float2 v = g.visibleOriginAndStep.xy + pixel * g.visibleOriginAndStep.zw;
    float2 t = g.thermalOriginAndRight.xy + pixel.x * g.thermalOriginAndRight.zw +
               pixel.y * g.thermalDownAndStyle.xy;
    float detailConfidence = g.guidance.y;
    if (g.guidance.z > 0.5f) {
        const float2 local = registration(v, g, knots);
        t += local.x * (g.nearOffsetAndRight.xy + pixel.x * g.nearOffsetAndRight.zw + pixel.y * g.nearDown.xy);
        detailConfidence = local.y;
    }
    const float3 camera = visible.sample(linearPixels, v).rgb;
    const float light = dot(camera, luminance);
    const float4 linear = thermal.sample(linearPixels, t);
    const float4 field = g.guidance.x > 0.5f && detailConfidence > 0.16f ?
        mix(linear, guidedField(visible, thermal, v, t, light, g), detailConfidence) : linear;
    const float2 signal = field.rg / max(field.a, 0.00001f);
    const float band = saturate(signal.x) * 4.f;
    const int stop = min(3, int(band));
    float3 color = mix(g.palette[stop].rgb, g.palette[stop + 1].rgb, band - float(stop));
    const float strength = g.thermalDownAndStyle.z;
    float amount = field.a * smoothstep(0.f, 0.24f, strength);
    if (g.thermalDownAndStyle.w > 0.5f) {
        color += light - dot(color, luminance);
        amount = field.a * strength * smoothstep(0.12f, 0.88f, signal.y);
    } else {
        const float2 x(3.f, 0.f), y(0.f, 3.f);
        const float3 base = (visible.sample(linearPixels, v - x).rgb + visible.sample(linearPixels, v + x).rgb +
                             visible.sample(linearPixels, v - y).rgb + visible.sample(linearPixels, v + y).rgb) * 0.25f;
        const float detail = clamp(light - dot(base, luminance), -0.15f, 0.15f);
        color += detail * detailConfidence * (0.55f + strength * 0.65f);
    }
    output.write(float4(mix(camera, saturate(color), amount), 1.f), index);
}
