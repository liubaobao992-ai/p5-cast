import Foundation
import Metal
import MetalFX
import MetalPerformanceShaders
import CoreVideo
import QuartzCore
import VeyraCore

struct Effects: Equatable {
    var exposure: Float = 0
    var contrast: Float = 1
    var saturation: Float = 1
    var shadows: Float = 0
    var highlights: Float = 0
    var midtones: Float = 0
    var temperature: Float = 0
    var tint: Float = 0
    var vibrance: Float = 0
    var lut: ColorCube?
    var lutStrength: Float = 1
    var lutEnabled = true
    var denoise: Float = 0
    var sharpen: Float = 0
    var fxaa = false
    var spatial = true
    var compare = false
    var bypass = false

    var activeLUT: ColorCube? { lutEnabled && lutStrength > 0 ? lut : nil }
    var needsGrade: Bool {
        exposure != 0 || saturation != 1 || contrast != 1 || denoise > 0 ||
        shadows != 0 || highlights != 0 || midtones != 0 ||
        temperature != 0 || tint != 0 || vibrance != 0 || activeLUT != nil
    }
}

private struct GradeParameters {
    var basic, tones, color, domainMin, domainScale: SIMD4<Float>
    init(_ fx: Effects) {
        let lut = fx.activeLUT
        basic = SIMD4(fx.exposure, fx.contrast, fx.saturation, fx.denoise)
        tones = SIMD4(fx.shadows, fx.midtones, fx.highlights, fx.vibrance)
        color = SIMD4(fx.temperature, fx.tint, lut == nil ? 0 : fx.lutStrength, 0)
        let low = lut?.minimum ?? SIMD3<Float>.zero
        domainMin = SIMD4(low, 0)
        domainScale = SIMD4(SIMD3<Float>.one / ((lut?.maximum ?? .one) - low), 0)
    }
}

struct RenderResult {
    let picture, original: MTLTexture
}

