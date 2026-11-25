// The post pass of fx.fxpost and the resolve of render.raster on the GPU, in the step that scales the
// image to the window. Two kernels, then the scale kernel of raster.m:
//   postComposite  motion blur, exposure, bloom, lens dirt, grade, tone curve, vignette, grain, flare ghosts
//   postAntialias  the edge blend and the sharpen of rr_fxaa_rows
// Both follow the CPU code term for term (fxo_compositeWorker, fxo_ghosts, rr_fxaa_rows) and quantise
// to bytes where it does, so the image matches the CPU path.
//
// Q (floats): 0 width  1 height  2 exposure  3 motion blur reach (0 for none)  4 bloom on
//   5, 6 bloom grid size  7 bloom strength  8 lens dirt  9 vignette  10 grain  11 grade (0, 1, 2)
//   12 tone curve on  13 the tone curve as a table of 256 (bytes in, no bloom, blur or grade)
//   14 frame number  15 sun visibility (0 for no ghosts)  16, 17 sun on the image  18 sharpen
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

static inline float3 bytes(uint c) {
    return float3(float(c & 255u), float((c >> 8) & 255u), float((c >> 16) & 255u));
}

kernel void postComposite(device const uint *src [[buffer(0)]],
                          device const float *Q [[buffer(1)]],
                          device const float *bloom [[buffer(2)]],
                          device const float *tone8 [[buffer(3)]],
                          device const float *toneLut [[buffer(4)]],
                          device const float *dirt [[buffer(5)]],
                          texture2d<float, access::write> dst [[texture(0)]],
                          uint2 id [[thread_position_in_grid]]) {
    int w = int(Q[0]), h = int(Q[1]);
    int x = int(id.x), y = int(id.y);
    if (x >= w || y >= h) return;
    float cx = float(w) * 0.5f, cy = float(h) * 0.5f;
    float invr = 1.0f / sqrt(cx * cx + cy * cy);
    float dx = (float(x) + 0.5f) - cx, dy = (float(y) + 0.5f) - cy;
    float r2 = (dx * dx + dy * dy) * invr * invr;
    uint c = src[y * w + x];
    float3 v = bytes(c);

    // motion blur: two taps along the ray from the centre, and the pixel
    float mb = Q[3];
    if (mb > 0.0005f) {
        float ramp = smooth01(0.12f, 0.95f, r2);
        if (ramp > 0.01f) {
            float k = mb * 0.5f * ramp;
            float fsx = float(x) + 0.5f, fsy = float(y) + 0.5f;
            float3 acc = v;
            for (int t = 1; t < 3; t++) {
                fsx -= dx * k;
                fsy -= dy * k;
                acc += bytes(src[clamp(int(fsy), 0, h - 1) * w + clamp(int(fsx), 0, w - 1)]);
            }
            v = acc * (1.0f / 3.0f);
        }
    }

    if (Q[13] > 0.5f) {
        v = float3(tone8[c & 255u], tone8[(c >> 8) & 255u], tone8[(c >> 16) & 255u]);
    } else {
        v = v * (Q[2] * (1.0f / 255.0f));
        if (Q[4] > 0.5f) {
            int bw = int(Q[5]), bh = int(Q[6]);
            float gu = (float(x) + 0.5f) * 0.25f - 0.5f, gv = (float(y) + 0.5f) * 0.25f - 0.5f;
            int i0 = int(floor(gu)), j0 = int(floor(gv));
            float tx = gu - float(i0), ty = gv - float(j0);
            int i1 = clamp(i0 + 1, 0, bw - 1), j1 = clamp(j0 + 1, 0, bh - 1);
            i0 = clamp(i0, 0, bw - 1);
            j0 = clamp(j0, 0, bh - 1);
            int pa = (j0 * bw + i0) * 3, pb = (j0 * bw + i1) * 3, pc = (j1 * bw + i0) * 3, pd = (j1 * bw + i1) * 3;
            float3 a = float3(bloom[pa], bloom[pa + 1], bloom[pa + 2]), b = float3(bloom[pb], bloom[pb + 1], bloom[pb + 2]);
            float3 d = float3(bloom[pc], bloom[pc + 1], bloom[pc + 2]), e = float3(bloom[pd], bloom[pd + 1], bloom[pd + 2]);
            float3 top = a + (b - a) * tx;
            float3 glow = top + ((d + (e - d) * tx) - top) * ty;
            float dm = 1.0f;
            float dk = Q[8];
            if (dk > 0.45f) {
                float u = (float(x) / float(w)) * 40.0f, vv = (float(y) / float(h)) * 25.0f;
                int iu = int(floor(u)), iv = int(floor(vv));
                float fu = u - float(iu), fv = vv - float(iv);
                float d00 = dirt[(iv & 63) * 64 + (iu & 63)], d10 = dirt[(iv & 63) * 64 + ((iu + 1) & 63)];
                float d01 = dirt[((iv + 1) & 63) * 64 + (iu & 63)], d11 = dirt[((iv + 1) & 63) * 64 + ((iu + 1) & 63)];
                float dt0 = d00 + (d10 - d00) * fu;
                dm = 1.0f + dk * (dt0 + ((d01 + (d11 - d01) * fu) - dt0) * fv);
            }
            v += (Q[7] * dm) * glow;
        }
        int grade = int(Q[11]);
        if (grade != 0) {
            float3 gain = grade == 1 ? float3(1.07f, 1.0f, 0.89f) : float3(0.91f, 0.99f, 1.09f);
            float sat = grade == 1 ? 1.08f : 0.94f;
            float3 lift = grade == 1 ? float3(0.012f, 0.0f, -0.012f) : float3(-0.008f, 0.0f, 0.014f);
            float l = 0.3f * v.x + 0.59f * v.y + 0.11f * v.z;
            v = (l + (v - l) * sat) * gain + lift;
        }
        if (Q[12] > 0.5f) {
            int3 ti = clamp(int3(v * 255.75f), 0, 1023);
            v = float3(toneLut[ti.x], toneLut[ti.y], toneLut[ti.z]);
        }
    }
    if (Q[9] > 0.0f) v = v * (1.0f - Q[9] * r2 * sqrt(r2));
    if (Q[10] > 0.0f) v += (hash3(x + int(Q[14]) * 31, y, 47) - 0.5f) * Q[10];
    float3 px = floor(clamp(v, 0.0f, 1.0f) * 255.0f + 0.5f);

    // flare ghosts: five rings on the line through the sun and the centre of the image
    float vis = Q[15];
    if (vis >= 0.05f) {
        float sx = Q[16], sy = Q[17];
        float falloff = max(0.0f, 1.0f - sqrt((sx - cx) * (sx - cx) + (sy - cy) * (sy - cy)) / (0.9f * float(w)));
        const float ks[5] = { 0.45f, 0.8f, 1.25f, 1.7f, -0.6f };
        const float rs[5] = { 0.045f, 0.08f, 0.03f, 0.12f, 0.06f };
        const float3 cs[5] = { float3(255.0f, 170.0f, 80.0f), float3(120.0f, 220.0f, 255.0f), float3(255.0f, 130.0f, 200.0f),
                               float3(90.0f, 150.0f, 255.0f), float3(255.0f, 210.0f, 120.0f) };
        for (int q = 0; q < 5; q++) {
            float gx = cx + (cx - sx) * ks[q], gy = cy + (cy - sy) * ks[q];
            float rad = rs[q] * float(h);
            // the CPU draws each ring inside its clamped box of whole pixels
            int ya = clamp(int(floor(gy - rad)), 0, h - 1), yb = clamp(int(floor(gy + rad)), 0, h - 1);
            int xa = clamp(int(floor(gx - rad)), 0, w - 1), xb = clamp(int(floor(gx + rad)), 0, w - 1);
            if (x < xa || x > xb || y < ya || y > yb) continue;
            float ex = (float(x) + 0.5f) - gx, ey = (float(y) + 0.5f) - gy;
            float d = sqrt(ex * ex + ey * ey) / rad;
            if (d < 1.0f) {
                float a = (0.35f * d * d * d + 0.12f) * (1.0f - d) * 1.6f * vis * falloff;
                px = floor(min(float3(255.0f), px + cs[q] * a));
            }
        }
    }
    dst.write(float4(px * (1.0f / 255.0f), 1.0f), uint2(id));
}

