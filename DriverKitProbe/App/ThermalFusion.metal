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
    float4 opticalHorizontal;
    float4 opticalVertical;
    float4 opticalPerspective;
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
    const float2 top = mix(knots[start], knots[start + 1], f.x);
    const float2 bottom = mix(knots[start + columns], knots[start + columns + 1], f.x);
    return mix(top, bottom, f.y);
}

static float4 guidedField(texture2d<float, access::sample> visible, texture2d<float, access::sample> thermal,
                          float2 v, float2 t, float light, constant Geometry& g) {
    const float2 base = floor(t - 0.5f) + 0.5f;
    const float2 fraction = t - base;
    float4 value = float4(0.f);
    float total = 0.f;
    for (int y = 0; y <= 1; ++y) {
        for (int x = 0; x <= 1; ++x) {
            const float2 p = base + float2(x, y);
            const float2 offset = p - t;
            const float2 guide = v + float2(dot(g.fieldToVisible.xy, offset), dot(g.fieldToVisible.zw, offset));
            const float difference = dot(visible.sample(linearPixels, guide).rgb, luminance) - light;
            const float blend = (x ? fraction.x : 1.f - fraction.x) * (y ? fraction.y : 1.f - fraction.y);
            const float weight = blend / (1.f + 32.f * difference * difference);
            const float4 sampleValue = thermal.sample(linearPixels, p);
            value += weight * sampleValue;
            total += weight;
        }
    }
    return value / max(total, 0.00001f);
}

static float heatDifference(float4 a, float4 b) {
    return min(a.a, b.a) > 0.85f ? b.r / b.a - a.r / a.a : 0.f;
}

static float4 cubicField(texture2d<float, access::sample> thermal, float2 t) {
    const float2 base = floor(t - 0.5f) + 0.5f;
    const float2 f = t - base;
    const float2 squared = f * f;
    const float2 a = f * (-0.5f + f * (1.f - 0.5f * f));
    const float2 b = 1.f + squared * (-2.5f + 1.5f * f);
    const float2 c = f * (0.5f + f * (2.f - 1.5f * f));
    const float2 d = squared * (-0.5f + 0.5f * f);
    const float2 center = base + c / (b + c);
    const float2 offsets[] = {base - 1.f, center, base + 2.f};
    const float2 weights[] = {a, b + c, d};
    float4 result(0.f);
    for (int y = 0; y < 3; ++y) {
        for (int x = 0; x < 3; ++x) {
            result += thermal.sample(linearPixels, float2(offsets[x].x, offsets[y].y)) * weights[x].x * weights[y].y;
        }
    }
    return result;
}

