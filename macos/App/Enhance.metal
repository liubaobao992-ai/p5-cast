// Veyra's SDR filter, adapted from linux/obs/veyra.effect.
// Camera and decoded files both enter as biplanar Y'CbCr.
#include <metal_stdlib>
using namespace metal;
constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
inline float luma(float3 c) { return dot(c, float3(.299, .587, .114)); }
inline float3 at(texture2d<float> tex, float2 uv) { return tex.sample(linearClamp, uv).rgb; }

// 5-tap Catmull-Rom luma upsampling keeps moving regions crisp on synthesized midpoints.
inline float sampleCatmullRom5(texture2d<float> tex, float2 st) {
    float2 texSize = float2(tex.get_width(), tex.get_height());
    float2 invSize = 1.f / texSize;
    float2 samplePos = st * texSize;
    float2 tc1 = floor(samplePos - 0.5f) + 0.5f;
    float2 f = samplePos - tc1;
    float2 f2 = f * f;
    float2 f3 = f2 * f;

    float2 w0 = f2 - 0.5f * (f3 + f);
    float2 w1 = 1.5f * f3 - 2.5f * f2 + 1.f;
    float2 w3 = 0.5f * (f3 - f2);
    float2 w2 = 1.f - w0 - w1 - w3;

    float2 w12 = w1 + w2;
    float2 tc0 = (tc1 - 1.f) * invSize;
    float2 tc3 = (tc1 + 2.f) * invSize;
    float2 tc12 = (tc1 + w2 / w12) * invSize;

    float result =
        tex.sample(linearClamp, float2(tc12.x, tc0.y)).r * (w12.x * w0.y) +
        tex.sample(linearClamp, float2(tc0.x, tc12.y)).r * (w0.x * w12.y) +
        tex.sample(linearClamp, float2(tc12.x, tc12.y)).r * (w12.x * w12.y) +
        tex.sample(linearClamp, float2(tc3.x, tc12.y)).r * (w3.x * w12.y) +
        tex.sample(linearClamp, float2(tc12.x, tc3.y)).r * (w12.x * w3.y);
    float norm = w12.x * w0.y + w0.x * w12.y + w12.x * w12.y + w3.x * w12.y + w12.x * w3.y;
    return clamp(result / norm, 0.f, 1.f);
}

inline float4 lumaCross(texture2d<float> tex, float2 center, float2 step) {
    return float4(tex.sample(linearClamp, center - float2(step.x, 0)).r,
                  tex.sample(linearClamp, center + float2(step.x, 0)).r,
                  tex.sample(linearClamp, center - float2(0, step.y)).r,
                  tex.sample(linearClamp, center + float2(0, step.y)).r);
}

