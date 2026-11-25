// The sky of render.raster on the GPU, painted before the readback into every pixel no triangle covered.
// Two kernels that follow rr_sky_eval, rr_sky_pixel and rr_sky_rows term for term:
//   skyGrid   the smooth part of the sky at the points of a grid of 2 to 8 pixels
//   skyPaint  each sky pixel from the four grid points around it, or evaluated whole near the sun and the moon,
//             with the stars added at every pixel at night. Other pixels are copied.
//
// S (floats): 0 width  1 height  2 grid step  3, 4 focal lengths in pixels  5..7 forward  8..10 up  11..13 right
//   14..16 direction to the light  17 sun glow  18..20 horizon colour  21..23 zenith colour
//   24 sun table present  25 moon table present  26 cloud table present  27 grid columns
//   32..95 the parameters of the renderer (rr_p, indexed by RP_ in raster.flow)
#include <metal_stdlib>
using namespace metal;

#define RP_CAMX 9
#define RP_CAMZ 10
#define RP_MOONX 13
#define RP_ROT 16
#define RP_STARS 25
#define RP_MILKY 26
#define RP_CLOUD_COVER 27
#define RP_CLOUD_H 28
#define RP_CLOUD_OX 29
#define RP_CLOUD_OZ 30
#define RP_CLOUD_LIT 31
#define RP_CLOUD_SHADE 34
#define RP_SUNDISC 37
#define RP_MOONK 40
#define RP_SKYDEBUG 50
#define LUTU 40
#define LUTV 40

struct Sky {
    device const float *S;
    device const float *sunLut;
    device const float *moonLut;
    device const float *cloud;
};
struct SkyOut { float3 rgb; float sdm; float ca; float dy; };

static inline float P(Sky k, int i) { return k.S[32 + i]; }
static inline float3 P3(Sky k, int i) { return float3(k.S[32 + i], k.S[33 + i], k.S[34 + i]); }
static inline float3 lightDir(Sky k) { return float3(k.S[14], k.S[15], k.S[16]); }

