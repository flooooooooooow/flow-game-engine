// The shade triangles of render.raster (rr_band_shade) on the GPU: car shadows, skid marks and lamp
// quads. Each multiplies or adds to the colour where it lies at or in front of the surface. Drawn after
// the sky is painted and before the overlay, with the depth test done here against the stored 1/z.
// Records are the 16 words of the world triangles: three corners (x, y, 1/z, colour), then row bounds,
// the mode (2 adds, else multiplies by the red byte of the first colour over 255) and the class.
#include <metal_stdlib>
using namespace metal;

struct ShadeU { float w, h; };
struct ShadeV {
    float4 p [[position]];
    float3 rgb [[center_no_perspective]];
    float iw [[center_no_perspective]];
    float k [[flat]];
    uint add [[flat]];
};

vertex ShadeV shadeVertex(uint id [[vertex_id]], device const uint *r [[buffer(0)]], constant ShadeU &u [[buffer(1)]]) {
    uint base = (id / 3) * 16, o = base + (id % 3) * 4;
    float2 a = float2(as_type<float>(r[base]), as_type<float>(r[base + 1]));
    float2 b = float2(as_type<float>(r[base + 4]), as_type<float>(r[base + 5]));
    float2 c = float2(as_type<float>(r[base + 8]), as_type<float>(r[base + 9]));
    float area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
    float maxIw = max(as_type<float>(r[base + 2]), max(as_type<float>(r[base + 6]), as_type<float>(r[base + 10])));
    ShadeV v;
    float x = as_type<float>(r[o]), y = as_type<float>(r[o + 1]);
    v.p = float4(x / u.w * 2.0f - 1.0f, 1.0f - y / u.h * 2.0f, 0.5f, 1.0f);
    // the CPU loop skips the other winding and triangles wholly beyond 120 m
    if (!(area > 0.0f) || maxIw < 0.0083333f) v.p = float4(2.0f, 2.0f, 0.5f, 1.0f);
    uint col = r[o + 3];
    v.rgb = float3(col & 255u, (col >> 8) & 255u, (col >> 16) & 255u);
    v.iw = as_type<float>(r[o + 2]);
    v.k = float(r[base + 3] & 255u) * (1.0f / 255.0f);
    v.add = r[base + 14] == 2u ? 1u : 0u;
    return v;
}

fragment float4 shadeFragment(ShadeV v [[stage_in]], float4 behind [[color(0)]], float depth [[color(1)]]) {
    // a pixel with no triangle holds the sky, which the CPU paints after its shade triangles
    if (depth <= 0.0f || !(v.iw >= depth * 0.995f)) discard_fragment();
    float3 c = floor(behind.rgb * 255.0f + 0.5f);
    if (v.add != 0u) return float4(float3(clamp(int3(c + v.rgb + 0.5f), 0, 255)) * (1.0f / 255.0f), 1.0f);
    return float4(floor(c * v.k) * (1.0f / 255.0f), 1.0f);
}