kernel void nv12(texture2d<float> y [[texture(0)]],
                 texture2d<float> uv [[texture(1)]],
                 texture2d<float> before [[texture(2)]],
                 texture2d<float> after [[texture(3)]],
                 texture2d<float, access::write> raw [[texture(4)]],
                 constant float4 &p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    if (xy.x >= raw.get_width() || xy.y >= raw.get_height()) return;
    float2 st = (float2(xy) + .5f) / float2(raw.get_width(), raw.get_height());
    // Read originals exactly. Upsample the smaller generated plane with 5-tap Catmull-Rom.
    float code = y.get_width() == raw.get_width() && y.get_height() == raw.get_height()
                  ? y.read(xy).r : sampleCatmullRom5(y, st);
    if (before.get_width() == 2 * y.get_width() && before.get_height() == 2 * y.get_height() &&
        before.get_width() == raw.get_width() && before.get_height() == raw.get_height()) {
        // Only restore luma when both endpoints and the synthesized midpoint
        // agree. An object crossing a static background must still be visible.
        uint2 halfPixel = xy / 2;
        float2 center = (float2(halfPixel) + .5f) / float2(y.get_width(), y.get_height());
        float a = before.read(xy).r, b = after.read(xy).r;
        float lowA = before.sample(linearClamp, center).r;
        float lowB = after.sample(linearClamp, center).r;
        float spread = max(abs(a - b), abs(lowA - lowB));
        float stationary = 1.f - smoothstep(1.f/255.f, 5.f/255.f, spread);
        float inferred = y.read(halfPixel).r;
        float reference = 0.5f * (lowA + lowB);
        float agreement = abs(inferred - reference);
        float matched = 1.f - smoothstep(4.f/255.f, 14.f/255.f, agreement);
        // The 720p model can soften a stationary HUD edge even when the two
        // original frames agree exactly. Check the surrounding pixels before
        // using full-resolution detail across that edge.
        if (stationary > 0.f && matched < 1.f) {
            float2 step = 1.f / float2(y.get_width(), y.get_height());
            float4 prev = lumaCross(before, center, step);
            float4 next = lumaCross(after, center, step);
            float4 delta = abs(prev - next);
            float change = max(max(delta.x, delta.y), max(delta.z, delta.w));
            float4 neighbors = 0.5f * (prev + next);
            float lo = min(reference, min(min(neighbors.x, neighbors.y), min(neighbors.z, neighbors.w)));
            float hi = max(reference, max(max(neighbors.x, neighbors.y), max(neighbors.z, neighbors.w)));
            float still = 1.f - smoothstep(1.f / 255.f, 5.f / 255.f, change);
            float outside = max(lo - inferred, inferred - hi);
            float inside = 1.f - smoothstep(3.f / 255.f, 12.f / 255.f, outside);
            float edge = smoothstep(10.f / 255.f, 28.f / 255.f, hi - lo);
            // A new foreground object may pass over the same background in
            // both endpoints. Keep the VT midpoint when the local mean moves.
            float4 mid = lumaCross(y, center, step);
            float meanError = abs((inferred - reference) + dot(mid - neighbors, float4(1.f))) * 0.2f;
            float meanMatch = 1.f - smoothstep(14.f / 255.f, 36.f / 255.f, meanError);
            matched = max(matched, still * inside * edge * meanMatch);
        }
        code = mix(code, 0.5f * (a + b), stationary * matched);
    }
    float lum = (code * 255.f - p.x) / p.y;
    // Joint luma-guided 2x2 chroma reconstruction eliminates 4:2:0 color bleeding
    // across high-contrast text, HUD icons, and bright-to-dark object edges.
    float2 uvTexSize = float2(uv.get_width(), uv.get_height());
    float2 uvPos = st * uvTexSize - 0.5f;
    float2 uvBase = floor(uvPos);
    float2 uvFrac = uvPos - uvBase;
    float2 uvBaseCenter = (uvBase + 0.5f) / uvTexSize;
    float2 uvStep = 1.f / uvTexSize;
    float wx0 = 1.f - uvFrac.x, wx1 = uvFrac.x;
    float wy0 = 1.f - uvFrac.y, wy1 = uvFrac.y;

    float2 c00 = uv.sample(linearClamp, uvBaseCenter).rg;
    float2 c10 = uv.sample(linearClamp, uvBaseCenter + float2(uvStep.x, 0.f)).rg;
    float2 c01 = uv.sample(linearClamp, uvBaseCenter + float2(0.f, uvStep.y)).rg;
    float2 c11 = uv.sample(linearClamp, uvBaseCenter + uvStep).rg;

    float y00 = y.sample(linearClamp, uvBaseCenter).r;
    float y10 = y.sample(linearClamp, uvBaseCenter + float2(uvStep.x, 0.f)).r;
    float y01 = y.sample(linearClamp, uvBaseCenter + float2(0.f, uvStep.y)).r;
    float y11 = y.sample(linearClamp, uvBaseCenter + uvStep).r;

    float g00 = wx0 * wy0 * exp2(-abs(y00 - code) * 28.f);
    float g10 = wx1 * wy0 * exp2(-abs(y10 - code) * 28.f);
    float g01 = wx0 * wy1 * exp2(-abs(y01 - code) * 28.f);
    float g11 = wx1 * wy1 * exp2(-abs(y11 - code) * 28.f);
    float gSum = g00 + g10 + g01 + g11;
    float2 uvVal = gSum > 1e-4f
        ? (c00 * g00 + c10 * g10 + c01 * g01 + c11 * g11) / gSum
        : uv.sample(linearClamp, st).rg;
    float2 c = (uvVal * 255.f - 128.f) / p.z;
    float3 rgb;
    if (p.w == 601.f) rgb = lum + float3(1.402*c.y, -.344136*c.x-.714136*c.y, 1.772*c.x);
    else if (p.w == 2020.f) rgb = lum + float3(1.4746*c.y, -.164553*c.x-.571353*c.y, 1.8814*c.x);
    else rgb = lum + float3(1.5748*c.y, -.187324*c.x-.468124*c.y, 1.8556*c.x);
    raw.write(float4(saturate(rgb), 1), xy);
}

struct GradeParameters {
    float4 basic, tones, color, domainMin, domainScale;
};

kernel void grade(texture2d<float> raw [[texture(0)]], texture3d<float> lut [[texture(1)]],
                  texture2d<float, access::write> dst [[texture(2)]],
                  constant GradeParameters &g [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    if (xy.x >= dst.get_width() || xy.y >= dst.get_height()) return;
    float4 p = g.basic;
    float2 step = 1.f/float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(xy) + .5f) * step;
    float3 c = at(raw, uv);
    if (p.w > 0) {
        // Spatial range weights prevent smoothing across high-contrast HUD edges.
        float3 sum = c;
        float amount = 1;
        for (int j = -1; j <= 1; ++j) for (int i = -1; i <= 1; ++i) {
            if (!i && !j) continue;
            float3 neighbor = at(raw, uv + step * float2(i, j));
            float3 d = c - neighbor;
            float weight = exp2(-dot(d,d) * 110.f);
            sum += neighbor * weight;
            amount += weight;
        }
        c = mix(c, sum / amount, p.w);
    }
    c = (c * exp2(p.x) - .5) * p.y + .5;
    // SDR controls share the existing grade pass. Preserve the old exposure,
    // contrast and saturation path exactly when the new controls are neutral.
    c *= 1.f + float3(.24f, .03f, -.24f) * g.color.x + float3(.09f, -.16f, .09f) * g.color.y;
    float y = saturate(luma(c));
    float low = 1.f - smoothstep(.04f, .58f, y);
    float high = smoothstep(.42f, .96f, y);
    float mid = 4.f * y * (1.f - y);
    c += .20f * (low * g.tones.x + high * g.tones.z) + .18f * mid * g.tones.y;
    float range = saturate(max(c.r,max(c.g,c.b)) - min(c.r,min(c.g,c.b)));
    c = mix(float3(luma(c)), c, p.z * (1.f + g.tones.w * (1.f - range)));
    if (g.color.z > 0.f) {
        float size = float(lut.get_width());
        float3 value = saturate(c);
        float3 index = saturate((value - g.domainMin.xyz) * g.domainScale.xyz);
        // Normalized texture coordinates address texel centers, not corners.
        float3 coord = (index * (size - 1.f) + .5f) / size;
        c = mix(value, lut.sample(linearClamp, coord).rgb, g.color.z);
    }
    dst.write(float4(saturate(c), 1), xy);
}

