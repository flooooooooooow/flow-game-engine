// The scene pass of fx.fxcore on the GPU: cast shadows, the moon, point and spot lights and snow cover,
// applied to the image of the raster pass before it is read back. It follows fxc_sceneRow and
// fxc_shadowRow in libraries/game-engine/src/fx/fxcore.flow term for term. Wet ground and the terrain
// shadow ring are not here. A frame that needs them runs on the CPU.
//
// P (floats): 0..37 as rr_env_fx (0..8 camera right, up, forward. 11, 12 focal lengths. 19..21 sun.
//   22..24 ambient. 28..30 horizon. 34 fog range. 36 width. 37 height)
//   40..42 direction to the light of the shadow maps    43..48 its right and up axes
//   49..53 near map: texel, offset u, offset v, 1 / texel, size    54..58 far map, the same
//   59 shadow distance   60 shadows on   61 number of lights   62 night factor
//   63 moon strength (0 for none)   64 1 by day, 0 by moonlight   65 snow cover (0 for none)
//   66, 67 camera x and z in the world   68 distance the pass reaches
// L: 16 floats per light, as fx_light_add stores them.
#include <metal_stdlib>
using namespace metal;

static inline float smooth01(float a, float b, float x) {
    float t = clamp((x - a) / (b - a), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

static inline float hash3(int i, int j, int s) {
    uint h = uint(i) * 374761393u + uint(j) * 668265263u + uint(s) * 1274126177u;
    h = (h ^ (h >> 13)) * 1103515245u;
    h = h ^ (h >> 16);
    h = h * 2246822519u;
    h = h ^ (h >> 15);
    return float(h & 16777215u) / 16777216.0f;
}

static inline float vnoise(float x, float z, int s) {
    float fx = floor(x), fz = floor(z);
    int ix = int(fx), iz = int(fz);
    float tx = x - fx, tz = z - fz;
    float u = tx * tx * (3.0f - 2.0f * tx), v = tz * tz * (3.0f - 2.0f * tz);
    float a = hash3(ix, iz, s), b = hash3(ix + 1, iz, s), c = hash3(ix, iz + 1, s), d = hash3(ix + 1, iz + 1, s);
    return (a + (b - a) * u) + ((c + (d - c) * u) - (a + (b - a) * u)) * v;
}

// The lit fraction of a point: two shadow maps, a normal offset, a slope scaled bias, four taps.
static float shadowAt(device const float *P, device const float *sm0, device const float *sm1, float3 e, float3 n, float z) {
    float3 toLight = float3(P[40], P[41], P[42]);
    float far = P[59];
    float ndl = dot(n, toLight);
    if (z >= far || ndl <= 0.0f) return 1.0f;
    float sinT = sqrt(max(0.0f, 1.0f - ndl * ndl));
    float tanT = sinT / max(ndl, 0.15f);
    float best = 1.0f, wsel = 0.0f;
    for (int c = 0; c < 2; c++) {
        int o = 49 + c * 5;
        float texel = P[o], inv = P[o + 3], nf = P[o + 4];
        int size = int(nf);
        float3 p = e + n * (texel * 1.1f * sinT);
        float u = (dot(p, float3(P[43], P[44], P[45])) + P[o + 1]) * inv + nf * 0.5f;
        float v = (dot(p, float3(P[46], P[47], P[48])) + P[o + 2]) * inv + nf * 0.5f;
        if (u < 3.0f || v < 3.0f || u > nf - 3.0f || v > nf - 3.0f) continue;
        float lim = dot(p, toLight) + texel * (0.5f + min(tanT, 3.0f)) + 0.01f;
        float uu = u - 0.5f, vv = v - 0.5f;
        int ui = int(floor(uu)), vi = int(floor(vv));
        float fu = uu - float(ui), fv = vv - float(vi);
        float c00, c10, c01, c11;
        if (c == 0) {
            c00 = sm0[vi * size + ui] > lim ? 1.0f : 0.0f;
            c10 = sm0[vi * size + ui + 1] > lim ? 1.0f : 0.0f;
            c01 = sm0[(vi + 1) * size + ui] > lim ? 1.0f : 0.0f;
            c11 = sm0[(vi + 1) * size + ui + 1] > lim ? 1.0f : 0.0f;
        } else {
            c00 = sm1[vi * size + ui] > lim ? 1.0f : 0.0f;
            c10 = sm1[vi * size + ui + 1] > lim ? 1.0f : 0.0f;
            c01 = sm1[(vi + 1) * size + ui] > lim ? 1.0f : 0.0f;
            c11 = sm1[(vi + 1) * size + ui + 1] > lim ? 1.0f : 0.0f;
        }
        float occ = (c00 * (1.0f - fu) + c10 * fu) * (1.0f - fv) + (c01 * (1.0f - fu) + c11 * fu) * fv;
        float edge = min(min(u, nf - u), min(v, nf - v));
        edge = clamp((edge - 3.0f) / (0.08f * nf), 0.0f, 1.0f);
        if (c == 0) {
            best = 1.0f - occ;
            wsel = edge;
            if (edge >= 1.0f) break;
        } else {
            float o1 = 1.0f - occ;
            best = wsel > 0.0f ? o1 + (best - o1) * wsel : o1;
            wsel = 1.0f;
        }
    }
    float df = smooth01(0.62f * far, far, z);
    return 1.0f - (1.0f - best) * (1.0f - df);
}

kernel void scene(texture2d<float, access::read> src [[texture(0)]],
                  texture2d<float, access::read> inverse [[texture(1)]],
                  texture2d<float, access::write> dst [[texture(2)]],
                  device const float *P [[buffer(0)]],
                  device const float *L [[buffer(1)]],
                  device const float *sm0 [[buffer(2)]],
                  device const float *sm1 [[buffer(3)]],
                  device const float *fog [[buffer(4)]],
                  uint2 id [[thread_position_in_grid]]) {
    uint w = uint(P[36]), h = uint(P[37]);
    if (id.x >= w || id.y >= h) return;
    float4 c4 = src.read(id);
    float d = inverse.read(id).r;
    float passDist = P[68];
    if (!(d >= 0.999f / passDist)) { dst.write(c4, id); return; }
    float z = 1.0f / d;
    if (z > passDist) { dst.write(c4, id); return; }

    // position in the camera frame, and a normal from the depth of the right and lower neighbours
    float cx = float(w) * 0.5f, cy = float(h) * 0.5f;
    float invx = 1.0f / P[11], invy = 1.0f / P[12];
    float3 R = float3(P[0], P[1], P[2]), U = float3(P[3], P[4], P[5]), F = float3(P[6], P[7], P[8]);
    float vx = (float(id.x) + 0.5f - cx) * invx;
    float vy = -(float(id.y) + 0.5f - cy) * invy;
    float3 e = z * (F + vx * R + vy * U);
    float3 n = float3(0.0f, 1.0f, 0.0f);
    if (id.x + 1 < w && id.y + 1 < h) {
        float d1 = inverse.read(uint2(id.x + 1, id.y)).r;
        float d2 = inverse.read(uint2(id.x, id.y + 1)).r;
        if (d1 > 0.0f && d2 > 0.0f) {
            float z1 = 1.0f / d1, z2 = 1.0f / d2;
            if (fabs(z1 - z) < 0.25f * z && fabs(z2 - z) < 0.25f * z) {
                float3 a = z1 * (F + (vx + invx) * R + vy * U) - e;
                float3 b = z2 * (F + vx * R + (vy - invy) * U) - e;
                float3 cn = float3(b.y * a.z - b.z * a.y, b.z * a.x - b.x * a.z, b.x * a.y - b.y * a.x);
                float ln = dot(cn, cn);
                if (ln > 1.0e-14f) {
                    cn = cn * (1.0f / sqrt(ln));
                    if (dot(cn, e) > 0.0f) cn = -cn;
                    n = cn;
                }
            }
        }
    }

    float3 toLight = float3(P[40], P[41], P[42]);
    float ndl = max(0.0f, dot(n, toLight));
    float s = 1.0f;
    if (P[60] > 0.5f && z < P[59]) s = shadowAt(P, sm0, sm1, e, n, z);

    float3 rgb = floor(c4.rgb * 255.0f + 0.5f);
    uint fi = min(uint(z * (8191.0f / P[34])), 8191u);
    float fg = fog[fi * 3 + 1];
    float vis = 1.0f - fg;
    float3 sun = float3(P[19], P[20], P[21]), amb = float3(P[22], P[23], P[24]);
    float3 hor = float3(P[28], P[29], P[30]) * 255.0f;
    float sunSteady = P[64];
    bool changed = false;

    // cast shadows by day: take the sun out
    if (s < 1.0f && sunSteady > 0.0f) {
        changed = true;
        float3 f = (amb + sun * ndl * s) / max(amb + sun * ndl, 0.001f);
        rgb = rgb * (1.0f - vis * (1.0f - f));
    }
    float3 rgb0 = rgb;

    // the moon, then point and spot lights
    float3 lsum = float3(0.06f, 0.075f, 0.125f) * (P[63] * ndl * s);
    int nlt = int(P[61]);
    float night = P[62];
    for (int li = 0; li < nlt; li++) {
        int lo = li * 16;
        float3 dl = e - float3(L[lo + 1], L[lo + 2], L[lo + 3]);
        float d2 = dot(dl, dl);
        float range2 = L[lo + 12] * L[lo + 12];
        if (d2 >= range2) continue;
        float3 ld = dl * (1.0f / sqrt(d2 + 1.0e-6f));
        float cone = 1.0f;
        if (L[lo] > 0.5f) {
            float ca = dot(ld, float3(L[lo + 4], L[lo + 5], L[lo + 6]));
            if (ca <= L[lo + 7]) continue;
            cone = smooth01(L[lo + 7], L[lo + 8], ca);
        }
        float ndlL = -dot(n, ld);
        if (ndlL <= 0.0f) continue;
        float win = 1.0f - d2 / range2;
        float fall = win * win / (d2 + L[lo + 15]) * (night + (1.0f - night) * L[lo + 14]);
        lsum += (cone * (0.3f + 0.7f * sqrt(ndlL)) * fall) * float3(L[lo + 9], L[lo + 10], L[lo + 11]);
    }
    if (lsum.x != 0.0f || lsum.y != 0.0f || lsum.z != 0.0f) {
        changed = true;
        // albedo: the colour with the fog taken out, over the light the renderer used for the pixel
        float3 albedo = max(rgb0 - hor * fg, 0.0f) / max(amb + sun * (ndl * s * sunSteady), 0.04f);
        float lsoft = 1.0f / (1.0f + 0.22f * max(lsum.x, max(lsum.y, lsum.z)));
        rgb += albedo * lsum * (lsoft * vis);
    }

    // snow cover on faces that look up
    float snow = P[65];
    if (snow > 0.01f && n.y > 0.55f) {
        changed = true;
        float up = clamp((n.y - 0.55f) * 2.5f, 0.0f, 1.0f);
        float k = clamp(snow * up * (0.55f + 0.7f * vnoise((e.x + P[66]) * 0.9f, (e.z + P[67]) * 0.9f, 21)) - 0.1f, 0.0f, 1.0f);
        float3 lit = (amb + sun * (ndl * s * sunSteady) + lsum) * vis;
        rgb += (float3(238.0f, 242.0f, 250.0f) * lit + hor * fg - rgb) * k;
    }

    if (!changed) { dst.write(c4, id); return; }
    dst.write(float4(floor(clamp(rgb, 0.0f, 255.0f)) / 255.0f, 1.0f), id);
}
