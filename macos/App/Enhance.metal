// Veyra's SDR filter, adapted from linux/obs/veyra.effect.
// Camera and decoded files both enter as biplanar Y'CbCr.
#include <metal_stdlib>
using namespace metal;
constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
inline float luma(float3 c) { return dot(c, float3(.299, .587, .114)); }
inline float3 at(texture2d<float> tex, float2 uv) { return tex.sample(linearClamp, uv).rgb; }

kernel void nv12(texture2d<float> y [[texture(0)]],
                 texture2d<float> uv [[texture(1)]],
                 texture2d<float, access::write> raw [[texture(2)]],
                 constant float4 &p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    if (xy.x >= raw.get_width() || xy.y >= raw.get_height()) return;
    float2 st = (float2(xy) + .5f) / float2(raw.get_width(), raw.get_height());
    // Read originals exactly. Upsample the smaller generated plane in this pass.
    float code = y.get_width() == raw.get_width() && y.get_height() == raw.get_height()
                  ? y.read(xy).r : y.sample(linearClamp, st).r;
    float lum = (code * 255.f - p.x) / p.y;
    float2 c = (uv.sample(linearClamp, st).rg * 255.f - 128.f) / p.z;
    float3 rgb;
    if (p.w == 601.f) rgb = lum + float3(1.402*c.y, -.344136*c.x-.714136*c.y, 1.772*c.x);
    else if (p.w == 2020.f) rgb = lum + float3(1.4746*c.y, -.164553*c.x-.571353*c.y, 1.8814*c.x);
    else rgb = lum + float3(1.5748*c.y, -.187324*c.x-.468124*c.y, 1.8556*c.x);
    raw.write(float4(saturate(rgb), 1), xy);
}

kernel void grade(texture2d<float> raw [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                  constant float4 &p [[buffer(0)]], uint2 xy [[thread_position_in_grid]]) {
    if (xy.x >= dst.get_width() || xy.y >= dst.get_height()) return;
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
    c = mix(float3(luma(c)), c, p.z);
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
    c += (4*c - n - s - w - e) * (.25 * p.y);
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