/// All passes for one frame run on a single Metal command queue. Reusing private
/// textures on that queue is safe because each draw consumes them before the next write.
final class Renderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let screen: MTLRenderPipelineState
    private let cache: CVMetalTextureCache
    private let decode, grade, detail: MTLComputePipelineState
    private let lanczos: MPSImageLanczosScale
    private var buffers: [String: MTLTexture] = [:]
    private var gradeTexture: GradeTexture?
    private let identity = ColorCube(name: "", size: 2) { $0 }
    private var scaler: MTLFXSpatialScaler?
    private var scaleKey: [Int] = []
    private(set) var usingSpatial = false
    private(set) var spatialFailed = false
    private(set) var usingDownscale = false

    init(device: MTLDevice) throws {
        self.device = device
        var cvCache: CVMetalTextureCache?
        guard let q = device.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &cvCache) == kCVReturnSuccess, let cvCache
        else { throw VideoError("无法建立 Metal 队列") }
        queue = q
        cache = cvCache
        lanczos = MPSImageLanczosScale(device: device)
        guard let file = Bundle.main.url(forResource: "Enhance", withExtension: "metal")
                ?? Bundle.module.url(forResource: "Enhance", withExtension: "metal")
        else { throw VideoError("应用缺少 Enhance.metal") }
        let library = try device.makeLibrary(source: String(contentsOf: file, encoding: .utf8), options: nil)
        func compute(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw VideoError("无法加载 \(name)") }
            return try device.makeComputePipelineState(function: function)
        }
        decode = try compute("nv12")
        grade = try compute("grade")
        detail = try compute("detail")
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "screenVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "screenPixel")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        screen = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    private func texture(_ key: String, _ width: Int, _ height: Int, _ usage: MTLTextureUsage = []) throws -> MTLTexture {
        let flags = usage.union([.shaderRead, .shaderWrite])
        if let t = buffers[key], t.width == width, t.height == height, t.usage.isSuperset(of: flags) { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.storageMode = .private
        d.usage = flags
        guard let t = device.makeTexture(descriptor: d) else { throw VideoError("GPU 纹理分配失败") }
        t.label = key
        buffers[key] = t
        return t
    }

    private func plane(_ p: CVPixelBuffer, _ index: Int) throws -> (CVMetalTexture, MTLTexture) {
        var cv: CVMetalTexture?
        let rc = CVMetalTextureCacheCreateTextureFromImage(nil, cache, p, nil, index == 0 ? .r8Unorm : .rg8Unorm,
            CVPixelBufferGetWidthOfPlane(p, index), CVPixelBufferGetHeightOfPlane(p, index), index, &cv)
        guard rc == kCVReturnSuccess, let cv, let tex = CVMetalTextureGetTexture(cv)
        else { throw VideoError("无法共享视频纹理（\(rc)）") }
        return (cv, tex)
    }

    private func pass<T>(_ command: MTLCommandBuffer, _ pipeline: MTLComputePipelineState,
                         _ textures: [MTLTexture], _ values: T) throws {
        guard let encoder = command.makeComputeCommandEncoder(), let dst = textures.last
        else { throw VideoError("Metal 编码器不可用") }
        encoder.setComputePipelineState(pipeline)
        for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
        withUnsafeBytes(of: values) { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        let x = pipeline.threadExecutionWidth
        let y = min(8, pipeline.maxTotalThreadsPerThreadgroup / x)
        encoder.dispatchThreads(.init(width: dst.width, height: dst.height, depth: 1),
                                threadsPerThreadgroup: .init(width: x, height: y, depth: 1))
        encoder.endEncoding()
    }

    private func spatial(_ w: Int, _ h: Int, _ ow: Int, _ oh: Int) -> MTLFXSpatialScaler? {
        let key = [w,h,ow,oh]
        if scaleKey != key {
            scaleKey = key
            scaler = nil
            if MTLFXSpatialScalerDescriptor.supportsDevice(device) {
                let d = MTLFXSpatialScalerDescriptor()
                d.inputWidth = w
                d.inputHeight = h
                d.outputWidth = ow
                d.outputHeight = oh
                d.colorTextureFormat = .bgra8Unorm
                d.outputTextureFormat = .bgra8Unorm
                d.colorProcessingMode = .perceptual
                scaler = d.makeSpatialScaler(device: device)
            }
        }
        return scaler
    }

    private func downscale(_ source: MTLTexture, to target: (Int, Int), key: String,
                           command: MTLCommandBuffer) throws -> MTLTexture {
        let destination = try texture(key, target.0, target.1)
        lanczos.encode(commandBuffer: command, sourceTexture: source, destinationTexture: destination)
        return destination
    }

    /// MetalFX already rendered every output pixel. A matching drawable needs only a copy.
    func copyFullscreen(_ image: MTLTexture, to destination: MTLTexture, command: MTLCommandBuffer) -> Bool {
        guard !destination.isFramebufferOnly, image.pixelFormat == destination.pixelFormat,
              image.width == destination.width, image.height == destination.height,
              let blit = command.makeBlitCommandEncoder() else { return false }
        blit.copy(from: image, to: destination)
        blit.endEncoding()
        return true
    }

    func encode(_ frame: VideoFrame, effects fx: Effects, target: (Int,Int),
                command: MTLCommandBuffer) throws -> RenderResult {
        let p = frame.buffer, w = frame.displayWidth, h = frame.displayHeight
        let format = CVPixelBufferGetPixelFormatType(p)
        let full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard format == videoNV12 || full else { throw VideoError("仅支持双平面 NV12 输入") }
        let matrix = CVBufferCopyAttachment(p, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let transfer = CVBufferCopyAttachment(p, kCVImageBufferTransferFunctionKey, nil) as? String
        if transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String ||
           transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String {
            throw VideoError("当前版本仅支持 SDR，请将输入设为 SDR")
        }
        let kind: Float = matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String ? 601 :
            (matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String ? 2020 : 709)
        let (yy, luma) = try plane(p, 0), (cc, chroma) = try plane(p, 1)
        command.addCompletedHandler { _ in withExtendedLifetime((p, yy, cc)) {} }
        let wantsScale = fx.spatial && !fx.bypass && target.0 > w && target.1 > h
        let wantsDownscale = target.0 < w || target.1 < h
        let scale = wantsScale ? spatial(w,h,target.0,target.1) : nil
        usingSpatial = scale != nil
        spatialFailed = wantsScale && !usingSpatial
        usingDownscale = wantsDownscale
        let usage = scale?.colorTextureUsage ?? []
        let raw = try texture("decoded", w, h, usage)
        // Non-interpolated and file frames bind their own plane twice. The
        // shader takes the normal decode path unless the references are 2×.
        var before = luma, after = luma
        if let refs = frame.detailReferences {
            let (cvA, a) = try plane(refs.0,0)
            let (cvB, b) = try plane(refs.1,0)
            before = a
            after = b
            command.addCompletedHandler { _ in withExtendedLifetime((refs,cvA,cvB)) {} }
        }
        try pass(command, decode, [luma, chroma, before, after, raw], SIMD4<Float>(full ? 0 : 16, full ? 255 : 219, full ? 255 : 224, kind))
        var image = raw
        if !fx.bypass && fx.needsGrade {
            image = try texture("graded", w, h, usage)
            let table = fx.lut ?? identity
            if gradeTexture?.cube !== table {
                gradeTexture = try GradeTexture(table, device: device)
            }
            guard let gradeTexture else { throw VideoError("无法读取 LUT 纹理") }
            try pass(command, grade, [raw, gradeTexture.texture, image], GradeParameters(fx))
        }
        if !fx.bypass && (fx.fxaa || fx.sharpen > 0) {
            let dest = try texture("detail", w, h, usage)
            try pass(command, detail, [image,dest], SIMD2<Float>(fx.fxaa ? 1 : 0,fx.sharpen))
            image = dest
        }
        if let scale {
            let scaled = try texture("MetalFX", target.0, target.1, scale.outputTextureUsage)
            scale.colorTexture = image
            scale.outputTexture = scaled
            scale.encode(commandBuffer: command)
            image = scaled
        } else if wantsDownscale {
            image = try downscale(image, to: target, key: "LanczosPicture", command: command)
        }
        CVMetalTextureCacheFlush(cache, 0)
        let original: MTLTexture
        if wantsDownscale && fx.compare && !fx.bypass && image !== raw {
            original = try downscale(raw, to: target, key: "LanczosOriginal", command: command)
        } else {
            original = image === raw && wantsDownscale ? image : raw
        }
        return RenderResult(picture: image, original: original)
    }
}
