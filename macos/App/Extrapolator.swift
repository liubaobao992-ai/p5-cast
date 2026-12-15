import Foundation
import CoreMedia
import CoreVideo
import Metal

/// Native-resolution Metal forward motion extrapolator (v2).
/// Multi-feature pyramid (Y+Cb+Cr+grad) + temporal flow prior + dense 25-pt advection
/// with acceleration damping & disocclusion fill + 16-tap Bicubic Catmull-Rom warp.
final class Extrapolator {
    private struct FlowParams {
        var hasPrior: Int32
        var hasTemporal: Int32
        var searchRadius: Int32
        var smoothness: Float
        var maxFlow: Float
    }

    private struct AdvectParams {
        var hasTemporal: Int32
    }

    let width: Int
    let height: Int
    private(set) var lastGpuMS: Double = 0

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let pool: PixelPool

    private let pFeatL1: MTLComputePipelineState
    private let pDown: MTLComputePipelineState
    private let pEst: MTLComputePipelineState
    private let pProp: MTLComputePipelineState
    private let pSmooth: MTLComputePipelineState
    private let pCut: MTLComputePipelineState
    private let pAdvect: MTLComputePipelineState
    private let pExtrapY: MTLComputePipelineState
    private let pExtrapUV: MTLComputePipelineState

    // Multi-feature pyramid sizes: L1 (1/2), L2 (1/4), L3 (1/8), L4 (1/16), L5 (1/32)
    private let pyrSizes: [(Int, Int)]
    private var pyrA: [MTLTexture]
    private var pyrB: [MTLTexture]
    private weak var cachedABuffer: CVPixelBuffer?
    private var cachedATime = CMTime.invalid

    // Coarse-to-fine levels: L5 -> L4 -> L3 -> L2 -> L1 (bwd), L5 -> L4 -> L3 -> L2 (fwd)
    private let bwdLevels: [Int]
    private let fwdLevels: [Int]
    private let bwdRaw: [MTLTexture]
    private var bwdSmooth: [MTLTexture]
    private var prevBwdL1: MTLTexture
    private var hasTemporalFlow = false
    private let fwdRaw: [MTLTexture]
    private let fwdSmooth: [MTLTexture]
    private let extrapFlow: MTLTexture
    private let bgFlow: MTLTexture
    private let sceneFactor: MTLBuffer

    init(width: Int, height: Int) throws {
        guard width >= 128, height >= 72, width <= 8192, height <= 4320 else {
            throw VideoError("外推不支持当前画面尺寸（\(width)×\(height)）")
        }
        var cvCache: CVMetalTextureCache?
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, dev, nil, &cvCache) == kCVReturnSuccess, let cvCache,
              let file = Bundle.main.url(forResource: "Extrapolate", withExtension: "metal")
                  ?? Bundle.module.url(forResource: "Extrapolate", withExtension: "metal")
        else {
            throw VideoError("无法初始化 Metal 外推管线")
        }
        self.width = width
        self.height = height
        self.device = dev
        self.queue = q
        self.cache = cvCache
        self.pool = try PixelPool(width: width, height: height)

        let library = try dev.makeLibrary(source: String(contentsOf: file, encoding: .utf8), options: nil)
        func makePSO(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = library.makeFunction(name: name) else { throw VideoError("缺少外推着色器 \(name)") }
            return try dev.makeComputePipelineState(function: fn)
        }
        pFeatL1 = try makePSO("buildFeatureL1")
        pDown = try makePSO("downsampleFeature2x")
        pEst = try makePSO("estimateFlow")
        pProp = try makePSO("propagateFlow")
        pSmooth = try makePSO("smoothFlow")
        pCut = try makePSO("sceneCutMetric")
        pAdvect = try makePSO("advectFlow")
        pExtrapY = try makePSO("extrapolateY")
        pExtrapUV = try makePSO("extrapolateUV")