static inline int luma(int3 c) { return (c.x * 77 + c.y * 150 + c.z * 29) >> 8; }
static inline int3 texel(texture2d<float, access::read> t, int x, int y) { return int3(t.read(uint2(x, y)).rgb * 255.0f + 0.5f); }
static inline float3 round255(float3 v) { return float3(clamp(int3(v + 0.5f), 0, 255)); }

kernel void postAntialias(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<float, access::write> dst [[texture(1)]],
                          device const float *Q [[buffer(0)]],
                          uint2 id [[thread_position_in_grid]]) {
    int w = int(Q[0]), h = int(Q[1]);
    int x = int(id.x), y = int(id.y);
    if (x >= w || y >= h) return;
    int3 m = texel(src, x, y);
    float3 res = float3(m);
    if (x > 0 && y > 0 && x < w - 1 && y < h - 1) {
        int3 cn = texel(src, x, y - 1), cs = texel(src, x, y + 1), cw = texel(src, x - 1, y), ce = texel(src, x + 1, y);
        int lm = luma(m), ln = luma(cn), ls = luma(cs), lw = luma(cw), le = luma(ce);
        int mx = max(max(lm, ln), max(ls, max(lw, le))), mn = min(min(lm, ln), min(ls, min(lw, le)));
        int range = mx - mn;
        int thr = max(mx >> 3, 8);
        float sharp = Q[18];
        if (range < thr) {
            if (sharp > 0.0f && range > 0) {
                float3 avg = float3(cn + cs + cw + ce) * 0.25f;
                res = round255(float3(m) + sharp * (float3(m) - avg));
            }
        } else {
            int avgl = (ln + ls + lw + le) >> 2;
            float blend = min(1.0f, float(abs(avgl - lm)) / float(range));
            int vdiff = abs(ln + ls - 2 * lm), hdiff = abs(lw + le - 2 * lm);
            // The edge runs along x when the vertical second difference is larger. Blend toward the
            // neighbour across the edge that differs most from the centre.
            int3 other = cn;
            if (vdiff >= hdiff) {
                if (abs(ls - lm) > abs(ln - lm)) other = cs;
            } else {
                other = abs(le - lm) > abs(lw - lm) ? ce : cw;
            }
            res = round255(float3(m) + (float3(other) - float3(m)) * (blend * 0.425f));
        }
    }
    dst.write(float4(res * (1.0f / 255.0f), 1.0f), uint2(id));
}