static inline float smooth01(float a, float b, float x) {
    if (b <= a) return x >= b ? 1.0f : 0.0f;
    float t = clamp((x - a) / (b - a), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

static float tex2(device const float *tb, float u, float v) {
    float fu = floor(u), fv = floor(v);
    int iu = int(fu) & 255, iv = int(fv) & 255;
    int i1 = (iu + 1) & 255, j1 = (iv + 1) & 255;
    float tu = u - fu, tv = v - fv;
    float a = tb[iv * 256 + iu], b = tb[iv * 256 + i1], c = tb[j1 * 256 + iu], d = tb[j1 * 256 + i1];
    return a + (b - a) * tu + (c - a) * tv + (a - b - c + d) * tu * tv;
}

static float3 lut(device const float *tb, float e, float c) {
    float ee = clamp(e, 0.0f, 1.0f), cc = clamp(c, -1.0f, 1.0f);
    float u = sqrt(ee) * float(LUTU - 1) * 0.99999f;
    float v = sqrt(acos(cc) * 0.31830988f) * float(LUTV - 1) * 0.99999f;
    int iu = int(u), iv = int(v);
    float tu = u - float(iu), tv = v - float(iv);
    int o00 = (iu * LUTV + iv) * 3, o10 = o00 + LUTV * 3;
    float3 a = float3(tb[o00], tb[o00 + 1], tb[o00 + 2]), b = float3(tb[o00 + 3], tb[o00 + 4], tb[o00 + 5]);
    float3 c2 = float3(tb[o10], tb[o10 + 1], tb[o10 + 2]), d = float3(tb[o10 + 3], tb[o10 + 4], tb[o10 + 5]);
    return a + (b - a) * tv + (c2 - a) * tu + (a - b - c2 + d) * tu * tv;
}

static inline float cloudDensity(device const float *tb, float x, float z) {
    return 0.5f * tex2(tb, x * 0.016f, z * 0.016f) + 0.32f * tex2(tb, x * 0.047f + 91.0f, z * 0.047f - 37.0f) + 0.18f * tex2(tb, x * 0.141f - 13.0f, z * 0.141f + 55.0f);
}

// Cloud layer along the direction d: colour in xyz, opacity in w.
static float4 cloudLayer(Sky k, float3 d) {
    float cover = P(k, RP_CLOUD_COVER);
    if (k.S[26] < 0.5f || cover < 0.02f || d.y < 0.012f) return float4(0.0f);
    float3 L = lightDir(k);
    float t = P(k, RP_CLOUD_H) / d.y;
    float x = P(k, RP_CAMX) + d.x * t + P(k, RP_CLOUD_OX);
    float z = P(k, RP_CAMZ) + d.z * t + P(k, RP_CLOUD_OZ);
    float c = cloudDensity(k.cloud, x, z);
    float thr = 0.78f - 0.9f * cover, soft = 0.10f + 0.30f * cover;
    float a = smooth01(thr, thr + soft, c) * smooth01(0.012f, 0.10f, d.y);
    if (a <= 0.002f) return float4(0.0f);
    float sh = max(0.05f, sqrt(L.x * L.x + L.z * L.z));
    float cs = cloudDensity(k.cloud, x + L.x / sh * 420.0f, z + L.z / sh * 420.0f);
    float lit = clamp(0.62f + (c - cs) * 3.2f, 0.0f, 1.0f);
    float dark = clamp((c - thr) / (soft + 0.45f), 0.0f, 1.0f);
    lit = lit * (1.0f - 0.5f * dark);
    float3 ls = P3(k, RP_CLOUD_SHADE), ll = P3(k, RP_CLOUD_LIT);
    return float4(ls + (ll - ls) * lit, a);
}

static inline float3 pixDir(Sky k, float xf, float yf) {
    float vy = (k.S[1] * 0.5f - yf) / k.S[4], vx = (xf - k.S[0] * 0.5f) / k.S[3];
    float3 F = float3(k.S[5], k.S[6], k.S[7]), U = float3(k.S[8], k.S[9], k.S[10]), R = float3(k.S[11], k.S[12], k.S[13]);
    float3 d = F + vx * R + vy * U;
    return d * (1.0f / sqrt(d.x * d.x + d.y * d.y + d.z * d.z));
}

static inline float h3(int a, int b, int c, int q) {
    int h = int(uint(a) * 374761393u + uint(b) * 668265263u + uint(c) * 1274126177u + uint(q) * 69069u);
    h = int(uint(h ^ (h >> 13)) * 1103515245u);
    h = h ^ (h >> 16);
    return float(h & 65535) / 65536.0f;
}

static inline float3 rotate(Sky k, float3 d) {
    return float3(P(k, RP_ROT) * d.x + P(k, RP_ROT + 1) * d.y + P(k, RP_ROT + 2) * d.z,
                  P(k, RP_ROT + 3) * d.x + P(k, RP_ROT + 4) * d.y + P(k, RP_ROT + 5) * d.z,
                  P(k, RP_ROT + 6) * d.x + P(k, RP_ROT + 7) * d.y + P(k, RP_ROT + 8) * d.z);
}

// Adds the stars, the disc of the moon and the disc of the sun to the colour for the unit direction d.
static float3 skyPixel(Sky k, float3 d, float3 out, float cloudA) {
    float clear = 1.0f - cloudA;
    float3 L = lightDir(k);
    float stars = P(k, RP_STARS);
    if (stars > 0.01f && d.y > 0.0f) {
        float3 r = rotate(k, d);
        float kk = 150.0f;
        int ca = int(floor(r.x * kk)), cb = int(floor(r.y * kk)), cc = int(floor(r.z * kk));
        if (h3(ca, cb, cc, 7) < 0.0075f) {
            float3 s0 = float3((float(ca) + 0.3f + 0.4f * h3(ca, cb, cc, 8)) / kk, (float(cb) + 0.3f + 0.4f * h3(ca, cb, cc, 9)) / kk,
                               (float(cc) + 0.3f + 0.4f * h3(ca, cb, cc, 10)) / kk);
            float sl = 1.0f / sqrt(s0.x * s0.x + s0.y * s0.y + s0.z * s0.z);
            float3 e = r - s0 * sl;
            float dpx = sqrt(e.x * e.x + e.y * e.y + e.z * e.z) * k.S[3];
            float mag = h3(ca, cb, cc, 11);
            float br = (0.30f + 2.2f * mag * mag * mag) * stars * clear * exp(-dpx * dpx * 1.6f);
            float tint = h3(ca, cb, cc, 12);
            out += br * float3(0.85f + 0.3f * tint, 0.92f, 1.15f - 0.3f * tint);
        }
    }
    float3 m = P3(k, RP_MOONX);
    float md = d.x * m.x + d.y * m.y + d.z * m.z;
    if (md > 0.99985f && P(k, RP_MOONK) > 0.001f) {
        float3 e1 = float3(-m.z, 0.0f, m.x);
        e1 = e1 * (1.0f / sqrt(e1.x * e1.x + e1.y * e1.y + e1.z * e1.z + 1.0e-9f));
        float3 e2 = float3(m.y * e1.z - m.z * e1.y, m.z * e1.x - m.x * e1.z, m.x * e1.y - m.y * e1.x);
        float rad = 0.0112f;
        float u = (d.x * e1.x + d.y * e1.y + d.z * e1.z) / rad, v = (d.x * e2.x + d.y * e2.y + d.z * e2.z) / rad;
        float q = u * u + v * v;
        if (q < 1.0f) {
            float w = sqrt(1.0f - q);
            float sx = L.x * e1.x + L.y * e1.y + L.z * e1.z, sy = L.x * e2.x + L.y * e2.y + L.z * e2.z, sz = L.x * m.x + L.y * m.y + L.z * m.z;
            float lit = smooth01(-0.03f, 0.06f, u * sx + v * sy + w * sz);
            lit = lit * (0.55f + 0.45f * w) + 0.03f;
            float tone = 1.0f;
            if (k.S[26] > 0.5f) tone = 0.78f + 0.5f * tex2(k.cloud, u * 9.0f + 120.0f, v * 9.0f + 80.0f) * tex2(k.cloud, u * 3.0f + 5.0f, v * 3.0f + 9.0f) * 2.0f;
            float edge = smooth01(1.0f, 0.94f, q);
            float kq = lit * tone * 1.15f * clear * edge;
            out = out * (1.0f - edge * clear) + float3(0.96f, 0.95f, 0.90f) * kq;
        }
    }
    float sd = d.x * L.x + d.y * L.y + d.z * L.z;
    if (sd > 0.9998f) {
        float kk2 = smooth01(0.99991f, 0.99996f, sd) * clear;
        out = out * (1.0f - kk2) + P3(k, RP_SUNDISC) * kk2;
    }
    return out;
}

static SkyOut skyEval(Sky k, float xf, float yf, bool full) {
    SkyOut o;
    if (P(k, RP_SKYDEBUG) > 0.5f) {
        // the plain sky of the stills stage: one colour
        o.rgb = P3(k, RP_SKYDEBUG + 1); o.sdm = -1.0f; o.ca = 0.0f; o.dy = 0.5f;
        return o;
    }
    float3 d = pixDir(k, xf, yf);
    float3 L = lightDir(k);
    float sh = sqrt(L.x * L.x + L.z * L.z) + 1.0e-6f;
    float dh = sqrt(d.x * d.x + d.z * d.z) + 1.0e-6f;
    float cs = (d.x * L.x + d.z * L.z) / (sh * dh);
    float sd = d.x * L.x + d.y * L.y + d.z * L.z;
    float3 out;
    if (k.S[24] > 0.5f) {
        out = lut(k.sunLut, d.y, cs);
    } else {
        float t = sqrt(sqrt(max(d.y, 0.0f)));
        float3 hor = float3(k.S[18], k.S[19], k.S[20]), zen = float3(k.S[21], k.S[22], k.S[23]);
        out = hor + (zen - hor) * t;
    }
    float sdm = sd;
    if (k.S[25] > 0.5f && P(k, RP_MOONK) > 0.001f) {
        float3 m = P3(k, RP_MOONX);
        float mh = sqrt(m.x * m.x + m.z * m.z) + 1.0e-6f;
        out += lut(k.moonLut, d.y, (d.x * m.x + d.z * m.z) / (mh * dh));
        sdm = max(sdm, d.x * m.x + d.y * m.y + d.z * m.z);
    }
    if (sd > 0.0f) out += (0.55f / (1.0f + (1.0f - sd) * 2600.0f) * k.S[17]) * P3(k, RP_SUNDISC);
    if (P(k, RP_MILKY) > 0.01f && d.y > 0.0f) {
        float3 r = rotate(k, d);
        float b = (r.x * 0.30f + r.y * 0.83f + r.z * 0.47f) / 0.1f;
        float band = exp(-b * b);
        if (k.S[26] > 0.5f) band = band * (0.35f + 1.1f * tex2(k.cloud, r.x * 55.0f + 17.0f, r.z * 55.0f + 3.0f) * tex2(k.cloud, r.y * 30.0f, r.z * 30.0f + 40.0f));
        band = band * P(k, RP_MILKY) * smooth01(0.0f, 0.15f, d.y);
        out += band * float3(0.17f, 0.19f, 0.26f);
    }
    float4 cl = cloudLayer(k, d);
    if (cl.w > 0.0f) out = out + (cl.xyz - out) * cl.w;
    if (full) out = skyPixel(k, d, out, cl.w);
    o.rgb = out; o.sdm = sdm; o.ca = cl.w; o.dy = d.y;
    return o;
}

kernel void skyGrid(device const float *S [[buffer(0)]],
                    device const float *sunLut [[buffer(1)]],
                    device const float *moonLut [[buffer(2)]],
                    device const float *cloud [[buffer(3)]],
                    device float *grid [[buffer(4)]],
                    uint2 id [[thread_position_in_grid]]) {
    int gs = int(S[2]), gcols = int(S[27]);
    int grows = (int(S[1]) - 1) / gs + 2;
    int gx = int(id.x), gy = int(id.y);
    if (gx >= gcols || gy >= grows) return;
    Sky k = { S, sunLut, moonLut, cloud };
    SkyOut o = skyEval(k, float(gx * gs) + 0.5f, float(gy * gs) + 0.5f, false);
    int i = (gy * gcols + gx) * 6;
    grid[i] = o.rgb.x; grid[i + 1] = o.rgb.y; grid[i + 2] = o.rgb.z; grid[i + 3] = o.sdm; grid[i + 4] = o.ca; grid[i + 5] = o.dy;
}

static inline float4 pack(float3 v) { return float4(floor(clamp(v, 0.0f, 1.0f) * 255.0f + 0.5f) * (1.0f / 255.0f), 1.0f); }

kernel void skyPaint(texture2d<float, access::read> src [[texture(0)]],
                     texture2d<float, access::read> inverse [[texture(1)]],
                     texture2d<float, access::write> dst [[texture(2)]],
                     device const float *S [[buffer(0)]],
                     device const float *sunLut [[buffer(1)]],
                     device const float *moonLut [[buffer(2)]],
                     device const float *cloud [[buffer(3)]],
                     device const float *grid [[buffer(4)]],
                     uint2 id [[thread_position_in_grid]]) {
    int w = int(S[0]), h = int(S[1]);
    int x = int(id.x), y = int(id.y);
    if (x >= w || y >= h) return;
    if (inverse.read(id).r > 0.0f) { dst.write(src.read(id), id); return; }
    Sky k = { S, sunLut, moonLut, cloud };
    int gs = int(S[2]), gcols = int(S[27]);
    int gx = x / gs, gy = y / gs;
    int a = (gy * gcols + gx) * 6, b = a + 6, c = a + gcols * 6, d = c + 6;
    float sdm = max(max(grid[a + 3], grid[b + 3]), max(grid[c + 3], grid[d + 3]));
    float xf = float(x) + 0.5f, yf = float(y) + 0.5f;
    if (sdm > 0.998f) { dst.write(pack(skyEval(k, xf, yf, true).rgb), id); return; }
    float inv = 1.0f / float(gs);
    float u = float(x - gx * gs) * inv, v = float(y - gy * gs) * inv;
    float w00 = (1.0f - u) * (1.0f - v), w10 = u * (1.0f - v), w01 = (1.0f - u) * v, w11 = u * v;
    float3 px = float3(grid[a] * w00 + grid[b] * w10 + grid[c] * w01 + grid[d] * w11,
                       grid[a + 1] * w00 + grid[b + 1] * w10 + grid[c + 1] * w01 + grid[d + 1] * w11,
                       grid[a + 2] * w00 + grid[b + 2] * w10 + grid[c + 2] * w01 + grid[d + 2] * w11);
    if (P(k, RP_STARS) > 0.01f) {
        float el = grid[a + 5] * w00 + grid[b + 5] * w10 + grid[c + 5] * w01 + grid[d + 5] * w11;
        if (el > 0.0f) {
            float ca = grid[a + 4] * w00 + grid[b + 4] * w10 + grid[c + 4] * w01 + grid[d + 4] * w11;
            px = skyPixel(k, pixDir(k, xf, yf), px, ca);
        }
    }
    dst.write(pack(px), id);
}