        func makeTex(_ w: Int, _ h: Int, _ fmt: MTLPixelFormat) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
            d.storageMode = .private
            d.usage = [.shaderRead, .shaderWrite]
            guard let t = dev.makeTexture(descriptor: d) else { throw VideoError("无法分配外推纹理") }
            return t
        }

        // Build 5 multi-feature pyramid levels (rgba8Unorm: Y, Cb, Cr, gradMag).
        var sizes: [(Int, Int)] = []
        var pw = width, ph = height
        for _ in 0..<5 {
            pw = max(16, pw / 2)
            ph = max(16, ph / 2)
            sizes.append((pw, ph))
        }
        pyrSizes = sizes
        pyrA = try sizes.map { try makeTex($0.0, $0.1, .rgba8Unorm) }
        pyrB = try sizes.map { try makeTex($0.0, $0.1, .rgba8Unorm) }

        bwdLevels = [4, 3, 2, 1, 0]
        fwdLevels = [4, 3, 2, 1]
        bwdRaw = try bwdLevels.map { try makeTex(sizes[$0].0, sizes[$0].1, .rgba16Float) }
        bwdSmooth = try bwdLevels.map { try makeTex(sizes[$0].0, sizes[$0].1, .rgba16Float) }
        prevBwdL1 = try makeTex(sizes[0].0, sizes[0].1, .rgba16Float)
        fwdRaw = try fwdLevels.map { try makeTex(sizes[$0].0, sizes[$0].1, .rgba16Float) }
        fwdSmooth = try fwdLevels.map { try makeTex(sizes[$0].0, sizes[$0].1, .rgba16Float) }
        extrapFlow = try makeTex(sizes[0].0, sizes[0].1, .rgba16Float)
        bgFlow = try makeTex(sizes[0].0, sizes[0].1, .rg16Float)

        guard let cutBuf = dev.makeBuffer(length: MemoryLayout<Float>.size, options: .storageModePrivate) else {
            throw VideoError("无法分配场景切换缓冲")
        }
        sceneFactor = cutBuf
    }

    private func plane(_ buffer: CVPixelBuffer, _ index: Int, writable: Bool) throws -> (CVMetalTexture, MTLTexture) {
        let usage: MTLTextureUsage = writable ? [.shaderWrite, .shaderRead] : .shaderRead
        let attrs = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
        var cv: CVMetalTexture?
        let fmt: MTLPixelFormat = index == 0 ? .r8Unorm : .rg8Unorm
        let rc = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, attrs, fmt,
            CVPixelBufferGetWidthOfPlane(buffer, index),
            CVPixelBufferGetHeightOfPlane(buffer, index),
            index, &cv
        )
        guard rc == kCVReturnSuccess, let cv, let tex = CVMetalTextureGetTexture(cv) else {
            throw VideoError("外推无法共享视频平面（\(rc)）")
        }
        return (cv, tex)
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pso: MTLComputePipelineState, _ w: Int, _ h: Int) {
        let tw = pso.threadExecutionWidth
        let th = min(8, pso.maxTotalThreadsPerThreadgroup / tw)
        enc.setComputePipelineState(pso)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    func reset() {
        cachedABuffer = nil
        cachedATime = .invalid
        hasTemporalFlow = false
        CVMetalTextureCacheFlush(cache, 0)
    }

    /// Extrapolate +0.5 frame ahead of `curr`, returning a native-resolution NV12 VideoFrame.
    func extrapolate(_ prev: VideoFrame, _ curr: VideoFrame) throws -> VideoFrame {
        guard prev.width == width, prev.height == height,
              curr.width == width, curr.height == height,
              CVPixelBufferGetPixelFormatType(prev.buffer) == videoNV12,
              CVPixelBufferGetPixelFormatType(curr.buffer) == videoNV12,
              curr.time > prev.time else {
            throw VideoError("外推参考帧格式或时间不连续")
        }

        let delta = CMTimeSubtract(curr.time, prev.time)
        let targetTime = CMTimeAdd(curr.time, CMTimeMultiplyByRatio(delta, multiplier: 1, divisor: 2))
        let output = try pool.make()
        CVBufferPropagateAttachments(curr.buffer, output)

        let (cvPrevY, prevY) = try plane(prev.buffer, 0, writable: false)
        let (cvPrevUV, prevUV) = try plane(prev.buffer, 1, writable: false)
        let (cvCurrY, currY) = try plane(curr.buffer, 0, writable: false)
        let (cvCurrUV, currUV) = try plane(curr.buffer, 1, writable: false)
        let (cvOutY, outY) = try plane(output, 0, writable: true)
        let (cvOutUV, outUV) = try plane(output, 1, writable: true)

        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            throw VideoError("Metal 外推编码器不可用")
        }

        // Reuse prev's multi-feature pyramid & temporal flow if prev was the previous call's curr.
        let reusePrev = (cachedABuffer === prev.buffer && cachedATime == prev.time)
        let useTemporal = reusePrev && hasTemporalFlow

        if !reusePrev {
            enc.setTexture(prevY, index: 0)
            enc.setTexture(prevUV, index: 1)
            enc.setTexture(pyrA[0], index: 2)
            dispatch(enc, pFeatL1, pyrSizes[0].0, pyrSizes[0].1)
            for i in 1..<pyrSizes.count {
                enc.setTexture(pyrA[i - 1], index: 0)
                enc.setTexture(pyrA[i], index: 1)
                dispatch(enc, pDown, pyrSizes[i].0, pyrSizes[i].1)
            }
        }
        enc.setTexture(currY, index: 0)
        enc.setTexture(currUV, index: 1)
        enc.setTexture(pyrB[0], index: 2)
        dispatch(enc, pFeatL1, pyrSizes[0].0, pyrSizes[0].1)
        for i in 1..<pyrSizes.count {
            enc.setTexture(pyrB[i - 1], index: 0)
            enc.setTexture(pyrB[i], index: 1)
            dispatch(enc, pDown, pyrSizes[i].0, pyrSizes[i].1)
        }

        // Coarse-to-fine backward flow (curr -> prev) down to L1 (1280x720 for 2K input).
        for (step, pyrIdx) in bwdLevels.enumerated() {
            let (fw, fh) = pyrSizes[pyrIdx]
            // Use radius=3 at L4 & L3 so thin/small objects lost at L5 can still lock onto fast motion.
            let radius: Int32 = step == 0 ? 4 : (pyrIdx == 3 || pyrIdx == 2 ? 3 : (step == bwdLevels.count - 1 ? 1 : 2))
            // Feed temporal prior at finer levels (L2 and L1) where motion is well-localized.
            let temporalHere: Int32 = (useTemporal && step >= 3) ? 1 : 0
            var params = FlowParams(hasPrior: step == 0 ? 0 : 1,
                                    hasTemporal: temporalHere,
                                    searchRadius: radius,
                                    smoothness: 0.25,
                                    maxFlow: Float(fw) * 0.22)
            enc.setTexture(pyrB[pyrIdx], index: 0)
            enc.setTexture(pyrA[pyrIdx], index: 1)
            enc.setTexture(step == 0 ? bwdSmooth[0] : bwdSmooth[step - 1], index: 2)
            enc.setTexture(prevBwdL1, index: 3)
            enc.setTexture(bwdRaw[step], index: 4)
            enc.setBytes(&params, length: MemoryLayout<FlowParams>.size, index: 0)
            dispatch(enc, pEst, fw, fh)

            enc.setTexture(pyrB[pyrIdx], index: 0)
            enc.setTexture(bwdRaw[step], index: 1)
            enc.setTexture(bwdSmooth[step], index: 2)
            dispatch(enc, pSmooth, fw, fh)

            // Spatial PatchMatch propagation at L3 (320x180) and L2 (640x360) so thin/small
            // fast objects lock onto true motion before finer levels inherit the prior.
            if pyrIdx == 2 || pyrIdx == 1 {
                enc.setTexture(pyrB[pyrIdx], index: 0)
                enc.setTexture(pyrA[pyrIdx], index: 1)
                enc.setTexture(bwdSmooth[step], index: 2)
                enc.setTexture(bwdRaw[step], index: 3)
                dispatch(enc, pProp, fw, fh)

                enc.setTexture(pyrB[pyrIdx], index: 0)
                enc.setTexture(bwdRaw[step], index: 1)
                enc.setTexture(bwdSmooth[step], index: 2)
                dispatch(enc, pSmooth, fw, fh)
            }
        }

        // Coarse-to-fine forward flow (prev -> curr) down to L2 (640x360) for FB consistency.
        for (step, pyrIdx) in fwdLevels.enumerated() {
            let (fw, fh) = pyrSizes[pyrIdx]
            let radius: Int32 = step == 0 ? 4 : (pyrIdx == 3 || pyrIdx == 2 ? 3 : 2)
            var params = FlowParams(hasPrior: step == 0 ? 0 : 1,
                                    hasTemporal: 0,
                                    searchRadius: radius,
                                    smoothness: 0.25,
                                    maxFlow: Float(fw) * 0.22)
            enc.setTexture(pyrA[pyrIdx], index: 0)
            enc.setTexture(pyrB[pyrIdx], index: 1)
            enc.setTexture(step == 0 ? fwdSmooth[0] : fwdSmooth[step - 1], index: 2)
            enc.setTexture(prevBwdL1, index: 3)
            enc.setTexture(fwdRaw[step], index: 4)
            enc.setBytes(&params, length: MemoryLayout<FlowParams>.size, index: 0)
            dispatch(enc, pEst, fw, fh)

            enc.setTexture(pyrA[pyrIdx], index: 0)
            enc.setTexture(fwdRaw[step], index: 1)
            enc.setTexture(fwdSmooth[step], index: 2)
            dispatch(enc, pSmooth, fw, fh)

            if pyrIdx == 2 || pyrIdx == 1 {
                enc.setTexture(pyrA[pyrIdx], index: 0)
                enc.setTexture(pyrB[pyrIdx], index: 1)
                enc.setTexture(fwdSmooth[step], index: 2)
                enc.setTexture(fwdRaw[step], index: 3)
                dispatch(enc, pProp, fw, fh)

                enc.setTexture(pyrA[pyrIdx], index: 0)
                enc.setTexture(fwdRaw[step], index: 1)
                enc.setTexture(fwdSmooth[step], index: 2)
                dispatch(enc, pSmooth, fw, fh)
            }
        }

        // Global scene-cut metric on L2 bwdFlow (index 3 in bwdSmooth).
        enc.setComputePipelineState(pCut)
        enc.setTexture(bwdSmooth[3], index: 0)
        enc.setBuffer(sceneFactor, offset: 0, index: 0)
        enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        // Advect velocity forward by +0.5 frame at L1 with temporal acceleration damping & bgFlow.
        var advParams = AdvectParams(hasTemporal: useTemporal ? 1 : 0)
        enc.setTexture(bwdSmooth.last!, index: 0)
        enc.setTexture(fwdSmooth.last!, index: 1)
        enc.setTexture(prevBwdL1, index: 2)
        enc.setTexture(extrapFlow, index: 3)
        enc.setTexture(bgFlow, index: 4)
        enc.setBytes(&advParams, length: MemoryLayout<AdvectParams>.size, index: 0)
        dispatch(enc, pAdvect, pyrSizes[0].0, pyrSizes[0].1)

        // Native-resolution Y plane extrapolation (16-tap Bicubic + micro-CAS + disocclusion + HUD lock).
        enc.setTexture(prevY, index: 0)
        enc.setTexture(currY, index: 1)
        enc.setTexture(extrapFlow, index: 2)
        enc.setTexture(bgFlow, index: 3)
        enc.setTexture(outY, index: 4)
        enc.setBuffer(sceneFactor, offset: 0, index: 0)
        dispatch(enc, pExtrapY, width, height)

        // Native chroma plane extrapolation (with static colored HUD lock + disocclusion fill).
        enc.setTexture(prevUV, index: 0)
        enc.setTexture(currUV, index: 1)
        enc.setTexture(extrapFlow, index: 2)
        enc.setTexture(bgFlow, index: 3)
        enc.setTexture(outUV, index: 4)
        enc.setBuffer(sceneFactor, offset: 0, index: 0)
        dispatch(enc, pExtrapUV, outUV.width, outUV.height)

        enc.endEncoding()
        let keepAlive = (prev.buffer, curr.buffer, output, cvPrevY, cvPrevUV, cvCurrY, cvCurrUV, cvOutY, cvOutUV)
        cmd.addCompletedHandler { _ in withExtendedLifetime(keepAlive) {} }
        cmd.commit()
        cmd.waitUntilCompleted()
        CVMetalTextureCacheFlush(cache, 0)

        if let err = cmd.error { throw err }
        guard cmd.status == .completed else { throw VideoError("Metal 外推未完成") }
        lastGpuMS = max(0, (cmd.gpuEndTime - cmd.gpuStartTime) * 1000)

        // Swap pyramids and save L1 bwdSmooth as next frame's temporal prior (zero copy!).
        swap(&pyrA, &pyrB)
        let lastIdx = bwdSmooth.count - 1
        swap(&bwdSmooth[lastIdx], &prevBwdL1)
        cachedABuffer = curr.buffer
        cachedATime = curr.time
        hasTemporalFlow = true

        var result = VideoFrame(output, time: targetTime, method: .extrapolation)
        result.liveCapture = curr.liveCapture
        return result
    }
}