static float3 colorWithLuma(float3 color, float originalLuma, float newLuma) {
    const float3 chroma = color - originalLuma;
    const float positive = max(chroma.x, max(chroma.y, chroma.z));
    const float negative = -min(chroma.x, min(chroma.y, chroma.z));
    const float gamut = min(1.f, min((1.f - newLuma) / max(positive, 0.0001f), newLuma / max(negative, 0.0001f)));
    return newLuma + chroma * gamut;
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
    float confidence = 1.f;
    if (g.guidance.z > 0.5f) {
        const float2 local = registration(v, g, knots);
        t += local.x * (g.nearOffsetAndRight.xy + pixel.x * g.nearOffsetAndRight.zw + pixel.y * g.nearDown.xy);
        confidence = local.y;
    }
    const float3 camera = visible.sample(linearPixels, v).rgb;
    if (g.guidance.w > 0.5f) {
        const float2 sensorSize(thermal.get_width(), thermal.get_height());
        const float2 rough = (t - sensorSize * 0.5f) / sensorSize.x;
        const float w = 1.f + dot(g.opticalPerspective.xy, rough);
        if (w <= 0.12f) {
            output.write(float4(camera, 1.f), index);
            return;
        }
        const float3 position(rough, 1.f);
        const float2 u = float2(dot(g.opticalHorizontal.xyz, position), dot(g.opticalVertical.xyz, position)) / w;
        t = sensorSize * 0.5f + sensorSize.x * u * (1.f + g.opticalPerspective.z * dot(u, u));
        if (any(t < 0.f) || any(t >= sensorSize)) {
            output.write(float4(camera, 1.f), index);
            return;
        }
    }
    const float light = dot(camera, luminance);
    const float4 linear = thermal.sample(linearPixels, t);
    const float2 x(g.guidance.y, 0.f), y(0.f, g.guidance.y);
    const float left = dot(visible.sample(linearPixels, v - x).rgb, luminance);
    const float right = dot(visible.sample(linearPixels, v + x).rgb, luminance);
    const float top = dot(visible.sample(linearPixels, v - y).rgb, luminance);
    const float bottom = dot(visible.sample(linearPixels, v + y).rgb, luminance);
    const float baseLuma = (left + right + top + bottom) * 0.25f;
    const float2 tx(1.f, 0.f), ty(0.f, 1.f);
    const float4 heatLeft = thermal.sample(linearPixels, t - tx), heatRight = thermal.sample(linearPixels, t + tx);
    const float4 heatTop = thermal.sample(linearPixels, t - ty), heatBottom = thermal.sample(linearPixels, t + ty);
    const float2 heatGradient(heatDifference(heatLeft, heatRight), heatDifference(heatTop, heatBottom));
    const float2 imageGradient(right - left, bottom - top);
    // A thermal transition and a visible contour must agree locally before sharpening the heat field.
    const float2 guideGradient(dot(float2(g.fieldToVisible.x, g.fieldToVisible.z), imageGradient),
                               dot(float2(g.fieldToVisible.y, g.fieldToVisible.w), imageGradient));
    const float heatEdge = smoothstep(0.045f, 0.20f, length(heatGradient));
    const float orientation = abs(dot(heatGradient, guideGradient)) /
                              max(length(heatGradient) * length(guideGradient), 0.0001f);
    const float agreement = smoothstep(0.77f, 0.96f, orientation) * smoothstep(0.035f, 0.21f, length(imageGradient));
    float4 reconstructed = linear;
    if (min(min(heatLeft.a, heatRight.a), min(heatTop.a, heatBottom.a)) > 0.96f && linear.a > 0.96f) {
        // Filter faint sensor/JPEG noise in flat areas and constrain cubic interpolation at thermal edges.
        const float2 neighbors = (heatLeft.rg + heatRight.rg + heatTop.rg + heatBottom.rg) * 0.25f;
        reconstructed.rg = mix(linear.rg, neighbors, 0.24f * (1.f - heatEdge));
        if (heatEdge > 0.06f) {
            const float4 sharp = cubicField(thermal, t);
            const float2 low = min(linear.rg, min(min(heatLeft.rg, heatRight.rg), min(heatTop.rg, heatBottom.rg)));
            const float2 high = max(linear.rg, max(max(heatLeft.rg, heatRight.rg), max(heatTop.rg, heatBottom.rg)));
            if (abs(sharp.a - linear.a) < 0.04f) {
                reconstructed.rg = mix(reconstructed.rg, clamp(sharp.rg, low, high), heatEdge * 0.87f);
            }
        }
    }
    const float steering = heatEdge * agreement * confidence * 0.40f;
    const float4 field = g.guidance.x > 0.5f && g.guidance.w < 0.5f && steering > 0.02f ?
        mix(reconstructed, guidedField(visible, thermal, v, t, light, g), steering) : reconstructed;
    const float2 signal = field.rg / max(field.a, 0.00001f);
    const float band = saturate(signal.x) * 4.f;
    const int stop = min(3, int(band));
    const float3 color = mix(g.palette[stop].rgb, g.palette[stop + 1].rgb, band - float(stop));
    const float paletteLuma = dot(color, luminance);
    const float strength = g.thermalDownAndStyle.z;
    const bool highlight = g.thermalDownAndStyle.w > 0.5f;
    const float brightness = smoothstep(0.025f, 0.17f, baseLuma);
    const float signalWeight = smoothstep(0.012f, 0.068f, max(light, baseLuma));
    const float residual = light - baseLuma;
    const float detail = sign(residual) * min(0.21f, max(0.f, abs(residual) - mix(0.011f, 0.002f, brightness)));
    const float conflict = g.guidance.x * max(heatEdge, 0.72f * smoothstep(0.55f, 0.91f, signal.y));
    const float colocated = mix(1.f, 0.18f + 0.82f * agreement * confidence, conflict);
    const float detailGain = mix(2.05f, 1.10f, brightness) * signalWeight * colocated;
    const float target = highlight ? light : saturate(mix(paletteLuma, baseLuma, 0.21f * brightness * colocated) + detail * detailGain);
    const float amount = field.a * (highlight ? strength * smoothstep(0.32f, 0.85f, signal.y) :
                                     smoothstep(0.f, 0.82f, strength));
    output.write(float4(saturate(mix(camera, colorWithLuma(color, paletteLuma, target), amount)), 1.f), index);
}
