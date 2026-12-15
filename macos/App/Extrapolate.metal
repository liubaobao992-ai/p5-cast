// Native-resolution Metal optical flow and forward motion-compensated extrapolation (v3).
// Multi-feature pyramid (Y + Cb + Cr + gradient) -> bi-directional coarse-to-fine flow
// with spatial PatchMatch propagation & temporal prior -> scene-cut detection ->
// dense 25-pt advection with acceleration damping & disocclusion background fill ->
// 16-tap Bicubic Catmull-Rom (Y & UV) + subpixel micro-CAS + decoupled confidence
// anti-ghosting + static HUD luma & chroma lock.
#include <metal_stdlib>
using namespace metal;

constexpr sampler linClamp(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler nearClamp(coord::normalized, address::clamp_to_edge, filter::nearest);

struct FlowParams {
    int hasPrior;
    int hasTemporal;
    int searchRadius;
    float smoothness;
    float maxFlow;
};

struct AdvectParams {
    int hasTemporal;
};

// Build L1 (half-resolution) multi-feature texture: R=Y, G=Cb, B=Cr, A=gradMag.
kernel void buildFeatureL1(texture2d<float, access::sample> fullY [[texture(0)]],
                           texture2d<float, access::sample> fullUV [[texture(1)]],
                           texture2d<float, access::write> dst [[texture(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float2 stepY = 0.25f / float2(w, h);
    float y00 = fullY.sample(linClamp, uv + float2(-stepY.x, -stepY.y)).r;
    float y10 = fullY.sample(linClamp, uv + float2( stepY.x, -stepY.y)).r;
    float y01 = fullY.sample(linClamp, uv + float2(-stepY.x,  stepY.y)).r;
    float y11 = fullY.sample(linClamp, uv + float2( stepY.x,  stepY.y)).r;
    float yMean = 0.25f * (y00 + y10 + y01 + y11);
    float gx = (y10 + y11) - (y00 + y01);
    float gy = (y01 + y11) - (y00 + y10);
    float grad = saturate(length(float2(gx, gy)) * 2.5f);
    float2 chroma = fullUV.sample(linClamp, uv).rg;
    dst.write(float4(yMean, chroma.x, chroma.y, grad), gid);
}

kernel void downsampleFeature2x(texture2d<float, access::sample> src [[texture(0)]],
                                texture2d<float, access::write> dst [[texture(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float2 step = 0.25f / float2(w, h);
    float4 v = 0.25f * (src.sample(linClamp, uv + float2(-step.x, -step.y)) +
                        src.sample(linClamp, uv + float2( step.x, -step.y)) +
                        src.sample(linClamp, uv + float2(-step.x,  step.y)) +
                        src.sample(linClamp, uv + float2( step.x,  step.y)));
    dst.write(v, gid);
}

// 9-tap multi-feature cost: raw Y + zero-mean Y + soft Census + Cb/Cr chroma + edge gradient.
inline float patchCost(texture2d<float, access::sample> src,
                       texture2d<float, access::sample> ref,
                       float2 uv, float2 deltaUV, float2 texel) {
    const float2 offs[9] = {
        float2(0.0f, 0.0f),
        float2(-1.0f, 0.0f), float2(1.0f, 0.0f), float2(0.0f, -1.0f), float2(0.0f, 1.0f),
        float2(-2.0f, -2.0f), float2(2.0f, -2.0f), float2(-2.0f, 2.0f), float2(2.0f, 2.0f)
    };
    float4 a[9], b[9];
    float meanA = 0.0f, meanB = 0.0f;
    for (int i = 0; i < 9; ++i) {
        float2 o = offs[i] * texel;
        a[i] = src.sample(linClamp, uv + o);
        b[i] = ref.sample(linClamp, uv + deltaUV + o);
        meanA += a[i].r;
        meanB += b[i].r;
    }
    meanA *= (1.0f / 9.0f);
    meanB *= (1.0f / 9.0f);
    float aCenter = a[0].r;
    float bCenter = b[0].r;
    float sum = 0.0f;
    for (int i = 0; i < 9; ++i) {
        float rawY = abs(a[i].r - b[i].r);
        float zmY = abs((a[i].r - meanA) - (b[i].r - meanB));
        float chromaD = abs(a[i].g - b[i].g) + abs(a[i].b - b[i].b);
        float gradD = abs(a[i].a - b[i].a);
        // Soft census comparison against center tap (robust to lighting/exposure shifts).
        float cA = clamp((a[i].r - aCenter) * 14.0f, -1.0f, 1.0f);
        float cB = clamp((b[i].r - bCenter) * 14.0f, -1.0f, 1.0f);
        float censusD = abs(cA - cB) * 0.045f;
        sum += 0.42f * rawY + 0.30f * zmY + 0.35f * chromaD + 0.14f * gradD + censusD;
    }
    return sum * (1.0f / 9.0f);
}

// Finds flow d such that ref(x + d) ~= src(x), with coarse spatial + temporal priors.
kernel void estimateFlow(texture2d<float, access::sample> src [[texture(0)]],
                         texture2d<float, access::sample> ref [[texture(1)]],
                         texture2d<float, access::sample> priorFlow [[texture(2)]],
                         texture2d<float, access::sample> temporalFlow [[texture(3)]],
                         texture2d<float, access::write> outFlow [[texture(4)]],
                         constant FlowParams &p [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint w = outFlow.get_width(), h = outFlow.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 size = float2(w, h);
    float2 texel = 1.0f / size;
    float2 uv = (float2(gid) + 0.5f) / size;

    float2 bestD = float2(0.0f);
    float zeroCost = patchCost(src, ref, uv, float2(0.0f), texel);
    float bestCost = zeroCost - (p.hasPrior == 0 ? 0.0025f : 0.0f);
    float minLenTie = 0.00025f;

    if (p.hasPrior != 0) {
        float2 pTexel = 1.0f / float2(priorFlow.get_width(), priorFlow.get_height());
        const float2 pOffs[5] = {
            float2(0.0f, 0.0f), float2(-1.0f, 0.0f), float2(1.0f, 0.0f),
            float2(0.0f, -1.0f), float2(0.0f, 1.0f)
        };
        float2 scaleRatio = size / float2(priorFlow.get_width(), priorFlow.get_height());
        // Preserve coarse prior inside low-texture moving regions.
        float2 centerPrior = priorFlow.sample(nearClamp, uv).xy * scaleRatio;
        float centerCost = patchCost(src, ref, uv, centerPrior * texel, texel) + minLenTie * length(centerPrior);
        float priorBias = length(centerPrior) < 0.25f ? 0.0025f : 0.0018f;
        if (centerCost - priorBias < bestCost) {
            bestCost = centerCost - priorBias;
            bestD = centerPrior;
        }
        for (int k = 1; k < 5; ++k) {
            float2 cand = priorFlow.sample(nearClamp, uv + pOffs[k] * pTexel).xy * scaleRatio;
            float c = patchCost(src, ref, uv, cand * texel, texel) + minLenTie * length(cand);
            if (c < bestCost) {
                bestCost = c;
                bestD = cand;
            }
        }
    }

    // Temporal prior candidate from previous frame's backward flow (advected forward).
    if (p.hasTemporal != 0) {
        float2 tScale = size / float2(temporalFlow.get_width(), temporalFlow.get_height());
        float2 tCand = temporalFlow.sample(linClamp, uv).xy * tScale;
        float2 tAdv = temporalFlow.sample(linClamp, uv + tCand * texel).xy * tScale;
        float cT1 = patchCost(src, ref, uv, tCand * texel, texel) + minLenTie * length(tCand);
        if (cT1 < bestCost) {
            bestCost = cT1;
            bestD = tCand;
        }
        float cT2 = patchCost(src, ref, uv, tAdv * texel, texel) + minLenTie * length(tAdv);
        if (cT2 < bestCost) {
            bestCost = cT2;
            bestD = tAdv;
        }
    }

    float2 centerD = round(bestD);
    int r = p.searchRadius;
    for (int dy = -r; dy <= r; ++dy) {
        for (int dx = -r; dx <= r; ++dx) {
            float2 d = centerD + float2(dx, dy);
            float c = patchCost(src, ref, uv, d * texel, texel)
                    + p.smoothness * length(d - bestD) * 0.001f
                    + minLenTie * length(d);
            if (c < bestCost) {
                bestCost = c;
                bestD = d;
            }
        }
    }

    // Parabolic subpixel refinement along X and Y.
    float c0 = patchCost(src, ref, uv, bestD * texel, texel);
    float cL = patchCost(src, ref, uv, (bestD + float2(-1.0f, 0.0f)) * texel, texel);
    float cR = patchCost(src, ref, uv, (bestD + float2( 1.0f, 0.0f)) * texel, texel);
    float cU = patchCost(src, ref, uv, (bestD + float2(0.0f, -1.0f)) * texel, texel);
    float cD = patchCost(src, ref, uv, (bestD + float2(0.0f,  1.0f)) * texel, texel);

    float denomX = cL + cR - 2.0f * c0;
    float denomY = cU + cD - 2.0f * c0;
    float subX = abs(denomX) > 1e-5f ? clamp(0.5f * (cL - cR) / denomX, -0.5f, 0.5f) : 0.0f;
    float subY = abs(denomY) > 1e-5f ? clamp(0.5f * (cU - cD) / denomY, -0.5f, 0.5f) : 0.0f;

    float2 finalD = clamp(bestD + float2(subX, subY), -p.maxFlow, p.maxFlow);
    if (length(finalD) < 0.15f && c0 >= zeroCost - 0.002f) {
        finalD = float2(0.0f);
    }
    outFlow.write(float4(finalD, c0, 1.0f), gid);
}

// Edge-aware 3x3 joint bilateral flow filter guided by Y + Cb + Cr color similarity.
kernel void smoothFlow(texture2d<float, access::sample> feat [[texture(0)]],
                       texture2d<float, access::sample> flowIn [[texture(1)]],
                       texture2d<float, access::write> flowOut [[texture(2)]],
                       uint2 gid [[thread_position_in_grid]]) {
    uint w = flowOut.get_width(), h = flowOut.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 texel = 1.0f / float2(w, h);
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    float3 cCol = feat.sample(nearClamp, uv).rgb;
    float4 cFlow = flowIn.sample(nearClamp, uv);
    float2 sum = float2(0.0f);
    float wSum = 0.0f;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            float2 nuv = uv + float2(dx, dy) * texel;
            float3 nCol = feat.sample(nearClamp, nuv).rgb;
            float4 nFlow = flowIn.sample(nearClamp, nuv);
            float3 dc = cCol - nCol;
            float colDist2 = dc.x * dc.x * 90.0f + (dc.y * dc.y + dc.z * dc.z) * 55.0f;
            float df = length(cFlow.xy - nFlow.xy);
            float weight = exp2(-colDist2 - df * 0.35f) * (1.0f / (0.02f + nFlow.z));
            sum += nFlow.xy * weight;
            wSum += weight;
        }
    }
    flowOut.write(float4(wSum > 0.0f ? sum / wSum : cFlow.xy, cFlow.z, 1.0f), gid);
}

// Spatial PatchMatch flow propagation: lets thin/small fast-moving objects
// borrow true fast motion from nearby blocks that coarser pyramid levels blurred out.
kernel void propagateFlow(texture2d<float, access::sample> src [[texture(0)]],
                          texture2d<float, access::sample> ref [[texture(1)]],
                          texture2d<float, access::sample> flowIn [[texture(2)]],
                          texture2d<float, access::write> flowOut [[texture(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint w = flowOut.get_width(), h = flowOut.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 size = float2(w, h);
    float2 texel = 1.0f / size;
    float2 uv = (float2(gid) + 0.5f) / size;

    float4 cur = flowIn.sample(nearClamp, uv);
    float2 bestD = cur.xy;
    float bestCost = cur.z + 0.00025f * length(bestD);

    // 8 spatial neighbor taps at +/-2 and +/-5 flow pixels.
    const float2 offs[8] = {
        float2(-2.0f, 0.0f), float2(2.0f, 0.0f), float2(0.0f, -2.0f), float2(0.0f, 2.0f),
        float2(-5.0f, -3.0f), float2(5.0f, -3.0f), float2(-5.0f, 3.0f), float2(5.0f, 3.0f)
    };
    for (int i = 0; i < 8; ++i) {
        float2 cand = flowIn.sample(nearClamp, uv + offs[i] * texel).xy;
        if (length(cand - bestD) < 0.35f) continue;
        float c = patchCost(src, ref, uv, cand * texel, texel) + 0.00025f * length(cand);
        // Require slight strict improvement so smooth static regions stay stable.
        if (c + 0.0015f < bestCost) {
            bestCost = c;
            bestD = cand;
        }
    }
    flowOut.write(float4(bestD, max(0.0f, bestCost - 0.00025f * length(bestD)), 1.0f), gid);
}

// Compute global scene-cut / validity factor (1.0 = valid motion, 0.0 = scene cut) on GPU.
kernel void sceneCutMetric(texture2d<float, access::sample> bwdFlow [[texture(0)]],
                           device float *sceneFactor [[buffer(0)]],
                           uint tid [[thread_index_in_threadgroup]]) {
    threadgroup float sumCost[256];
    threadgroup float sumHigh[256];
    float localCost = 0.0f;
    float localHigh = 0.0f;
    const uint total = 128 * 72;
    for (uint i = tid; i < total; i += 256) {
        float2 uv = (float2(i % 128, i / 128) + 0.5f) / float2(128.0f, 72.0f);
        float c = bwdFlow.sample(nearClamp, uv).z;
        localCost += c;
        localHigh += (c > 0.085f) ? 1.0f : 0.0f;
    }
    sumCost[tid] = localCost;
    sumHigh[tid] = localHigh;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint stride = 128; stride != 0; stride >>= 1) {
        if (tid < stride) {
            sumCost[tid] += sumCost[tid + stride];
            sumHigh[tid] += sumHigh[tid + stride];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (tid == 0) {
        float meanCost = sumCost[0] / float(total);
        float highRatio = sumHigh[0] / float(total);
        float cOk = 1.0f - smoothstep(0.070f, 0.125f, meanCost);
        float hOk = 1.0f - smoothstep(0.35f, 0.58f, highRatio);
        *sceneFactor = cOk * hOk;
    }
}

// Dense 25-point forward velocity advection to t = 1.5 with FB consistency,
// temporal acceleration damping, and separate background velocity output for disocclusion fill.
kernel void advectFlow(texture2d<float, access::sample> bwdFlow [[texture(0)]],      // curr -> prev (L1)
                       texture2d<float, access::sample> fwdFlow [[texture(1)]],      // prev -> curr (L2)
                       texture2d<float, access::sample> prevBwdFlow [[texture(2)]],  // prev -> prev2 (L1)
                       texture2d<float, access::write> extrapFlow [[texture(3)]],    // (ux, uy, conf, holeMix)
                       texture2d<float, access::write> bgFlow [[texture(4)]],        // (bgUx, bgUy)
                       constant AdvectParams &ap [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    uint w = extrapFlow.get_width(), h = extrapFlow.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 size = float2(w, h);
    float2 texel = 1.0f / size;
    float2 q = float2(gid) + 0.5f;

    float2 fwdToBwdScale = size / float2(fwdFlow.get_width(), fwdFlow.get_height());
    float fbScale = max(1.0f, size.x / 640.0f);

    float2 bestU = float2(0.0f);
    float bestScore = 1e9f;
    float bestErr = 1e9f;
    float bestConf = 0.0f;
    float2 bestPrevPos = q;

    float2 bgU = float2(0.0f);
    float bgMag = 1e9f;

    // 25-point multi-ring candidate grid (axes + diagonals out to +/-12 flow px = +/-24 full-res px).
    const float2 samplePts[25] = {
        float2(0.0f, 0.0f),
        float2(-1.5f, 0.0f), float2(1.5f, 0.0f), float2(0.0f, -1.5f), float2(0.0f, 1.5f),
        float2(-2.0f, -2.0f), float2(2.0f, -2.0f), float2(-2.0f, 2.0f), float2(2.0f, 2.0f),
        float2(-4.0f, 0.0f), float2(4.0f, 0.0f), float2(0.0f, -4.0f), float2(0.0f, 4.0f),
        float2(-4.0f, -4.0f), float2(4.0f, -4.0f), float2(-4.0f, 4.0f), float2(4.0f, 4.0f),
        float2(-8.0f, 0.0f), float2(8.0f, 0.0f), float2(0.0f, -8.0f), float2(0.0f, 8.0f),
        float2(-12.0f, 0.0f), float2(12.0f, 0.0f), float2(0.0f, -12.0f), float2(0.0f, 12.0f)
    };

    for (int i = 0; i < 25; ++i) {
        float2 p = q + samplePts[i];
        float4 bf = bwdFlow.sample(linClamp, p * texel);
        float2 u = -bf.xy;
        // Two fixed-point iterations to solve p + 0.5 * u(p) = q.
        p = q - 0.5f * u;
        bf = bwdFlow.sample(linClamp, p * texel);
        u = -bf.xy;
        float2 landed = p + 0.5f * u;
        float err = length(landed - q);

        // Forward-backward consistency at p.
        float2 prevPos = p + bf.xy;
        float2 ff = fwdFlow.sample(linClamp, prevPos * texel).xy * fwdToBwdScale;
        float fbErr = length(bf.xy + ff) / fbScale;
        float conf = (1.0f - smoothstep(1.2f, 3.8f, fbErr)) * (1.0f - smoothstep(0.055f, 0.16f, bf.z));

        float mag = length(u);
        if (conf > 0.30f && mag < bgMag) {
            bgMag = mag;
            bgU = u;
        }

        // Prefer tight landing; tie-break toward foreground occluder (larger consistent motion).
        float score = err - 0.08f * min(mag, 14.0f) + (1.0f - conf) * 1.6f;
        if (score < bestScore) {
            bestScore = score;
            bestErr = err;
            bestU = u;
            bestConf = conf;
            bestPrevPos = prevPos;
        }
    }

    // Temporal acceleration damping: attenuate overshoot on abrupt stops or direction reversals.
    if (ap.hasTemporal != 0 && length(bestU) > 1.0f) {
        float2 prevU = -prevBwdFlow.sample(linClamp, bestPrevPos * texel).xy;
        float prevMag = length(prevU);
        float curMag = length(bestU);
        if (prevMag > 1.0f) {
            float cosAng = dot(bestU, prevU) / max(1e-4f, curMag * prevMag);
            if (cosAng < 0.25f) {
                // Sharp turn or reversal: damp extrapolation to prevent overshoot ghosting.
                float turnDamp = mix(0.55f, 1.0f, saturate((cosAng + 0.5f) / 0.75f));
                bestConf *= turnDamp;
            } else if (curMag < prevMag * 0.65f) {
                // Rapid deceleration: gently damp forward prediction.
                float decelDamp = mix(0.72f, 1.0f, saturate(curMag / (prevMag * 0.65f)));
                bestConf *= decelDamp;
            }
        }
    }

    // Disocclusion detection: no clean foreground trajectory landed at q.
    float holeMix = 0.0f;
    if (bestErr > 1.5f && bgMag < 1e8f) {
        holeMix = smoothstep(1.5f, 3.2f, bestErr);
        bestU = mix(bestU, bgU, holeMix * 0.85f);
        bestConf *= mix(1.0f, 0.75f, holeMix);
    }

    // Suppress border stretching where warped source exits the frame.
    float2 srcPos = q - 0.5f * bestU;
    float border = min(min(srcPos.x, size.x - srcPos.x), min(srcPos.y, size.y - srcPos.y));
    float borderFade = smoothstep(0.0f, 6.0f, border);
    bestConf *= borderFade;

    extrapFlow.write(float4(bestU, bestConf, holeMix), gid);
    bgFlow.write(float4(bgMag < 1e8f ? bgU : float2(0.0f), 0.0f, 0.0f), gid);
}

// Exact 16-tap Bicubic Catmull-Rom with anti-ringing clamp + subpixel micro-CAS sharpness recovery.
inline float cubicWeight(float x) {
    float ax = abs(x);
    if (ax < 1.0f) return (1.5f * ax - 2.5f) * ax * ax + 1.0f;
    if (ax < 2.0f) return ((-0.5f * ax + 2.5f) * ax - 4.0f) * ax + 2.0f;
    return 0.0f;
}

inline float sampleBicubic16CrispY(texture2d<float, access::sample> tex, float2 pixelPos, float2 maxCoord) {
    float2 p = clamp(pixelPos, float2(0.5f), maxCoord - 0.5f);
    float2 base = floor(p - 0.5f);
    float2 f = (p - 0.5f) - base;

    float wx[4] = { cubicWeight(f.x + 1.0f), cubicWeight(f.x), cubicWeight(1.0f - f.x), cubicWeight(2.0f - f.x) };
    float wy[4] = { cubicWeight(f.y + 1.0f), cubicWeight(f.y), cubicWeight(1.0f - f.y), cubicWeight(2.0f - f.y) };

    int maxX = int(maxCoord.x) - 1;
    int maxY = int(maxCoord.y) - 1;
    int bx = int(base.x);
    int by = int(base.y);

    float sum = 0.0f;
    float lo = 1.0f, hi = 0.0f;
    float inner[4];
    int innerIdx = 0;

    for (int j = -1; j <= 2; ++j) {
        int sy = clamp(by + j, 0, maxY);
        float rowSum = 0.0f;
        for (int i = -1; i <= 2; ++i) {
            int sx = clamp(bx + i, 0, maxX);
            float v = tex.read(uint2(sx, sy)).r;
            rowSum += v * wx[i + 1];
            if (i >= 0 && i <= 1 && j >= 0 && j <= 1) {
                lo = min(lo, v);
                hi = max(hi, v);
                inner[innerIdx++] = v;
            }
        }
        sum += rowSum * wy[j + 1];
    }

    // Anti-ringing clamp to inner 2x2 neighborhood (+ tiny headroom for crisp peaks).
    float span = hi - lo;
    float result = clamp(sum, lo - span * 0.06f, hi + span * 0.06f);

    // Subpixel adaptive micro-CAS: compensates only for half-pixel cubic softening
    // (0 at integer pixels, gentle peak at 0.5 fractional offset), preventing 30 Hz shimmer.
    float fracStrength = max(sin(3.14159265f * f.x), sin(3.14159265f * f.y));
    if (fracStrength > 0.05f && span > 0.015f) {
        float avg4 = 0.25f * (inner[0] + inner[1] + inner[2] + inner[3]);
        float highFreq = result - avg4;
        // Contrast-adaptive gain: boost mid-contrast textures, stay gentle on hard edges.
        float adaptive = saturate(1.0f - smoothstep(0.18f, 0.55f, span));
        result = clamp(result + highFreq * (0.24f * fracStrength * (0.35f + 0.65f * adaptive)), lo, hi);
    }
    return saturate(result);
}

inline float2 sampleBicubic16UV(texture2d<float, access::sample> tex, float2 pixelPos, float2 maxCoord) {
    float2 p = clamp(pixelPos, float2(0.5f), maxCoord - 0.5f);
    float2 base = floor(p - 0.5f);
    float2 f = (p - 0.5f) - base;

    float wx[4] = { cubicWeight(f.x + 1.0f), cubicWeight(f.x), cubicWeight(1.0f - f.x), cubicWeight(2.0f - f.x) };
    float wy[4] = { cubicWeight(f.y + 1.0f), cubicWeight(f.y), cubicWeight(1.0f - f.y), cubicWeight(2.0f - f.y) };

    int maxX = int(maxCoord.x) - 1;
    int maxY = int(maxCoord.y) - 1;
    int bx = int(base.x);
    int by = int(base.y);

    float2 sum = float2(0.0f);
    float2 lo = float2(1.0f), hi = float2(0.0f);
    for (int j = -1; j <= 2; ++j) {
        int sy = clamp(by + j, 0, maxY);
        float2 rowSum = float2(0.0f);
        for (int i = -1; i <= 2; ++i) {
            int sx = clamp(bx + i, 0, maxX);
            float2 v = tex.read(uint2(sx, sy)).rg;
            rowSum += v * wx[i + 1];
            if (i >= 0 && i <= 1 && j >= 0 && j <= 1) {
                lo = min(lo, v);
                hi = max(hi, v);
            }
        }
        sum += rowSum * wy[j + 1];
    }
    return clamp(sum, lo, hi);
}

// Native-resolution NV12 Y-plane extrapolation with decoupled confidence anti-ghosting,
// 16-tap Bicubic + micro-CAS, disocclusion fill, and static HUD lock.
kernel void extrapolateY(texture2d<float, access::sample> prevY [[texture(0)]],
                         texture2d<float, access::sample> currY [[texture(1)]],
                         texture2d<float, access::sample> extrapFlow [[texture(2)]],
                         texture2d<float, access::sample> bgFlow [[texture(3)]],
                         texture2d<float, access::write> outY [[texture(4)]],
                         constant float *sceneFactor [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint w = outY.get_width(), h = outY.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float cRaw = currY.read(gid).r;
    float cut = *sceneFactor;
    if (cut < 0.02f) {
        outY.write(float4(cRaw, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    float2 fullSize = float2(w, h);
    float2 pixelPos = float2(gid) + 0.5f;
    float2 st = pixelPos / fullSize;
    float4 ef = extrapFlow.sample(linClamp, st);
    float2 scale = fullSize / float2(extrapFlow.get_width(), extrapFlow.get_height());
    // Decouple motion displacement from confidence so low-confidence boundaries
    // don't smear half-way; instead warp with full motion and blend cleanly.
    float2 uFull = ef.xy * scale * cut;
    float conf = smoothstep(0.10f, 0.45f, ef.z);

    float maxShift = 0.06f * fullSize.x;
    float mag = length(uFull);
    if (mag > maxShift) {
        uFull *= (maxShift / mag);
        mag = maxShift;
    }

    // Exact pass-through for stationary regions.
    if (mag < 0.25f || conf < 0.02f) {
        outY.write(float4(cRaw, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    // Native-resolution static HUD / text edge protection.
    float staticHud = 0.0f;
    float pRaw = prevY.read(gid).r;
    float diffC = abs(cRaw - pRaw);
    if (diffC < 4.0f / 255.0f && gid.x > 0 && gid.y > 0 && gid.x + 1 < w && gid.y + 1 < h) {
        float cL = currY.read(gid - uint2(1, 0)).r, cR = currY.read(gid + uint2(1, 0)).r;
        float cU = currY.read(gid - uint2(0, 1)).r, cD = currY.read(gid + uint2(0, 1)).r;
        float hi = max(cRaw, max(max(cL, cR), max(cU, cD)));
        float lo = min(cRaw, min(min(cL, cR), min(cU, cD)));
        if (hi - lo > 16.0f / 255.0f) {
            float dN = max(max(abs(cL - prevY.read(gid - uint2(1, 0)).r),
                               abs(cR - prevY.read(gid + uint2(1, 0)).r)),
                           max(abs(cU - prevY.read(gid - uint2(0, 1)).r),
                               abs(cD - prevY.read(gid + uint2(0, 1)).r)));
            staticHud = 1.0f - smoothstep(2.0f / 255.0f, 5.0f / 255.0f, max(diffC, dN));
        }
    }
    if (staticHud >= 0.99f) {
        outY.write(float4(cRaw, 0.0f, 0.0f, 1.0f), gid);
        return;
    }

    float warped = sampleBicubic16CrispY(currY, pixelPos - 0.5f * uFull, fullSize);

    // Dual-frame disocclusion synthesis & low-confidence fallback (only when needed).
    float holeMix = ef.w * cut;
    if (holeMix > 0.05f || conf < 0.99f) {
        float2 bgU = bgFlow.sample(linClamp, st).xy * scale;
        float bgCurr = sampleBicubic16CrispY(currY, pixelPos - 0.5f * bgU, fullSize);
        float bgPrev = sampleBicubic16CrispY(prevY, pixelPos - 1.5f * bgU, fullSize);
        float bgAgree = 1.0f - smoothstep(0.03f, 0.12f, abs(bgCurr - bgPrev));
        float bgFill = mix(bgCurr, 0.5f * (bgCurr + bgPrev), bgAgree);

        if (holeMix > 0.05f) {
            warped = mix(warped, bgFill, holeMix * 0.80f);
        }
        if (conf < 0.99f) {
            float fallback = mix(cRaw, bgFill, bgAgree * 0.7f);
            warped = mix(fallback, warped, conf);
        }
    }

    float finalY = staticHud > 0.0f ? mix(warped, cRaw, staticHud) : warped;
    outY.write(float4(finalY, 0.0f, 0.0f, 1.0f), gid);
}

// Native chroma-plane extrapolation with 16-tap Bicubic, decoupled confidence,
// disocclusion fill, and static colored HUD lock.
kernel void extrapolateUV(texture2d<float, access::sample> prevUV [[texture(0)]],
                          texture2d<float, access::sample> currUV [[texture(1)]],
                          texture2d<float, access::sample> extrapFlow [[texture(2)]],
                          texture2d<float, access::sample> bgFlow [[texture(3)]],
                          texture2d<float, access::write> outUV [[texture(4)]],
                          constant float *sceneFactor [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    uint w = outUV.get_width(), h = outUV.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 cRaw = currUV.read(gid).rg;
    float cut = *sceneFactor;
    if (cut < 0.02f) {
        outUV.write(float4(cRaw, 0.0f, 1.0f), gid);
        return;
    }

    float2 uvSize = float2(w, h);
    float2 pixelPos = float2(gid) + 0.5f;
    float2 st = pixelPos / uvSize;
    float4 ef = extrapFlow.sample(linClamp, st);
    float2 scale = uvSize / float2(extrapFlow.get_width(), extrapFlow.get_height());
    float2 uChroma = ef.xy * scale * cut;
    float conf = smoothstep(0.10f, 0.45f, ef.z);

    float maxShift = 0.06f * uvSize.x;
    float mag = length(uChroma);
    if (mag > maxShift) {
        uChroma *= (maxShift / mag);
        mag = maxShift;
    }

    if (mag < 0.125f || conf < 0.02f) {
        outUV.write(float4(cRaw, 0.0f, 1.0f), gid);
        return;
    }

    // Lock static high-contrast colored HUD elements (health bars, icons, colored text).
    float staticHud = 0.0f;
    float2 pRaw = prevUV.read(gid).rg;
    float diffC = length(cRaw - pRaw);
    if (diffC < 4.0f / 255.0f && gid.x > 0 && gid.y > 0 && gid.x + 1 < w && gid.y + 1 < h) {
        float2 cL = currUV.read(gid - uint2(1, 0)).rg, cR = currUV.read(gid + uint2(1, 0)).rg;
        float2 cU = currUV.read(gid - uint2(0, 1)).rg, cD = currUV.read(gid + uint2(0, 1)).rg;
        float edge = max(max(length(cRaw - cL), length(cRaw - cR)),
                         max(length(cRaw - cU), length(cRaw - cD)));
        if (edge > 12.0f / 255.0f) {
            float dN = max(max(length(cL - prevUV.read(gid - uint2(1, 0)).rg),
                               length(cR - prevUV.read(gid + uint2(1, 0)).rg)),
                           max(length(cU - prevUV.read(gid - uint2(0, 1)).rg),
                               length(cD - prevUV.read(gid + uint2(0, 1)).rg)));
            staticHud = 1.0f - smoothstep(2.0f / 255.0f, 5.0f / 255.0f, max(diffC, dN));
        }
    }
    if (staticHud >= 0.99f) {
        outUV.write(float4(cRaw, 0.0f, 1.0f), gid);
        return;
    }

    float2 warped = sampleBicubic16UV(currUV, pixelPos - 0.5f * uChroma, uvSize);

    float holeMix = ef.w * cut;
    if (holeMix > 0.05f || conf < 0.99f) {
        float2 bgU = bgFlow.sample(linClamp, st).xy * scale;
        float2 bgCurr = sampleBicubic16UV(currUV, pixelPos - 0.5f * bgU, uvSize);
        float2 bgPrev = sampleBicubic16UV(prevUV, pixelPos - 1.5f * bgU, uvSize);
        float bgAgree = 1.0f - smoothstep(0.03f, 0.12f, length(bgCurr - bgPrev));
        float2 bgFill = mix(bgCurr, 0.5f * (bgCurr + bgPrev), bgAgree);

        if (holeMix > 0.05f) {
            warped = mix(warped, bgFill, holeMix * 0.80f);
        }
        if (conf < 0.99f) {
            float2 fallback = mix(cRaw, bgFill, bgAgree * 0.7f);
            warped = mix(fallback, warped, conf);
        }
    }

    float2 finalUV = staticHud > 0.0f ? mix(warped, cRaw, staticHud) : warped;
    outUV.write(float4(finalUV, 0.0f, 1.0f), gid);
}