// ---- the bloom chain of fx.fxpost (fxo_downWorker, fxo_glow, fxo_blurH, fxo_blurV, fxo_down2, fxo_mergeWorker)
//
// Two levels of three floats per cell: the first a quarter of the image, the second a quarter of that.
// More of Q: 19 threshold   20, 21 size of the second level   22 the chain runs here (1) or came from the CPU (0)
//   23 sun visibility for the glow (0 for none; the ghosts have their own in 15)
struct BloomLevel { uint w, h; int r; uint vertical; };

static inline float3 cell(device const float *b, int i) { return float3(b[i * 3], b[i * 3 + 1], b[i * 3 + 2]); }
static inline void put(device float *b, int i, float3 v) { b[i * 3] = v.x; b[i * 3 + 1] = v.y; b[i * 3 + 2] = v.z; }

// The bright part of each 4 x 4 block of pixels, and the glow of the sun where it is in view.
kernel void bloomDown(device const uint *src [[buffer(0)]],
                      device const float *Q [[buffer(1)]],
                      device float *b0 [[buffer(2)]],
                      uint2 id [[thread_position_in_grid]]) {
    int w = int(Q[0]), h = int(Q[1]), bw = int(Q[5]), bh = int(Q[6]);
    int gx = int(id.x), gy = int(id.y);
    if (gx >= bw || gy >= bh) return;
    float3 sum = float3(0.0f);
    for (int j = 0; j < 4; j++) {
        int y = clamp(gy * 4 + j, 0, h - 1);
        for (int i = 0; i < 4; i++) sum += bytes(src[y * w + clamp(gx * 4 + i, 0, w - 1)]);
    }
    float3 v = sum * (Q[2] * (1.0f / 255.0f)) * 0.0625f;
    float l = 0.3f * v.x + 0.59f * v.y + 0.11f * v.z;
    v = v * (max(l - Q[19], 0.0f) / (l + 0.001f));
    float vis = Q[23];
    if (vis >= 0.02f) {
        int i = gx - int(Q[16] / 4.0f), j = gy - int(Q[17] / 4.0f);
        if (abs(i) <= 5 && abs(j) <= 5) {
            float d = sqrt(float(i * i + j * j)) / 5.0f;
            if (d < 1.0f) v += ((1.0f - d) * (1.0f - d) * vis * 1.6f) * float3(1.0f, 0.92f, 0.78f);
        }
    }
    put(b0, gy * bw + gx, v);
}