kernel void detail(texture2d<float> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                   constant float2 &p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    if (xy.x >= dst.get_width() || xy.y >= dst.get_height()) return;
    float2 step = 1.f / float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(xy) + .5f) * step;
    float3 c = at(src,uv);
    float3 n = at(src,uv-float2(0,step.y)), s = at(src,uv+float2(0,step.y));
    float3 w = at(src,uv-float2(step.x,0)), e = at(src,uv+float2(step.x,0));
    float m = luma(c), a = luma(n), b = luma(s), l = luma(w), r = luma(e);
    float lo = min(m,min(min(a,b),min(l,r))), hi = max(m,max(max(a,b),max(l,r)));
    if (p.x > 0 && hi-lo >= max(.04f,hi*.125f)) {
        float2 d = float2(b-a,l-r);
        float reduce = max((a+b+l+r)*.03125f, 1.f/128.f);
        d = clamp(d/(min(abs(d.x),abs(d.y))+reduce), -8.f, 8.f) * step;
        float3 first = .5 * (at(src,uv-d/6.f)+at(src,uv+d/6.f));
        float3 second = .5 * first + .25 * (at(src,uv-d*.5)+at(src,uv+d*.5));
        float v = luma(second);
        c = v < lo || v > hi ? first : second;
    }
    if (p.y > 0) {
        // Contrast-Adaptive Sharpening (CAS): boosts soft mid-contrast detail
        // while attenuating automatically at high-contrast HUD/text edges to avoid halos.
        float3 minRGB = min(c, min(min(n, s), min(w, e)));
        float3 maxRGB = max(c, max(max(n, s), max(w, e)));
        float3 amp = sqrt(saturate(min(minRGB, 1.f - maxRGB) / max(maxRGB, float3(1e-4f))));
        float3 wCas = amp * (-0.20f * saturate(p.y));
        c = (c + (n + s + w + e) * wCas) / (1.f + 4.f * wCas);
    }
    dst.write(float4(saturate(c),1),xy);
}

struct VertexOut { float4 position [[position]]; float2 uv; };
vertex VertexOut screenVertex(uint vid [[vertex_id]]) {
    float2 uv = float2((vid << 1) & 2, vid & 2);
    return { float4(uv.x*2-1, 1-uv.y*2, 0, 1), uv };
}
fragment float4 screenPixel(VertexOut in [[stage_in]], texture2d<float> image [[texture(0)]],
                            texture2d<float> raw [[texture(1)]], constant float4 &p [[buffer(0)]]) {
    float2 uv = in.uv;
    if (p.z == 1) uv = float2(uv.y, 1-uv.x);
    if (p.z == 2) uv = 1-uv;
    if (p.z == 3) uv = float2(1-uv.y, uv.x);
    if (p.w > 0) uv.x = 1-uv.x;
    if (p.x > 0 && abs(in.uv.x-p.x) < p.y) return float4(1,.66,.32,1);
    return in.uv.x < p.x ? raw.sample(linearClamp,uv) : image.sample(linearClamp,uv);
}

// Read a sparse luma grid. Only a change count leaves the GPU.
kernel void captureChanges(texture2d<float, access::read> a [[texture(0)]],
                           texture2d<float, access::read> b [[texture(1)]],
                           device uint *total [[buffer(0)]],
                           uint tid [[thread_index_in_threadgroup]]) {
    threadgroup uint hits[256];
    uint count = 0;
    for (uint i = tid; i < 128 * 72; i += 256) {
        uint2 pos = ((2 * uint2(i % 128, i / 128) + 1) * uint2(a.get_width(), a.get_height())) / uint2(256, 144);
        count += abs(a.read(pos).r - b.read(pos).r) > (5.5f/255.0f);
    }
    hits[tid] = count;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint stride = 128; stride != 0; stride >>= 1) {
        if (tid < stride) hits[tid] += hits[tid + stride];
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (tid == 0) *total = hits[0];
}