// A box blur of 2 r + 1 cells along a row or a column, with the edge cell repeated.
kernel void bloomBlur(device const float *in [[buffer(0)]],
                      device float *out [[buffer(1)]],
                      constant BloomLevel &p [[buffer(2)]],
                      uint2 id [[thread_position_in_grid]]) {
    int w = int(p.w), h = int(p.h);
    int x = int(id.x), y = int(id.y);
    if (x >= w || y >= h) return;
    float3 acc = float3(0.0f);
    for (int k = -p.r; k <= p.r; k++) {
        int i = p.vertical != 0 ? clamp(y + k, 0, h - 1) * w + x : y * w + clamp(x + k, 0, w - 1);
        acc += cell(in, i);
    }
    put(out, y * w + x, acc * (1.0f / float(2 * p.r + 1)));
}

// The second level: the mean of each 4 x 4 block of the first.
kernel void bloomDown2(device const float *b0 [[buffer(0)]],
                       device float *c0 [[buffer(1)]],
                       device const float *Q [[buffer(2)]],
                       uint2 id [[thread_position_in_grid]]) {
    int bw = int(Q[5]), bh = int(Q[6]), cw = int(Q[20]), ch = int(Q[21]);
    int gx = int(id.x), gy = int(id.y);
    if (gx >= cw || gy >= ch) return;
    float3 s = float3(0.0f);
    for (int j = 0; j < 4; j++) {
        int y = clamp(gy * 4 + j, 0, bh - 1);
        for (int i = 0; i < 4; i++) s += cell(b0, y * bw + clamp(gx * 4 + i, 0, bw - 1));
    }
    put(c0, gy * cw + gx, s * 0.0625f);
}

// The grid the composite reads: the first level plus 0.7 of the second, interpolated.
kernel void bloomMerge(device const float *b0 [[buffer(0)]],
                       device const float *c0 [[buffer(1)]],
                       device float *out [[buffer(2)]],
                       device const float *Q [[buffer(3)]],
                       uint2 id [[thread_position_in_grid]]) {
    int bw = int(Q[5]), bh = int(Q[6]), cw = int(Q[20]), ch = int(Q[21]);
    int gx = int(id.x), gy = int(id.y);
    if (gx >= bw || gy >= bh) return;
    float gu = (float(gx) + 0.5f) * 0.25f - 0.5f, gv = (float(gy) + 0.5f) * 0.25f - 0.5f;
    int i0 = int(floor(gu)), j0 = int(floor(gv));
    float tx = gu - float(i0), ty = gv - float(j0);
    int i1 = clamp(i0 + 1, 0, cw - 1), j1 = clamp(j0 + 1, 0, ch - 1);
    i0 = clamp(i0, 0, cw - 1);
    j0 = clamp(j0, 0, ch - 1);
    float3 a = cell(c0, j0 * cw + i0), b = cell(c0, j0 * cw + i1), d = cell(c0, j1 * cw + i0), e = cell(c0, j1 * cw + i1);
    float3 top = a + (b - a) * tx;
    put(out, gy * bw + gx, cell(b0, gy * bw + gx) + 0.7f * (top + ((d + (e - d) * tx) - top) * ty));
}
